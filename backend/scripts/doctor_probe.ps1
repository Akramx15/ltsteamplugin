#requires -Version 5.1
# Diagnostics probe for Akram's System Doctor.
# Adapted from DeMoN288/LuaToolsDoctor (MIT License): https://github.com/DeMoN288/LuaToolsDoctor
param(
    [string]$SteamDir = ""
)

$ErrorActionPreference = "SilentlyContinue"
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072

function Strip-ProxyCredentials([string]$Raw) {
    if ([string]::IsNullOrWhiteSpace($Raw)) { return "" }
    $s = $Raw.Trim()
    $s = [regex]::Replace($s, '(://)[^/@\s]+@', '$1')
    $s = [regex]::Replace($s, '^[^/@\s:]+:[^/@\s]+@', '')
    return $s
}

# 1. System proxy settings
$proxyEnabled = $false
$proxyServer = ""
$autoConfigUrl = ""
try {
    $reg = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings" -EA SilentlyContinue
    if ($reg) {
        if ($reg.ProxyEnable -and [int]$reg.ProxyEnable -eq 1 -and $reg.ProxyServer) {
            $proxyEnabled = $true
            $srv = [string]$reg.ProxyServer
            if ($srv.Contains("=")) {
                $pick = ""
                foreach ($part in ($srv -split ";")) {
                    $p = $part.Trim()
                    if ($p -match '^http=(.+)$') { $pick = $Matches[1]; break }
                    if ($pick -eq "" -and $p -match '^[^=]+=(.+)$') { $pick = $Matches[1] }
                }
                if ($pick -ne "") { $srv = $pick }
            }
            $proxyServer = Strip-ProxyCredentials $srv
        }
        if ($reg.AutoConfigURL) {
            $autoConfigUrl = Strip-ProxyCredentials ([string]$reg.AutoConfigURL)
        }
    }
} catch { }

# 2. VPN / DPI-bypass processes
$exactNames = @(
    "winws", "winws2", "zapret", "goodbyedpi", "sing-box", "xray", "v2ray",
    "clash", "clash-verge", "mihomo", "wireguard", "openvpn", "amnezia",
    "amneziavpn", "warp-svc", "cloudflare-warp", "tailscaled", "tailscale",
    "throne", "tor"
)
$subMatches = @("goodbyedpi", "zapret", "wireguard", "amnezia", "sing-box", "tailscale", "openvpn")
$vpnSet = New-Object System.Collections.Generic.HashSet[string]([StringComparer]::OrdinalIgnoreCase)
try {
    foreach ($proc in @(Get-Process -EA SilentlyContinue)) {
        $n = [string]$proc.ProcessName
        if (-not $n) { continue }
        $nl = $n.ToLowerInvariant()
        if ($exactNames -contains $nl) {
            [void]$vpnSet.Add($n)
            continue
        }
        foreach ($sub in $subMatches) {
            if ($nl.Contains($sub)) {
                [void]$vpnSet.Add($n)
                break
            }
        }
    }
} catch { }
$vpnList = @($vpnSet | Sort-Object)

# 3. Steam drive free space
$driveName = ""
$freeGb = -1.0
$lowDisk = $false
try {
    $probePath = if ($SteamDir -and (Test-Path -LiteralPath $SteamDir)) { $SteamDir } else { $env:SystemDrive + "\" }
    $root = [IO.Path]::GetPathRoot([IO.Path]::GetFullPath($probePath))
    if ($root) {
        $di = New-Object IO.DriveInfo($root)
        if ($di.IsReady) {
            $driveName = $di.Name
            $freeGb = [Math]::Round(($di.AvailableFreeSpace / 1073741824.0), 1)
            $lowDisk = ($freeGb -lt 2.0)
        }
    }
} catch { }

# 4. Parallel 6-host reachability + HTTP Date clock skew
$targets = @(
    @{ name = "raw.githubusercontent.com"; url = "https://raw.githubusercontent.com/Akramx15/ltsteamplugin/main/plugin.json" },
    @{ name = "codeload.github.com";       url = "https://codeload.github.com/" },
    @{ name = "api.steamcmd.net";          url = "https://api.steamcmd.net/" },
    @{ name = "lua.tools";                 url = "https://lua.tools/" },
    @{ name = "hubcapmanifest.com";        url = "https://hubcapmanifest.com/" },
    @{ name = "gh-proxy.org";              url = "https://gh-proxy.org/" }
)

$probeScript = {
    param([string]$HostName, [string]$Url)
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $ok = $false
    $status = 0
    $errKind = ""
    $dateHdr = ""
    $resp = $null
    try {
        $req = [Net.HttpWebRequest]::Create($Url)
        $req.Method = "HEAD"
        $req.Timeout = 3000
        $req.ReadWriteTimeout = 3000
        $req.AllowAutoRedirect = $true
        $req.UserAgent = "AkramDoctor/9.3.0"
        $resp = $req.GetResponse()
        $status = [int]$resp.StatusCode
        if ($status -ge 200 -and $status -lt 500) { $ok = $true }
        $dateHdr = [string]$resp.Headers["Date"]
    } catch [Net.WebException] {
        $we = $_.Exception
        if ($we.Response) {
            try {
                $status = [int]$we.Response.StatusCode
                $dateHdr = [string]$we.Response.Headers["Date"]
                if ($status -ge 200 -and $status -lt 500) { $ok = $true }
                else { $errKind = "http_" + $status }
                $we.Response.Close()
            } catch {
                $errKind = "connect"
            }
        } else {
            switch ($we.Status) {
                ([Net.WebExceptionStatus]::NameResolutionFailure) { $errKind = "dns" }
                ([Net.WebExceptionStatus]::TrustFailure)          { $errKind = "tls" }
                ([Net.WebExceptionStatus]::SecureChannelFailure)  { $errKind = "tls" }
                ([Net.WebExceptionStatus]::Timeout)               { $errKind = "timeout" }
                default                                           { $errKind = "connect" }
            }
        }
    } catch {
        $errKind = "connect"
    } finally {
        if ($resp) { try { $resp.Close() } catch { } }
        $sw.Stop()
    }
    return [pscustomobject]@{
        host = $HostName
        ok = $ok
        status = $status
        error = $errKind
        ms = [int]$sw.ElapsedMilliseconds
        dateHeader = $dateHdr
    }
}

$pool = $null
$jobs = @()
$hostResults = @()
$unreachable = @()
$clockSkewMinutes = $null
$clockSkewWarn = $false
$clockHost = ""

try {
    $pool = [RunspaceFactory]::CreateRunspacePool(1, 6)
    $pool.Open()
    foreach ($t in $targets) {
        $ps = [PowerShell]::Create()
        $ps.RunspacePool = $pool
        [void]$ps.AddScript($probeScript).AddArgument($t.name).AddArgument($t.url)
        $handle = $ps.BeginInvoke()
        $jobs += [pscustomobject]@{ ps = $ps; handle = $handle; name = $t.name }
    }
    foreach ($j in $jobs) {
        try {
            $res = $j.ps.EndInvoke($j.handle) | Select-Object -First 1
            if ($res) {
                if ($clockSkewMinutes -eq $null -and $res.dateHeader) {
                    $srv = [DateTimeOffset]::MinValue
                    if ([DateTimeOffset]::TryParse([string]$res.dateHeader, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::AssumeUniversal, [ref]$srv)) {
                        $skew = [Math]::Round(([DateTimeOffset]::UtcNow - $srv.ToUniversalTime()).TotalMinutes, 1)
                        $clockSkewMinutes = $skew
                        $clockHost = [string]$res.host
                        $clockSkewWarn = ([Math]::Abs($skew) -ge 5.0)
                    }
                }
                $hostResults += [ordered]@{
                    host = [string]$res.host
                    ok = [bool]$res.ok
                    status = [int]$res.status
                    error = [string]$res.error
                    ms = [int]$res.ms
                }
                if (-not $res.ok) {
                    $unreachable += [string]$res.host
                }
            }
        } catch {
            $hostResults += [ordered]@{ host = $j.name; ok = $false; status = 0; error = "connect"; ms = 0 }
            $unreachable += [string]$j.name
        } finally {
            try { $j.ps.Dispose() } catch { }
        }
    }
} finally {
    if ($pool) { try { $pool.Close(); $pool.Dispose() } catch { } }
}

$out = [ordered]@{
    success = $true
    proxy = [ordered]@{
        enabled = [bool]$proxyEnabled
        server = [string]$proxyServer
        autoConfigUrl = [string]$autoConfigUrl
    }
    vpnProcesses = [string[]]$vpnList
    disk = [ordered]@{
        drive = [string]$driveName
        freeGb = [double]$freeGb
        lowDisk = [bool]$lowDisk
    }
    hosts = @($hostResults)
    unreachableHosts = [string[]]$unreachable
    clock = [ordered]@{
        skewMinutes = $clockSkewMinutes
        warn = [bool]$clockSkewWarn
        sourceHost = [string]$clockHost
    }
}

Write-Output ($out | ConvertTo-Json -Compress -Depth 5)
exit 0
