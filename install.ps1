#Requires -Version 5.1
<#
.SYNOPSIS
Tap-Code Windows x64 执行内核安装脚本（支持 irm <url> | iex 与下载后带参数运行）。

.DESCRIPTION
从 GitHub Releases 下载并校验 SHA-256 后，将 Tap-Code 执行内核安装至当前用户目录：
  程序与数据：%LOCALAPPDATA%\<实例>\（releases\<版本>\、current、data\）
  配置文件：  %APPDATA%\<实例>\server.env
  自动启动：  当前用户登录计划任务（有限权限，无需管理员权限）
#>

[CmdletBinding()]
param(
    [string]$Name = '',
    [switch]$Preview,
    [switch]$Dev,
    [string]$Version = '',
    [string]$Listen = '',
    [string[]]$Origin = @(),
    [switch]$NoStart,
    [switch]$NoPath,
    [switch]$NoCredential,
    [switch]$Help
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 默认发布仓库（scripts/sync-install-script.sh 同步至公开仓时替换此行默认值）。
$Repo = if ($env:TAP_CODE_REPO) { $env:TAP_CODE_REPO } else { 'tapaixx/Tap-Code' }
$script:TapUtf8NoBom = New-Object System.Text.UTF8Encoding($false)

function Write-InstallError {
    param([string]$Message)
    [Console]::Error.WriteLine("tap-code: $Message")
}

function Show-InstallUsage {
    Write-Host @'
用法：install.ps1 [-Name NAME] [-Preview | -Dev] [-Version VER] [-Listen IP:PORT] [-Origin URL]...
                  [-NoStart] [-NoPath] [-NoCredential] [-Help]

默认安装 tap-code 正式版（Windows x64），以当前用户运行，无需管理员权限。
默认仅监听 127.0.0.1:3001。使用 irm ... | iex 时亦可通过环境变量指定参数：
  TAP_CODE_CHANNEL=preview|dev、TAP_CODE_VERSION、TAP_CODE_NAME、TAP_CODE_LISTEN、TAP_CODE_ORIGIN（逗号分隔）。

选项：
  -Name NAME        实例名称（默认 tap-code，小写字母开头，仅含小写字母、数字与 -）
  -Preview          安装预览版（公开仓库正式版发布前须指定此选项）
  -Dev              安装开发版（须通过 TAP_CODE_REPO 指定私有仓库，并配置 TAP_CODE_GITHUB_TOKEN 或登录 gh）
  -Version VER      指定要安装的执行内核版本（例如 0.1、pre-0.1.3 或 dev-0.1.3），不查询发布列表
  -Listen IP:PORT   监听地址（默认 127.0.0.1:3001，IPv6 须加方括号，不允许 0.0.0.0 或 [::]）
  -Origin URL       反向代理来源（仅接受 http:// 或 https://，不可含路径或通配符，可重复）
  -NoStart          仅安装与配置，不立即启动执行内核
  -NoPath           不将实例命令目录加入当前用户 PATH
  -NoCredential     不创建首次访问凭据（由客户端创建自己的登录凭据时使用）
  -Help             显示此帮助信息

退出码：0 成功；1 下载、校验或安装失败；2 参数格式有误。
'@
}

function ConvertTo-TapCoreVersionKey {
    param([string]$Version)
    if ([string]::IsNullOrEmpty($Version)) { return $null }
    if ($Version -cmatch '^(pre|dev)-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.([1-9][0-9]*)$') {
        return [PSCustomObject]@{
            Aa        = [int]$Matches[2]
            Bb        = [int]$Matches[3]
            Cc        = [int]$Matches[4]
            IsPreview = $true
            Kind      = $Matches[1]
        }
    }
    if ($Version -cmatch '^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$' -and $Version -ne '0.0') {
        return [PSCustomObject]@{
            Aa        = [int]$Matches[1]
            Bb        = [int]$Matches[2]
            Cc        = 0
            IsPreview = $false
            Kind      = 'stable'
        }
    }
    return $null
}

function Test-InstallCoreVersion {
    param([string]$Version)
    return ($null -ne (ConvertTo-TapCoreVersionKey -Version $Version))
}

function Test-InstallInstanceName {
    param([string]$InstanceName)
    if ([string]::IsNullOrEmpty($InstanceName)) { return $false }
    if ($InstanceName -cnotmatch '^[a-z][a-z0-9-]{0,63}$') { return $false }
    if ($InstanceName -cmatch '-(manager|retained|frontend)$') { return $false }
    return $true
}

function Test-InstallRepoFormat {
    param([string]$RepoName)
    return ($RepoName -cmatch '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$')
}

function Test-InstallListenAddress {
    param([string]$Address)
    if ([string]::IsNullOrEmpty($Address)) { return $true }
    $hostPart = $null
    $portStr = $null
    if ($Address -match '^\[([0-9a-fA-F:.]+)\]:([0-9]{1,5})$') {
        $hostPart = $Matches[1]
        $portStr = $Matches[2]
    } elseif ($Address -match '^([0-9.]+):([0-9]{1,5})$') {
        $hostPart = $Matches[1]
        $portStr = $Matches[2]
    } else {
        return $false
    }
    $port = 0
    if (-not [int]::TryParse($portStr, [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
        return $false
    }
    $ip = $null
    if (-not [System.Net.IPAddress]::TryParse($hostPart, [ref]$ip)) {
        return $false
    }
    # 禁止监听所有接口（0.0.0.0、:: 与 IPv4 映射的 ::ffff:0.0.0.0）。
    if ($ip.Equals([System.Net.IPAddress]::Any) -or $ip.Equals([System.Net.IPAddress]::IPv6Any)) {
        return $false
    }
    if ($ip.IsIPv4MappedToIPv6 -and $ip.MapToIPv4().Equals([System.Net.IPAddress]::Any)) {
        return $false
    }
    return $true
}

function Test-InstallOrigin {
    param([string]$OriginUrl)
    if ([string]::IsNullOrEmpty($OriginUrl)) { return $false }
    if ($OriginUrl -notmatch '^https?://(?:\[[0-9a-fA-F:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(?::([0-9]{1,5}))?$') {
        return $false
    }
    if ($Matches.ContainsKey(1) -and $Matches[1]) {
        $port = 0
        if (-not [int]::TryParse($Matches[1], [ref]$port) -or $port -lt 1 -or $port -gt 65535) {
            return $false
        }
    }
    $uri = $null
    if (-not [System.Uri]::TryCreate($OriginUrl, [System.UriKind]::Absolute, [ref]$uri)) {
        return $false
    }
    if ($uri.Scheme -notin @('http', 'https')) { return $false }
    if ($uri.AbsolutePath -ne '/' -or -not [string]::IsNullOrEmpty($uri.Query) -or -not [string]::IsNullOrEmpty($uri.Fragment)) {
        return $false
    }
    return $true
}

function Get-InstallNormalizedPath {
    param([string]$Path)
    return [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/')
}

function Test-InstallPathUnderRoot {
    param(
        [string]$Path,
        [string]$Root
    )
    $fp = Get-InstallNormalizedPath $Path
    $fr = Get-InstallNormalizedPath $Root
    if ($fp.Equals($fr, [System.StringComparison]::OrdinalIgnoreCase)) { return $false }
    return $fp.StartsWith($fr + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)
}

function Test-InstallIsX64 {
    try {
        $arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture
        if ($arch) {
            return ([string]$arch -ieq 'X64')
        }
    } catch {}
    return ($env:PROCESSOR_ARCHITECTURE -ieq 'AMD64' -or $env:PROCESSOR_ARCHITEW6432 -ieq 'AMD64')
}

function Get-TapResponseHeaderValue {
    param(
        $Response,
        [string]$HeaderName
    )
    if ($null -eq $Response) { return '' }
    try {
        $headers = $Response.Headers
        if ($null -eq $headers) { return '' }
        if ($HeaderName -ieq 'Location' -and $headers.PSObject.Properties['Location'] -and $null -ne $headers.Location) {
            return [string]$headers.Location
        }
        if ($headers -is [System.Net.Http.Headers.HttpHeaders]) {
            $values = $null
            if ($headers.TryGetValues($HeaderName, [ref]$values)) {
                return [string](@($values)[0])
            }
            return ''
        }
        $val = $headers[$HeaderName]
        if ($null -ne $val) {
            if ($val -is [System.Array]) { return [string]$val[0] }
            return [string]$val
        }
    } catch {}
    return ''
}

function Test-InstallGhLoggedIn {
    if ($env:TAP_CODE_NO_GH -eq '1') { return $false }
    $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
    if ($null -eq $ghCmd) { return $false }
    try {
        $prevPrompt = $env:GH_PROMPT_DISABLED
        $env:GH_PROMPT_DISABLED = '1'
        try {
            & $ghCmd.Source auth status --hostname github.com 2>$null | Out-Null
            return ($LASTEXITCODE -eq 0)
        } finally {
            $env:GH_PROMPT_DISABLED = $prevPrompt
        }
    } catch {
        return $false
    }
}

function Invoke-TapWebHeadRedirect {
    param([string]$Url)
    if (-not $Url.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "拒绝非 HTTPS 下载地址：$Url"
    }
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch {}
    # 不顯示進度條（只影響本函式）：Windows PowerShell 5.1 畫進度條會讓下載慢上數倍，由用戶端在隱藏的主控台裡執行時也無處顯示。
    $ProgressPreference = 'SilentlyContinue'

    $lastError = ''
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -Method Head -MaximumRedirection 0 -UseBasicParsing -ErrorAction Stop
            $statusCode = [int]$resp.StatusCode
            $location = Get-TapResponseHeaderValue -Response $resp -HeaderName 'Location'
            $remaining = Get-TapResponseHeaderValue -Response $resp -HeaderName 'x-ratelimit-remaining'
            return [PSCustomObject]@{
                Ok          = $true
                StatusCode  = $statusCode
                Location    = $location
                RateLimited = ($statusCode -eq 403 -and $remaining -eq '0')
                Error       = ''
            }
        } catch {
            $statusCode = 0
            $location = ''
            $remaining = ''
            $ex = $_.Exception
            if ($ex -and $ex.PSObject.Properties['Response'] -and $null -ne $ex.Response) {
                try { $statusCode = [int]$ex.Response.StatusCode } catch { $statusCode = 0 }
                $location = Get-TapResponseHeaderValue -Response $ex.Response -HeaderName 'Location'
                $remaining = Get-TapResponseHeaderValue -Response $ex.Response -HeaderName 'x-ratelimit-remaining'
            }
            if ($statusCode -in @(301, 302, 303, 307, 308)) {
                return [PSCustomObject]@{
                    Ok          = $true
                    StatusCode  = $statusCode
                    Location    = $location
                    RateLimited = $false
                    Error       = ''
                }
            }
            if ($statusCode -eq 403 -and $remaining -eq '0') {
                return [PSCustomObject]@{
                    Ok          = $false
                    StatusCode  = 403
                    Location    = ''
                    RateLimited = $true
                    Error       = 'HTTP 403 rate limit'
                }
            }
            if ($statusCode -eq 404) {
                return [PSCustomObject]@{
                    Ok          = $false
                    StatusCode  = 404
                    Location    = ''
                    RateLimited = $false
                    Error       = 'HTTP 404'
                }
            }
            $lastError = if ($ex) { $ex.Message } else { '未知网络错误' }
            if ($attempt -lt 3) {
                Start-Sleep -Seconds $attempt
            }
        }
    }
    return [PSCustomObject]@{
        Ok          = $false
        StatusCode  = 0
        Location    = ''
        RateLimited = $false
        Error       = $lastError
    }
}

function Invoke-TapApiJson {
    param(
        [string]$Url,
        [string]$Token = ''
    )
    if (-not $Url.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "拒绝非 HTTPS 下载地址：$Url"
    }
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch {}
    # 不顯示進度條（只影響本函式）：Windows PowerShell 5.1 畫進度條會讓下載慢上數倍，由用戶端在隱藏的主控台裡執行時也無處顯示。
    $ProgressPreference = 'SilentlyContinue'

    $headers = @{
        'Accept'               = 'application/vnd.github+json'
        'X-GitHub-Api-Version' = '2022-11-28'
        'User-Agent'           = 'tap-code-installer'
    }
    if (-not [string]::IsNullOrWhiteSpace($Token)) {
        $headers['Authorization'] = "Bearer $($Token.Trim())"
    }
    $lastError = ''
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $resp = Invoke-WebRequest -Uri $Url -Headers $headers -UseBasicParsing -ErrorAction Stop
            return [PSCustomObject]@{
                Ok          = $true
                StatusCode  = [int]$resp.StatusCode
                RateLimited = $false
                Body        = [string]$resp.Content
                Error       = ''
            }
        } catch {
            $statusCode = 0
            $remaining = ''
            $ex = $_.Exception
            if ($ex -and $ex.PSObject.Properties['Response'] -and $null -ne $ex.Response) {
                try { $statusCode = [int]$ex.Response.StatusCode } catch { $statusCode = 0 }
                $remaining = Get-TapResponseHeaderValue -Response $ex.Response -HeaderName 'x-ratelimit-remaining'
            }
            if ($statusCode -eq 403 -and $remaining -eq '0') {
                return [PSCustomObject]@{
                    Ok          = $false
                    StatusCode  = 403
                    RateLimited = $true
                    Body        = ''
                    Error       = 'HTTP 403 rate limit'
                }
            }
            if ($statusCode -in @(401, 404)) {
                return [PSCustomObject]@{
                    Ok          = $false
                    StatusCode  = $statusCode
                    RateLimited = $false
                    Body        = ''
                    Error       = "HTTP $statusCode"
                }
            }
            $lastError = if ($ex) { $ex.Message } else { '未知网络错误' }
            if ($attempt -lt 3) {
                Start-Sleep -Seconds $attempt
            }
        }
    }
    return [PSCustomObject]@{
        Ok          = $false
        StatusCode  = 0
        RateLimited = $false
        Body        = ''
        Error       = $lastError
    }
}

function Invoke-TapGhApi {
    param([string]$ApiPath)
    $prevPrompt = $env:GH_PROMPT_DISABLED
    $env:GH_PROMPT_DISABLED = '1'
    try {
        for ($attempt = 1; $attempt -le 3; $attempt++) {
            $outLines = @(& gh api $ApiPath 2>&1)
            $code = $LASTEXITCODE
            $text = ($outLines | ForEach-Object { $_.ToString() }) -join "`n"
            if ($code -eq 0) {
                return [PSCustomObject]@{ Ok = $true; StatusCode = 200; RateLimited = $false; Body = $text; Error = '' }
            }
            if ($text -match 'HTTP 404') {
                return [PSCustomObject]@{ Ok = $false; StatusCode = 404; RateLimited = $false; Body = ''; Error = 'HTTP 404' }
            }
            if ($text -match 'HTTP 403' -and $text -match 'rate limit') {
                return [PSCustomObject]@{ Ok = $false; StatusCode = 403; RateLimited = $true; Body = ''; Error = 'HTTP 403 rate limit' }
            }
            if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
        }
        return [PSCustomObject]@{ Ok = $false; StatusCode = 0; RateLimited = $false; Body = ''; Error = 'gh api failed' }
    } finally {
        $env:GH_PROMPT_DISABLED = $prevPrompt
    }
}

function Invoke-TapGhReleaseDownload {
    param(
        [string]$RepoName,
        [string]$Tag,
        [string]$DestDir,
        [string[]]$Patterns
    )
    $prevPrompt = $env:GH_PROMPT_DISABLED
    $env:GH_PROMPT_DISABLED = '1'
    try {
        $args = @('release', 'download', $Tag, '--repo', $RepoName, '--dir', $DestDir)
        foreach ($p in $Patterns) {
            $args += @('--pattern', $p)
        }
        $outLines = @(& gh @args 2>&1)
        if ($LASTEXITCODE -eq 0) {
            return [PSCustomObject]@{ Ok = $true; Error = '' }
        }
        return [PSCustomObject]@{ Ok = $false; Error = (($outLines | ForEach-Object { $_.ToString() }) -join ' ') }
    } finally {
        $env:GH_PROMPT_DISABLED = $prevPrompt
    }
}

function Select-TapCoreReleaseFromJson {
    param(
        [string]$JsonText,
        [string]$Channel,
        [string]$Platform = 'windows-x64'
    )
    if ([string]::IsNullOrWhiteSpace($JsonText)) {
        return [PSCustomObject]@{ Found = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; Count = 0 }
    }
    $parsed = $JsonText | ConvertFrom-Json
    # 整個包在 @() 裡：if 的輸出會把陣列展開，單一 Release（releases/latest）或空清單指派後不再是陣列；
    # Windows PowerShell 5.1 在嚴格模式下對它讀 .Count 會報錯。
    $items = @(if ($null -ne $parsed) { $parsed })
    $best = $null
    foreach ($rel in $items) {
        if ($null -eq $rel) { continue }
        $isDraft = if ($rel.PSObject.Properties['draft']) { [bool]$rel.draft } else { $false }
        if ($isDraft) { continue }
        $tag = if ($rel.PSObject.Properties['tag_name']) { [string]$rel.tag_name } else { '' }
        if (-not $tag.StartsWith('core-', [System.StringComparison]::Ordinal)) { continue }
        $ver = $tag.Substring(5)
        $key = ConvertTo-TapCoreVersionKey -Version $ver
        if ($null -eq $key) { continue }
        $isPre = if ($rel.PSObject.Properties['prerelease']) { [bool]$rel.prerelease } else { $false }
        if ($Channel -eq 'stable' -and ($key.IsPreview -or $isPre)) { continue }
        if ($Channel -eq 'preview' -and $key.Kind -eq 'dev') { continue }

        # 純執行內核的包是 tap-code-kernel-…（舊版安裝腳本不認得），過渡格式與更早的是 tap-code-core-…；兩種都有時用前者。
        $assets = if ($rel.PSObject.Properties['assets'] -and $null -ne $rel.assets) { @($rel.assets) } else { @() }
        $urls = @{}
        foreach ($a in $assets) {
            $n = if ($a -and $a.PSObject.Properties['name']) { [string]$a.name } else { '' }
            $u = if ($a -and $a.PSObject.Properties['url']) { [string]$a.url } else { '' }
            if ($n -and -not $urls.ContainsKey($n)) { $urls[$n] = $u }
        }
        $assetName = ''
        foreach ($candidate in @("tap-code-kernel-$ver-$Platform.zip", "tap-code-core-$ver-$Platform.zip")) {
            # Hashtable 的鍵不分大小寫，附件名稱要完全相同：再以 -ceq 比一次。
            $exact = @($urls.Keys | Where-Object { $_ -ceq $candidate -or $_ -ceq "$candidate.sha256" })
            if ($exact.Count -eq 2) { $assetName = $candidate; break }
        }
        if (-not $assetName) { continue }
        $assetApiUrl = [string]$urls[$assetName]
        $shaApiUrl = [string]$urls["$assetName.sha256"]

        $better = $false
        if ($null -eq $best) {
            $better = $true
        } elseif ($key.Aa -gt $best.Key.Aa) {
            $better = $true
        } elseif ($key.Aa -eq $best.Key.Aa -and $key.Bb -gt $best.Key.Bb) {
            $better = $true
        } elseif ($key.Aa -eq $best.Key.Aa -and $key.Bb -eq $best.Key.Bb -and $key.Cc -gt $best.Key.Cc) {
            $better = $true
        }
        if ($better) {
            $best = [PSCustomObject]@{
                Key         = $key
                Tag         = $tag
                Version     = $ver
                AssetName   = $assetName
                AssetApiUrl = $assetApiUrl
                ShaApiUrl   = $shaApiUrl
            }
        }
    }
    if ($null -ne $best) {
        return [PSCustomObject]@{
            Found       = $true
            Tag         = $best.Tag
            Version     = $best.Version
            AssetName   = $best.AssetName
            AssetApiUrl = $best.AssetApiUrl
            ShaApiUrl   = $best.ShaApiUrl
            Count       = $items.Count
        }
    }
    return [PSCustomObject]@{ Found = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; Count = $items.Count }
}

function Resolve-TapInstallTarget {
    param(
        [string]$RepoName,
        [string]$Channel,
        [string]$RequestedVersion = '',
        [bool]$UseGh = $false,
        [bool]$ForceApi = $false,
        [string]$Token = ''
    )
    if (-not [string]::IsNullOrEmpty($RequestedVersion)) {
        $tag = "core-$RequestedVersion"
        # 只知道版本：先試純執行內核的新檔名，下載不到時用 AltAssetName（過渡格式與更早的舊檔名）。
        $assetName = "tap-code-kernel-$RequestedVersion-windows-x64.zip"
        $altAssetName = "tap-code-core-$RequestedVersion-windows-x64.zip"
        if (-not [string]::IsNullOrWhiteSpace($Token) -and -not $UseGh) {
            $tagRes = Invoke-TapApiJson -Url "https://api.github.com/repos/$RepoName/releases/tags/$tag" -Token $Token
            if ($tagRes.RateLimited) {
                return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'rate_limited' }
            }
            if (-not $tagRes.Ok) {
                $errCode = if ($tagRes.StatusCode -in @(401, 404)) { 'unreachable' } else { 'not_found' }
                return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = $errCode }
            }
            $pickedTag = Select-TapCoreReleaseFromJson -JsonText $tagRes.Body -Channel $Channel
            if (-not $pickedTag.Found) {
                return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'not_found' }
            }
            return [PSCustomObject]@{
                Ok           = $true
                Tag          = $pickedTag.Tag
                Version      = $pickedTag.Version
                AssetName    = $pickedTag.AssetName
                AssetApiUrl  = $pickedTag.AssetApiUrl
                ShaApiUrl    = $pickedTag.ShaApiUrl
                FromRedirect = $false
                ErrorCode    = ''
            }
        }
        return [PSCustomObject]@{
            Ok           = $true
            Tag          = $tag
            Version      = $RequestedVersion
            AssetName    = $assetName
            AltAssetName = $altAssetName
            AssetApiUrl  = ''
            ShaApiUrl    = ''
            FromRedirect = $false
            ErrorCode    = ''
        }
    }

    if ($Channel -eq 'stable' -and -not $UseGh -and [string]::IsNullOrWhiteSpace($Token) -and -not $ForceApi) {
        $head = Invoke-TapWebHeadRedirect -Url "https://github.com/$RepoName/releases/latest"
        if ($head.RateLimited) {
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'rate_limited' }
        }
        if ($head.StatusCode -eq 404) {
            # 公開倉沒有正式版時 releases/latest 轉到 /releases；404 多半是私有倉或倉庫不存在，交給呼叫端核對。
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'unreachable' }
        }
        if ($head.Ok -and $head.StatusCode -in @(301, 302, 303, 307, 308)) {
            if ($head.Location -cmatch '/releases/tag/(core-(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$') {
                $candTag = $Matches[1]
                $candVer = $candTag.Substring(5)
                if ($candVer -ne '0.0') {
                    return [PSCustomObject]@{
                        Ok           = $true
                        Tag          = $candTag
                        Version      = $candVer
                        AssetName    = "tap-code-kernel-$candVer-windows-x64.zip"
                        AltAssetName = "tap-code-core-$candVer-windows-x64.zip"
                        AssetApiUrl  = ''
                        ShaApiUrl    = ''
                        FromRedirect = $true
                        ErrorCode    = ''
                    }
                }
            }
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'no_stable' }
        }
        return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'not_found' }
    }

    if ($Channel -eq 'stable' -and $UseGh -and -not $ForceApi) {
        $latestRes = Invoke-TapGhApi -ApiPath "repos/$RepoName/releases/latest"
        if ($latestRes.RateLimited) {
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'rate_limited' }
        }
        if ($latestRes.StatusCode -eq 404) {
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'no_stable' }
        }
        if ($latestRes.Ok) {
            $pickedLatest = Select-TapCoreReleaseFromJson -JsonText $latestRes.Body -Channel 'stable'
            if ($pickedLatest.Found) {
                return [PSCustomObject]@{
                    Ok           = $true
                    Tag          = $pickedLatest.Tag
                    Version      = $pickedLatest.Version
                    AssetName    = $pickedLatest.AssetName
                    AssetApiUrl  = $pickedLatest.AssetApiUrl
                    ShaApiUrl    = $pickedLatest.ShaApiUrl
                    FromRedirect = $false
                    ErrorCode    = ''
                }
            }
        }
    }

    for ($page = 1; $page -le 3; $page++) {
        $res = if ($UseGh) {
            Invoke-TapGhApi -ApiPath "repos/$RepoName/releases?per_page=100&page=$page"
        } elseif (-not [string]::IsNullOrWhiteSpace($Token)) {
            Invoke-TapApiJson -Url "https://api.github.com/repos/$RepoName/releases?per_page=100&page=$page" -Token $Token
        } else {
            Invoke-TapApiJson -Url "https://api.github.com/repos/$RepoName/releases?per_page=100&page=$page"
        }
        if ($res.RateLimited) {
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = 'rate_limited' }
        }
        if (-not $res.Ok) {
            $listCode = if ($res.StatusCode -in @(401, 404)) { 'unreachable' } else { 'not_found' }
            return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = $listCode }
        }
        $picked = Select-TapCoreReleaseFromJson -JsonText $res.Body -Channel $Channel
        if ($picked.Found) {
            return [PSCustomObject]@{
                Ok           = $true
                Tag          = $picked.Tag
                Version      = $picked.Version
                AssetName    = $picked.AssetName
                AssetApiUrl  = $picked.AssetApiUrl
                ShaApiUrl    = $picked.ShaApiUrl
                FromRedirect = $false
                ErrorCode    = ''
            }
        }
        if ($picked.Count -lt 100) { break }
    }
    $errCode = if ($Channel -eq 'stable') { 'no_stable' } else { 'not_found' }
    return [PSCustomObject]@{ Ok = $false; Tag = ''; Version = ''; AssetName = ''; AssetApiUrl = ''; ShaApiUrl = ''; FromRedirect = $false; ErrorCode = $errCode }
}

function Invoke-TapDownloadFile {
    param(
        [string]$Url,
        [string]$Destination
    )
    if (-not $Url.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "拒绝非 HTTPS 下载地址：$Url"
    }
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch {}
    # 不顯示進度條（只影響本函式）：Windows PowerShell 5.1 畫進度條會讓下載慢上數倍，由用戶端在隱藏的主控台裡執行時也無處顯示。
    $ProgressPreference = 'SilentlyContinue'

    $lastError = $null
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            Invoke-WebRequest -Uri $Url -OutFile $Destination -UseBasicParsing -ErrorAction Stop
            return [PSCustomObject]@{ Ok = $true; StatusCode = 200; Error = '' }
        } catch {
            $statusCode = 0
            $ex = $_.Exception
            if ($ex -and $ex.PSObject.Properties['Response'] -and $ex.Response -and $ex.Response.PSObject.Properties['StatusCode']) {
                try { $statusCode = [int]$ex.Response.StatusCode } catch { $statusCode = 0 }
            }
            if ($statusCode -eq 404) {
                return [PSCustomObject]@{ Ok = $false; StatusCode = 404; Error = 'HTTP 404' }
            }
            $lastError = if ($ex) { $ex.Message } else { '未知网络错误' }
            if ($attempt -lt 3) {
                Start-Sleep -Seconds $attempt
            }
        }
    }
    return [PSCustomObject]@{ Ok = $false; StatusCode = 0; Error = $lastError }
}

function Invoke-TapApiAssetDownload {
    param(
        [string]$AssetApiUrl,
        [string]$Destination,
        [string]$Token
    )
    if (-not $AssetApiUrl.StartsWith('https://', [System.StringComparison]::OrdinalIgnoreCase)) {
        throw "拒绝非 HTTPS 下载地址：$AssetApiUrl"
    }
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
    } catch {}
    $ProgressPreference = 'SilentlyContinue'

    $lastError = ''
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        $resp = $null
        try {
            $req = [System.Net.HttpWebRequest]::Create($AssetApiUrl)
            $req.Method = 'GET'
            $req.Accept = 'application/octet-stream'
            $req.UserAgent = 'tap-code-installer'
            $req.Headers['X-GitHub-Api-Version'] = '2022-11-28'
            if (-not [string]::IsNullOrWhiteSpace($Token)) {
                $req.Headers['Authorization'] = "Bearer $($Token.Trim())"
            }
            # 不自动跟随跳转，避免将 GitHub 访问令牌转发给对象存储签名地址（会导致 HTTP 400）。
            $req.AllowAutoRedirect = $false
            $resp = [System.Net.HttpWebResponse]$req.GetResponse()
            $code = [int]$resp.StatusCode
            if ($code -in @(301, 302, 303, 307, 308)) {
                $loc = [string]$resp.Headers['Location']
                $resp.Close()
                $resp = $null
                if ([string]::IsNullOrWhiteSpace($loc)) {
                    return [PSCustomObject]@{ Ok = $false; StatusCode = $code; Error = '缺少下载跳转地址' }
                }
                return (Invoke-TapDownloadFile -Url $loc -Destination $Destination)
            }
            $outStream = [System.IO.File]::Create($Destination)
            try {
                $resp.GetResponseStream().CopyTo($outStream)
            } finally {
                $outStream.Dispose()
            }
            return [PSCustomObject]@{ Ok = $true; StatusCode = $code; Error = '' }
        } catch [System.Net.WebException] {
            $wex = $_.Exception
            $httpResp = [System.Net.HttpWebResponse]$wex.Response
            if ($null -ne $httpResp) {
                $code = [int]$httpResp.StatusCode
                $loc = [string]$httpResp.Headers['Location']
                $httpResp.Close()
                if ($code -in @(301, 302, 303, 307, 308) -and -not [string]::IsNullOrWhiteSpace($loc)) {
                    return (Invoke-TapDownloadFile -Url $loc -Destination $Destination)
                }
                if ($code -in @(401, 403, 404)) {
                    return [PSCustomObject]@{ Ok = $false; StatusCode = $code; Error = "HTTP $code" }
                }
            }
            $lastError = if ($wex) { $wex.Message } else { '未知网络错误' }
            if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
        } catch {
            $lastError = $_.Exception.Message
            if ($attempt -lt 3) { Start-Sleep -Seconds $attempt }
        } finally {
            if ($null -ne $resp) { try { $resp.Close() } catch {} }
        }
    }
    return [PSCustomObject]@{ Ok = $false; StatusCode = 0; Error = $lastError }
}

function Get-TapFileSha256 {
    param([string]$FilePath)
    return (Get-FileHash -LiteralPath $FilePath -Algorithm SHA256).Hash.ToLowerInvariant()
}

function Test-TapZipArchiveStructure {
    param([string]$ZipPath)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::OpenRead($ZipPath)
        $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)
        $files = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::OrdinalIgnoreCase)

        foreach ($entry in $zip.Entries) {
            $name = $entry.FullName.Replace('\', '/')
            if ([string]::IsNullOrEmpty($name)) { return $false }
            if ($name.StartsWith('/') -or $name -match '^[A-Za-z]:') { return $false }
            $trimmed = $name.TrimEnd('/')
            $parts = $trimmed.Split('/')
            if ($parts[0] -ne 'tap-code') { return $false }
            foreach ($p in $parts) {
                if ([string]::IsNullOrEmpty($p) -or $p -eq '.' -or $p -eq '..') { return $false }
                foreach ($ch in $p.ToCharArray()) {
                    if ([int]$ch -lt 32) { return $false }
                }
            }
            if (-not $seen.Add($trimmed)) {
                # 忽略纯目录重复项，但不允许同名文件重复。
                if (-not $name.EndsWith('/')) { return $false }
            }
            if (-not $name.EndsWith('/')) {
                [void]$files.Add($trimmed)
            }
        }

        foreach ($required in @(
            'tap-code/tap-code-server.exe',
            'tap-code/tap-code.ps1',
            'tap-code/tap-code.cmd',
            'tap-code/release.json'
        )) {
            if (-not $files.Contains($required)) { return $false }
        }
        return $true
    } catch {
        return $false
    } finally {
        if ($zip) { $zip.Dispose() }
    }
}

function Expand-TapZipArchive {
    param(
        [string]$ZipPath,
        [string]$DestinationDir
    )
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [System.IO.Compression.ZipFile]::ExtractToDirectory($ZipPath, $DestinationDir)
}

function Remove-TapDirectoryJunction {
    param([string]$JunctionPath)
    if (-not (Test-Path -LiteralPath $JunctionPath)) { return }
    $item = Get-Item -LiteralPath $JunctionPath -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        [System.IO.Directory]::Delete($JunctionPath, $false)
    }
}

function Set-TapCurrentRelease {
    param(
        [string]$InstallDir,
        [string]$ReleaseName
    )
    $releaseDir = Join-Path (Join-Path $InstallDir 'releases') $ReleaseName
    $currentLink = Join-Path $InstallDir 'current'
    $currentFile = Join-Path $InstallDir 'current.txt'

    # 写入 current.txt 指针文件，并在支持 NTFS 目录联结时同步维护 current 联结（无需管理员权限或开发者模式）。
    [System.IO.File]::WriteAllText($currentFile, "$ReleaseName`r`n", $script:TapUtf8NoBom)
    try {
        Remove-TapDirectoryJunction -JunctionPath $currentLink
        if (-not (Test-Path -LiteralPath $currentLink)) {
            New-Item -ItemType Junction -Path $currentLink -Target $releaseDir -Force | Out-Null
        }
    } catch {
        # 非 NTFS 卷无法创建目录联结时，由 current.txt 指针文件兜底。
    }
}

function Get-TapUserPath {
    return [System.Environment]::GetEnvironmentVariable('Path', 'User')
}

function Set-TapUserPath {
    param([string]$Value)
    [System.Environment]::SetEnvironmentVariable('Path', $Value, 'User')
}

function Add-TapBinToUserPath {
    param([string]$BinDir)
    $normBin = Get-InstallNormalizedPath $BinDir
    $current = Get-TapUserPath
    $entries = @()
    if (-not [string]::IsNullOrEmpty($current)) {
        $entries = @($current.Split(';') | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    }
    foreach ($entry in $entries) {
        try {
            if ((Get-InstallNormalizedPath $entry).Equals($normBin, [System.StringComparison]::OrdinalIgnoreCase)) {
                return $false
            }
        } catch {}
    }
    $newValue = if ($entries.Count -gt 0) { ($entries + $normBin) -join ';' } else { $normBin }
    Set-TapUserPath -Value $newValue
    if ($env:Path -notlike "*$normBin*") {
        $env:Path = if ($env:Path) { "$normBin;$env:Path" } else { $normBin }
    }
    return $true
}

function Get-TapLogonTaskActionSpec {
    param(
        [string]$InstallDir,
        [string]$InstanceName,
        [string]$CmdShimPath
    )
    $escapedBase = $InstallDir.Replace("'", "''")
    $escapedShim = $CmdShimPath.Replace("'", "''")
    # 登录时优先按 current.txt 定位实体版本目录（避开错误 448 目录联结拦截，且后续更新版本无需重写计划任务），
    # 再依次回退至 current 目录联结与命令垫片；内部仅用单引号避免双引号嵌套转义歧义。
    $psCmd = "`$b='$escapedBase';`$f=Join-Path `$b 'current.txt';`$s=`$null;" +
        "if(Test-Path -LiteralPath `$f -PathType Leaf){`$c=([System.IO.File]::ReadAllText(`$f)).Trim();" +
        "if(`$c -and `$c -notmatch '[/\\]' -and `$c -ne '.' -and `$c -ne '..' -and -not `$c.StartsWith('.')){" +
        "`$p=Join-Path (Join-Path `$b 'releases') (Join-Path `$c 'tap-code.ps1');" +
        "if(Test-Path -LiteralPath `$p -PathType Leaf){`$s=`$p}}};" +
        "if(-not `$s){`$p=Join-Path (Join-Path `$b 'current') 'tap-code.ps1';" +
        "try{if(Test-Path -LiteralPath `$p -PathType Leaf -ErrorAction Stop){`$s=`$p}}catch{}};" +
        "if(`$s){& `$s --name $InstanceName start;exit `$LASTEXITCODE};" +
        "& '$escapedShim' start;exit `$LASTEXITCODE"
    return [PSCustomObject]@{
        Execute  = 'powershell.exe'
        Argument = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -Command `"$psCmd`""
        Command  = $psCmd
    }
}

function Register-TapLogonTask {
    param(
        [string]$TaskName,
        [string]$InstanceName,
        [string]$CmdShimPath,
        [string]$WorkingDirectory
    )
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $installDir = Split-Path -Parent $WorkingDirectory
    $spec = Get-TapLogonTaskActionSpec -InstallDir $installDir -InstanceName $InstanceName -CmdShimPath $CmdShimPath
    $action = New-ScheduledTaskAction `
        -Execute $spec.Execute `
        -Argument $spec.Argument `
        -WorkingDirectory $WorkingDirectory
    $trigger = New-ScheduledTaskTrigger -AtLogOn -User $currentUser
    # 明确使用当前用户有限权限（RunLevel Limited），绝不请求最高权限。
    $principal = New-ScheduledTaskPrincipal -UserId $currentUser -LogonType Interactive -RunLevel Limited
    # 不因电池供电或运行时间限制中止任务；停止任务时不强制清理子进程树，
    # 后续 N2 保管程序将通过 CREATE_BREAKAWAY_FROM_JOB 脱离作业对象以保持会话不中断。
    $settings = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit ([TimeSpan]::Zero) `
        -MultipleInstances IgnoreNew
    Register-ScheduledTask `
        -TaskName $TaskName `
        -Action $action `
        -Trigger $trigger `
        -Principal $principal `
        -Settings $settings `
        -Description "Tap Code Core ($InstanceName) 登录自动启动" `
        -Force | Out-Null
}

function Write-TapInstanceShim {
    param(
        [string]$BinDir,
        [string]$InstanceName
    )
    if (-not (Test-Path -LiteralPath $BinDir -PathType Container)) {
        New-Item -ItemType Directory -Path $BinDir -Force | Out-Null
    }
    $shimPath = Join-Path $BinDir "$InstanceName.cmd"
    $content = @(
        '@echo off'
        'setlocal'
        "set `"TAP_CODE_INSTANCE=$InstanceName`""
        'set "BASE=%~dp0.."'
        'set "CUR="'
        'if exist "%BASE%\current.txt" set /p CUR=<"%BASE%\current.txt"'
        'if defined CUR if exist "%BASE%\releases\%CUR%\tap-code.ps1" ('
        '    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%BASE%\releases\%CUR%\tap-code.ps1" %*'
        '    exit /b %ERRORLEVEL%'
        ')'
        'if exist "%BASE%\current\tap-code.ps1" ('
        '    powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%BASE%\current\tap-code.ps1" %*'
        '    exit /b %ERRORLEVEL%'
        ')'
        'echo tap-code: 找不到当前版本的管理脚本。 1>&2'
        'exit /b 1'
    ) -join "`r`n"
    [System.IO.File]::WriteAllText($shimPath, "$content`r`n", $script:TapUtf8NoBom)
    return $shimPath
}

function Write-TapManagedMarker {
    param(
        [string]$MarkerPath,
        [string]$InstanceName,
        [string]$InstallDir,
        [string]$DataDir,
        [string]$ConfigDir,
        [string]$TaskName
    )
    $marker = [ordered]@{
        managedBy  = 'tap-code'
        version    = 1
        instance   = $InstanceName
        installDir = $InstallDir
        dataDir    = $DataDir
        configDir  = $ConfigDir
        taskName   = $TaskName
        installedAt = (Get-Date).ToUniversalTime().ToString('o')
    } | ConvertTo-Json -Depth 4
    [System.IO.File]::WriteAllText($MarkerPath, "$marker`n", $script:TapUtf8NoBom)
}

function Invoke-TapBootstrapCredential {
    param(
        [string]$ExePath,
        [string]$DataDir,
        [string]$InstanceName
    )
    # 凭据由执行内核直接输出到控制终端（CONOUT$），不经管道捕获，不写入日志或文件。
    & $ExePath --data-dir $DataDir bootstrap-credential --instance $InstanceName
}

function Invoke-TapManageScript {
    param(
        [string]$ScriptPath,
        [string[]]$Arguments
    )
    # 将子脚本标准输出直接转发给终端，避免混入本函数的退出码返回值。
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $ScriptPath @Arguments | Out-Host
    if ($null -eq $LASTEXITCODE) { return 0 }
    return [int]$LASTEXITCODE
}

function Remove-TapOldReleases {
    param(
        [string]$ReleasesDir,
        [string]$KeepReleaseName,
        [int]$KeepCount = 5
    )
    if (-not (Test-Path -LiteralPath $ReleasesDir -PathType Container)) { return }
    $dirs = @(Get-ChildItem -LiteralPath $ReleasesDir -Directory -Force |
        Where-Object { -not $_.Name.StartsWith('.') } |
        Sort-Object LastWriteTimeUtc -Descending)
    $kept = 0
    foreach ($d in $dirs) {
        if ($d.Name -eq $KeepReleaseName) {
            $kept++
            continue
        }
        $kept++
        if ($kept -le $KeepCount) { continue }
        try {
            Remove-Item -LiteralPath $d.FullName -Recurse -Force -ErrorAction Stop
        } catch {
            # 旧版本文件若仍被占用，留待下次安装或卸载时再清理。
        }
    }
}

function Test-TapRepoNeedsLogin {
    param([string]$RepoName)
    # 匿名查詢回 401／404 時核對倉庫本身，分出「私有仓库需要登录」與「公開倉缺少該版本」（同 scripts/install.sh）。
    $res = Invoke-TapApiJson -Url "https://api.github.com/repos/$RepoName"
    if ($res.RateLimited) { return 'rate_limited' }
    if ($res.StatusCode -in @(401, 404)) { return 'private' }
    return ''
}

function Write-TapResolveError {
    param(
        [string]$ErrorCode,
        [string]$RepoName,
        [string]$Channel,
        [bool]$UseGh = $false,
        [bool]$HasToken = $false
    )
    $code = $ErrorCode
    if ($code -eq 'unreachable') {
        # 已登入 gh 或提供權杖仍讀不到時，是帳號或權杖沒有權限；匿名時再問一次倉庫本身。
        $access = if ($UseGh -or $HasToken) { 'private' } else { Test-TapRepoNeedsLogin -RepoName $RepoName }
        $code = if ($access) { $access } elseif ($Channel -eq 'stable') { 'no_stable' } else { 'not_found' }
    }
    switch ($code) {
        'no_stable' { Write-InstallError '尚未发布正式版。如需安装预览版，请加 -Preview。' }
        'rate_limited' { Write-InstallError 'GitHub 的匿名查询次数已用完，请约一小时后再试，或登录 gh 后重试。' }
        'private' {
            if ($HasToken) {
                Write-InstallError "无法访问 ${RepoName}：私有仓库访问被拒绝，请检查私有仓库名称与 GitHub 访问令牌权限。"
            } else {
                Write-InstallError "无法访问 ${RepoName}：私有仓库需要登录。请在终端执行 gh auth login 后重试。"
            }
        }
        default { Write-InstallError '未能找到可安装的版本。' }
    }
}

function Write-TapDevConfigFile {
    param(
        [string]$DataDir,
        [string]$RepoName,
        [string]$Token = ''
    )
    $devFile = Join-Path $DataDir 'update-dev.json'
    $savedToken = $Token
    if ([string]::IsNullOrWhiteSpace($savedToken) -and (Test-Path -LiteralPath $devFile -PathType Leaf)) {
        try {
            $old = Get-Content -LiteralPath $devFile -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($old -and $old.PSObject.Properties['token'] -and $old.token) {
                $savedToken = [string]$old.token
            }
        } catch {}
    }
    $payload = [ordered]@{
        enabled = $true
        repo    = $RepoName
        token   = $savedToken
    } | ConvertTo-Json -Depth 2
    [System.IO.File]::WriteAllText($devFile, "$payload`n", $script:TapUtf8NoBom)
}

function Invoke-TapInstall {
    param(
        [string]$InstanceName = '',
        [bool]$UsePreview = $false,
        [bool]$UseDev = $false,
        [string]$RequestedVersion = '',
        [string]$ListenAddr = '',
        [string[]]$Origins = @(),
        [bool]$SkipStart = $false,
        [bool]$SkipPath = $false,
        [bool]$SkipCredential = $false,
        [bool]$ShowHelp = $false,
        [string]$TargetRepo = ''
    )

    if ($ShowHelp) {
        Show-InstallUsage
        return 0
    }

    if ($UsePreview -and $UseDev) {
        Write-InstallError '-Preview 与 -Dev 不能同时指定。'
        return 2
    }

    # 支持 irm ... | iex 通过环境变量传入常用选项；显式参数优先。
    if ([string]::IsNullOrEmpty($InstanceName)) {
        $InstanceName = if ($env:TAP_CODE_NAME) { $env:TAP_CODE_NAME } else { 'tap-code' }
    }
    if (-not $UsePreview -and -not $UseDev) {
        if ($env:TAP_CODE_CHANNEL -eq 'preview') {
            $UsePreview = $true
        } elseif ($env:TAP_CODE_CHANNEL -eq 'dev') {
            $UseDev = $true
        }
    }
    if ([string]::IsNullOrEmpty($RequestedVersion) -and $env:TAP_CODE_VERSION) {
        $RequestedVersion = $env:TAP_CODE_VERSION
    }
    if ([string]::IsNullOrEmpty($ListenAddr) -and $env:TAP_CODE_LISTEN) {
        $ListenAddr = $env:TAP_CODE_LISTEN
    }
    if (($null -eq $Origins -or $Origins.Count -eq 0) -and $env:TAP_CODE_ORIGIN) {
        $Origins = @($env:TAP_CODE_ORIGIN.Split(',') | ForEach-Object { $_.Trim() } | Where-Object { $_ })
    }
    $resolvedRepo = if (-not [string]::IsNullOrEmpty($TargetRepo)) { $TargetRepo } elseif ($env:TAP_CODE_REPO) { $env:TAP_CODE_REPO } else { $Repo }

    if (-not (Test-InstallInstanceName $InstanceName)) {
        if ($InstanceName -cmatch '-(manager|retained|frontend)$') {
            Write-InstallError '实例名称格式有误：不能以 -manager、-retained、-frontend 结尾。'
        } else {
            Write-InstallError '实例名称格式有误。'
        }
        return 2
    }
    if (-not (Test-InstallRepoFormat $resolvedRepo)) {
        Write-InstallError 'TAP_CODE_REPO 格式有误。'
        return 2
    }
    if (-not [string]::IsNullOrEmpty($RequestedVersion)) {
        if (-not (Test-InstallCoreVersion $RequestedVersion)) {
            Write-InstallError '版本号格式有误。请使用例如 0.1、pre-0.1.3 或 dev-0.1.3。'
            return 2
        }
        if ($RequestedVersion.StartsWith('dev-', [System.StringComparison]::Ordinal)) {
            $UseDev = $true
            $UsePreview = $false
        } elseif ($RequestedVersion.StartsWith('pre-', [System.StringComparison]::Ordinal) -and -not $UseDev) {
            $UsePreview = $true
        }
    }
    if (-not (Test-InstallListenAddress $ListenAddr)) {
        Write-InstallError '监听地址须为明确的 IP:PORT（IPv6 须加方括号），不能监听所有接口。'
        return 2
    }
    $cleanOrigins = New-Object System.Collections.Generic.List[string]
    foreach ($o in $Origins) {
        if (-not (Test-InstallOrigin $o)) {
            Write-InstallError '-Origin 需要明确的 HTTP 或 HTTPS 来源（不能包含路径或通配符）。'
            return 2
        }
        if (-not $cleanOrigins.Contains($o)) {
            $cleanOrigins.Add($o)
        }
    }

    if (-not (Test-InstallIsX64)) {
        Write-InstallError '目前没有适用于此平台或架构的安装包（仅支持 Windows x64）。'
        return 1
    }

    $localAppData = $env:LOCALAPPDATA
    $appData = $env:APPDATA
    if ([string]::IsNullOrWhiteSpace($localAppData) -or [string]::IsNullOrWhiteSpace($appData)) {
        Write-InstallError '未设置 LOCALAPPDATA 或 APPDATA 环境变量，无法确定安装目录。'
        return 1
    }

    $installDir = Get-InstallNormalizedPath (Join-Path $localAppData $InstanceName)
    $configDir = Get-InstallNormalizedPath (Join-Path $appData $InstanceName)
    if (-not (Test-InstallPathUnderRoot -Path $installDir -Root $localAppData) -or
        -not (Test-InstallPathUnderRoot -Path $configDir -Root $appData)) {
        Write-InstallError '安装目录或配置目录超出当前用户目录范围。'
        return 1
    }

    $channel = if ($UseDev) { 'dev' } elseif ($UsePreview) { 'preview' } else { 'stable' }
    $isPublicRepo = @('tapaixx/tapcode', 'tapaixx/tap-code-releases', 'tapaixx/tap-code') -icontains $resolvedRepo
    if ($channel -eq 'dev' -and $isPublicRepo) {
        Write-InstallError '安装开发版须通过 TAP_CODE_REPO 指定私有仓库（所有者/仓库）。'
        return 2
    }
    # 凭据隔离：公开仓（tapaixx/Tap-Code 及旧名 tapaixx/tapcode、tapaixx/tap-code-releases）的正式版与预览版绝不发送 TAP_CODE_GITHUB_TOKEN。
    $authToken = ''
    if ($channel -eq 'dev' -or -not $isPublicRepo) {
        if (-not [string]::IsNullOrWhiteSpace($env:TAP_CODE_GITHUB_TOKEN)) {
            $authToken = $env:TAP_CODE_GITHUB_TOKEN.Trim()
        }
    }
    $hasToken = -not [string]::IsNullOrWhiteSpace($authToken)
    $useGh = if ($hasToken) { $false } else { Test-InstallGhLoggedIn }
    $resolved = Resolve-TapInstallTarget -RepoName $resolvedRepo -Channel $channel -RequestedVersion $RequestedVersion -UseGh $useGh -Token $authToken
    if (-not $resolved.Ok) {
        Write-TapResolveError -ErrorCode $resolved.ErrorCode -RepoName $resolvedRepo -Channel $channel -UseGh $useGh -HasToken $hasToken
        return 1
    }

    $tag = $resolved.Tag
    $assetName = $resolved.AssetName
    # 只知道版本時（指定版本、正式版的轉址）另有舊檔名可退：純執行內核的包不存在時是過渡格式或更早的版本。
    $altAssetName = if ($resolved.PSObject.Properties['AltAssetName']) { [string]$resolved.AltAssetName } else { '' }

    $workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("tap-code-install-" + [System.Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
    try {
        Write-Host "==> 正在下载 Tap-Code $channel 安装包（$resolvedRepo，版本 $($resolved.Version)）"
        $zipPath = Join-Path $workDir $assetName
        $shaPath = Join-Path $workDir "$assetName.sha256"

        if ($useGh) {
            $ghDl = Invoke-TapGhReleaseDownload -RepoName $resolvedRepo -Tag $tag -DestDir $workDir -Patterns @($assetName, "$assetName.sha256")
            if (-not $ghDl.Ok -and $altAssetName) {
                $altDl = Invoke-TapGhReleaseDownload -RepoName $resolvedRepo -Tag $tag -DestDir $workDir -Patterns @($altAssetName, "$altAssetName.sha256")
                if ($altDl.Ok) {
                    $ghDl = $altDl
                    $assetName = $altAssetName
                    $zipPath = Join-Path $workDir $assetName
                    $shaPath = Join-Path $workDir "$assetName.sha256"
                }
            }
            if (-not $ghDl.Ok) {
                Write-InstallError "GitHub CLI 未能下载安装包（$($ghDl.Error)）。"
                return 1
            }
        } elseif ($hasToken -and $resolved.AssetApiUrl -and $resolved.ShaApiUrl) {
            $dlZip = Invoke-TapApiAssetDownload -AssetApiUrl $resolved.AssetApiUrl -Destination $zipPath -Token $authToken
            if (-not $dlZip.Ok) {
                Write-InstallError "未能下载安装包（$($dlZip.Error)）。"
                return 1
            }
            $dlSha = Invoke-TapApiAssetDownload -AssetApiUrl $resolved.ShaApiUrl -Destination $shaPath -Token $authToken
            if (-not $dlSha.Ok) {
                Write-InstallError "未能下载校验文件（$($dlSha.Error)）。"
                return 1
            }
        } else {
            $baseUrl = "https://github.com/$resolvedRepo/releases/download/$tag"
            $bundleUrl = "$baseUrl/$assetName"
            $shaUrl = "$baseUrl/$assetName.sha256"

            $dlZip = Invoke-TapDownloadFile -Url $bundleUrl -Destination $zipPath
            if (-not $dlZip.Ok -and $dlZip.StatusCode -eq 404 -and $altAssetName) {
                Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
                $assetName = $altAssetName
                $zipPath = Join-Path $workDir $assetName
                $shaPath = Join-Path $workDir "$assetName.sha256"
                $bundleUrl = "$baseUrl/$assetName"
                $shaUrl = "$baseUrl/$assetName.sha256"
                $dlZip = Invoke-TapDownloadFile -Url $bundleUrl -Destination $zipPath
            }
            if (-not $dlZip.Ok) {
                if ($resolved.FromRedirect -and $dlZip.StatusCode -eq 404) {
                    $fallback = Resolve-TapInstallTarget -RepoName $resolvedRepo -Channel 'stable' -UseGh $false -ForceApi $true
                    if (-not $fallback.Ok) {
                        Write-TapResolveError -ErrorCode $fallback.ErrorCode -RepoName $resolvedRepo -Channel 'stable'
                        return 1
                    }
                    if ($fallback.Tag -eq $tag) {
                        Write-InstallError "未能下载安装包（$($dlZip.Error)）。"
                        return 1
                    }
                    $tag = $fallback.Tag
                    $assetName = $fallback.AssetName
                    $zipPath = Join-Path $workDir $assetName
                    $shaPath = Join-Path $workDir "$assetName.sha256"
                    $baseUrl = "https://github.com/$resolvedRepo/releases/download/$tag"
                    $bundleUrl = "$baseUrl/$assetName"
                    $shaUrl = "$baseUrl/$assetName.sha256"
                    $dlZip = Invoke-TapDownloadFile -Url $bundleUrl -Destination $zipPath
                }
                if (-not $dlZip.Ok) {
                    # 匿名下載私有倉的附件也是 404：先核對倉庫，需要登入時照實說。
                    if ($dlZip.StatusCode -eq 404 -and (Test-TapRepoNeedsLogin -RepoName $resolvedRepo) -eq 'private') {
                        Write-TapResolveError -ErrorCode 'private' -RepoName $resolvedRepo -Channel $channel
                        return 1
                    }
                    Write-InstallError "未能下载安装包（$($dlZip.Error)）。"
                    return 1
                }
            }

            $dlSha = Invoke-TapDownloadFile -Url $shaUrl -Destination $shaPath
            if (-not $dlSha.Ok) {
                Write-InstallError "未能下载校验文件（$($dlSha.Error)）。"
                return 1
            }
        }

        $shaLine = ([System.IO.File]::ReadAllLines($shaPath) | Select-Object -First 1)
        $expectedHash = if ($shaLine) { ($shaLine.Trim() -split '\s+')[0].ToLowerInvariant() } else { '' }
        if ($expectedHash -cnotmatch '^[0-9a-f]{64}$') {
            Write-InstallError '校验文件格式有误，尚未更改本机。'
            return 1
        }

        $actualHash = Get-TapFileSha256 -FilePath $zipPath
        if ($actualHash -ne $expectedHash) {
            Remove-Item -LiteralPath $zipPath -Force -ErrorAction SilentlyContinue
            Write-InstallError '安装包与校验文件不符，尚未更改本机。'
            return 1
        }

        if (-not (Test-TapZipArchiveStructure -ZipPath $zipPath)) {
            Write-InstallError '安装包结构有误，尚未更改本机。'
            return 1
        }

        $extractDir = Join-Path $workDir 'extract'
        New-Item -ItemType Directory -Path $extractDir -Force | Out-Null
        Expand-TapZipArchive -ZipPath $zipPath -DestinationDir $extractDir

        $bundleRoot = Join-Path $extractDir 'tap-code'
        $metaPath = Join-Path $bundleRoot 'release.json'
        $meta = Get-Content -LiteralPath $metaPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $version = if ($meta -and $meta.PSObject.Properties['version']) { [string]$meta.version } else { '' }
        if ([string]::IsNullOrWhiteSpace($version)) {
            Write-InstallError '安装包缺少版本信息，尚未更改本机。'
            return 1
        }
        $safeFolder = ($version -replace '[^A-Za-z0-9._-]', '-')

        $releasesDir = Join-Path $installDir 'releases'
        $dataDir = Join-Path $installDir 'data'
        $binDir = Join-Path $installDir 'bin'
        $envFile = Join-Path $configDir 'server.env'
        $markerFile = Join-Path $installDir '.tap-code-managed'
        $currentFile = Join-Path $installDir 'current.txt'
        $taskName = "Tap-Code-$InstanceName"

        $alreadyInstalled = (Test-Path -LiteralPath $markerFile -PathType Leaf) -and (Test-Path -LiteralPath $envFile -PathType Leaf)
        $previousRelease = if (Test-Path -LiteralPath $currentFile -PathType Leaf) {
            ([System.IO.File]::ReadAllText($currentFile)).Trim()
        } else {
            ''
        }

        if ($alreadyInstalled -and $previousRelease -eq $safeFolder) {
            Write-Host '执行内核已安装且版本相同；保留现有版本、设置和运行状态。'
            $existingListen = '127.0.0.1:3001'
            foreach ($line in [System.IO.File]::ReadAllLines($envFile)) {
                if ($line -match '^\s*TAP_CODE_LISTEN\s*=\s*(.+)$') {
                    $existingListen = $Matches[1].Trim()
                }
            }
            Write-Host "实例：$InstanceName（当前用户）"
            Write-Host "版本：$version"
            Write-Host "本机工作区：http://$existingListen"
            return 0
        }

        New-Item -ItemType Directory -Path $releasesDir -Force | Out-Null
        New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
        New-Item -ItemType Directory -Path $configDir -Force | Out-Null

        # 将本版本复制到 releases\<version>（原子目录替换，避免半成品）。
        $targetReleaseDir = Join-Path $releasesDir $safeFolder
        $stagingDir = Join-Path $releasesDir (".staging-" + [System.Guid]::NewGuid().ToString('N'))
        Copy-Item -LiteralPath $bundleRoot -Destination $stagingDir -Recurse -Force

        # 若为已有实例升级，先安全停止旧版本再切换目录。
        if ($alreadyInstalled -and $previousRelease) {
            $prevScript = Join-Path (Join-Path $releasesDir $previousRelease) 'tap-code.ps1'
            if (Test-Path -LiteralPath $prevScript -PathType Leaf) {
                $stopCode = Invoke-TapManageScript -ScriptPath $prevScript -Arguments @('--name', $InstanceName, 'stop')
                if ($stopCode -ne 0) {
                    Remove-Item -LiteralPath $stagingDir -Recurse -Force -ErrorAction SilentlyContinue
                    Write-InstallError '无法停止正在运行的旧版本执行内核，升级已中止。'
                    return 1
                }
            }
        }

        if (Test-Path -LiteralPath $targetReleaseDir) {
            try {
                Remove-Item -LiteralPath $targetReleaseDir -Recurse -Force -ErrorAction Stop
            } catch {
                $staleDir = Join-Path $releasesDir (".replaced-" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
                Move-Item -LiteralPath $targetReleaseDir -Destination $staleDir -Force
            }
        }
        Move-Item -LiteralPath $stagingDir -Destination $targetReleaseDir -Force

        Set-TapCurrentRelease -InstallDir $installDir -ReleaseName $safeFolder
        Write-TapManagedMarker `
            -MarkerPath $markerFile `
            -InstanceName $InstanceName `
            -InstallDir $installDir `
            -DataDir $dataDir `
            -ConfigDir $configDir `
            -TaskName $taskName

        # 仅在首次安装时创建 server.env（默认只写 TAP_CODE_LISTEN）；已有部署保留现有配置。
        $effectiveListen = if ($ListenAddr) { $ListenAddr } else { '127.0.0.1:3001' }
        if (-not $alreadyInstalled) {
            $envLines = New-Object System.Collections.Generic.List[string]
            $envLines.Add("TAP_CODE_LISTEN=$effectiveListen")
            if ($cleanOrigins.Count -gt 0) {
                $envLines.Add("TAP_CODE_ORIGINS=$($cleanOrigins -join ',')")
            }
            [System.IO.File]::WriteAllText($envFile, (($envLines -join "`n") + "`n"), $script:TapUtf8NoBom)
        } else {
            foreach ($line in [System.IO.File]::ReadAllLines($envFile)) {
                if ($line -match '^\s*TAP_CODE_LISTEN\s*=\s*(.+)$') {
                    $effectiveListen = $Matches[1].Trim()
                }
            }
        }

        # 更新频道文件仅在首次安装或明确指定 -Preview/-Dev 时写入；开发版一并写入开发环境配置。
        $channelFile = Join-Path $dataDir 'update-channel'
        if (-not $alreadyInstalled -or $UsePreview -or $UseDev) {
            [System.IO.File]::WriteAllText($channelFile, "$channel`n", $script:TapUtf8NoBom)
        }
        if ($channel -eq 'dev') {
            Write-TapDevConfigFile -DataDir $dataDir -RepoName $resolvedRepo -Token $authToken
        }

        $shimPath = Write-TapInstanceShim -BinDir $binDir -InstanceName $InstanceName
        $pathAdded = $false
        if (-not $SkipPath) {
            try {
                $pathAdded = Add-TapBinToUserPath -BinDir $binDir
            } catch {
                Write-Host "提示：未能自动将 $binDir 加入当前用户 PATH，请手动添加。"
            }
        }

        try {
            Register-TapLogonTask `
                -TaskName $taskName `
                -InstanceName $InstanceName `
                -CmdShimPath $shimPath `
                -WorkingDirectory $dataDir
        } catch {
            Write-Host "提示：未能注册登录自动启动任务（$($_.Exception.Message)）；仍可手动运行 $InstanceName start。"
        }

        $manageScript = Join-Path $targetReleaseDir 'tap-code.ps1'
        $serverExe = Join-Path $targetReleaseDir 'tap-code-server.exe'

        if (-not $SkipStart) {
            $startCode = Invoke-TapManageScript -ScriptPath $manageScript -Arguments @('--name', $InstanceName, 'start')
            if ($startCode -ne 0) {
                if ($alreadyInstalled -and $previousRelease) {
                    Set-TapCurrentRelease -InstallDir $installDir -ReleaseName $previousRelease
                    $prevScript = Join-Path (Join-Path $releasesDir $previousRelease) 'tap-code.ps1'
                    if (Test-Path -LiteralPath $prevScript -PathType Leaf) {
                        Invoke-TapManageScript -ScriptPath $prevScript -Arguments @('--name', $InstanceName, 'start') | Out-Null
                    }
                    Write-InstallError "新版本启动失败，已回退至上一版本（$previousRelease）。"
                } else {
                    Write-InstallError '执行内核启动失败，请检查日志。'
                }
                return 1
            }
        }

        # 由用戶端安裝時（-NoCredential）不建首次憑據：用戶端在隱藏的主控台裡執行，印出來沒有人看得到；用戶端另外建自己的登入憑據。
        if (-not $alreadyInstalled -and -not $SkipCredential) {
            Invoke-TapBootstrapCredential -ExePath $serverExe -DataDir $dataDir -InstanceName $InstanceName
        }

        Remove-TapOldReleases -ReleasesDir $releasesDir -KeepReleaseName $safeFolder -KeepCount 5

        Write-Host ''
        Write-Host "实例：$InstanceName（当前用户）"
        Write-Host "版本：$version"
        if ($SkipStart) {
            Write-Host '状态：已安装，未启动'
            Write-Host "请执行：$InstanceName start"
        } else {
            Write-Host '状态：运行中'
        }
        Write-Host "部署命令：$shimPath"
        Write-Host "本机工作区：http://$effectiveListen"
        Write-Host '远程连接请使用 SSH 隧道、Tailscale 或 HTTPS 反向代理。请勿通过不受信任的网络发送访问凭据。'
        if ($pathAdded) {
            Write-Host "已将 $binDir 加入当前用户 PATH；如当前终端未识别命令，请重新打开终端。"
        } elseif ($SkipPath) {
            Write-Host "未修改用户 PATH；可直接运行：$shimPath"
        }
        return 0
    } finally {
        if (Test-Path -LiteralPath $workDir) {
            Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

if (-not $env:TAP_CODE_PS_IMPORT_ONLY) {
    $code = Invoke-TapInstall `
        -InstanceName $Name `
        -UsePreview ([bool]$Preview) `
        -UseDev ([bool]$Dev) `
        -RequestedVersion $Version `
        -ListenAddr $Listen `
        -Origins $Origin `
        -SkipStart ([bool]$NoStart) `
        -SkipPath ([bool]$NoPath) `
        -SkipCredential ([bool]$NoCredential) `
        -ShowHelp ([bool]$Help)
    if ($code -ne 0) {
        $global:LASTEXITCODE = $code
        exit $code
    }
}
