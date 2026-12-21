#Requires -Version 5.1
<#
.SYNOPSIS
Tap-Code Windows 独立卸载脚本（支持 irm <url> | iex 与下载后带参数运行）。

.DESCRIPTION
默认保留会话数据与访问凭据（%LOCALAPPDATA%\<实例>\data\），仅移除执行内核程序、
登录启动任务、当前用户 PATH 条目与配置文件；指定 -Purge 时彻底删除数据目录。

安全边界：
- 删除前强制核对目标目录严格位于 %LOCALAPPDATA% 之下且包含本工具写入的 .tap-code-managed 标记。
- 停止执行内核时仅按记录的 PID 并核对可执行文件路径位于本实例目录内后停止，绝不按进程名称强杀。
- 遇到仍被占用的 .exe 文件时先重试，仍无法删除则移至延迟清理目录并给出提示，不导致脚本崩溃。
#>

[CmdletBinding()]
param(
    [string]$Name = '',
    [switch]$Purge,
    [switch]$DryRun,
    [switch]$Yes,
    [string]$ConfirmName = '',
    [switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Write-UninstallError {
    param([string]$Message)
    [Console]::Error.WriteLine("tap-code: $Message")
}

function Show-UninstallUsage {
    Write-Host @'
用法：uninstall.ps1 [-Name NAME] [-Purge] [-DryRun] [-Yes -ConfirmName NAME] [-Help]

默认卸载 tap-code 实例并保留数据目录（%LOCALAPPDATA%\<实例>\data\）。
非交互环境或使用 -Yes 时，必须同时显式指定 -Name NAME 与 -ConfirmName NAME。

选项：
  -Name NAME          要卸载的实例名称（默认 tap-code）
  -Purge              一并删除数据目录（会话记录、凭据与自定义插件将不可恢复）
  -DryRun             仅列出将要移除与保留的项目，不更改本机
  -Yes                跳过交互确认（须配合显式 -Name 与 -ConfirmName）
  -ConfirmName NAME   与 -Yes 搭配确认要卸载的实例名称
  -Help               显示此帮助信息

退出码：0 成功；1 校验失败或卸载出错；2 参数格式有误或缺少确认。
'@
}

function Test-UninstallInstanceName {
    param([string]$InstanceName)
    if ([string]::IsNullOrEmpty($InstanceName)) { return $false }
    return ($InstanceName -cmatch '^[a-z][a-z0-9-]{0,63}$')
}

function Get-UninstallNormalizedPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
    } catch {
        return $null
    }
}

function Test-UninstallPathUnderRoot {
    param(
        [string]$Path,
        [string]$Root
    )
    $fp = Get-UninstallNormalizedPath $Path
    $fr = Get-UninstallNormalizedPath $Root
    if (-not $fp -or -not $fr) { return $false }
    if ($fp.Equals($fr, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $fp.StartsWith($fr + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
}

function Read-UninstallManagedMarker {
    param(
        [string]$MarkerPath,
        [string]$ExpectedInstance,
        [string]$ExpectedInstallDir
    )
    if (-not (Test-Path -LiteralPath $MarkerPath -PathType Leaf)) {
        return $null
    }
    try {
        $obj = Get-Content -LiteralPath $MarkerPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if (-not $obj) { return $null }
        $managedBy = if ($obj.PSObject.Properties['managedBy']) { [string]$obj.managedBy } else { '' }
        $recordedInst = if ($obj.PSObject.Properties['instance']) { [string]$obj.instance } else { '' }
        $rawInstall = if ($obj.PSObject.Properties['installDir']) { [string]$obj.installDir } else { '' }
        if ($managedBy -ne 'tap-code') { return $null }
        if ($recordedInst -ne $ExpectedInstance) { return $null }
        $recordedInstall = Get-UninstallNormalizedPath $rawInstall
        $expectedNorm = Get-UninstallNormalizedPath $ExpectedInstallDir
        if (-not $recordedInstall -or -not $recordedInstall.Equals($expectedNorm, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $null
        }
        return $obj
    } catch {
        return $null
    }
}

function Get-UninstallProcessInfo {
    param([int]$ProcessId)
    try {
        $proc = Get-Process -Id $ProcessId -ErrorAction Stop
        $exePath = $null
        try { $exePath = $proc.Path } catch {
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

function Stop-UninstallProcessById {
    param([int]$ProcessId)
    Stop-Process -Id $ProcessId -ErrorAction Stop
}

function Stop-UninstallBackendSafely {
    param(
        [string]$PidFile,
        [string]$InstallDir
    )
    if (-not (Test-Path -LiteralPath $PidFile -PathType Leaf)) { return }
    $raw = ([System.IO.File]::ReadAllText($PidFile)).Trim()
    if ([string]::IsNullOrEmpty($raw)) { return }
    $pidVal = 0
    if ($raw.StartsWith('{')) {
        try {
            $parsedObj = $raw | ConvertFrom-Json
            if ($parsedObj -and $parsedObj.PSObject.Properties['pid']) {
                $pidVal = [int]$parsedObj.pid
            }
        } catch {
            $pidVal = 0
        }
    } else {
        [void][int]::TryParse($raw, [ref]$pidVal)
    }
    if ($pidVal -le 0) { return }

    $info = Get-UninstallProcessInfo -ProcessId $pidVal
    if (-not $info -or $info.HasExited) {
        Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
        return
    }
    $normExe = Get-UninstallNormalizedPath $info.Path
    $releasesDir = Join-Path $InstallDir 'releases'
    $currentLink = Join-Path $InstallDir 'current'
    $belongs = $normExe -and
        $normExe.EndsWith('\tap-code-server.exe', [System.StringComparison]::OrdinalIgnoreCase) -and
        ((Test-UninstallPathUnderRoot -Path $normExe -Root $releasesDir) -or
         (Test-UninstallPathUnderRoot -Path $normExe -Root $currentLink))
    if (-not $belongs) {
        Write-Host "跳过停止 PID $pidVal：该进程不属于本实例可执行文件。"
        return
    }
    try {
        Stop-UninstallProcessById -ProcessId $pidVal
    } catch {}
    $deadline = (Get-Date).AddSeconds(10)
    while ((Get-Date) -lt $deadline) {
        if (-not (Get-UninstallProcessInfo -ProcessId $pidVal)) { break }
        Start-Sleep -Milliseconds 200
    }
    Remove-Item -LiteralPath $PidFile -Force -ErrorAction SilentlyContinue
}

function Get-UninstallUserPath {
    return [System.Environment]::GetEnvironmentVariable('Path', 'User')
}

function Set-UninstallUserPath {
    param([string]$Value)
    [System.Environment]::SetEnvironmentVariable('Path', $Value, 'User')
}

function Remove-UninstallBinFromUserPath {
    param([string]$BinDir)
    $normBin = Get-UninstallNormalizedPath $BinDir
    $current = Get-UninstallUserPath
    if ([string]::IsNullOrEmpty($current)) { return $false }
    $kept = New-Object System.Collections.Generic.List[string]
    $removed = $false
    foreach ($entry in $current.Split(';')) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        $normEntry = Get-UninstallNormalizedPath $entry
        if ($normEntry -and $normEntry.Equals($normBin, [System.StringComparison]::OrdinalIgnoreCase)) {
            $removed = $true
        } else {
            $kept.Add($entry)
        }
    }
    if ($removed) {
        Set-UninstallUserPath -Value ($kept -join ';')
    }
    return $removed
}

function Test-UninstallTaskExists {
    param([string]$TaskName)
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        return ($null -ne $task)
    } catch {
        return $false
    }
}

function Unregister-TapLogonTask {
    param([string]$TaskName)
    if (Test-UninstallTaskExists -TaskName $TaskName) {
        Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction Stop
        return $true
    }
    return $false
}

function Remove-UninstallJunctionSafe {
    param([string]$JunctionPath)
    if (-not (Test-Path -LiteralPath $JunctionPath)) { return }
    $item = Get-Item -LiteralPath $JunctionPath -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        # 仅解除目录联结本身，绝不递归删除其指向的目标目录。
        [System.IO.Directory]::Delete($JunctionPath, $false)
    }
}

function Remove-TapPathWithRetry {
    param(
        [string]$TargetPath,
        [string]$InstallDir,
        [int]$MaxRetries = 5,
        [int]$DelayMs = 300
    )
    if (-not (Test-Path -LiteralPath $TargetPath)) {
        return [PSCustomObject]@{ Removed = $true; DeferredPath = '' }
    }
    $lastErr = $null
    for ($attempt = 1; $attempt -le $MaxRetries; $attempt++) {
        try {
            Remove-Item -LiteralPath $TargetPath -Recurse -Force -ErrorAction Stop
            return [PSCustomObject]@{ Removed = $true; DeferredPath = '' }
        } catch {
            $lastErr = $_
            if ($attempt -lt $MaxRetries) {
                Start-Sleep -Milliseconds $DelayMs
            }
        }
    }
    # 文件仍被占用（例如 .exe 尚未完全释放句柄）：移入延迟清理目录并提示，不崩溃。
    $deferredRoot = Join-Path $InstallDir '.pending-delete'
    try {
        New-Item -ItemType Directory -Path $deferredRoot -Force | Out-Null
        $leaf = Split-Path -Leaf $TargetPath
        $dest = Join-Path $deferredRoot ("$leaf-" + [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
        Move-Item -LiteralPath $TargetPath -Destination $dest -Force -ErrorAction Stop
        return [PSCustomObject]@{ Removed = $false; DeferredPath = $dest; Error = $lastErr.Exception.Message }
    } catch {
        return [PSCustomObject]@{ Removed = $false; DeferredPath = $TargetPath; Error = $lastErr.Exception.Message }
    }
}

function Read-UninstallConfirmation {
    param([string]$PromptText)
    return (Read-Host -Prompt $PromptText)
}

function Test-UninstallIsInteractive {
    try {
        return ([Environment]::UserInteractive -and -not [Console]::IsInputRedirected)
    } catch {
        return $false
    }
}

function Invoke-TapUninstall {
    param(
        [string]$InstanceName = '',
        [bool]$NameExplicit = $false,
        [bool]$PurgeData = $false,
        [bool]$IsDryRun = $false,
        [bool]$AssumeYes = $false,
        [string]$ConfirmInstanceName = '',
        [bool]$ShowHelp = $false
    )

    if ($ShowHelp) {
        Show-UninstallUsage
        return 0
    }

    if ([string]::IsNullOrEmpty($InstanceName)) {
        $InstanceName = 'tap-code'
    }
    if (-not (Test-UninstallInstanceName $InstanceName)) {
        Write-UninstallError '实例名称格式有误。'
        return 2
    }

    if ($AssumeYes) {
        if (-not $NameExplicit) {
            Write-UninstallError '使用 -Yes 时必须显式指定 -Name NAME。'
            return 2
        }
        if ($ConfirmInstanceName -cne $InstanceName) {
            Write-UninstallError "使用 -Yes 时必须提供匹配的 -ConfirmName $InstanceName。"
            return 2
        }
    } elseif (-not [string]::IsNullOrEmpty($ConfirmInstanceName)) {
        Write-UninstallError '-ConfirmName 仅与 -Yes 搭配使用。'
        return 2
    }

    $localAppData = $env:LOCALAPPDATA
    $appData = $env:APPDATA
    if ([string]::IsNullOrWhiteSpace($localAppData) -or [string]::IsNullOrWhiteSpace($appData)) {
        Write-UninstallError '未设置 LOCALAPPDATA 或 APPDATA 环境变量，无法定位安装目录。'
        return 1
    }

    $installDir = Get-UninstallNormalizedPath (Join-Path $localAppData $InstanceName)
    $configDir = Get-UninstallNormalizedPath (Join-Path $appData $InstanceName)
    if (-not (Test-UninstallPathUnderRoot -Path $installDir -Root $localAppData) -or
        -not (Test-UninstallPathUnderRoot -Path $configDir -Root $appData)) {
        Write-UninstallError '目标目录超出当前用户目录范围，已拒绝执行。'
        return 1
    }

    $markerFile = Join-Path $installDir '.tap-code-managed'
    $releasesDir = Join-Path $installDir 'releases'
    $pendingDir = Join-Path $installDir 'pending'
    $currentLink = Join-Path $installDir 'current'
    $currentFile = Join-Path $installDir 'current.txt'
    $binDir = Join-Path $installDir 'bin'
    $dataDir = Join-Path $installDir 'data'
    $pidFile = Join-Path $dataDir 'server.pid'
    $envFile = Join-Path $configDir 'server.env'
    $taskName = "Tap-Code-$InstanceName"

    $hasInstallDir = Test-Path -LiteralPath $installDir
    $hasConfigDir = Test-Path -LiteralPath $configDir
    $hasTask = Test-UninstallTaskExists -TaskName $taskName

    if (-not $hasInstallDir -and -not $hasConfigDir -and -not $hasTask) {
        Write-Host "未发现实例 $InstanceName，未更改本机。"
        return 0
    }

    $marker = Read-UninstallManagedMarker -MarkerPath $markerFile -ExpectedInstance $InstanceName -ExpectedInstallDir $installDir
    if (-not $marker) {
        Write-UninstallError "目标目录缺少有效的受管标记文件（$markerFile），无法确认属于 Tap-Code 实例，未更改本机。"
        return 1
    }

    # 计划清单
    $toRemove = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($currentLink, $currentFile, $binDir, $releasesDir, $pendingDir, $envFile)) {
        if (Test-Path -LiteralPath $p) { $toRemove.Add($p) }
    }
    if ($PurgeData -and (Test-Path -LiteralPath $dataDir)) {
        $toRemove.Add($dataDir)
    }

    if ($IsDryRun) {
        Write-Host "卸载演练（-DryRun），以下操作不会实际执行："
        Write-Host "实例：$InstanceName"
        if ($hasTask) { Write-Host "将移除登录启动任务：$taskName" }
        Write-Host "将从当前用户 PATH 移除：$binDir"
        foreach ($item in $toRemove) {
            Write-Host "将移除：$item"
        }
        if (-not $PurgeData -and (Test-Path -LiteralPath $dataDir)) {
            Write-Host "将保留数据目录：$dataDir"
        }
        return 0
    }

    if (-not $AssumeYes) {
        if (-not (Test-UninstallIsInteractive)) {
            Write-UninstallError "非交互环境卸载须同时指定 -Name $InstanceName -Yes -ConfirmName $InstanceName。"
            return 2
        }
        if ($PurgeData) {
            Write-Host "警告：已指定 -Purge，将永久删除数据目录 $dataDir 中的会话记录与凭据。"
        } else {
            Write-Host "将卸载实例 $InstanceName（保留数据目录 $dataDir）。"
        }
        $typed = Read-UninstallConfirmation -PromptText "请输入实例名称 $InstanceName 以确认卸载"
        if ($typed -cne $InstanceName) {
            Write-Host '输入不匹配，已取消卸载。'
            return 1
        }
    }

    # 1. 安全停止本实例后端进程
    Stop-UninstallBackendSafely -PidFile $pidFile -InstallDir $installDir

    # 2. 移除登录启动任务
    try {
        if (Unregister-TapLogonTask -TaskName $taskName) {
            Write-Host "已移除登录启动任务：$taskName"
        }
    } catch {
        Write-Host "提示：未能移除登录启动任务 ${taskName}：$($_.Exception.Message)"
    }

    # 3. 从当前用户 PATH 移除本实例 bin 目录
    try {
        if (Remove-UninstallBinFromUserPath -BinDir $binDir) {
            Write-Host "已从当前用户 PATH 移除：$binDir"
        }
    } catch {
        Write-Host "提示：未能更新当前用户 PATH：$($_.Exception.Message)"
    }

    # 4. 解除 current 目录联结，清理程序、指针与配置
    Remove-UninstallJunctionSafe -JunctionPath $currentLink
    $deferred = New-Object System.Collections.Generic.List[string]
    foreach ($p in @($currentFile, $binDir, $releasesDir, $pendingDir)) {
        if (Test-Path -LiteralPath $p) {
            $res = Remove-TapPathWithRetry -TargetPath $p -InstallDir $installDir
            if (-not $res.Removed) {
                $deferred.Add($res.DeferredPath)
            }
        }
    }

    if (Test-Path -LiteralPath $envFile) {
        Remove-Item -LiteralPath $envFile -Force -ErrorAction SilentlyContinue
    }
    if (Test-Path -LiteralPath $configDir -PathType Container) {
        $remainingConf = @(Get-ChildItem -LiteralPath $configDir -Force -ErrorAction SilentlyContinue)
        if ($remainingConf.Count -eq 0) {
            Remove-Item -LiteralPath $configDir -Force -ErrorAction SilentlyContinue
        }
    }

    if ($PurgeData) {
        if (Test-Path -LiteralPath $dataDir) {
            $res = Remove-TapPathWithRetry -TargetPath $dataDir -InstallDir $installDir
            if (-not $res.Removed) {
                $deferred.Add($res.DeferredPath)
            }
        }
        if ($deferred.Count -eq 0) {
            Remove-Item -LiteralPath $markerFile -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $installDir -PathType Container) {
                $remainingRoot = @(Get-ChildItem -LiteralPath $installDir -Force -ErrorAction SilentlyContinue)
                if ($remainingRoot.Count -eq 0) {
                    Remove-Item -LiteralPath $installDir -Force -ErrorAction SilentlyContinue
                }
            }
        }
        Write-Host "已卸载实例 $InstanceName 并清除数据目录。"
    } else {
        Write-Host "已卸载实例 $InstanceName。"
        if (Test-Path -LiteralPath $dataDir) {
            Write-Host "已保留数据目录：$dataDir"
        }
    }

    if ($deferred.Count -gt 0) {
        Write-Host '部分文件仍被占用，已标记等待下次清理：'
        foreach ($d in $deferred) {
            Write-Host "  $d"
        }
    }
    return 0
}

if (-not $env:TAP_CODE_PS_IMPORT_ONLY) {
    $nameExplicit = $PSBoundParameters.ContainsKey('Name')
    $code = Invoke-TapUninstall `
        -InstanceName $Name `
        -NameExplicit $nameExplicit `
        -PurgeData ([bool]$Purge) `
        -IsDryRun ([bool]$DryRun) `
        -AssumeYes ([bool]$Yes) `
        -ConfirmInstanceName $ConfirmName `
        -ShowHelp ([bool]$Help)
    if ($code -ne 0) {
        $global:LASTEXITCODE = $code
        exit $code
    }
}
