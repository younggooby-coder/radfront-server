# Keeps the Radfront server and its Cloudflare tunnel running on the server PC, and updates the server by itself.
# Started at boot by the scheduled task "Radfront server" (see setup.ps1), as the low-rights LOCAL SERVICE account.
#
# Updates: the public GitHub repository younggooby-coder/radfront-server (the game's own is private) holds latest.txt (version, file, sha256) and the server as a zip. When the
# version changes, the new one is downloaded and checked, new matches are held back until the running ones finish, and
# the server is swapped. If the new one doesn't answer, the old one goes back on.
param(
    [string]$Root = $PSScriptRoot,
    [string]$Source = 'https://raw.githubusercontent.com/younggooby-coder/radfront-server/main',
    [int]$Port = 8650,
    [int]$CheckEvery = 300,      # seconds between looks for an update
    [int]$DrainLimit = 5400,     # longest wait for running matches before updating anyway
    [int]$StopAfter = 0          # tests only
)
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$logs = Join-Path $Root 'logs'
New-Item -ItemType Directory -Force $logs, (Join-Path $Root 'app') | Out-Null

function Log($text) {
    $line = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + '  ' + $text
    Write-Host $line
    try { Add-Content (Join-Path $logs ('supervisor-' + (Get-Date -Format 'yyyy-MM') + '.log')) $line } catch { }
}

function Health {
    try {
        $r = [Net.HttpWebRequest]::Create("http://127.0.0.1:$Port/health")
        $r.Timeout = 4000; $r.Proxy = $null
        $a = $r.GetResponse()
        try { return (New-Object IO.StreamReader($a.GetResponseStream())).ReadToEnd() | ConvertFrom-Json } finally { $a.Close() }
    } catch { return $null }
}

function Launch($exe, $arguments, $folder) {
    $i = New-Object Diagnostics.ProcessStartInfo($exe, $arguments)
    $i.WorkingDirectory = $folder
    $i.UseShellExecute = $false
    $i.CreateNoWindow = $true
    return [Diagnostics.Process]::Start($i)
}

function StartServer($version) {
    $folder = Join-Path $Root "app\$version"
    Remove-Item (Join-Path $folder 'drain') -Force -ErrorAction SilentlyContinue
    Log "starting server $version"
    return Launch (Join-Path $Root 'dotnet\dotnet.exe') ('"' + (Join-Path $folder 'RadfrontServer.dll') + "`" --listen http://127.0.0.1:$Port --log `"$logs`"") $folder
}

function Stop($process) {
    if ($process -and -not $process.HasExited) { try { $process.Kill(); $process.WaitForExit(5000) | Out-Null } catch { } }
}

function Current { $f = Join-Path $Root 'current.txt'; if (Test-Path $f) { (Get-Content $f -TotalCount 1).Trim() } else { '' } }

# What GitHub says is the latest version, or $null.
function Latest {
    $w = New-Object Net.WebClient
    $text = $w.DownloadString("$Source/latest.txt?t=" + [DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
    $v = @{}
    foreach ($l in $text -split "`n") { if ($l -match '^\s*(\w+)\s*=\s*(\S+)\s*$') { $v[$matches[1]] = $matches[2] } }
    if ($v.version -notmatch '^[\w.\-]+$' -or $v.file -notmatch '^[\w.\-]+\.zip$' -or $v.sha256 -notmatch '^[0-9A-Fa-f]{64}$') { throw 'latest.txt is not readable' }
    return $v
}

function Download($v) {
    $folder = Join-Path $Root "app\$($v.version)"
    if (Test-Path (Join-Path $folder 'RadfrontServer.dll')) { return }
    $zip = Join-Path $Root 'app\download.zip'
    (New-Object Net.WebClient).DownloadFile("$Source/$($v.file)", $zip)
    if ((Get-FileHash $zip -Algorithm SHA256).Hash -ne $v.sha256) { Remove-Item $zip -Force; throw 'the download is damaged (checksum differs)' }
    $temp = Join-Path $Root 'app\unpacking'
    Remove-Item $temp -Recurse -Force -ErrorAction SilentlyContinue
    Expand-Archive $zip $temp -Force
    Remove-Item $folder -Recurse -Force -ErrorAction SilentlyContinue
    Move-Item $temp $folder
    Remove-Item $zip -Force
    Log "downloaded $($v.version)"
}

function WaitHealthy($process, $seconds) {
    for ($i = 0; $i -lt $seconds * 2; $i++) {
        if ($process.HasExited) { return $false }
        $h = Health
        if ($h -and $h.ok) { return $true }
        Start-Sleep -Milliseconds 500
    }
    return $false
}

# Anything of ours left running by an earlier supervisor.
$mine = @((Join-Path $Root 'dotnet\dotnet.exe'), (Join-Path $Root 'tunnel\cloudflared.exe'))
Get-Process dotnet, cloudflared -ErrorAction SilentlyContinue | Where-Object { $mine -contains $_.Path } | ForEach-Object { Log "stopping leftover $($_.Name)"; Stop $_ }

Log 'supervisor started'
$server = $null; $tunnel = $null; $pending = $null; $bad = @{}; $unwell = 0
$nextCheck = Get-Date; $nextStart = Get-Date; $nextTunnel = Get-Date; $drainSince = $null; $began = Get-Date

while ($true) {
    try {
        if ($StopAfter -gt 0 -and ((Get-Date) - $began).TotalSeconds -gt $StopAfter) { Stop $server; Stop $tunnel; Log 'test over'; break }
        $current = Current

        # An update?
        if (-not $pending -and (Get-Date) -ge $nextCheck) {
            $nextCheck = (Get-Date).AddSeconds($CheckEvery)
            $v = Latest
            if ($v.version -ne $current -and -not $bad[$v.version]) {
                Download $v
                $pending = $v.version
                $drainSince = Get-Date
                if ($server -and -not $server.HasExited) { New-Item -ItemType File -Force (Join-Path $Root "app\$current\drain") | Out-Null; Log "update to $pending ready: no new matches until the running ones finish" }
            }
        }
        if ($pending) {
            if ($current -and $server -and -not $server.HasExited -and -not (Test-Path (Join-Path $Root "app\$current\drain"))) { New-Item -ItemType File -Force (Join-Path $Root "app\$current\drain") | Out-Null }
            $h = Health
            $waited = ((Get-Date) - $drainSince).TotalSeconds
            $idle = -not $h -or ($h.draining -and $h.matches -eq 0)
            if ($idle -or $waited -gt $DrainLimit) {
                Stop $server
                $server = StartServer $pending
                if (WaitHealthy $server 40) {
                    Set-Content (Join-Path $Root 'current.txt') $pending
                    Log "now running $pending"
                    Get-ChildItem (Join-Path $Root 'app') -Directory | Where-Object { $_.Name -ne $pending -and $_.Name -ne $current } | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
                    # A newer supervisor came with it: hand over (the scheduled task starts it again within a minute).
                    $new = Join-Path $Root "app\$pending\supervisor.ps1"; $old = Join-Path $Root 'supervisor.ps1'
                    if ((Test-Path $new) -and (Get-FileHash $new).Hash -ne (Get-FileHash $old).Hash) { Copy-Item $new $old -Force; Log 'supervisor updated, restarting'; Stop $server; Stop $tunnel; break }
                } else {
                    Log "UPDATE FAILED: $pending did not answer; going back to $current"
                    $bad[$pending] = $true
                    Stop $server
                    $server = $null
                }
                $pending = $null
                $current = Current
                $unwell = 0
            }
        }

        # The server.
        if ($current -and -not $pending -or ($pending -and $current -and $server -and $server.HasExited)) {
            if (-not $server -or $server.HasExited) {
                if ((Get-Date) -ge $nextStart) {
                    if ($server) { Log "the server stopped by itself (code $($server.ExitCode))" }
                    $nextStart = (Get-Date).AddSeconds(10)
                    $server = StartServer $current
                    $unwell = -4
                }
            } elseif (Health) { $unwell = 0 }
            elseif (++$unwell -ge 6) { Log 'the server stopped answering: restarting it'; Stop $server; $unwell = 0 }
        }

        # The tunnel.
        $config = Join-Path $Root 'tunnel\config.yml'
        if ((Test-Path $config) -and (-not $tunnel -or $tunnel.HasExited) -and (Get-Date) -ge $nextTunnel) {
            $nextTunnel = (Get-Date).AddSeconds(15)
            Log 'starting tunnel'
            $tunnel = Launch (Join-Path $Root 'tunnel\cloudflared.exe') ("tunnel --no-autoupdate --config `"$config`" --logfile `"" + (Join-Path $logs 'tunnel.log') + '" run') (Join-Path $Root 'tunnel')
        }
    } catch {
        Log "problem: $($_.Exception.Message)"
    }
    Start-Sleep -Seconds 5
}
