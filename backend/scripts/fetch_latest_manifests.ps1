#requires -Version 5.1
# Live Latest-Manifest Sync Engine for Akram's (SteamCMD + MRC + Valve SteamPipe CDN).
# Fetches the newest public depot manifests for an added game and pins setManifestid(...) atomically.
param(
    [Parameter(Mandatory = $true)][string]$AppId,
    [Parameter(Mandatory = $true)][string]$SteamDir,
    [Parameter(Mandatory = $true)][string]$StateFile
)

$ErrorActionPreference = "Stop"
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$CurlExe = Join-Path $env:SystemRoot "System32\curl.exe"
$TotalSw = [Diagnostics.Stopwatch]::StartNew()
$DeadlineMs = 90000
$Last2077Ms = -10000L

function Write-StateJson([hashtable]$Obj) {
    try {
        $parent = Split-Path -Path $StateFile -Parent
        if ($parent -and -not (Test-Path -LiteralPath $parent)) {
            [IO.Directory]::CreateDirectory($parent) | Out-Null
        }
        $json = $Obj | ConvertTo-Json -Compress -Depth 4
        $tmp = $StateFile + ".tmp"
        [IO.File]::WriteAllText($tmp, $json, $Utf8NoBom)
        Move-Item -LiteralPath $tmp -Destination $StateFile -Force
    } catch { }
}

function Test-ValidManifestFile([string]$Path) {
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $false }
        $fi = New-Object IO.FileInfo($Path)
        if ($fi.Length -lt 32) { return $false }
        $fs = [IO.File]::OpenRead($Path)
        try {
            $buf = New-Object byte[] 4
            if ($fs.Read($buf, 0, 4) -ne 4) { return $false }
            return ($buf[0] -eq 0xD0 -and $buf[1] -eq 0x17 -and $buf[2] -eq 0xF6 -and $buf[3] -eq 0x71)
        } finally {
            $fs.Dispose()
        }
    } catch {
        return $false
    }
}

function Test-ValidManifestBytes([byte[]]$Bytes) {
    if (-not $Bytes -or $Bytes.Length -lt 32) { return $false }
    return ($Bytes[0] -eq 0xD0 -and $Bytes[1] -eq 0x17 -and $Bytes[2] -eq 0xF6 -and $Bytes[3] -eq 0x71)
}

function Update-LuaLines([System.Collections.Generic.List[string]]$Lines, [string]$DepotId, [string]$ManifestId, [string]$SizeStr) {
    $newLine = 'setManifestid(' + $DepotId + ', "' + $ManifestId + '"' + $(if ($SizeStr -and $SizeStr -match '^\d+$') { ", $SizeStr" } else { "" }) + ')'
    $replaced = $false
    $addIdx = -1
    for ($i = 0; $i -lt $Lines.Count; $i++) {
        $line = $Lines[$i]
        if ($line -match ('^(\s*)--\s*setManifestid\s*\(\s*' + [regex]::Escape($DepotId) + '\s*,')) {
            $Lines[$i] = $Matches[1] + $newLine
            $replaced = $true
            break
        }
        if ($line -match ('^(\s*)setManifestid\s*\(\s*' + [regex]::Escape($DepotId) + '\s*,')) {
            $Lines[$i] = $Matches[1] + $newLine
            $replaced = $true
            break
        }
        if ($addIdx -lt 0 -and $line -match ('^\s*addappid\s*\(\s*' + [regex]::Escape($DepotId) + '\s*,')) {
            $addIdx = $i
        }
    }
    if (-not $replaced) {
        if ($addIdx -ge 0) {
            $Lines.Insert($addIdx + 1, $newLine)
        } else {
            $Lines.Add($newLine)
        }
    }
}

function Invoke-MrcFetch([string]$ProviderName, [string]$Url, [string]$UserAgent, [int]$TimeoutSec) {
    try {
        if ($ProviderName -eq "20770407") {
            $elapsed = $TotalSw.ElapsedMilliseconds - $script:Last2077Ms
            if ($elapsed -lt 650) {
                Start-Sleep -Milliseconds ([int](650 - $elapsed))
            }
            $script:Last2077Ms = $TotalSw.ElapsedMilliseconds
        }
        $raw = & $CurlExe -fsSL --connect-timeout $TimeoutSec --max-time ($TimeoutSec + 2) -A $UserAgent $Url 2>$null
        if ($LASTEXITCODE -ne 0 -or -not $raw) { return $null }
        $txt = ($raw -join "`n").Trim()
        if ($txt -match '^\d+$') { return $txt }
        return $null
    } catch {
        return $null
    }
}

function Download-ManifestFromCdn([string]$DepotId, [string]$Gid, [string]$Mrc, [string]$DestPath) {
    $cdns = @(
        "fastly.cdn.steampipe.steamcontent.com",
        "steampipe.akamaized.net",
        "cache1-fra1.steamcontent.com",
        "akamai.cdn.steampipe.steamcontent.com"
    )
    $binTmp = $DestPath + ".dl." + [guid]::NewGuid().ToString("N").Substring(0, 8)
    $outTmp = $DestPath + ".tmp"
    $sawAuthReject = $false
    try {
        foreach ($cdn in $cdns) {
            if ($TotalSw.ElapsedMilliseconds -ge $DeadlineMs) { break }
            Remove-Item -LiteralPath $binTmp -Force -EA SilentlyContinue
            $url = "https://$cdn/depot/$DepotId/manifest/$Gid/5/$Mrc"
            $httpStr = (& $CurlExe -sS -L --connect-timeout 5 --max-time 15 -A "Valve/Steam HTTP Client 1.0" -w "%{http_code}" -o $binTmp $url 2>$null | Select-Object -Last 1)
            $code = 0
            [void][int]::TryParse(([string]$httpStr).Trim(), [ref]$code)
            if ($code -eq 401 -or $code -eq 403) {
                $sawAuthReject = $true
                break
            }
            if ($code -ne 200 -or -not (Test-Path -LiteralPath $binTmp -PathType Leaf)) {
                continue
            }
            $bytes = [IO.File]::ReadAllBytes($binTmp)
            if ($bytes.Length -lt 32) { continue }

            $rawManifest = $null
            if ($bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B) {
                Add-Type -AssemblyName System.IO.Compression.FileSystem
                $arc = $null
                try {
                    $arc = [System.IO.Compression.ZipFile]::OpenRead($binTmp)
                    if ($arc.Entries.Count -gt 0) {
                        $entry = $arc.Entries[0]
                        $ms = New-Object IO.MemoryStream
                        $s = $entry.Open()
                        try { $s.CopyTo($ms) } finally { $s.Dispose() }
                        $rawManifest = $ms.ToArray()
                        $ms.Dispose()
                    }
                } catch {
                    $rawManifest = $null
                } finally {
                    if ($arc) { $arc.Dispose() }
                }
            } else {
                $rawManifest = $bytes
            }

            if (Test-ValidManifestBytes $rawManifest) {
                [IO.File]::WriteAllBytes($outTmp, $rawManifest)
                Move-Item -LiteralPath $outTmp -Destination $DestPath -Force
                return @{ ok = $true; authReject = $false }
            }
        }
        return @{ ok = $false; authReject = $sawAuthReject }
    } finally {
        Remove-Item -LiteralPath $binTmp -Force -EA SilentlyContinue
        Remove-Item -LiteralPath $outTmp -Force -EA SilentlyContinue
    }
}

try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor 3072
    if ($AppId -notmatch '^\d+$') {
        Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="invalid_appid"; totalDepots=0; upgraded=0; alreadyLatest=0; fallbackKept=0 }
        exit 0
    }

    $steamNorm = $SteamDir.Replace('/', '\').TrimEnd('\')
    $luaPath = Join-Path $steamNorm ("config\stplug-in\" + $AppId + ".lua")
    $depotCache = Join-Path $steamNorm "depotcache"
    if (-not (Test-Path -LiteralPath $luaPath -PathType Leaf)) {
        Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="missing_lua"; totalDepots=0; upgraded=0; alreadyLatest=0; fallbackKept=0 }
        exit 0
    }
    if (-not (Test-Path -LiteralPath $depotCache -PathType Container)) {
        [IO.Directory]::CreateDirectory($depotCache) | Out-Null
    }

    $origText = [IO.File]::ReadAllText($luaPath, [Text.Encoding]::UTF8)
    if ($origText.Length -gt 0 -and $origText[0] -eq [char]0xFEFF) { $origText = $origText.Substring(1) }
    $normText = $origText -replace "`r`n", "`n" -replace "`r", "`n"
    $luaLines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($ln in ($normText -split "`n")) { [void]$luaLines.Add($ln) }
    if ($luaLines.Count -gt 0 -and $luaLines[$luaLines.Count - 1] -eq "") {
        $luaLines.RemoveAt($luaLines.Count - 1)
    }

    $candidates = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($ln in $luaLines) {
        if ($ln -match '^\s*addappid\s*\(\s*(\d+)\s*,\s*\d+\s*,\s*["''][0-9a-fA-F]+["'']') {
            [void]$candidates.Add($Matches[1])
        } elseif ($ln -match '^\s*(?:--\s*)?setManifestid\s*\(\s*(\d+)\s*,') {
            [void]$candidates.Add($Matches[1])
        }
    }
    if ($candidates.Count -eq 0) {
        Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="no_depots"; totalDepots=0; upgraded=0; alreadyLatest=0; fallbackKept=0 }
        exit 0
    }

    Write-StateJson @{ status="updating_manifests"; buildId=""; done=0; total=0; currentDepot="" }

    $infoUrl = "https://api.steamcmd.net/v1/info/$AppId"
    $infoJson = $null
    try {
        $rawInfo = & $CurlExe -fsSL --connect-timeout 6 --max-time 12 -A "Akram/9.4.2" $infoUrl 2>$null
        if ($LASTEXITCODE -eq 0 -and $rawInfo) {
            $infoJson = ($rawInfo -join "`n") | ConvertFrom-Json
        }
    } catch { $infoJson = $null }
    if (-not $infoJson) {
        try {
            $infoJson = Invoke-RestMethod -Uri $infoUrl -TimeoutSec 12 -Headers @{ "User-Agent" = "Akram/9.4.2" }
        } catch { $infoJson = $null }
    }
    if (-not $infoJson -or -not $infoJson.data -or -not $infoJson.data.$AppId -or -not $infoJson.data.$AppId.depots) {
        Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="steamcmd_unavailable"; totalDepots=0; upgraded=0; alreadyLatest=0; fallbackKept=0 }
        exit 0
    }

    $appObj = $infoJson.data.$AppId
    $depotsObj = $appObj.depots
    $buildId = ""
    $timeUpdated = 0
    if ($depotsObj.branches -and $depotsObj.branches.public) {
        if ($depotsObj.branches.public.buildid) { $buildId = [string]$depotsObj.branches.public.buildid }
        if ($depotsObj.branches.public.timeupdated) {
            [void][long]::TryParse([string]$depotsObj.branches.public.timeupdated, [ref]$timeUpdated)
        }
    }

    $targets = New-Object 'System.Collections.Generic.List[object]'
    foreach ($depId in $candidates) {
        $depNum = 0L
        if (-not [long]::TryParse($depId, [ref]$depNum)) { continue }
        if ($depNum -ge 228980 -and $depNum -le 228990) { continue }
        $prop = $depotsObj.PSObject.Properties[$depId]
        if (-not $prop -or -not $prop.Value) { continue }
        $dVal = $prop.Value
        if ($dVal.config -and $dVal.config.oslist) {
            $osList = ([string]$dVal.config.oslist).Trim().ToLowerInvariant()
            if ($osList -ne "" -and -not $osList.Contains("windows")) { continue }
        }
        if (-not $dVal.manifests -or -not $dVal.manifests.public) { continue }
        $pubMan = $dVal.manifests.public
        $gid = ""
        $szStr = ""
        $szNum = 0L
        if ($pubMan -is [string]) {
            $gid = $pubMan.Trim()
        } else {
            if ($pubMan.gid) { $gid = ([string]$pubMan.gid).Trim() }
            if ($pubMan.size) {
                $szStr = ([string]$pubMan.size).Trim()
                [void][long]::TryParse($szStr, [ref]$szNum)
            }
        }
        if ($gid -notmatch '^\d+$') { continue }
        [void]$targets.Add([pscustomobject]@{ depot=$depId; gid=$gid; sizeStr=$szStr; sizeNum=$szNum })
    }

    $orderedTargets = @($targets | Sort-Object -Property @{ Expression = { $_.sizeNum }; Descending = $true }, @{ Expression = { [long]$_.depot }; Ascending = $true } | Select-Object -First 24)
    $total = $orderedTargets.Count
    if ($total -eq 0) {
        Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="no_public_manifests"; buildId=$buildId; timeUpdated=$timeUpdated; totalDepots=0; upgraded=0; alreadyLatest=0; fallbackKept=0 }
        exit 0
    }

    $upgraded = 0
    $alreadyLatest = 0
    $fallbackKept = 0
    $done = 0
    $luaDirty = $false

    foreach ($item in $orderedTargets) {
        if (-not (Test-Path -LiteralPath $luaPath -PathType Leaf)) {
            Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="deleted_during_sync"; totalDepots=$total; upgraded=$upgraded; alreadyLatest=$alreadyLatest; fallbackKept=$fallbackKept }
            exit 0
        }
        if ($TotalSw.ElapsedMilliseconds -ge $DeadlineMs) {
            $fallbackKept += ($total - $done)
            break
        }
        Write-StateJson @{ status="updating_manifests"; buildId=$buildId; done=$done; total=$total; currentDepot=$item.depot }
        $destFile = Join-Path $depotCache ($item.depot + "_" + $item.gid + ".manifest")

        if (Test-ValidManifestFile $destFile) {
            $alreadyLatest++
            Update-LuaLines $luaLines $item.depot $item.gid $item.sizeStr
            $luaDirty = $true
        } else {
            $providers = @(
                @{ name="20770407";      url="https://20770407.xyz/manifest/$($item.depot)/$($item.gid)";                    ua="Akram/9.4.2";     timeout=6 },
                @{ name="opensteamtool"; url="https://manifest.opensteamtool.com/$AppId/$($item.depot)/$($item.gid)";       ua="Akram/9.4.2";     timeout=5 },
                @{ name="manifestdex";   url="https://manifest.manifestdex.com/$($item.depot)";                               ua="ManifestDeX/1.0"; timeout=5 },
                @{ name="wudrm";         url="http://gmrc.wudrm.com/manifest/$($item.depot)";                                 ua="Akram/9.4.2";     timeout=5 }
            )
            $fetched = $false
            foreach ($p in $providers) {
                if ($TotalSw.ElapsedMilliseconds -ge $DeadlineMs) { break }
                $mrc = Invoke-MrcFetch $p.name $p.url $p.ua $p.timeout
                if (-not $mrc) { continue }
                $dlRes = Download-ManifestFromCdn $item.depot $item.gid $mrc $destFile
                if ($dlRes.ok) {
                    $fetched = $true
                    break
                }
                if (-not $dlRes.authReject) {
                    break
                }
            }
            if ($fetched) {
                $upgraded++
                Update-LuaLines $luaLines $item.depot $item.gid $item.sizeStr
                $luaDirty = $true
            } else {
                $fallbackKept++
            }
        }
        $done++
    }

    if ($luaDirty) {
        if (-not (Test-Path -LiteralPath $luaPath -PathType Leaf)) {
            Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="deleted_during_sync"; totalDepots=$total; upgraded=$upgraded; alreadyLatest=$alreadyLatest; fallbackKept=$fallbackKept }
            exit 0
        }
        $newText = ($luaLines -join "`n") + "`n"
        if ($newText -ne ($normText.TrimEnd("`n") + "`n") -and $newText -ne $origText) {
            $luaTmp = $luaPath + ".tmp"
            [IO.File]::WriteAllText($luaTmp, $newText, $Utf8NoBom)
            if (-not (Test-Path -LiteralPath $luaPath -PathType Leaf)) {
                Remove-Item -LiteralPath $luaTmp -Force -EA SilentlyContinue
                Write-StateJson @{ status="done"; success=$true; skipped=$true; reason="deleted_during_sync"; totalDepots=$total; upgraded=$upgraded; alreadyLatest=$alreadyLatest; fallbackKept=$fallbackKept }
                exit 0
            }
            Move-Item -LiteralPath $luaTmp -Destination $luaPath -Force
        }
    }

    Write-StateJson @{
        status = "done"
        success = $true
        skipped = $false
        buildId = $buildId
        timeUpdated = $timeUpdated
        totalDepots = $total
        upgraded = $upgraded
        alreadyLatest = $alreadyLatest
        fallbackKept = $fallbackKept
    }
    exit 0
} catch {
    Write-StateJson @{
        status = "done"
        success = $true
        skipped = $true
        reason = "error"
        totalDepots = 0
        upgraded = 0
        alreadyLatest = 0
        fallbackKept = 0
    }
    exit 0
}
