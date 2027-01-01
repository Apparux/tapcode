#Requires -Version 5.1
<#
.SYNOPSIS
Tap-Code Windows 实例管理工具（随发布包提供，支持 PowerShell 5.1 与 PowerShell 7）。

.DESCRIPTION
管理当前用户的 Tap-Code 执行内核实例：
  status | start | stop | restart | update | apply | rollback | channel | logs | token | uninstall | help

设计原则：
- 仅操作当前用户目录（%LOCALAPPDATA%\<实例> 与 %APPDATA%\<实例>），不请求管理员权限。
- 停止服务时仅按记录的 PID 并核对可执行文件路径位于本实例目录内后停止后端进程，
  绝不按进程名称强杀，也不中止受保管程序或 CLI 子进程。
- 自动启动使用当前用户登录计划任务（有限权限，不随任务停止而终止子进程；保管程序通过
  CREATE_BREAKAWAY_FROM_JOB 脱离作业对象以保持更新与重启期间会话不中断）。
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$CliArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$script:TapUtf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:TapLogFile = $null
$script:TapHealthTimeoutSec = 25
$script:TapPollIntervalMs = 300
$script:TapStopTimeoutSec = 10
$script:TapStopPollIntervalMs = 200

function Write-TapLogLine {
    param([string]$Line)
    if (-not $script:TapLogFile) { return }
    try {
        [System.IO.File]::AppendAllText($script:TapLogFile, "$Line`n", $script:TapUtf8NoBom)
    } catch {}
}

function Write-TapError {
    param([string]$Message)
    $line = "tap-code: $Message"
    [Console]::Error.WriteLine($line)
    Write-TapLogLine -Line $line
}

function Write-TapInfo {
    param([string]$Message)
    [Console]::Out.WriteLine($Message)
    Write-TapLogLine -Line $Message
}

function Test-TapInstanceName {
    param([string]$Name)
    if ([string]::IsNullOrEmpty($Name)) { return $false }
    if ($Name -cnotmatch '^[a-z][a-z0-9-]{0,63}$') { return $false }
    return $true
}

function Get-TapNormalizedFullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    } catch {
        return $null
    }
}

function Test-TapPathUnderRoot {
    param(
        [string]$Path,
        [string]$Root
    )
    $fullPath = Get-TapNormalizedFullPath $Path
    $fullRoot = Get-TapNormalizedFullPath $Root
    if (-not $fullPath -or -not $fullRoot) { return $false }
    if ($fullPath.Equals($fullRoot, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    $prefix = $fullRoot + [System.IO.Path]::DirectorySeparatorChar
    return $fullPath.StartsWith($prefix, [System.StringComparison]::OrdinalIgnoreCase)
}

function Get-TapInstancePaths {
    param([string]$InstanceName)

    $localAppData = $env:LOCALAPPDATA
    $appData = $env:APPDATA
    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        throw '未设置 LOCALAPPDATA 环境变量，无法定位安装目录。'
    }
    if ([string]::IsNullOrWhiteSpace($appData)) {
        throw '未设置 APPDATA 环境变量，无法定位配置目录。'
    }

    $installDir = Join-Path $localAppData $InstanceName
    $configDir = Join-Path $appData $InstanceName
    if (-not (Test-TapPathUnderRoot -Path $installDir -Root $localAppData)) {
        throw "安装目录超出 LOCALAPPDATA 范围：$installDir"
    }
    if (-not (Test-TapPathUnderRoot -Path $configDir -Root $appData)) {
        throw "配置目录超出 APPDATA 范围：$configDir"
    }

    return [PSCustomObject]@{
        Name          = $InstanceName
        LocalAppData  = (Get-TapNormalizedFullPath $localAppData)
        AppData       = (Get-TapNormalizedFullPath $appData)
        InstallDir    = (Get-TapNormalizedFullPath $installDir)
        ReleasesDir   = (Join-Path $installDir 'releases')
        PendingDir    = (Join-Path $installDir 'pending')
        CurrentLink   = (Join-Path $installDir 'current')
        CurrentFile   = (Join-Path $installDir 'current.txt')
        BinDir        = (Join-Path $installDir 'bin')
        CmdShim       = (Join-Path (Join-Path $installDir 'bin') "$InstanceName.cmd")
        DataDir       = (Join-Path $installDir 'data')
        PidFile       = (Join-Path (Join-Path $installDir 'data') 'server.pid')
        LogFile       = (Join-Path (Join-Path (Join-Path $installDir 'data') 'logs') 'tap-code.log')
        ChannelFile   = (Join-Path (Join-Path $installDir 'data') 'update-channel')
        DeployLock    = (Join-Path $installDir '.deploy.lock')
        PendingDelete = (Join-Path $installDir '.pending-delete')
        MarkerFile    = (Join-Path $installDir '.tap-code-managed')
        ConfigDir     = (Get-TapNormalizedFullPath $configDir)
        EnvFile       = (Join-Path $configDir 'server.env')
        TaskName      = "Tap-Code-$InstanceName"
    }
}

function Read-TapEnvFile {
    param([string]$EnvFile)
    $map = @{}
    if (-not (Test-Path -LiteralPath $EnvFile -PathType Leaf)) {
        return $map
    }
    foreach ($rawLine in [System.IO.File]::ReadAllLines($EnvFile)) {
        $line = $rawLine.Trim()
        if ([string]::IsNullOrEmpty($line) -or $line.StartsWith('#') -or $line.StartsWith(';')) {
            continue
        }
        $eq = $line.IndexOf('=')
        if ($eq -le 0) { continue }
        $key = $line.Substring(0, $eq).Trim()
        $val = $line.Substring($eq + 1).Trim()
        if ($val.Length -ge 2) {
            if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        if ($key) {
            $map[$key] = $val
        }
    }
    return $map
}

function Test-TapSafeReleaseName {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $false }
    if ($Name -match '[/\\]') { return $false }
    if ($Name -eq '.' -or $Name -eq '..' -or $Name.StartsWith('.')) { return $false }
    foreach ($ch in $Name.ToCharArray()) {
        if ([int]$ch -lt 32) { return $false }
    }
    return $true
}

function Test-TapIsJunction {
    param([string]$Path)
    try {
        if (-not (Test-Path -LiteralPath $Path)) { return $false }
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction Stop
        return [bool]($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
    } catch {
        return $false
    }
}

function Test-TapTraversableJunction {
    param([string]$Path)
    if (-not (Test-TapIsJunction -Path $Path)) { return $false }
    try {
        return [bool](
            (Test-Path -LiteralPath (Join-Path $Path 'release.json') -PathType Leaf -ErrorAction Stop) -or
            (Test-Path -LiteralPath (Join-Path $Path 'tap-code-server.exe') -PathType Leaf -ErrorAction Stop) -or
            (Test-Path -LiteralPath (Join-Path $Path (Join-Path 'app-web' 'index.html')) -PathType Leaf -ErrorAction Stop)
        )
    } catch {
        return $false
    }
}

function Remove-TapManageJunction {
    param([string]$JunctionPath)
    if (-not (Test-Path -LiteralPath $JunctionPath)) { return }
    $item = Get-Item -LiteralPath $JunctionPath -Force -ErrorAction Stop
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        [System.IO.Directory]::Delete($JunctionPath, $false)
    } else {
        throw "路径不是目录联结，拒绝删除：$JunctionPath"
    }
}

function New-TapManageJunction {
    param(
        [string]$JunctionPath,
        [string]$TargetPath
    )
    New-Item -ItemType Junction -Path $JunctionPath -Target $TargetPath -Force | Out-Null
}

function Get-TapCurrentReleaseName {
    param([PSCustomObject]$Paths)

    if (Test-Path -LiteralPath $Paths.CurrentFile -PathType Leaf) {
        $relName = ([System.IO.File]::ReadAllText($Paths.CurrentFile)).Trim()
        if (Test-TapSafeReleaseName -Name $relName) {
            $candidate = Join-Path $Paths.ReleasesDir $relName
            if ((Test-TapPathUnderRoot -Path $candidate -Root $Paths.ReleasesDir) -and (Test-Path -LiteralPath $candidate -PathType Container)) {
                return $relName
            }
        }
    }
    if (Test-TapIsJunction -Path $Paths.CurrentLink) {
        try {
            $item = Get-Item -LiteralPath $Paths.CurrentLink -Force -ErrorAction Stop
            $target = $null
            if ($item.PSObject.Properties['Target'] -and $item.Target) {
                $target = @($item.Target)[0]
            }
            if ($target) {
                $name = Split-Path -Leaf ([string]$target)
                if (Test-TapSafeReleaseName -Name $name) {
                    return $name
                }
            }
        } catch {}
    }
    return $null
}

function Get-TapActiveReleaseDir {
    param([PSCustomObject]$Paths)

    $relName = Get-TapCurrentReleaseName -Paths $Paths
    if ($relName) {
        $candidate = Join-Path $Paths.ReleasesDir $relName
        if ((Test-TapPathUnderRoot -Path $candidate -Root $Paths.ReleasesDir) -and (Test-Path -LiteralPath $candidate -PathType Container)) {
            return (Get-TapNormalizedFullPath $candidate)
        }
    }
    if ((Test-Path -LiteralPath $Paths.CurrentLink -PathType Container) -and
        ((-not (Test-TapIsJunction -Path $Paths.CurrentLink)) -or (Test-TapTraversableJunction -Path $Paths.CurrentLink))) {
        return (Get-TapNormalizedFullPath $Paths.CurrentLink)
    }
    return $null
}

function Read-TapReleaseInfo {
    param([string]$ReleaseDir)
    if (-not $ReleaseDir) { return $null }
    $metaPath = Join-Path $ReleaseDir 'release.json'
    if (-not (Test-Path -LiteralPath $metaPath -PathType Leaf)) { return $null }
    try {
        return (Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json)
    } catch {
        return $null
    }
}

function Get-TapReleaseField {
    param(
        [string]$ReleaseDir,
        [string]$Field
    )
    $info = Read-TapReleaseInfo -ReleaseDir $ReleaseDir
    if (-not $info) { return '' }
    if ($info.PSObject.Properties[$Field] -and $null -ne $info.$Field) {
        return ([string]$info.$Field).Trim()
    }
    return ''
}

function Write-TapCurrentPointerFile {
    param(
        [string]$CurrentFile,
        [string]$ReleaseName
    )
    $tmp = "$CurrentFile.tmp." + [System.Guid]::NewGuid().ToString('N')
    try {
        [System.IO.File]::WriteAllText($tmp, "$ReleaseName`r`n", $script:TapUtf8NoBom)
        [System.IO.File]::Copy($tmp, $CurrentFile, $true)
    } finally {
        if (Test-Path -LiteralPath $tmp) {
            Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
        }
    }
}

function Switch-TapCurrentRelease {
    param(
        [PSCustomObject]$Paths,
        [string]$ReleaseName
    )
    if (-not (Test-TapSafeReleaseName -Name $ReleaseName)) {
        throw "发布版本目录名称不合法：$ReleaseName"
    }
    $newReleaseDir = Join-Path $Paths.ReleasesDir $ReleaseName
    if (-not (Test-TapPathUnderRoot -Path $newReleaseDir -Root $Paths.ReleasesDir) -or
        -not (Test-Path -LiteralPath $newReleaseDir -PathType Container)) {
        throw "目标发布版本目录不存在：$newReleaseDir"
    }

    $oldName = Get-TapCurrentReleaseName -Paths $Paths
    $oldDir = if ($oldName) { Join-Path $Paths.ReleasesDir $oldName } else { $null }
    $linkExists = Test-Path -LiteralPath $Paths.CurrentLink
    $hadJunction = Test-TapIsJunction -Path $Paths.CurrentLink
    if ($linkExists -and -not $hadJunction) {
        throw "current 路径不是目录联结，拒绝覆盖：$($Paths.CurrentLink)"
    }

    $junctionSwitched = $false
    try {
        if ($hadJunction) {
            Remove-TapManageJunction -JunctionPath $Paths.CurrentLink
        }
        New-TapManageJunction -JunctionPath $Paths.CurrentLink -TargetPath $newReleaseDir
        $junctionSwitched = $true
    } catch {
        # 切换失败时把目录联结恢复至原版本，且不改写 current.txt，保证两者一致留在原版本。
        if ($hadJunction -and $oldDir -and (Test-Path -LiteralPath $oldDir -PathType Container)) {
            try {
                if (Test-TapIsJunction -Path $Paths.CurrentLink) {
                    Remove-TapManageJunction -JunctionPath $Paths.CurrentLink
                }
                New-TapManageJunction -JunctionPath $Paths.CurrentLink -TargetPath $oldDir
            } catch {}
        }
        if ($hadJunction) {
            throw "切换 current 目录联结失败，已保留原版本：$($_.Exception.Message)"
        }
        # 非 NTFS 卷无法创建目录联结时，由 current.txt 指针文件兜底。
        $junctionSwitched = $false
    }

    try {
        Write-TapCurrentPointerFile -CurrentFile $Paths.CurrentFile -ReleaseName $ReleaseName
    } catch {
        if ($junctionSwitched) {
            try {
                if (Test-TapIsJunction -Path $Paths.CurrentLink) {
                    Remove-TapManageJunction -JunctionPath $Paths.CurrentLink
                }
                if ($hadJunction -and $oldDir -and (Test-Path -LiteralPath $oldDir -PathType Container)) {
                    New-TapManageJunction -JunctionPath $Paths.CurrentLink -TargetPath $oldDir
                }
            } catch {}
        }
        throw "更新 current.txt 失败，已恢复原版本：$($_.Exception.Message)"
    }

    return [PSCustomObject]@{
        ReleaseName = $ReleaseName
        HasJunction = $junctionSwitched
    }
}

function Read-TapPidRecord {
    param([string]$PidFile)
    if (-not (Test-Path -LiteralPath $PidFile -PathType Leaf)) { return $null }
    try {
        $raw = ([System.IO.File]::ReadAllText($PidFile)).Trim()
        if ([string]::IsNullOrEmpty($raw)) { return $null }
        if ($raw.StartsWith('{')) {
            $obj = $raw | ConvertFrom-Json
            if ($obj -and $obj.PSObject.Properties['pid'] -and $obj.pid -and ([int]$obj.pid -gt 0)) {
                $exeVal = if ($obj.PSObject.Properties['exe']) { [string]$obj.exe } else { '' }
                $startedVal = if ($obj.PSObject.Properties['startedAt']) { [string]$obj.startedAt } else { '' }
                return [PSCustomObject]@{
                    Pid       = [int]$obj.pid
                    Exe       = $exeVal
                    StartedAt = $startedVal
                }
            }
            return $null
        }
        $parsed = 0
        if ([int]::TryParse($raw, [ref]$parsed) -and $parsed -gt 0) {
            return [PSCustomObject]@{
                Pid       = $parsed
                Exe       = ''
                StartedAt = ''
            }
        }
        return $null
    } catch {
        return $null
    }
}

function Get-TapProcessInfo {
    param([int]$ProcessId)
    try {
        $proc = Get-Process -Id $ProcessId -ErrorAction Stop
        $exePath = $null
        try {
            $exePath = $proc.Path
        } catch {
            try { $exePath = $proc.MainModule.FileName } catch { $exePath = $null }
        }
        return [PSCustomObject]@{
            Id        = $proc.Id
            Path      = $exePath
            HasExited = $proc.HasExited
        }
    } catch {
        return $null
    }
}

function Test-TapProcessBelongsToInstance {
    param(
        [PSCustomObject]$ProcessInfo,
        [PSCustomObject]$Paths
    )
    if (-not $ProcessInfo -or $ProcessInfo.HasExited) { return $false }
    if ([string]::IsNullOrWhiteSpace($ProcessInfo.Path)) { return $false }
    $normExe = Get-TapNormalizedFullPath $ProcessInfo.Path
    if (-not $normExe) { return $false }
    if (-not $normExe.EndsWith('\tap-code-server.exe', [System.StringComparison]::OrdinalIgnoreCase)) {
        return $false
    }
    return (Test-TapPathUnderRoot -Path $normExe -Root $Paths.ReleasesDir) -or
           (Test-TapPathUnderRoot -Path $normExe -Root $Paths.CurrentLink)
}

function Get-TapRunningBackend {
    param([PSCustomObject]$Paths)
    $rec = Read-TapPidRecord $Paths.PidFile
    if (-not $rec) { return $null }
    $info = Get-TapProcessInfo -ProcessId $rec.Pid
    if (-not $info) { return $null }
    if (-not (Test-TapProcessBelongsToInstance -ProcessInfo $info -Paths $Paths)) {
        return $null
    }
    return $info
}

function Stop-TapProcessById {
    param([int]$ProcessId)
    Stop-Process -Id $ProcessId -ErrorAction Stop
}

function Invoke-TapStopBackend {
    param([PSCustomObject]$Paths)

    $rec = Read-TapPidRecord $Paths.PidFile
    if (-not $rec) {
        return [PSCustomObject]@{ Stopped = $false; WasRunning = $false; Message = '执行内核未在运行。' }
    }

    $info = Get-TapProcessInfo -ProcessId $rec.Pid
    if (-not $info) {
        Remove-Item -LiteralPath $Paths.PidFile -Force -ErrorAction SilentlyContinue
        return [PSCustomObject]@{ Stopped = $false; WasRunning = $false; Message = '执行内核未在运行（已清理过期 PID 记录）。' }
    }

    if (-not (Test-TapProcessBelongsToInstance -ProcessInfo $info -Paths $Paths)) {
        Remove-Item -LiteralPath $Paths.PidFile -Force -ErrorAction SilentlyContinue
        return [PSCustomObject]@{
            Stopped    = $false
            WasRunning = $false
            Message    = "PID $($rec.Pid) 不属于本实例可执行文件，未中止该进程（已清理过期 PID 记录）。"
        }
    }

    # 仅停止本实例的执行内核主进程，不中止子进程树（保管程序与 CLI 会话不受影响）。
    try {
        Stop-TapProcessById -ProcessId $rec.Pid
    } catch {
        $check = Get-TapProcessInfo -ProcessId $rec.Pid
        if ($check) {
            throw "无法停止执行内核进程（PID $($rec.Pid)）：$($_.Exception.Message)"
        }
    }

    $deadline = (Get-Date).AddSeconds($script:TapStopTimeoutSec)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-TapProcessInfo -ProcessId $rec.Pid)) {
            break
        }
        Start-Sleep -Milliseconds $script:TapStopPollIntervalMs
    }

    if (Get-TapProcessInfo -ProcessId $rec.Pid) {
        throw "执行内核进程（PID $($rec.Pid)）在 $($script:TapStopTimeoutSec) 秒内未退出。"
    }

    Remove-Item -LiteralPath $Paths.PidFile -Force -ErrorAction SilentlyContinue
    return [PSCustomObject]@{ Stopped = $true; WasRunning = $true; Message = "已停止执行内核（PID $($rec.Pid)）。" }
}

function Get-TapHealthUrl {
    param([string]$Listen)
    $addr = if ([string]::IsNullOrWhiteSpace($Listen)) { '127.0.0.1:3001' } else { $Listen.Trim() }
    # 監聽所有網卡時改連回環位址（同 scripts/tap-code.sh 的 health_url）：Windows 不能連到 0.0.0.0 或 [::]。
    if ($addr -match '^\[([^\]]+)\]:(\d+)$') {
        $host6 = if ($Matches[1] -eq '::') { '::1' } else { $Matches[1] }
        return "http://[$host6]:$($Matches[2])/healthz"
    }
    if ($addr -match '^([^:]+):(\d+)$') {
        $host4 = if ($Matches[1] -eq '0.0.0.0') { '127.0.0.1' } else { $Matches[1] }
        return "http://${host4}:$($Matches[2])/healthz"
    }
    return 'http://127.0.0.1:3001/healthz'
}

function Invoke-TapHealthCheck {
    param([string]$Url)
    $resp = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Proxy = $null
        $req.Method = 'GET'
        $req.Timeout = 2000
        $req.ReadWriteTimeout = 2000
        $req.KeepAlive = $false
        $resp = [System.Net.HttpWebResponse]$req.GetResponse()
        $code = [int]$resp.StatusCode
        return ($code -ge 200 -and $code -lt 300)
    } catch {
        return $false
    } finally {
        if ($null -ne $resp) {
            try { $resp.Close() } catch {}
        }
    }
}

function Format-TapWindowsArg {
    param([AllowEmptyString()][string]$Value)
    if ($null -eq $Value -or $Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') {
            $bs++
        } elseif ($ch -eq '"') {
            [void]$sb.Append([char]'\', ($bs * 2) + 1)
            [void]$sb.Append('"')
            $bs = 0
        } else {
            if ($bs -gt 0) {
                [void]$sb.Append([char]'\', $bs)
                $bs = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($bs -gt 0) {
        [void]$sb.Append([char]'\', $bs * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Test-TapCurrentProcessInNonBreakawayJob {
    if ([System.Environment]::OSVersion.Platform -ne [System.PlatformID]::Win32NT) {
        return $false
    }
    try {
        if (-not ('TapCodeNativeJobCheck' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;

public static class TapCodeNativeJobCheck {
    private const int JobObjectExtendedLimitInformation = 9;
    private const uint JOB_OBJECT_LIMIT_BREAKAWAY_OK = 0x00000800;
    private const uint JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK = 0x00001000;

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetCurrentProcess();

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool IsProcessInJob(IntPtr processHandle, IntPtr jobHandle, out bool result);

    [DllImport("kernel32.dll", SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool QueryInformationJobObject(
        IntPtr jobHandle,
        int jobObjectInformationClass,
        IntPtr jobObjectInformation,
        uint jobObjectInformationLength,
        out uint returnLength);

    public static bool IsInNonBreakawayJob() {
        bool inJob = false;
        if (!IsProcessInJob(GetCurrentProcess(), IntPtr.Zero, out inJob) || !inJob) {
            return false;
        }
        int size = IntPtr.Size == 8 ? 144 : 112;
        IntPtr buf = Marshal.AllocHGlobal(size);
        try {
            for (int i = 0; i < size; i++) {
                Marshal.WriteByte(buf, i, 0);
            }
            uint retLen = 0;
            if (!QueryInformationJobObject(IntPtr.Zero, JobObjectExtendedLimitInformation, buf, (uint)size, out retLen)) {
                return true;
            }
            uint flags = (uint)Marshal.ReadInt32(buf, 16);
            return (flags & (JOB_OBJECT_LIMIT_BREAKAWAY_OK | JOB_OBJECT_LIMIT_SILENT_BREAKAWAY_OK)) == 0;
        } finally {
            Marshal.FreeHGlobal(buf);
        }
    }
}
'@ -ErrorAction Stop
        }
        return [bool][TapCodeNativeJobCheck]::IsInNonBreakawayJob()
    } catch {
        return $false
    }
}

function Build-TapMergedEnvironmentList {
    param([hashtable]$Environment)
    $merged = New-Object 'System.Collections.Generic.Dictionary[string, string]' ([System.StringComparer]::OrdinalIgnoreCase)
    $current = [System.Environment]::GetEnvironmentVariables()
    foreach ($entry in $current.GetEnumerator()) {
        $name = [string]$entry.Key
        if (-not [string]::IsNullOrEmpty($name) -and -not $name.Contains('=')) {
            $merged[$name] = [string]$entry.Value
        }
    }
    if ($null -ne $Environment) {
        foreach ($k in $Environment.Keys) {
            $name = [string]$k
            if (-not [string]::IsNullOrEmpty($name) -and -not $name.Contains('=')) {
                $merged[$name] = [string]$Environment[$k]
            }
        }
    }
    $keys = @($merged.Keys) | Sort-Object
    $list = New-Object 'System.Collections.Generic.List[string]'
    foreach ($k in $keys) {
        $list.Add("$k=$($merged[$k])")
    }
    return [string[]]$list.ToArray()
}

function Invoke-TapWmiCreateBackend {
    param(
        [string]$CommandLine,
        [string]$WorkingDirectory,
        [string[]]$EnvironmentList
    )
    $startupClass = Get-CimClass -Namespace 'root/cimv2' -ClassName 'Win32_ProcessStartup' -ErrorAction Stop
    $startupProps = @{
        ShowWindow = [uint16]0
    }
    if ($null -ne $EnvironmentList -and $EnvironmentList.Count -gt 0) {
        $startupProps['EnvironmentVariables'] = [string[]]$EnvironmentList
    }
    $startup = New-CimInstance -CimClass $startupClass -ClientOnly -Property $startupProps -ErrorAction Stop
    $res = Invoke-CimMethod -Namespace 'root/cimv2' -ClassName 'Win32_Process' -MethodName 'Create' -Arguments @{
        CommandLine               = $CommandLine
        CurrentDirectory          = $WorkingDirectory
        ProcessStartupInformation = $startup
    } -ErrorAction Stop
    if ($null -eq $res -or [uint32]$res.ReturnValue -ne 0 -or -not $res.ProcessId -or [uint32]$res.ProcessId -le 0) {
        $rv = if ($null -ne $res) { $res.ReturnValue } else { 'null' }
        throw "Win32_Process.Create 返回失败（ReturnValue=$rv）"
    }
    return [int][uint32]$res.ProcessId
}

function Start-TapBackendProcess {
    param(
        [string]$ExePath,
        [string[]]$Arguments,
        [string]$WorkingDirectory,
        [hashtable]$Environment
    )
    $quotedArgs = @()
    foreach ($a in $Arguments) {
        $quotedArgs += (Format-TapWindowsArg -Value $a)
    }
    $argString = ($quotedArgs -join ' ')

    if (Test-TapCurrentProcessInNonBreakawayJob) {
        $quotedExe = Format-TapWindowsArg -Value $ExePath
        $cmdLine = if ([string]::IsNullOrEmpty($argString)) { $quotedExe } else { "$quotedExe $argString" }
        $envList = Build-TapMergedEnvironmentList -Environment $Environment
        try {
            $wmiPid = Invoke-TapWmiCreateBackend -CommandLine $cmdLine -WorkingDirectory $WorkingDirectory -EnvironmentList $envList
            if ($wmiPid -gt 0) {
                return [PSCustomObject]@{
                    Id   = [int]$wmiPid
                    Path = $ExePath
                }
            }
        } catch {
            Write-TapInfo "提示：未能脱离计划任务作业启动执行内核（$($_.Exception.Message)），改用当前进程直接启动。"
        }
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ExePath
    $psi.Arguments = $argString
    $psi.WorkingDirectory = $WorkingDirectory
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($k in $Environment.Keys) {
        $psi.EnvironmentVariables[$k] = [string]$Environment[$k]
    }
    $proc = [System.Diagnostics.Process]::Start($psi)
    if (-not $proc) {
        throw "无法启动执行内核：$ExePath"
    }
    return [PSCustomObject]@{
        Id   = $proc.Id
        Path = $ExePath
    }
}

# 準備 <根>\custom（自建插件或主題的位置）並傳回 <根>：第一次建立時，把以前直接放在 <根>\<id> 的移進去（執行內核看到
# custom 就只讀它）。先移到 .custom-moving，全部移完再改名成 custom；中途失敗時下次啟動接著移。
function Initialize-TapCustomDir {
    param([string]$Root)
    $custom = Join-Path $Root 'custom'
    if (Test-Path -LiteralPath $custom -PathType Container) { return $Root }
    $moving = Join-Path $Root '.custom-moving'
    try {
        if (-not (Test-Path -LiteralPath $moving -PathType Container)) {
            New-Item -ItemType Directory -Path $moving -Force | Out-Null
        }
        foreach ($item in @(Get-ChildItem -LiteralPath $Root -Directory -Force)) {
            $name = $item.Name
            if ($name -eq 'custom' -or $name -eq 'default' -or $name.StartsWith('.') -or $name.StartsWith('_')) { continue }
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
            Move-Item -LiteralPath $item.FullName -Destination (Join-Path $moving $name) -ErrorAction Stop
        }
        Rename-Item -LiteralPath $moving -NewName 'custom' -ErrorAction Stop
    } catch {
        Write-TapError "未能将 $Root 中的自建内容移入 custom：$($_.Exception.Message)。下次启动时将重试。"
    }
    return $Root
}

function Invoke-TapStartBackend {
    param([PSCustomObject]$Paths)

    $running = Get-TapRunningBackend -Paths $Paths
    if ($running) {
        Write-TapInfo "执行内核已在运行（PID $($running.Id)）。"
        return 0
    }

    $releaseDir = Get-TapActiveReleaseDir -Paths $Paths
    if (-not $releaseDir) {
        Write-TapError '找不到已安装的执行内核版本，请重新运行安装命令。'
        return 1
    }

    $exePath = Join-Path $releaseDir 'tap-code-server.exe'
    $serveRoot = if (Test-TapTraversableJunction -Path $Paths.CurrentLink) { $Paths.CurrentLink } else { $releaseDir }
    $appWebDir = Join-Path $serveRoot 'app-web'
    $bridgeDir = Join-Path $serveRoot 'bridge'
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        Write-TapError "找不到执行内核程序：$exePath"
        return 1
    }

    foreach ($dirToCreate in @(
        $Paths.DataDir,
        (Join-Path $Paths.DataDir 'plugins'),
        (Join-Path $Paths.DataDir 'themes')
    )) {
        if (-not (Test-Path -LiteralPath $dirToCreate -PathType Container)) {
            New-Item -ItemType Directory -Path $dirToCreate -Force | Out-Null
        }
    }
    # 自建的插件與主題一律從資料目錄讀：放在 plugins\custom\<id>、themes\custom\<id>，與設定裡顯示的位置一致。
    # 預設的插件與主題由桌面用戶端掛載的網頁版提供。發佈版本裡不建指向資料目錄的目錄聯結：舊版清理發佈版本時
    # 可能沿著聯結刪掉裡面的內容。
    $pluginsDir = Initialize-TapCustomDir -Root (Join-Path $Paths.DataDir 'plugins')
    $themesDir = Initialize-TapCustomDir -Root (Join-Path $Paths.DataDir 'themes')
    $envMap = Read-TapEnvFile $Paths.EnvFile
    $listen = if ($envMap.ContainsKey('TAP_CODE_LISTEN') -and -not [string]::IsNullOrWhiteSpace($envMap['TAP_CODE_LISTEN'])) {
        $envMap['TAP_CODE_LISTEN']
    } else {
        '127.0.0.1:3001'
    }
    $envMap['TAP_CODE_LISTEN'] = $listen
    $envMap['TAP_CODE_DATA_DIR'] = $Paths.DataDir

    $serveArgs = @(
        '--data-dir', $Paths.DataDir,
        'serve',
        '--release-dir', $serveRoot,
        '--plugins-dir', $pluginsDir,
        '--themes-dir', $themesDir
    )
    if (Test-Path -LiteralPath (Join-Path $releaseDir 'app-web\index.html') -PathType Leaf) {
        $serveArgs += @('--app-dir', $appWebDir)
        if (Test-Path -LiteralPath $bridgeDir -PathType Container) {
            $serveArgs += @('--bridge-dir', $bridgeDir)
        }
    }

    $started = Start-TapBackendProcess -ExePath $exePath -Arguments $serveArgs -WorkingDirectory $Paths.DataDir -Environment $envMap
    $pidRecord = [ordered]@{
        pid       = $started.Id
        exe       = $exePath
        startedAt = (Get-Date).ToUniversalTime().ToString('o')
    } | ConvertTo-Json -Compress
    [System.IO.File]::WriteAllText($Paths.PidFile, "$pidRecord`n", $script:TapUtf8NoBom)

    $healthUrl = Get-TapHealthUrl -Listen $listen
    $deadline = (Get-Date).AddSeconds($script:TapHealthTimeoutSec)
    $healthy = $false
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-TapProcessInfo -ProcessId $started.Id)) {
            break
        }
        if (Invoke-TapHealthCheck -Url $healthUrl) {
            $healthy = $true
            break
        }
        Start-Sleep -Milliseconds $script:TapPollIntervalMs
    }

    if (-not $healthy) {
        try { Invoke-TapStopBackend -Paths $Paths | Out-Null } catch {}
        Write-TapError "执行内核启动后未通过健康检查（$healthUrl），请查看日志：$($Paths.LogFile)"
        return 1
    }

    Write-TapInfo "执行内核已启动（PID $($started.Id)，监听 $listen）。"
    return 0
}

function Test-TapLogonTaskExists {
    param([string]$TaskName)
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        return ($null -ne $task)
    } catch {
        return $false
    }
}

function Start-TapScheduledTask {
    param([string]$TaskName)
    Start-ScheduledTask -TaskName $TaskName -ErrorAction Stop
}

function Invoke-TapSleepSeconds {
    param([int]$Seconds)
    if ($Seconds -gt 0) {
        Start-Sleep -Seconds $Seconds
    }
}

function Get-TapListenAddress {
    param([PSCustomObject]$Paths)
    $envMap = Read-TapEnvFile $Paths.EnvFile
    if ($envMap.ContainsKey('TAP_CODE_LISTEN') -and -not [string]::IsNullOrWhiteSpace($envMap['TAP_CODE_LISTEN'])) {
        return $envMap['TAP_CODE_LISTEN']
    }
    return '127.0.0.1:3001'
}

function Wait-TapBackendHealthy {
    param(
        [PSCustomObject]$Paths,
        [int]$TimeoutSec = 0
    )
    if ($TimeoutSec -le 0) { $TimeoutSec = $script:TapHealthTimeoutSec }
    $listen = Get-TapListenAddress -Paths $Paths
    $healthUrl = Get-TapHealthUrl -Listen $listen
    $deadline = (Get-Date).AddSeconds($TimeoutSec)
    while ((Get-Date) -lt $deadline) {
        $running = Get-TapRunningBackend -Paths $Paths
        if ($running -and (Invoke-TapHealthCheck -Url $healthUrl)) {
            return $true
        }
        Start-Sleep -Milliseconds $script:TapPollIntervalMs
    }
    $running = Get-TapRunningBackend -Paths $Paths
    return [bool]($running -and (Invoke-TapHealthCheck -Url $healthUrl))
}

function Start-TapServiceChecked {
    param([PSCustomObject]$Paths)

    # 直接拉起执行内核，不调用 Start-ScheduledTask：计划任务宿主会将子进程放入不允许脱离（Breakaway）的 Job Object，
    # 导致执行内核无法启用会话保管程序（tap-code-server hold）。登录自启仍由已注册的 @AtLogOn 计划任务负责，
    # 且由计划任务触发 start 时，Start-TapBackendProcess 会经 WMI 脱离受限 Job。
    $rc = Invoke-TapStartBackend -Paths $Paths
    return ($rc -eq 0)
}

function Enter-TapDeployLock {
    param([PSCustomObject]$Paths)
    if (-not (Test-Path -LiteralPath $Paths.InstallDir -PathType Container)) {
        New-Item -ItemType Directory -Path $Paths.InstallDir -Force | Out-Null
    }
    $deadline = (Get-Date).AddSeconds(5)
    while ($true) {
        try {
            return [System.IO.File]::Open(
                $Paths.DeployLock,
                [System.IO.FileMode]::OpenOrCreate,
                [System.IO.FileAccess]::ReadWrite,
                [System.IO.FileShare]::None
            )
        } catch {
            if ((Get-Date) -ge $deadline) {
                throw "实例 $($Paths.Name) 的另一项更新或维护操作正在进行，请稍后重试。"
            }
            Start-Sleep -Milliseconds 150
        }
    }
}

function Exit-TapDeployLock {
    param($LockStream)
    if ($null -ne $LockStream) {
        try { $LockStream.Dispose() } catch {}
    }
}

function Test-TapCompleteRelease {
    param([string]$ReleaseDir)
    if ([string]::IsNullOrWhiteSpace($ReleaseDir)) { return $false }
    if (-not (Test-Path -LiteralPath $ReleaseDir -PathType Container)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir 'tap-code-server.exe') -PathType Leaf)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $ReleaseDir 'release.json') -PathType Leaf)) { return $false }
    return $true
}

function Test-TapBundleComplete {
    param([string]$BundleDir)
    if (-not (Test-TapCompleteRelease -ReleaseDir $BundleDir)) { return $false }
    $version = Get-TapReleaseField -ReleaseDir $BundleDir -Field 'version'
    if ([string]::IsNullOrWhiteSpace($version)) { return $false }
    if (-not (Test-Path -LiteralPath (Join-Path $BundleDir 'tap-code.ps1') -PathType Leaf)) { return $false }
    return $true
}

function Get-TapReleaseNamesSorted {
    param([PSCustomObject]$Paths)
    if (-not (Test-Path -LiteralPath $Paths.ReleasesDir -PathType Container)) { return @() }
    $names = New-Object System.Collections.Generic.List[string]
    foreach ($d in (Get-ChildItem -LiteralPath $Paths.ReleasesDir -Directory -Force)) {
        if (-not $d.Name.StartsWith('.')) {
            $names.Add($d.Name)
        }
    }
    $arr = $names.ToArray()
    [System.Array]::Sort($arr, [System.StringComparer]::Ordinal)
    return $arr
}

function Get-TapPreviousRelease {
    param(
        [PSCustomObject]$Paths,
        [string]$CurrentName
    )
    if ([string]::IsNullOrWhiteSpace($CurrentName)) { return $null }
    $prev = $null
    foreach ($name in @(Get-TapReleaseNamesSorted -Paths $Paths)) {
        if ([string]::CompareOrdinal($name, $CurrentName) -ge 0) { continue }
        $dir = Join-Path $Paths.ReleasesDir $name
        if (Test-TapCompleteRelease -ReleaseDir $dir) {
            $prev = $name
        }
    }
    return $prev
}

function Test-TapServerSame {
    param(
        [string]$CurrentDir,
        [string]$TargetDir
    )
    if (-not $CurrentDir -or -not $TargetDir) { return $false }
    $curTree = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'serverTree'
    $tgtTree = Get-TapReleaseField -ReleaseDir $TargetDir -Field 'serverTree'
    if ($curTree -and $tgtTree) {
        return ($curTree -ceq $tgtTree)
    }
    if (-not $curTree) {
        $curBackend = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'backend'
        $tgtBackend = Get-TapReleaseField -ReleaseDir $TargetDir -Field 'backend'
        if ($curBackend -and $tgtBackend) {
            return ($curBackend -ceq $tgtBackend)
        }
    }
    return $false
}

function Get-TapApplyKind {
    param(
        [string]$BundleDir,
        [string]$CurrentDir,
        [PSCustomObject]$Paths
    )
    if (-not $CurrentDir) { return 'full' }
    if (-not (Test-TapTraversableJunction -Path $Paths.CurrentLink)) { return 'full' }
    if (-not (Test-Path -LiteralPath (Join-Path $CurrentDir 'tap-code-server.exe') -PathType Leaf)) { return 'full' }
    $newTree = Get-TapReleaseField -ReleaseDir $BundleDir -Field 'serverTree'
    $curTree = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'serverTree'
    if ($newTree -and $curTree -and ($newTree -ceq $curTree)) {
        return 'web'
    }
    return 'full'
}

function Remove-TapStaleReleases {
    param(
        [PSCustomObject]$Paths,
        [string]$KeepCurrent,
        [string]$KeepPrevious = '',
        [int]$KeepCount = 5
    )
    # 尝试清理此前因占用延迟删除的目录，仍被占用则跳过。
    if (Test-Path -LiteralPath $Paths.PendingDelete -PathType Container) {
        foreach ($item in @(Get-ChildItem -LiteralPath $Paths.PendingDelete -Force -ErrorAction SilentlyContinue)) {
            try {
                Remove-Item -LiteralPath $item.FullName -Recurse -Force -ErrorAction Stop
            } catch {}
        }
    }

    if (-not (Test-Path -LiteralPath $Paths.ReleasesDir -PathType Container)) { return }
    $names = @(Get-TapReleaseNamesSorted -Paths $Paths)
    $excess = $names.Count - $KeepCount
    if ($excess -le 0) { return }
    foreach ($name in $names) {
        if ($excess -le 0) { break }
        if ($name -eq $KeepCurrent -or ($KeepPrevious -and $name -eq $KeepPrevious)) { continue }
        $target = Join-Path $Paths.ReleasesDir $name
        try {
            Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction Stop
            $excess--
        } catch {
            # 旧版本的 tap-code-server.exe 可能仍由保管程序运行，保留至后续清理。
        }
    }
}

# 新格式的版本號（aa.bb、pre-aa.bb.cc、pre-aa.bb.cc-local.N）排序用的键：
# 依序比 aa、bb、cc，正式版的 cc 算 0，本机建置照它的 cc 算。旧格式（semver、整数建置号）与看不懂的返回 $null。
# 与 scripts/tap-code.sh 的 numbered_key、后端 server/src/update/web.rs 的规则相同。
function ConvertTo-TapNumberedKey {
    param([string]$Version)
    if ([string]::IsNullOrWhiteSpace($Version)) { return $null }
    $m = [regex]::Match($Version, '^(?:pre|dev)-(0|[1-9][0-9]{0,11})\.(0|[1-9][0-9]{0,11})\.([1-9][0-9]{0,11})(-local\.[1-9][0-9]{0,11})?\z')
    if ($m.Success) {
        return ('{0:D12}{1:D12}{2:D12}' -f [long]$m.Groups[1].Value, [long]$m.Groups[2].Value, [long]$m.Groups[3].Value)
    }
    $m = [regex]::Match($Version, '^(0|[1-9][0-9]{0,11})\.(0|[1-9][0-9]{0,11})\z')
    if ($m.Success -and $Version -ne '0.0') {
        return ('{0:D12}{1:D12}{2:D12}' -f [long]$m.Groups[1].Value, [long]$m.Groups[2].Value, [long]0)
    }
    return $null
}

# $Newer 比 $Older 新（两个都是新格式）。
function Test-TapNumberedNewer {
    param([string]$Newer, [string]$Older)
    $a = ConvertTo-TapNumberedKey -Version $Newer
    $b = ConvertTo-TapNumberedKey -Version $Older
    if (-not $a -or -not $b) { return $false }
    return ([string]::CompareOrdinal($a, $b) -gt 0)
}

# 执行内核 $Core 够不够新、能不能提供需要 $MinCore 的网页版：旧格式的执行内核一律不够，$MinCore 看不懂也不算够。
function Test-TapCoreSatisfies {
    param([string]$MinCore, [string]$Core)
    $min = ConvertTo-TapNumberedKey -Version $MinCore
    $cur = ConvertTo-TapNumberedKey -Version $Core
    if (-not $min -or -not $cur) { return $false }
    return ([string]::CompareOrdinal($cur, $min) -ge 0)
}

# 网页版的包带的 web-release.json 里的一项：只收版本号、建置号、提交与指纹用得到的字符（写进 release.json 不必转义）。
function Get-TapWebField {
    param(
        [string]$WebDir,
        [string]$Field
    )
    $path = Join-Path $WebDir 'web-release.json'
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    try {
        $info = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return ''
    }
    if (-not $info -or -not $info.PSObject.Properties[$Field] -or $null -eq $info.$Field) { return '' }
    $value = ([string]$info.$Field).Trim()
    if ($value -cmatch '^[A-Za-z0-9._+-]+\z') { return $value }
    return ''
}

# 目录里有没有重解析点（符号链接、目录联结）：不进到重解析点里面，不会绕圈。
function Test-TapTreeHasReparsePoint {
    param([string]$Dir)
    $stack = New-Object System.Collections.Generic.Stack[string]
    $stack.Push($Dir)
    while ($stack.Count -gt 0) {
        $here = $stack.Pop()
        foreach ($item in @(Get-ChildItem -LiteralPath $here -Force -ErrorAction Stop)) {
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { return $true }
            if ($item.PSIsContainer) { $stack.Push($item.FullName) }
        }
    }
    return $false
}

# 网页版的包解开的文件夹（后端下载、核对、解开在 pending\web-<版本>\）有什么问题；没有问题时返回空字符串。只能有
# app-web\、bridge\、plugins\default\、themes\default\ 与 web-release.json，不能有链接，版本号与 minCore 要看得懂，
# 正在用的执行内核（$CoreVersion）要够新。
function Get-TapWebBundleProblem {
    param(
        [string]$WebDir,
        [string]$CoreVersion,
        [string]$CoreApiLevel = ''
    )
    if (-not (Test-Path -LiteralPath (Join-Path $WebDir 'web-release.json') -PathType Leaf)) {
        return "网页客户端缺少 web-release.json：$WebDir"
    }
    $version = Get-TapWebField -WebDir $WebDir -Field 'version'
    $minCore = Get-TapWebField -WebDir $WebDir -Field 'minCore'
    if (-not (ConvertTo-TapNumberedKey -Version $version)) { return '网页客户端的版本号无法识别。' }
    if (-not (ConvertTo-TapNumberedKey -Version $minCore)) { return '网页客户端缺少需要的执行内核版本（minCore）。' }
    if (-not (Test-Path -LiteralPath (Join-Path $WebDir 'app-web\index.html') -PathType Leaf)) { return '网页客户端不完整（缺少 app-web\index.html）。' }
    foreach ($part in @('bridge', 'plugins\default', 'themes\default')) {
        if (-not (Test-Path -LiteralPath (Join-Path $WebDir $part) -PathType Container)) { return "网页客户端不完整（缺少 $part）。" }
    }
    $allowed = @('app-web', 'bridge', 'plugins', 'themes', 'web-release.json')
    foreach ($item in @(Get-ChildItem -LiteralPath $WebDir -Force)) {
        if ($allowed -notcontains $item.Name) { return "网页客户端含有不接受的文件：$($item.Name)" }
    }
    foreach ($part in @('plugins', 'themes')) {
        foreach ($item in @(Get-ChildItem -LiteralPath (Join-Path $WebDir $part) -Force)) {
            if ($item.Name -ne 'default') { return "网页客户端含有不接受的文件：$part\$($item.Name)" }
        }
    }
    if (Test-TapTreeHasReparsePoint -Dir $WebDir) { return '网页客户端含有链接，已拒绝。' }
    $minLevel = Get-TapWebField -WebDir $WebDir -Field 'minCoreLevel'
    $minVer = Get-TapWebField -WebDir $WebDir -Field 'minCoreVersion'
    if ($minLevel -match '^\d+$' -and $CoreApiLevel -match '^\d+$') {
        if ([int]$CoreApiLevel -lt [int]$minLevel) {
            $hint = if ($minVer) { $minVer } else { $minCore }
            return "网页客户端 $version 需要执行内核 $hint 或更新版本，请先更新执行内核。"
        }
    } elseif (-not (Test-TapCoreSatisfies -MinCore $minCore -Core $CoreVersion)) {
        return "网页客户端 $version 需要执行内核 $minCore 或更新版本，请先更新执行内核。"
    }
    return ''
}

# 换执行内核时不让网页版变旧：正在提供的网页版（新格式）比更新包带的新，而且
# 它需要的执行内核不比更新包新，就沿用正在提供的那一份。更新包带的是旧格式（整数建置号）时，新格式的算新。
function Test-TapKeepsServedWeb {
    param(
        [string]$BundleDir,
        [string]$CurrentDir
    )
    if (-not (Test-Path -LiteralPath (Join-Path $BundleDir 'app-web\index.html') -PathType Leaf) -and
        -not (Test-Path -LiteralPath (Join-Path $BundleDir 'web\index.html') -PathType Leaf)) { return $false }
    if (-not $CurrentDir -or -not (Test-Path -LiteralPath (Join-Path $CurrentDir 'release.json') -PathType Leaf)) { return $false }
    $served = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'webVersion'
    $bundled = Get-TapReleaseField -ReleaseDir $BundleDir -Field 'webVersion'
    if (-not (ConvertTo-TapNumberedKey -Version $served)) { return $false }
    if ((ConvertTo-TapNumberedKey -Version $bundled) -and -not (Test-TapNumberedNewer -Newer $served -Older $bundled)) { return $false }
    $minCore = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'webMinCore'
    $newCore = Get-TapReleaseField -ReleaseDir $BundleDir -Field 'version'
    if (-not (Test-TapCoreSatisfies -MinCore $minCore -Core $newCore)) { return $false }
    foreach ($part in @('app-web\index.html', 'plugins\default', 'themes\default')) {
        if (-not (Test-Path -LiteralPath (Join-Path $CurrentDir $part))) { return $false }
    }
    return $true
}

function Publish-TapReleaseFromBundle {
    param(
        [PSCustomObject]$Paths,
        [string]$BundleDir,
        [string]$Kind,
        [string]$CurrentDir
    )
    if (-not (Test-Path -LiteralPath $Paths.ReleasesDir -PathType Container)) {
        New-Item -ItemType Directory -Path $Paths.ReleasesDir -Force | Out-Null
    }
    # 清理上次未完成的隐藏暂存目录（仍被占用的忽略）。
    foreach ($d in @(Get-ChildItem -LiteralPath $Paths.ReleasesDir -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name.StartsWith('.') })) {
        try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop } catch {}
    }

    $version = Get-TapReleaseField -ReleaseDir $BundleDir -Field 'version'
    $safeVer = ($version -replace '[^A-Za-z0-9._-]', '-')
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $baseId = "$stamp-$safeVer"
    $releaseId = $baseId
    $suffix = 2
    while (Test-Path -LiteralPath (Join-Path $Paths.ReleasesDir $releaseId)) {
        $releaseId = "$baseId-$suffix"
        $suffix++
    }

    $stageDir = Join-Path $Paths.ReleasesDir (".$releaseId-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    try {
        if ($Kind -eq 'web' -and $CurrentDir -and (Test-Path -LiteralPath (Join-Path $CurrentDir 'tap-code-server.exe') -PathType Leaf)) {
            $backendDir = $CurrentDir
            $backendCommit = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'backend'
            if (-not $backendCommit) { $backendCommit = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'commit' }
        } else {
            $backendDir = $BundleDir
            $backendCommit = Get-TapReleaseField -ReleaseDir $BundleDir -Field 'commit'
        }
        Copy-Item -LiteralPath (Join-Path $backendDir 'tap-code-server.exe') -Destination (Join-Path $stageDir 'tap-code-server.exe') -Force
        # 共享文件夹的 git helper 与执行内核同一次构建，跟着执行文件来自同一份；较早的安装包没有时不复制。
        $helperExe = Join-Path $backendDir 'git-remote-tap-pool.exe'
        if (Test-Path -LiteralPath $helperExe -PathType Leaf) {
            Copy-Item -LiteralPath $helperExe -Destination (Join-Path $stageDir 'git-remote-tap-pool.exe') -Force
        }

        foreach ($file in @('tap-code.ps1', 'tap-code.cmd', 'uninstall.ps1')) {
            $src = Join-Path $BundleDir $file
            if (Test-Path -LiteralPath $src -PathType Leaf) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $stageDir $file) -Force
            }
        }
        # 网页版、标注脚本与默认的插件、主题从哪一份来：正在提供的比较新时沿用它（Test-TapKeepsServedWeb）。
        $keepWeb = Test-TapKeepsServedWeb -BundleDir $BundleDir -CurrentDir $CurrentDir
        $webSource = if ($keepWeb) { $CurrentDir } else { $BundleDir }
        if ($keepWeb) {
            Write-TapInfo "保留正在提供的网页客户端 $(Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'webVersion')（比更新包带的 $(Get-TapReleaseField -ReleaseDir $BundleDir -Field 'webVersion') 新）"
        }
        $webDirs = if ($keepWeb) { @('app-web', 'bridge') } else { @('app-web', 'web', 'bridge') }
        foreach ($dirName in $webDirs) {
            $src = Join-Path $webSource $dirName
            if (Test-Path -LiteralPath $src -PathType Container) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $stageDir $dirName) -Recurse -Force
            }
        }
        foreach ($part in @('plugins', 'themes')) {
            $srcDefault = Join-Path (Join-Path $webSource $part) 'default'
            if (Test-Path -LiteralPath $srcDefault -PathType Container) {
                $dstPart = Join-Path $stageDir $part
                New-Item -ItemType Directory -Path $dstPart -Force | Out-Null
                Copy-Item -LiteralPath $srcDefault -Destination (Join-Path $dstPart 'default') -Recurse -Force
            }
        }

        $meta = [ordered]@{
            id   = $releaseId
            kind = $Kind
        }
        foreach ($key in @('version', 'channel', 'commit', 'coreApiLevel', 'minClientLevel', 'minClientVersion', 'webVersion', 'webBuild', 'webTree', 'webMinCore', 'serverVersion', 'serverTree', 'coreTree', 'parsers', 'platform', 'builtAt')) {
            $from = if ($key.StartsWith('web')) { $webSource } else { $BundleDir }
            $val = Get-TapReleaseField -ReleaseDir $from -Field $key
            if ($val) { $meta[$key] = $val }
        }
        if ($backendCommit) { $meta['backend'] = $backendCommit }
        $hasWebPages = (Test-Path -LiteralPath (Join-Path $webSource 'app-web\index.html') -PathType Leaf) -or
            (Test-Path -LiteralPath (Join-Path $webSource 'web\index.html') -PathType Leaf)
        if ($hasWebPages) {
            $webCommit = if ($keepWeb) { Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'web' } else { Get-TapReleaseField -ReleaseDir $BundleDir -Field 'commit' }
            if ($webCommit) { $meta['web'] = $webCommit }
        }
        $meta['deployedAt'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $metaJson = $meta | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText((Join-Path $stageDir 'release.json'), "$metaJson`n", $script:TapUtf8NoBom)

        $finalDir = Join-Path $Paths.ReleasesDir $releaseId
        Move-Item -LiteralPath $stageDir -Destination $finalDir -Force
        return $releaseId
    } catch {
        if (Test-Path -LiteralPath $stageDir) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

function Invoke-TapApply {
    param(
        [PSCustomObject]$Paths,
        [string]$BundleDir,
        [int]$DelaySeconds = 0
    )
    if ([string]::IsNullOrWhiteSpace($BundleDir)) {
        Write-TapError 'apply 需要更新包目录参数。'
        return 2
    }
    $normBundle = Get-TapNormalizedFullPath $BundleDir
    if (-not $normBundle -or -not (Test-Path -LiteralPath $normBundle -PathType Container)) {
        Write-TapError "找不到更新包目录：$BundleDir"
        return 1
    }
    if (-not (Test-TapBundleComplete -BundleDir $normBundle)) {
        Write-TapError "更新包不完整或缺少版本信息：$normBundle"
        return 1
    }
    if (-not (Test-Path -LiteralPath $Paths.ReleasesDir -PathType Container)) {
        Write-TapError "实例 $($Paths.Name) 尚未安装。"
        return 1
    }

    $dropPending = Test-TapPathUnderRoot -Path $normBundle -Root $Paths.PendingDir
    $version = Get-TapReleaseField -ReleaseDir $normBundle -Field 'version'
    $lock = $null
    try {
        $lock = Enter-TapDeployLock -Paths $Paths
        $previousName = Get-TapCurrentReleaseName -Paths $Paths
        $previousDir = Get-TapActiveReleaseDir -Paths $Paths
        $kind = Get-TapApplyKind -BundleDir $normBundle -CurrentDir $previousDir -Paths $Paths

        $releaseId = Publish-TapReleaseFromBundle -Paths $Paths -BundleDir $normBundle -Kind $kind -CurrentDir $previousDir
        Write-TapInfo "已准备发布版本 $releaseId（$kind）：Tap-Code $version"

        if ($kind -eq 'web') {
            Switch-TapCurrentRelease -Paths $Paths -ReleaseName $releaseId | Out-Null
            if (Test-TapTraversableJunction -Path $Paths.CurrentLink) {
                $healthUrl = Get-TapHealthUrl -Listen (Get-TapListenAddress -Paths $Paths)
                if (-not (Invoke-TapHealthCheck -Url $healthUrl)) {
                    Write-TapInfo "提示：$($Paths.Name) 未响应健康检查（$healthUrl）。"
                }
                if ($dropPending) {
                    Remove-Item -LiteralPath $normBundle -Recurse -Force -ErrorAction SilentlyContinue
                }
                Remove-TapStaleReleases -Paths $Paths -KeepCurrent $releaseId -KeepPrevious $previousName -KeepCount 5
                Write-TapInfo "网页已更新，未重启 $($Paths.Name)；已打开的页面会自动切换。"
                return 0
            }
        }

        if ($DelaySeconds -gt 0) {
            Invoke-TapSleepSeconds -Seconds $DelaySeconds
        }
        $stopRes = Invoke-TapStopBackend -Paths $Paths
        Write-TapInfo $stopRes.Message

        try {
            Switch-TapCurrentRelease -Paths $Paths -ReleaseName $releaseId | Out-Null
        } catch {
            Write-TapError $_.Exception.Message
            if ($previousName) {
                Start-TapServiceChecked -Paths $Paths | Out-Null
            }
            return 1
        }

        $started = Start-TapServiceChecked -Paths $Paths
        if (-not $started) {
            try { Invoke-TapStopBackend -Paths $Paths | Out-Null } catch {}
            if ($previousName -and (Test-TapCompleteRelease -ReleaseDir (Join-Path $Paths.ReleasesDir $previousName))) {
                Write-TapInfo "新版本未通过健康检查，正在回退到 $previousName"
                try {
                    Switch-TapCurrentRelease -Paths $Paths -ReleaseName $previousName | Out-Null
                } catch {
                    Write-TapError "新版本未通过健康检查，且切回 $previousName 失败：$($_.Exception.Message)"
                    return 1
                }
                if (Start-TapServiceChecked -Paths $Paths) {
                    Write-TapError "新版本未通过健康检查，已回退到 $previousName。未通过检查的版本保留在 $($Paths.ReleasesDir) 中，供排查。"
                } else {
                    Write-TapError "新版本未通过健康检查，回退到 $previousName 后仍未启动，请查看日志：$($Paths.LogFile)"
                }
            } else {
                Write-TapError "新版本未通过健康检查，请查看日志：$($Paths.LogFile)"
            }
            return 1
        }

        if ($dropPending) {
            Remove-Item -LiteralPath $normBundle -Recurse -Force -ErrorAction SilentlyContinue
        }
        Remove-TapStaleReleases -Paths $Paths -KeepCurrent $releaseId -KeepPrevious $previousName -KeepCount 5
        Write-TapInfo "已应用版本 $version（$releaseId），执行内核运行正常。"
        return 0
    } catch {
        Write-TapError $_.Exception.Message
        return 1
    } finally {
        Exit-TapDeployLock -LockStream $lock
    }
}

# 只换网页版：以正在用的那一份为底，执行文件与部署脚本沿用（复制），放进
# $WebDir 的网页版、标注脚本与默认的插件、主题，版本信息照抄执行内核的几项、换掉网页版的几项，做出
# releases\<时间>-<执行内核版本>+web-<网页版版本>。不重启、不改登录计划任务。
function Publish-TapWebRelease {
    param(
        [PSCustomObject]$Paths,
        [string]$WebDir,
        [string]$CurrentDir
    )
    foreach ($d in @(Get-ChildItem -LiteralPath $Paths.ReleasesDir -Directory -Force -ErrorAction SilentlyContinue | Where-Object { $_.Name.StartsWith('.') })) {
        try { Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop } catch {}
    }
    $core = Get-TapReleaseField -ReleaseDir $CurrentDir -Field 'version'
    $version = Get-TapWebField -WebDir $WebDir -Field 'version'
    $safeCore = if ($core) { $core -replace '[^A-Za-z0-9._-]', '-' } else { '0' }
    $safeWeb = $version -replace '[^A-Za-z0-9._-]', '-'
    $stamp = (Get-Date).ToUniversalTime().ToString('yyyyMMddTHHmmssZ')
    $baseId = "$stamp-$safeCore+web-$safeWeb"
    $releaseId = $baseId
    $suffix = 2
    while (Test-Path -LiteralPath (Join-Path $Paths.ReleasesDir $releaseId)) {
        $releaseId = "$baseId-$suffix"
        $suffix++
    }
    $stageDir = Join-Path $Paths.ReleasesDir (".$releaseId-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $stageDir -Force | Out-Null
    try {
        foreach ($file in @('tap-code-server.exe', 'git-remote-tap-pool.exe', 'tap-code.ps1', 'tap-code.cmd', 'uninstall.ps1')) {
            $src = Join-Path $CurrentDir $file
            if (Test-Path -LiteralPath $src -PathType Leaf) {
                Copy-Item -LiteralPath $src -Destination (Join-Path $stageDir $file) -Force
            }
        }
        foreach ($dirName in @('app-web', 'bridge')) {
            Copy-Item -LiteralPath (Join-Path $WebDir $dirName) -Destination (Join-Path $stageDir $dirName) -Recurse -Force
        }
        foreach ($part in @('plugins', 'themes')) {
            $dstPart = Join-Path $stageDir $part
            New-Item -ItemType Directory -Path $dstPart -Force | Out-Null
            Copy-Item -LiteralPath (Join-Path (Join-Path $WebDir $part) 'default') -Destination (Join-Path $dstPart 'default') -Recurse -Force
        }
        $meta = [ordered]@{
            id   = $releaseId
            kind = 'web'
        }
        foreach ($key in @('version', 'channel', 'commit', 'coreApiLevel', 'minClientLevel', 'minClientVersion', 'webVersion', 'webBuild', 'webTree', 'webMinCore', 'serverVersion', 'serverTree', 'coreTree', 'parsers', 'platform', 'builtAt', 'backend', 'web')) {
            $val = switch ($key) {
                'webVersion' { $version }
                'webBuild' { Get-TapWebField -WebDir $WebDir -Field 'build' }
                'webTree' { Get-TapWebField -WebDir $WebDir -Field 'webTree' }
                'webMinCore' { Get-TapWebField -WebDir $WebDir -Field 'minCore' }
                'web' { Get-TapWebField -WebDir $WebDir -Field 'commit' }
                default { Get-TapReleaseField -ReleaseDir $CurrentDir -Field $key }
            }
            if ($val) { $meta[$key] = $val }
        }
        $meta['deployedAt'] = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        $metaJson = $meta | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText((Join-Path $stageDir 'release.json'), "$metaJson`n", $script:TapUtf8NoBom)
        Move-Item -LiteralPath $stageDir -Destination (Join-Path $Paths.ReleasesDir $releaseId) -Force
        return $releaseId
    } catch {
        if (Test-Path -LiteralPath $stageDir) {
            Remove-Item -LiteralPath $stageDir -Recurse -Force -ErrorAction SilentlyContinue
        }
        throw
    }
}

# 换上一份下载好的网页版（apply --web WEBDIR）：目录联结可正常穿越时不重启，已打开的页面自己换新；
# 若无目录联结或受系统策略（错误 448）限制无法穿越，则切换后重启执行内核使其改读新实体版本目录。
function Invoke-TapApplyWeb {
    param(
        [PSCustomObject]$Paths,
        [string]$WebDir,
        [int]$DelaySeconds = 0
    )
    $normWeb = Get-TapNormalizedFullPath $WebDir
    if (-not $normWeb -or -not (Test-Path -LiteralPath $normWeb -PathType Container)) {
        Write-TapError "找不到网页客户端目录：$WebDir"
        return 1
    }
    if (-not (Test-Path -LiteralPath $Paths.ReleasesDir -PathType Container)) {
        Write-TapError "实例 $($Paths.Name) 尚未安装。"
        return 1
    }
    $dropPending = Test-TapPathUnderRoot -Path $normWeb -Root $Paths.PendingDir
    $lock = $null
    try {
        $lock = Enter-TapDeployLock -Paths $Paths
        $currentDir = Get-TapActiveReleaseDir -Paths $Paths
        if (-not $currentDir -or -not (Test-Path -LiteralPath (Join-Path $currentDir 'tap-code-server.exe') -PathType Leaf)) {
            Write-TapError "实例 $($Paths.Name) 没有正在使用的执行内核。"
            return 1
        }
        $problem = Get-TapWebBundleProblem -WebDir $normWeb -CoreVersion (Get-TapReleaseField -ReleaseDir $currentDir -Field 'version') -CoreApiLevel (Get-TapReleaseField -ReleaseDir $currentDir -Field 'coreApiLevel')
        if ($problem) {
            Write-TapError $problem
            return 1
        }
        $previousName = Get-TapCurrentReleaseName -Paths $Paths
        $version = Get-TapWebField -WebDir $normWeb -Field 'version'
        $hadTraversable = Test-TapTraversableJunction -Path $Paths.CurrentLink
        $releaseId = Publish-TapWebRelease -Paths $Paths -WebDir $normWeb -CurrentDir $currentDir
        Write-TapInfo "已准备发布版本 $releaseId（web）：网页客户端 $version"

        if ($hadTraversable) {
            Switch-TapCurrentRelease -Paths $Paths -ReleaseName $releaseId | Out-Null
            if (Test-TapTraversableJunction -Path $Paths.CurrentLink) {
                $healthUrl = Get-TapHealthUrl -Listen (Get-TapListenAddress -Paths $Paths)
                if (-not (Invoke-TapHealthCheck -Url $healthUrl)) {
                    Write-TapInfo "提示：$($Paths.Name) 未响应健康检查（$healthUrl）。"
                }
                if ($dropPending) {
                    Remove-Item -LiteralPath $normWeb -Recurse -Force -ErrorAction SilentlyContinue
                }
                Remove-TapStaleReleases -Paths $Paths -KeepCurrent $releaseId -KeepPrevious $previousName -KeepCount 5
                Write-TapInfo "网页客户端已更新到 $version，未重启 $($Paths.Name)；已打开的页面会自动切换。"
                return 0
            }
        }

        if ($DelaySeconds -gt 0) {
            Invoke-TapSleepSeconds -Seconds $DelaySeconds
        }
        $stopRes = Invoke-TapStopBackend -Paths $Paths
        Write-TapInfo $stopRes.Message

        if (-not $hadTraversable) {
            try {
                Switch-TapCurrentRelease -Paths $Paths -ReleaseName $releaseId | Out-Null
            } catch {
                Write-TapError $_.Exception.Message
                if ($previousName) {
                    Start-TapServiceChecked -Paths $Paths | Out-Null
                }
                return 1
            }
        }

        if (-not (Start-TapServiceChecked -Paths $Paths)) {
            try { Invoke-TapStopBackend -Paths $Paths | Out-Null } catch {}
            if ($previousName -and (Test-TapCompleteRelease -ReleaseDir (Join-Path $Paths.ReleasesDir $previousName))) {
                Write-TapInfo "新版本未通过健康检查，正在回退到 $previousName"
                try {
                    Switch-TapCurrentRelease -Paths $Paths -ReleaseName $previousName | Out-Null
                } catch {
                    Write-TapError "新版本未通过健康检查，且切回 $previousName 失败：$($_.Exception.Message)"
                    return 1
                }
                if (Start-TapServiceChecked -Paths $Paths) {
                    Write-TapError "新版本未通过健康检查，已回退到 $previousName。"
                } else {
                    Write-TapError "新版本未通过健康检查，回退到 $previousName 后仍未启动，请查看日志：$($Paths.LogFile)"
                }
            } else {
                Write-TapError "新版本未通过健康检查，请查看日志：$($Paths.LogFile)"
            }
            return 1
        }

        if ($dropPending) {
            Remove-Item -LiteralPath $normWeb -Recurse -Force -ErrorAction SilentlyContinue
        }
        Remove-TapStaleReleases -Paths $Paths -KeepCurrent $releaseId -KeepPrevious $previousName -KeepCount 5
        Write-TapInfo "网页客户端已更新到 $version，已重启 $($Paths.Name) 以应用新版本目录。"
        return 0
    } catch {
        Write-TapError $_.Exception.Message
        return 1
    } finally {
        Exit-TapDeployLock -LockStream $lock
    }
}

function Invoke-TapRollback {
    param(
        [PSCustomObject]$Paths,
        [int]$DelaySeconds = 0
    )
    $lock = $null
    try {
        $lock = Enter-TapDeployLock -Paths $Paths
        $currentName = Get-TapCurrentReleaseName -Paths $Paths
        if (-not $currentName) {
            Write-TapError '尚未部署任何版本。'
            return 1
        }
        $targetName = Get-TapPreviousRelease -Paths $Paths -CurrentName $currentName
        if (-not $targetName) {
            Write-TapError '没有可回退的上一版本。'
            return 1
        }

        $currentDir = Join-Path $Paths.ReleasesDir $currentName
        $targetDir = Join-Path $Paths.ReleasesDir $targetName
        $noRestart = (Test-TapTraversableJunction -Path $Paths.CurrentLink) -and (Test-TapServerSame -CurrentDir $currentDir -TargetDir $targetDir)
        if ($noRestart) {
            Switch-TapCurrentRelease -Paths $Paths -ReleaseName $targetName | Out-Null
            if (Test-TapTraversableJunction -Path $Paths.CurrentLink) {
                Write-TapInfo "已回退到 $targetName（执行内核相同，未重启）；已打开的页面会自动切换。"
                return 0
            }
        }

        if ($DelaySeconds -gt 0) {
            Invoke-TapSleepSeconds -Seconds $DelaySeconds
        }
        $stopRes = Invoke-TapStopBackend -Paths $Paths
        Write-TapInfo $stopRes.Message

        try {
            Switch-TapCurrentRelease -Paths $Paths -ReleaseName $targetName | Out-Null
        } catch {
            Write-TapError $_.Exception.Message
            Start-TapServiceChecked -Paths $Paths | Out-Null
            return 1
        }

        if (-not (Start-TapServiceChecked -Paths $Paths)) {
            try { Invoke-TapStopBackend -Paths $Paths | Out-Null } catch {}
            Write-TapInfo "目标版本 $targetName 未通过健康检查，正在恢复至 $currentName"
            try {
                Switch-TapCurrentRelease -Paths $Paths -ReleaseName $currentName | Out-Null
            } catch {
                Write-TapError "回退版本 $targetName 启动失败，且恢复 $currentName 失败：$($_.Exception.Message)"
                return 1
            }
            if (Start-TapServiceChecked -Paths $Paths) {
                Write-TapError "回退版本 $targetName 未通过健康检查，已恢复到 $currentName。"
            } else {
                Write-TapError "回退版本 $targetName 未通过健康检查，恢复 $currentName 后仍未启动，请查看日志：$($Paths.LogFile)"
            }
            return 1
        }

        Write-TapInfo "已回退到 $targetName，执行内核运行正常。"
        return 0
    } catch {
        Write-TapError $_.Exception.Message
        return 1
    } finally {
        Exit-TapDeployLock -LockStream $lock
    }
}

function Invoke-TapRestart {
    param(
        [PSCustomObject]$Paths,
        [int]$DelaySeconds = 0
    )
    $lock = $null
    try {
        $lock = Enter-TapDeployLock -Paths $Paths
        if ($DelaySeconds -gt 0) {
            Invoke-TapSleepSeconds -Seconds $DelaySeconds
        }
        $stopRes = Invoke-TapStopBackend -Paths $Paths
        Write-TapInfo $stopRes.Message
        if (Start-TapServiceChecked -Paths $Paths) {
            return 0
        }
        Write-TapError "执行内核重启后未通过健康检查，请查看日志：$($Paths.LogFile)"
        return 1
    } catch {
        Write-TapError $_.Exception.Message
        return 1
    } finally {
        Exit-TapDeployLock -LockStream $lock
    }
}

function Get-TapCurrentChannel {
    param([PSCustomObject]$Paths)
    if (Test-Path -LiteralPath $Paths.ChannelFile -PathType Leaf) {
        $val = ([System.IO.File]::ReadAllText($Paths.ChannelFile)).Trim()
        if ($val -eq 'stable' -or $val -eq 'preview' -or $val -eq 'dev') { return $val }
    }
    $curDir = Get-TapActiveReleaseDir -Paths $Paths
    $ch = Get-TapReleaseField -ReleaseDir $curDir -Field 'channel'
    if ($ch -eq 'stable' -or $ch -eq 'preview' -or $ch -eq 'dev') { return $ch }
    $ver = Get-TapReleaseField -ReleaseDir $curDir -Field 'version'
    if ([string]::IsNullOrWhiteSpace($ver)) { return 'preview' }
    return 'stable'
}

function Set-TapCurrentChannel {
    param(
        [PSCustomObject]$Paths,
        [string]$Channel
    )
    if ($Channel -ne 'stable' -and $Channel -ne 'preview' -and $Channel -ne 'dev') {
        throw '更新频道须为 stable、preview 或 dev。'
    }
    if (-not (Test-Path -LiteralPath $Paths.DataDir -PathType Container)) {
        New-Item -ItemType Directory -Path $Paths.DataDir -Force | Out-Null
    }
    [System.IO.File]::WriteAllText($Paths.ChannelFile, "$Channel`n", $script:TapUtf8NoBom)
}

function Invoke-TapChannel {
    param(
        [PSCustomObject]$Paths,
        [string[]]$SubArgs = @()
    )
    if ($null -eq $SubArgs) { $SubArgs = @() }
    if (-not (Get-TapActiveReleaseDir -Paths $Paths)) {
        Write-TapError "实例 $($Paths.Name) 尚未安装。"
        return 1
    }
    if ($SubArgs.Count -eq 0) {
        Write-TapInfo (Get-TapCurrentChannel -Paths $Paths)
        return 0
    }
    if ($SubArgs.Count -ne 1) {
        Write-TapError '用法：tap-code channel [stable|preview|dev]'
        return 2
    }
    $target = $SubArgs[0]
    if ($target -ne 'stable' -and $target -ne 'preview' -and $target -ne 'dev') {
        Write-TapError '更新频道须为 stable、preview 或 dev。'
        return 2
    }
    Set-TapCurrentChannel -Paths $Paths -Channel $target
    Write-TapInfo "已切换到 $target 频道。请执行：$($Paths.Name) update"
    return 0
}

function Invoke-TapUpdateFetch {
    param(
        [string]$ExePath,
        [string]$DataDir,
        [string]$InstallDir,
        [string]$Channel
    )
    $lines = & $ExePath --data-dir $DataDir update fetch --app $InstallDir --channel $Channel
    $code = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
    return [PSCustomObject]@{
        ExitCode = $code
        Lines    = @($lines)
    }
}

function Invoke-TapUpdate {
    param(
        [PSCustomObject]$Paths,
        [string[]]$SubArgs = @()
    )
    if ($null -eq $SubArgs) { $SubArgs = @() }
    $requestedChannel = ''
    $i = 0
    while ($i -lt $SubArgs.Count) {
        $arg = $SubArgs[$i]
        if ($arg -eq '--channel' -or $arg -eq '-Channel') {
            if ($i + 1 -ge $SubArgs.Count) {
                Write-TapError "$arg 需要频道参数（stable、preview 或 dev）。"
                return 2
            }
            $requestedChannel = $SubArgs[$i + 1]
            if ($requestedChannel -ne 'stable' -and $requestedChannel -ne 'preview' -and $requestedChannel -ne 'dev') {
                Write-TapError '更新频道须为 stable、preview 或 dev。'
                return 2
            }
            $i += 2
            continue
        }
        Write-TapError "update 不支持的参数：$arg"
        return 2
    }

    $releaseDir = Get-TapActiveReleaseDir -Paths $Paths
    if (-not $releaseDir) {
        Write-TapError "实例 $($Paths.Name) 尚未安装。"
        return 1
    }
    $exePath = Join-Path $releaseDir 'tap-code-server.exe'
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        Write-TapError "找不到执行内核程序：$exePath"
        return 1
    }

    if ($requestedChannel) {
        Set-TapCurrentChannel -Paths $Paths -Channel $requestedChannel
    }
    $channel = Get-TapCurrentChannel -Paths $Paths
    Write-TapInfo "==> 正在检查 GitHub 上的 $channel 频道"

    $fetched = Invoke-TapUpdateFetch -ExePath $exePath -DataDir $Paths.DataDir -InstallDir $Paths.InstallDir -Channel $channel
    if ($fetched.ExitCode -ne 0) {
        Write-TapError '无法下载更新（见上方说明）。'
        return 1
    }

    $ready = ''
    $readyWeb = ''
    $latest = ''
    $web = ''
    $webBlocked = ''
    foreach ($line in @($fetched.Lines)) {
        $text = [string]$line
        if ($text.StartsWith('ready=')) {
            $ready = $text.Substring(6).Trim()
        } elseif ($text.StartsWith('ready_web=')) {
            $readyWeb = $text.Substring(10).Trim()
        } elseif ($text.StartsWith('latest=')) {
            $latest = $text.Substring(7).Trim()
        } elseif ($text.StartsWith('web=')) {
            $web = $text.Substring(4).Trim()
        } elseif ($text.StartsWith('web_blocked=')) {
            $webBlocked = $text.Substring(12).Trim()
        }
    }

    if ([string]::IsNullOrWhiteSpace($ready) -and [string]::IsNullOrWhiteSpace($readyWeb)) {
        $curVer = Get-TapReleaseField -ReleaseDir $releaseDir -Field 'version'
        $latestText = if ($latest) { $latest } else { '无' }
        Write-TapInfo "已是最新版本（Tap-Code $curVer，$channel 频道最新：$latestText）"
        if ($webBlocked) {
            Write-TapInfo "提示：网页客户端 $web 需要执行内核 $webBlocked 或更新版本，请先更新执行内核。"
        }
        return 0
    }

    # 两个都有时先换执行内核，再换网页版（网页版照换过之后的执行内核比 minCore）。
    if (-not [string]::IsNullOrWhiteSpace($ready)) {
        $newVer = Get-TapReleaseField -ReleaseDir $ready -Field 'version'
        Write-TapInfo "    已下载 Tap-Code $newVer"
        $code = Invoke-TapApply -Paths $Paths -BundleDir $ready -DelaySeconds 0
        if ($code -ne 0 -or [string]::IsNullOrWhiteSpace($readyWeb)) { return $code }
    }
    Write-TapInfo "    已下载网页客户端 $(Get-TapWebField -WebDir $readyWeb -Field 'version')"
    return (Invoke-TapApplyWeb -Paths $Paths -WebDir $readyWeb)
}

function Get-TapLogonTaskState {
    param([string]$TaskName)
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        if ($task) {
            return [string]$task.State
        }
        return '未注册'
    } catch {
        return '未注册'
    }
}

function Invoke-TapStatus {
    param([PSCustomObject]$Paths)

    $releaseDir = Get-TapActiveReleaseDir -Paths $Paths
    $info = Read-TapReleaseInfo -ReleaseDir $releaseDir
    $envMap = Read-TapEnvFile $Paths.EnvFile
    $listen = if ($envMap.ContainsKey('TAP_CODE_LISTEN')) { $envMap['TAP_CODE_LISTEN'] } else { '127.0.0.1:3001' }
    $running = Get-TapRunningBackend -Paths $Paths
    $taskState = Get-TapLogonTaskState -TaskName $Paths.TaskName

    Write-TapInfo "实例：$($Paths.Name)（当前用户）"
    if ($running) {
        Write-TapInfo "状态：运行中（PID $($running.Id)）"
    } else {
        Write-TapInfo '状态：未运行'
    }
    $verText = if ($info -and $info.PSObject.Properties['version'] -and $info.version) { [string]$info.version } else { '未安装' }
    Write-TapInfo "版本：$verText"
    Write-TapInfo "监听地址：$listen"
    Write-TapInfo "安装目录：$($Paths.InstallDir)"
    Write-TapInfo "数据目录：$($Paths.DataDir)"
    Write-TapInfo "配置文件：$($Paths.EnvFile)"
    Write-TapInfo "登录启动任务：$($Paths.TaskName)（$taskState）"
    return 0
}

function Invoke-TapLogs {
    param(
        [PSCustomObject]$Paths,
        [string[]]$SubArgs = @()
    )
    if ($null -eq $SubArgs) { $SubArgs = @() }

    $lines = 100
    $follow = $false
    for ($i = 0; $i -lt $SubArgs.Count; $i++) {
        $arg = $SubArgs[$i]
        switch ($arg) {
            { $_ -in @('-f', '--follow', '-Follow') } { $follow = $true }
            { $_ -in @('-n', '--lines', '-Lines') } {
                if ($i + 1 -ge $SubArgs.Count) {
                    Write-TapError "$arg 需要数字参数。"
                    return 2
                }
                $i++
                $parsed = 0
                if (-not [int]::TryParse($SubArgs[$i], [ref]$parsed) -or $parsed -lt 1) {
                    Write-TapError '日志行数须为正整数。'
                    return 2
                }
                $lines = $parsed
            }
            default {
                Write-TapError "logs 不支持的参数：$arg"
                return 2
            }
        }
    }

    if (-not (Test-Path -LiteralPath $Paths.LogFile -PathType Leaf)) {
        Write-TapInfo "尚未生成日志文件：$($Paths.LogFile)"
        return 0
    }

    if ($follow) {
        Get-Content -LiteralPath $Paths.LogFile -Tail $lines -Wait -Encoding UTF8 | ForEach-Object { [Console]::Out.WriteLine($_) }
    } else {
        Get-Content -LiteralPath $Paths.LogFile -Tail $lines -Encoding UTF8 | ForEach-Object { [Console]::Out.WriteLine($_) }
    }
    return 0
}

function Invoke-TapToken {
    param(
        [PSCustomObject]$Paths,
        [string[]]$SubArgs = @()
    )
    if ($null -eq $SubArgs) { $SubArgs = @() }
    $releaseDir = Get-TapActiveReleaseDir -Paths $Paths
    if (-not $releaseDir) {
        Write-TapError '找不到已安装的执行内核版本。'
        return 1
    }
    $exePath = Join-Path $releaseDir 'tap-code-server.exe'
    if (-not (Test-Path -LiteralPath $exePath -PathType Leaf)) {
        Write-TapError "找不到执行内核程序：$exePath"
        return 1
    }
    & $exePath --data-dir $Paths.DataDir token @SubArgs | ForEach-Object { [Console]::Out.WriteLine($_) }
    if ($null -eq $LASTEXITCODE) { return 0 }
    return [int]$LASTEXITCODE
}

function Show-TapUsage {
    Write-TapInfo @'
用法：tap-code [--name NAME] <命令>

  status                         查看实例状态、版本与登录启动任务
  start                          启动执行内核并进行健康检查
  stop                           安全停止本实例执行内核（不中止会话子进程）
  restart                        重启执行内核
  update [--channel stable|preview|dev]
                                 下载并切换到频道最新版本（内核未改时不重启）
  apply DIR [--web WEBDIR]       应用已下载并校验的更新包目录；--web 换上已下载的网页客户端（不重启）
  rollback                       回到上一个完整版本（内核相同时不重启）
  channel [stable|preview|dev]   查看或切换更新频道
  logs [-n 行数] [-f]            查看执行内核日志
  token create [--label 名称] | token list | token revoke ID
                                 管理访问凭据
  uninstall [--purge] [--dry-run] [--yes --confirm-name NAME]
                                 卸载本实例（默认保留数据）
  help                           显示此帮助信息

目录位置（当前用户，无需管理员权限）：
  程序与数据：%LOCALAPPDATA%\<实例>\（releases\、current、pending\、data\）
  配置文件：  %APPDATA%\<实例>\server.env
'@
}

function Invoke-TapCommand {
    param([string[]]$Arguments = @())
    if ($null -eq $Arguments) { $Arguments = @() }

    $instanceName = if ($env:TAP_CODE_INSTANCE) { $env:TAP_CODE_INSTANCE } else { 'tap-code' }
    $nameExplicit = $false
    $logFile = ''
    $delaySeconds = 0
    $rest = New-Object System.Collections.Generic.List[string]
    $idx = 0
    while ($idx -lt $Arguments.Count) {
        $arg = $Arguments[$idx]
        if ($rest.Count -eq 0 -and ($arg -eq '--name' -or $arg -eq '-Name')) {
            if ($idx + 1 -ge $Arguments.Count) {
                Write-TapError "$arg 需要实例名称参数。"
                return 2
            }
            $instanceName = $Arguments[$idx + 1]
            $nameExplicit = $true
            $idx += 2
            continue
        }
        if ($rest.Count -eq 0 -and ($arg -eq '--log' -or $arg -eq '-Log')) {
            if ($idx + 1 -ge $Arguments.Count) {
                Write-TapError "$arg 需要日志文件路径参数。"
                return 2
            }
            $logFile = $Arguments[$idx + 1]
            $idx += 2
            continue
        }
        if ($rest.Count -eq 0 -and ($arg -eq '--delay' -or $arg -eq '-Delay')) {
            if ($idx + 1 -ge $Arguments.Count) {
                Write-TapError "$arg 需要秒数参数。"
                return 2
            }
            $parsedDelay = 0
            if (-not [int]::TryParse($Arguments[$idx + 1], [ref]$parsedDelay) -or $parsedDelay -lt 0 -or $parsedDelay -gt 60) {
                Write-TapError "$arg 须为 0 至 60 之间的整数。"
                return 2
            }
            $delaySeconds = $parsedDelay
            $idx += 2
            continue
        }
        $rest.Add($arg)
        $idx++
    }

    if ($rest.Count -eq 0) {
        Show-TapUsage
        return 2
    }

    $cmd = $rest[0]
    $subArgs = @()
    if ($rest.Count -gt 1) {
        $subArgs = @($rest.GetRange(1, $rest.Count - 1))
    }

    if ($cmd -in @('help', '--help', '-h', '-Help')) {
        Show-TapUsage
        return 0
    }

    if (-not (Test-TapInstanceName $instanceName)) {
        Write-TapError '实例名称格式有误。'
        return 2
    }

    try {
        $paths = Get-TapInstancePaths -InstanceName $instanceName
    } catch {
        Write-TapError $_.Exception.Message
        return 1
    }

    $prevLogFile = $script:TapLogFile
    if (-not [string]::IsNullOrWhiteSpace($logFile)) {
        if (-not (Test-TapPathUnderRoot -Path $logFile -Root $paths.DataDir)) {
            Write-TapError "更新日志路径必须位于本实例数据目录内：$logFile"
            return 2
        }
        $logParent = Split-Path -Parent $logFile
        if ($logParent -and -not (Test-Path -LiteralPath $logParent -PathType Container)) {
            New-Item -ItemType Directory -Path $logParent -Force | Out-Null
        }
        $script:TapLogFile = Get-TapNormalizedFullPath $logFile
        $stamp = (Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
        [System.IO.File]::WriteAllText($script:TapLogFile, "== $stamp`n", $script:TapUtf8NoBom)
    }

    $exitCode = 1
    try {
        switch ($cmd) {
            'status' {
                $exitCode = Invoke-TapStatus -Paths $paths
            }
            'start' {
                $exitCode = Invoke-TapStartBackend -Paths $paths
            }
            'stop' {
                try {
                    $res = Invoke-TapStopBackend -Paths $paths
                    Write-TapInfo $res.Message
                    $exitCode = 0
                } catch {
                    Write-TapError $_.Exception.Message
                    $exitCode = 1
                }
            }
            'restart' {
                $exitCode = Invoke-TapRestart -Paths $paths -DelaySeconds $delaySeconds
            }
            'apply' {
                # apply DIR、apply --web WEBDIR，或 apply DIR --web WEBDIR（先换执行内核再换网页版）。
                $bundleArg = ''
                $webArg = ''
                $bad = $false
                $j = 0
                while ($j -lt $subArgs.Count) {
                    if ($subArgs[$j] -eq '--web') {
                        if ($webArg -or $j + 1 -ge $subArgs.Count) { $bad = $true; break }
                        $webArg = $subArgs[$j + 1]
                        $j += 2
                        continue
                    }
                    if ($bundleArg -or $subArgs[$j].StartsWith('-')) { $bad = $true; break }
                    $bundleArg = $subArgs[$j]
                    $j++
                }
                if ($bad -or (-not $bundleArg -and -not $webArg)) {
                    Write-TapError '用法：tap-code apply DIR [--web WEBDIR]'
                    $exitCode = 2
                } else {
                    $exitCode = 0
                    if ($bundleArg) {
                        $exitCode = Invoke-TapApply -Paths $paths -BundleDir $bundleArg -DelaySeconds $delaySeconds
                    }
                    if ($exitCode -eq 0 -and $webArg) {
                        $webDelay = if ($bundleArg) { 0 } else { $delaySeconds }
                        $exitCode = Invoke-TapApplyWeb -Paths $paths -WebDir $webArg -DelaySeconds $webDelay
                    }
                }
            }
            'rollback' {
                if ($subArgs.Count -ne 0) {
                    Write-TapError '用法：tap-code rollback'
                    $exitCode = 2
                } else {
                    $exitCode = Invoke-TapRollback -Paths $paths -DelaySeconds $delaySeconds
                }
            }
            'update' {
                $exitCode = Invoke-TapUpdate -Paths $paths -SubArgs $subArgs
            }
            'channel' {
                $exitCode = Invoke-TapChannel -Paths $paths -SubArgs $subArgs
            }
            'logs' {
                $exitCode = Invoke-TapLogs -Paths $paths -SubArgs $subArgs
            }
            'token' {
                $exitCode = Invoke-TapToken -Paths $paths -SubArgs $subArgs
            }
            'uninstall' {
                $scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { '' }
                $uninstallScript = if ($scriptDir) { Join-Path $scriptDir 'uninstall.ps1' } else { '' }
                if (-not $uninstallScript -or -not (Test-Path -LiteralPath $uninstallScript -PathType Leaf)) {
                    Write-TapError '未找到内置卸载脚本，请运行公开卸载命令。'
                    $exitCode = 1
                } else {
                    # 必须使用哈希表 splatting（@passParams）绑定命名参数；数组 splatting 会把 -Yes 等当成位置参数。
                    $passParams = @{}
                    if ($nameExplicit) {
                        $passParams['Name'] = $instanceName
                    }
                    $badUninstall = $false
                    $uIdx = 0
                    while ($uIdx -lt $subArgs.Count) {
                        $a = $subArgs[$uIdx]
                        switch ($a) {
                            { $_ -eq '--purge' -or $_ -eq '-Purge' } {
                                $passParams['Purge'] = $true
                                $uIdx++
                            }
                            { $_ -eq '--dry-run' -or $_ -eq '-DryRun' } {
                                $passParams['DryRun'] = $true
                                $uIdx++
                            }
                            { $_ -eq '--yes' -or $_ -eq '-Yes' } {
                                $passParams['Yes'] = $true
                                $uIdx++
                            }
                            { $_ -eq '--help' -or $_ -eq '-Help' } {
                                $passParams['Help'] = $true
                                $uIdx++
                            }
                            { $_ -eq '--confirm-name' -or $_ -eq '-ConfirmName' } {
                                if ($uIdx + 1 -ge $subArgs.Count) {
                                    Write-TapError "$a 需要实例名称参数。"
                                    $badUninstall = $true
                                    break
                                }
                                $passParams['ConfirmName'] = $subArgs[$uIdx + 1]
                                $uIdx += 2
                            }
                            { $_ -eq '--name' -or $_ -eq '-Name' } {
                                if ($uIdx + 1 -ge $subArgs.Count) {
                                    Write-TapError "$a 需要实例名称参数。"
                                    $badUninstall = $true
                                    break
                                }
                                $passParams['Name'] = $subArgs[$uIdx + 1]
                                $uIdx += 2
                            }
                            default {
                                Write-TapError "uninstall 不支持的参数：$a"
                                $badUninstall = $true
                                $uIdx++
                            }
                        }
                        if ($badUninstall) { break }
                    }
                    if ($badUninstall) {
                        $exitCode = 2
                    } else {
                        if (-not $passParams.ContainsKey('Name')) {
                            $passParams['Name'] = $instanceName
                        }
                        $global:LASTEXITCODE = 0
                        & $uninstallScript @passParams | ForEach-Object { [Console]::Out.WriteLine($_) }
                        $lastCode = Get-Variable -Name LASTEXITCODE -ValueOnly -ErrorAction Ignore
                        $exitCode = if ($null -eq $lastCode) { 0 } else { [int]$lastCode }
                    }
                }
            }
            default {
                Write-TapError "不支持的命令：$cmd"
                Show-TapUsage
                $exitCode = 2
            }
        }
    } catch {
        Write-TapError $_.Exception.Message
        $exitCode = 1
    } finally {
        if ($script:TapLogFile) {
            Write-TapLogLine -Line "TAP-UPDATE-EXIT $exitCode"
        }
        $script:TapLogFile = $prevLogFile
    }
    return $exitCode
}

if (-not $env:TAP_CODE_PS_IMPORT_ONLY) {
    $code = Invoke-TapCommand -Arguments $CliArgs
    if ($code -ne 0) {
        $global:LASTEXITCODE = $code
        exit $code
    }
}
