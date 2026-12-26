# Sets up this Windows PC as the Radfront RTS server. Paste into PowerShell on that PC:
#   irm https://raw.githubusercontent.com/younggooby-coder/radfront-server/main/setup.ps1 | iex
# It asks for administrator rights, and once opens Cloudflare in the browser for you to approve the domain.
# Safe to run again: it repairs what's missing and keeps the tunnel it already has.
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$Source = 'https://raw.githubusercontent.com/younggooby-coder/radfront-server/main'
$Address = 'online.radfrontrts.com'
$Root = 'C:\RadfrontServer'
$Task = 'Radfront server'

$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $admin) {
    Write-Host 'Asking for administrator rights: click Yes, then follow the new window.'
    Start-Process powershell -Verb RunAs -ArgumentList '-NoExit', '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', "irm $Source/setup.ps1 | iex"
    return
}

function Step($t) { Write-Host ''; Write-Host "== $t" -ForegroundColor Cyan }
function Get-File($url, $to) { (New-Object Net.WebClient).DownloadFile($url, $to) }

try {
    if (-not [Environment]::Is64BitOperatingSystem) { throw 'This needs 64-bit Windows.' }
    New-Item -ItemType Directory -Force $Root, "$Root\app", "$Root\logs", "$Root\tunnel" | Out-Null
    Start-Transcript "$Root\logs\setup.log" -Append | Out-Null

    Step '1 of 5  Folder and permissions'
    if (Get-ScheduledTask $Task -ErrorAction SilentlyContinue) {
        Stop-ScheduledTask $Task
        Get-Process dotnet, cloudflared -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$Root\*" } | Stop-Process -Force
    }
    # Administrators and Windows: everything. The server's own low-rights account: this folder. Other users: may read, but not the tunnel key.
    icacls $Root /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-19:(OI)(CI)M' '*S-1-5-32-545:(OI)(CI)RX' /Q | Out-Null
    icacls "$Root\tunnel" /inheritance:r /grant:r '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-18:(OI)(CI)F' '*S-1-5-19:(OI)(CI)RX' /Q | Out-Null
    Get-File "$Source/supervisor.ps1" "$Root\supervisor.ps1"

    Step '2 of 5  Microsoft .NET (into the server folder only)'
    if (-not (Test-Path "$Root\dotnet\shared\Microsoft.AspNetCore.App\10.*")) {
        Get-File 'https://dot.net/v1/dotnet-install.ps1' "$Root\dotnet-install.ps1"
        & powershell -NoProfile -ExecutionPolicy Bypass -File "$Root\dotnet-install.ps1" -Runtime aspnetcore -Channel 10.0 -InstallDir "$Root\dotnet" -NoPath
        Remove-Item "$Root\dotnet-install.ps1" -Force
    }
    if (-not (Test-Path "$Root\dotnet\shared\Microsoft.AspNetCore.App\10.*")) { throw '.NET did not install.' }

    Step '3 of 5  Cloudflare tunnel'
    $cf = "$Root\tunnel\cloudflared.exe"
    if (-not (Test-Path $cf)) { Get-File 'https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-windows-amd64.exe' $cf }
    if (-not (Test-Path "$Root\tunnel\config.yml")) {
        $cert = "$env:USERPROFILE\.cloudflared\cert.pem"
        $hadCert = Test-Path $cert
        if (-not $hadCert) {
            Write-Host 'Your browser will open. Sign in to Cloudflare, click radfrontrts.com, then Authorize.' -ForegroundColor Yellow
            Write-Host '(If no page opens, copy the long address shown below into your browser.)'
            & $cf tunnel login
            if (-not (Test-Path $cert)) { throw 'Cloudflare was not approved. Run this again when ready.' }
        }
        $name = 'radfront-' + $env:COMPUTERNAME.ToLower() + '-' + (Get-Date -Format 'yyMMddHHmm')
        $key = "$Root\tunnel\tunnel.json"
        Remove-Item $key -Force -ErrorAction SilentlyContinue
        & $cf tunnel --origincert $cert create --credentials-file $key $name
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path $key)) { throw 'The tunnel could not be created.' }
        $id = (Get-Content $key -Raw | ConvertFrom-Json).TunnelID
        & $cf tunnel --origincert $cert route dns --overwrite-dns $id $Address
        if ($LASTEXITCODE -ne 0) { throw "$Address could not be pointed at this PC." }
        @("tunnel: $id", "credentials-file: $key", 'ingress:', "  - hostname: $Address", '    service: http://127.0.0.1:8650', '  - service: http_status:404') | Set-Content "$Root\tunnel\config.yml" -Encoding ASCII
        # That approval could change the whole domain; the tunnel only needs its own key from now on.
        if (-not $hadCert) { Remove-Item $cert -Force }
    }

    Step '4 of 5  Start with Windows, and never sleep'
    $action = New-ScheduledTaskAction -Execute 'powershell.exe' -Argument "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$Root\supervisor.ps1`"" -WorkingDirectory $Root
    $triggers = @((New-ScheduledTaskTrigger -AtStartup), (New-ScheduledTaskTrigger -Once -At (Get-Date) -RepetitionInterval (New-TimeSpan -Minutes 1)))
    $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable -MultipleInstances IgnoreNew -ExecutionTimeLimit ([TimeSpan]::Zero)
    $who = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\LOCAL SERVICE' -LogonType ServiceAccount
    Register-ScheduledTask $Task -Action $action -Trigger $triggers -Settings $settings -Principal $who -Force | Out-Null
    powercfg /change standby-timeout-ac 0
    powercfg /change hibernate-timeout-ac 0
    Start-ScheduledTask $Task

    Step '5 of 5  Checking (up to 2 minutes)'
    function Try-Url($u) { try { (Invoke-WebRequest $u -UseBasicParsing -TimeoutSec 8).Content } catch { $null } }
    $local = $null; $public = $null
    for ($i = 0; $i -lt 24 -and -not ($local -and $public); $i++) {
        Start-Sleep 5
        if (-not $local) { $local = Try-Url 'http://127.0.0.1:8650/health'; if ($local) { Write-Host "The server is running: $local" } }
        if ($local -and -not $public) { $public = Try-Url "https://$Address/health" }
    }
    if (-not $local) { throw "The server didn't start. See $Root\logs." }
    if ($public) { Write-Host "Reachable from the internet at https://$Address" ; Write-Host ''; Write-Host 'ALL DONE. You can close this window. The server starts and updates by itself from now on.' -ForegroundColor Green }
    else { Write-Host "The server runs, but https://$Address doesn't answer from here yet. A new address can take a few minutes. Tell Claude it got this far." -ForegroundColor Yellow }
} catch {
    Write-Host ''
    Write-Host "STOPPED: $($_.Exception.Message)" -ForegroundColor Red
    Write-Host 'Send Claude a picture of this window. It is safe to run the same line again.'
} finally { try { Stop-Transcript | Out-Null } catch { } }
