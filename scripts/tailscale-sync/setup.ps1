<#
.SYNOPSIS
  Sets up Iconiq folder sync on this Windows computer: Tailscale Serve (HTTPS, tailnet only)
  in front of a password-protected rclone WebDAV server bound to 127.0.0.1 only.

  Safe to run twice. Shows every change before making it and asks for confirmation.
  NEVER uses Tailscale Funnel (that would make the folder public on the internet).

  Requires Windows PowerShell 5.1 and an internet connection for the one-time rclone download.
#>
[CmdletBinding()]
param(
    [string]$Folder,
    [int]$Port = 8080,
    [string]$Username = "iconiq"
)
$ErrorActionPreference = "Stop"

$RuntimeDir   = Join-Path $env:LOCALAPPDATA "IconiqSync"
$RcloneDir    = Join-Path $RuntimeDir "rclone"
$RcloneExe    = Join-Path $RcloneDir "rclone.exe"
$ConfigPath   = Join-Path $RuntimeDir "config.json"
$PasswordPath = Join-Path $RuntimeDir "password.dpapi"
$WrapperPath  = Join-Path $RuntimeDir "run-rclone.ps1"
$TaskName     = "IconiqSync WebDAV"
$LogPath      = Join-Path $RuntimeDir "rclone.log"

function Read-PlainPassword {
    $secure = Get-Content -LiteralPath $PasswordPath | ConvertTo-SecureString
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
}

# ---------- Ask for the sync folder ----------
if (-not $Folder) {
    $suggested = Join-Path $HOME "IconiqSync"
    $answer = Read-Host "Folder on this computer that Iconiq should sync into [$suggested]"
    if ([string]::IsNullOrWhiteSpace($answer)) { $Folder = $suggested }
    else { $Folder = $answer }
}
$Folder = [System.IO.Path]::GetFullPath($Folder)

# ---------- Checks (no changes yet) ----------
$problems = @()
$tailscale = Get-Command tailscale.exe -ErrorAction SilentlyContinue
if (-not $tailscale) { $tailscale = Get-Command tailscale -ErrorAction SilentlyContinue }
if (-not $tailscale) { $problems += "Tailscale is not installed. Install it from https://tailscale.com/download and sign in, then run this script again." }

$existingRclone = Get-Command rclone.exe -ErrorAction SilentlyContinue
if (-not $existingRclone) { $existingRclone = Get-Command rclone -ErrorAction SilentlyContinue }

$tailscaleState = $null
if ($tailscale) {
    try {
        $statusJson = & tailscale status --json 2>$null
        if ($LASTEXITCODE -eq 0) { $tailscaleState = $statusJson | ConvertFrom-Json }
    } catch { }
    if (-not $tailscaleState -or $tailscaleState.BackendState -ne "Running") {
        $problems += "Tailscale does not look logged in / running. Open Tailscale, sign in, turn it on, then run this script again."
    }
}

if ($problems.Count -gt 0) {
    Write-Host ""
    Write-Host "Nothing was changed. Please fix these first:" -ForegroundColor Yellow
    $problems | ForEach-Object { Write-Host "  - $_" }
    exit 1
}

# ---------- Plan, then confirmation ----------
$passwordIsNew = -not (Test-Path -LiteralPath $PasswordPath)
$plan = @(
    "Iconiq sync setup plan (per-user; no administrator rights needed):",
    "",
    "  1. Create the sync folder if missing:        $Folder",
    "  2. rclone:                                    $(if ($existingRclone) { "use existing " + $existingRclone.Source } elseif (Test-Path -LiteralPath $RcloneExe) { "already downloaded at $RcloneExe" } else { "download from downloads.rclone.org and verify its SHA-256 checksum, then put rclone.exe in $RcloneDir" })",
    "  3. WebDAV password:                           $(if ($passwordIsNew) { "generate a new strong random password" } else { "keep the existing saved password" })",
    "     Stored protected for this user only at:   $PasswordPath (Windows DPAPI; the folder ACL is restricted to you)",
    "  4. Logon task '$TaskName':              start rclone serve webdav on 127.0.0.1:$Port only (never a network address)",
    "     The password is passed to rclone through environment variables, not command-line arguments,",
    "     so it does not appear in the process list. The server is then checked locally:",
    "     an unauthenticated request must be refused before anything is exposed.",
    "  5. Expose with 'tailscale serve' over HTTPS:  tailnet devices only. NEVER Funnel.",
    "",
    "Your synced lecture files will appear in:      $Folder",
    "Nothing is deleted. Running this script again is safe.",
    ""
)
$plan | ForEach-Object { Write-Host $_ }
$confirm = Read-Host "Make these changes? Type YES to continue"
if ($confirm -ne "YES") { Write-Host "Cancelled. Nothing was changed."; exit 0 }

# ---------- 1. Sync folder ----------
New-Item -ItemType Directory -Path $Folder -Force | Out-Null

# ---------- 2. rclone (existing, already downloaded, or verified download) ----------
if (Test-Path -LiteralPath $RcloneExe) {
    Write-Host "rclone.exe already present: $RcloneExe"
} elseif ($existingRclone) {
    New-Item -ItemType Directory -Path $RcloneDir -Force | Out-Null
    Copy-Item -LiteralPath $existingRclone.Source -Destination $RcloneExe -Force
    Write-Host "Using your existing rclone: $($existingRclone.Source)"
} else {
    Write-Host "Downloading rclone from downloads.rclone.org ..."
    New-Item -ItemType Directory -Path $RcloneDir -Force | Out-Null
    $zipPath = Join-Path $RcloneDir "rclone.zip"
    $sumsPath = Join-Path $RcloneDir "SHA256SUMS.txt"
    Invoke-WebRequest -Uri "https://downloads.rclone.org/rclone-current-windows-amd64.zip" -OutFile $zipPath -UseBasicParsing
    Invoke-WebRequest -Uri "https://downloads.rclone.org/SHA256SUMS" -OutFile $sumsPath -UseBasicParsing
    $expectedLine = Get-Content -LiteralPath $sumsPath | Where-Object { $_ -match "rclone-current-windows-amd64\.zip" } | Select-Object -First 1
    if (-not $expectedLine) { throw "Could not find the rclone zip checksum in the official SHA256SUMS file. Nothing was installed." }
    $expected = ($expectedLine -split "\s+")[0].ToLowerInvariant()
    $actual = (Get-FileHash -LiteralPath $zipPath -Algorithm SHA256).Hash.ToLowerInvariant()
    if ($actual -ne $expected) { throw "rclone download checksum mismatch (expected $expected, got $actual). Nothing was installed." }
    Write-Host "Checksum verified."
    $extractDir = Join-Path $RcloneDir "extracted"
    Expand-Archive -LiteralPath $zipPath -DestinationPath $extractDir -Force
    $found = Get-ChildItem -LiteralPath $extractDir -Recurse -Filter "rclone.exe" | Select-Object -First 1
    if (-not $found) { throw "rclone.exe was not inside the verified download. Nothing was installed." }
    Copy-Item -LiteralPath $found.FullName -Destination $RcloneExe -Force
    Remove-Item -LiteralPath $zipPath -Force
    Remove-Item -LiteralPath $sumsPath -Force
    Remove-Item -LiteralPath $extractDir -Recurse -Force
    Write-Host "Installed rclone to $RcloneExe"
}

# ---------- 3. Password: generate once, store DPAPI-protected, restrict the folder ----------
New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
# Restrict the runtime folder to this user only (no inheritance).
& icacls.exe $RuntimeDir /inheritance:r /grant:r "${env:USERNAME}:(OI)(CI)F" | Out-Null

if ($passwordIsNew) {
    $bytes = New-Object byte[] 32
    $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
    try { $rng.GetBytes($bytes) } finally { $rng.Dispose() }
    $script:PlainPassword = [Convert]::ToBase64String($bytes).TrimEnd("=") -replace "[+/]", { if ($_.Value -eq "+") { "-" } else { "_" } }
    $secure = ConvertTo-SecureString -String $script:PlainPassword -AsPlainText -Force
    $secure | ConvertFrom-SecureString | Set-Content -LiteralPath $PasswordPath -Encoding ASCII
    Write-Host "Generated a new strong random password and stored it protected for your user only."
} else {
    $script:PlainPassword = Read-PlainPassword
    Write-Host "Keeping your existing saved password."
}
& icacls.exe $PasswordPath /inheritance:r /grant:r "${env:USERNAME}:F" | Out-Null

# ---------- Config + launcher (password read from DPAPI at logon, never in arguments) ----------
$wrapper = @'
$ErrorActionPreference = "Stop"
$runtimeDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$config = Get-Content -LiteralPath (Join-Path $runtimeDir "config.json") | ConvertFrom-Json
$secure = Get-Content -LiteralPath (Join-Path $runtimeDir "password.dpapi") | ConvertFrom-SecureString
$ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
try { $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
$obscured = (& $config.RcloneExe obscure $plain | Select-Object -First 1).Trim()
# rclone reads these flags from the environment, so no password appears in the process list.
$env:RCLONE_WEBDAV_USER = $config.Username
$env:RCLONE_WEBDAV_PASS = $obscured
$env:RCLONE_SERVE_WEBDAV_USER = $config.Username
$env:RCLONE_SERVE_WEBDAV_PASS = $obscured
$env:RCLONE_USER = $config.Username
$env:RCLONE_PASS = $obscured
& $config.RcloneExe serve webdav $config.Folder --addr "127.0.0.1:$($config.Port)" --etag-hash auto --log-file $config.LogPath --log-level INFO
'@
Set-Content -LiteralPath $WrapperPath -Value $wrapper -Encoding ASCII

$configObject = @{
    Folder    = $Folder
    Port      = $Port
    Username  = $Username
    RcloneExe = $RcloneExe
    LogPath   = $LogPath
}
$configObject | ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding UTF8

# ---------- 4. Per-user logon task (idempotent) ----------
$action = New-ScheduledTaskAction -Execute "powershell.exe" -Argument "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$WrapperPath`""
$trigger = New-ScheduledTaskTrigger -AtLogOn -User $env:USERNAME
$settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Settings $settings `
    -Description "Iconiq sync: rclone WebDAV server on 127.0.0.1 only, exposed to your tailnet by Tailscale Serve." -Force | Out-Null
Write-Host "Logon task '$TaskName' registered."

# Stop any rclone we previously started from this runtime so the new config takes effect.
Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -eq $RcloneExe } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

Start-ScheduledTask -TaskName $TaskName
Write-Host "Waiting for the local WebDAV server ..."
$ready = $false
for ($i = 0; $i -lt 20; $i++) {
    Start-Sleep -Seconds 1
    $code = $null
    try { Invoke-WebRequest -Uri "http://127.0.0.1:$Port/" -UseBasicParsing -TimeoutSec 3 | Out-Null; $code = 200 }
    catch { if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode } }
    if ($code -eq 401) { $ready = $true; break }
    if ($code -eq 207 -or $code -eq 200) {
        # Server answered without asking for a password: refuse to expose it.
        throw "The local server answered WITHOUT requiring a password (HTTP $code). Stopping - nothing was exposed through Tailscale. Check $LogPath."
    }
}
if (-not $ready) { throw "The local WebDAV server did not come up requiring a password on 127.0.0.1:$Port. Nothing was exposed. Check $LogPath." }
Write-Host "Local check passed: unauthenticated requests are refused on 127.0.0.1:$Port."

# ---------- 5. Tailscale Serve (HTTPS, tailnet only, NEVER Funnel) ----------
$serveStatus = (& tailscale serve status 2>$null) -join "`n"
if ($serveStatus -match "127\.0\.0\.1:$Port") {
    Write-Host "Tailscale Serve is already exposing 127.0.0.1:$Port. Leaving it as it is."
} else {
    & tailscale serve --bg $Port
    if ($LASTEXITCODE -ne 0) { throw "tailscale serve failed (exit $LASTEXITCODE). Your local server is running; run 'tailscale serve --bg $Port' yourself to expose it, or see $LogPath." }
}
$serveStatus = (& tailscale serve status 2>$null) -join "`n"
$httpsLine = ($serveStatus -split "`n" | Where-Object { $_ -match "https://" } | Select-Object -First 1)
$address = "https://<this-computer-name>.<your-tailnet>.ts.net"
if ($httpsLine -and $httpsLine -match "(https://[^\s]+)") { $address = $Matches[1].TrimEnd("/") }

# ---------- Done: print the login details ONCE ----------
Write-Host ""
Write-Host "Done. Enter these in Iconiq > Settings > Sync > Computer (this password is shown only here):" -ForegroundColor Green
Write-Host ""
Write-Host "  Address:  $address"
Write-Host "  Username: $Username"
Write-Host "  Password: $($script:PlainPassword)"
Write-Host ""
Write-Host "Keep this computer on and signed in to Tailscale. Your files sync to: $Folder"
Write-Host "To undo everything, run uninstall.ps1 from the same folder as this script."
$script:PlainPassword = $null
