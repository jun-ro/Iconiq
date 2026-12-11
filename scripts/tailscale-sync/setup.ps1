<#
.SYNOPSIS
  Lets Iconiq copy finished lectures into a folder on this Windows computer, through Tailscale.

  rclone serves the folder over WebDAV on 127.0.0.1 with a password. "tailscale serve" gives it an HTTPS
  address that only your own Tailscale devices can reach. Funnel, which would make it public, is never used.

  Needs no administrator rights and is safe to run again. Nothing changes until you type YES.
#>
[CmdletBinding()]
param(
    [string]$Folder,
    [int]$Port = 18923,
    [int]$HttpsPort = 8443,
    [string]$Username = "iconiq"
)
$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

$RuntimeDir   = Join-Path $env:LOCALAPPDATA "IconiqSync"
$RcloneExe    = Join-Path $RuntimeDir "rclone.exe"
$ConfigPath   = Join-Path $RuntimeDir "config.json"
$PasswordPath = Join-Path $RuntimeDir "password.dpapi"
$LauncherPath = Join-Path $RuntimeDir "run-rclone.ps1"
$LogPath      = Join-Path $RuntimeDir "rclone.log"
$ShortcutPath = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup\Iconiq Sync.lnk"

# Windows PowerShell 5.1 turns anything a program prints to stderr into an error when the preference is Stop.
function Invoke-Tailscale {
    $ErrorActionPreference = "Continue"
    $output = & tailscale @args 2>$null
    return ($output -join "`n")
}

function Stop-IconiqServer {
    Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
        Where-Object { $_.CommandLine -and $_.CommandLine.Contains($LauncherPath) } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
    Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" |
        Where-Object { $_.ExecutablePath -eq $RcloneExe } |
        ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
}

# HTTP status of the local server, or 0 when nothing answers.
function Get-LocalStatus([string]$Password) {
    $request = [Net.WebRequest]::Create("http://127.0.0.1:$Port/")
    $request.Method = "OPTIONS"
    $request.Timeout = 3000
    $request.Proxy = $null
    if ($Password) {
        $token = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes("${Username}:$Password"))
        $request.Headers.Add("Authorization", "Basic $token")
    }
    $response = $null
    try { $response = $request.GetResponse() }
    catch [Net.WebException] { $response = $_.Exception.Response }
    if (-not $response) { return 0 }
    $code = [int]$response.StatusCode
    $response.Close()
    return $code
}

# ---------- Checks. Nothing changes here. ----------
$problems = @()
$status = $null
if (-not (Get-Command tailscale -ErrorAction SilentlyContinue)) {
    $problems += "Tailscale is not installed. Get it from https://tailscale.com/download and sign in."
} else {
    $json = Invoke-Tailscale status --json
    if ($json) { $status = $json | ConvertFrom-Json }
    if (-not $status -or $status.BackendState -ne "Running") {
        $problems += "Tailscale is not connected. Open it, sign in and turn it on."
    } elseif (-not $status.CertDomains) {
        $problems += "HTTPS is off for your Tailscale network. Turn on MagicDNS and HTTPS Certificates at https://login.tailscale.com/admin/dns"
    } else {
        $serveJson = Invoke-Tailscale serve status --json
        if ($serveJson) {
            $serve = $serveJson | ConvertFrom-Json
            $used = @()
            if ($serve.TCP) { $used = @($serve.TCP.PSObject.Properties | ForEach-Object { $_.Name }) }
            if (($used -contains "$HttpsPort") -and -not $serveJson.Contains("127.0.0.1:$Port")) {
                $problems += "Tailscale already serves something else on port $HttpsPort. Run this again with -HttpsPort and another number."
            }
            if ($serve.AllowFunnel) {
                foreach ($entry in $serve.AllowFunnel.PSObject.Properties) {
                    if ($entry.Name.EndsWith(":$HttpsPort") -and $entry.Value) {
                        $problems += "Funnel is on for port $HttpsPort, so that port is public. Run this again with -HttpsPort and another number."
                    }
                }
            }
        }
    }
}
$owner = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
if ($owner) {
    $process = Get-CimInstance Win32_Process -Filter "ProcessId=$($owner.OwningProcess)"
    if (-not $process -or $process.ExecutablePath -ne $RcloneExe) {
        $problems += "Another program already uses port $Port. Run this again with -Port and another number."
    }
}
if ($problems.Count -gt 0) {
    Write-Host "Nothing was changed. Fix this first:" -ForegroundColor Yellow
    $problems | ForEach-Object { Write-Host "  - $_" }
    exit 1
}

# ---------- Folder ----------
if (-not $Folder -and (Test-Path -LiteralPath $ConfigPath)) {
    $Folder = (Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json).Folder
}
if (-not $Folder) {
    $suggested = Join-Path $HOME "Iconiq Lectures"
    $Folder = Read-Host "Folder for your lectures [$suggested]"
    if ([string]::IsNullOrWhiteSpace($Folder)) { $Folder = $suggested }
}
$Folder = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Folder)

# ---------- Plan ----------
$isNewPassword = -not (Test-Path -LiteralPath $PasswordPath)
$rcloneStep = "Download rclone from downloads.rclone.org and check its SHA-256"
if (Test-Path -LiteralPath $RcloneExe) { $rcloneStep = "Keep the rclone copy from last time" }
$passwordStep = "Make a strong password. Only your Windows account can read the saved copy"
if (-not $isNewPassword) { $passwordStep = "Keep the password from last time" }
Write-Host ""
Write-Host "This will:"
Write-Host "  1. Create this folder if needed: $Folder"
Write-Host "  2. $rcloneStep"
Write-Host "  3. $passwordStep"
Write-Host "  4. Start the folder server now and at every sign-in. It listens on 127.0.0.1:$Port only"
Write-Host "  5. Share it over HTTPS on port $HttpsPort with your own Tailscale devices only"
Write-Host "Program files go in $RuntimeDir"
Write-Host ""
if ((Read-Host "Type YES to continue") -cne "YES") { Write-Host "Cancelled. Nothing was changed."; exit 0 }

# ---------- 1. Folders ----------
New-Item -ItemType Directory -Path $Folder -Force | Out-Null
New-Item -ItemType Directory -Path $RuntimeDir -Force | Out-Null
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
& icacls.exe $RuntimeDir /inheritance:r /grant:r "*${sid}:(OI)(CI)F" | Out-Null
if ($LASTEXITCODE -ne 0) { throw "Could not restrict $RuntimeDir to your account." }

# ---------- 2. rclone ----------
if (-not (Test-Path -LiteralPath $RcloneExe)) {
    $temp = Join-Path $RuntimeDir "download"
    New-Item -ItemType Directory -Path $temp -Force | Out-Null
    $oldProgress = $ProgressPreference
    try {
        $ProgressPreference = "SilentlyContinue"
        $versionText = (Invoke-WebRequest -Uri "https://downloads.rclone.org/version.txt" -UseBasicParsing).Content
        if ($versionText -is [byte[]]) { $versionText = [Text.Encoding]::ASCII.GetString($versionText) }
        if ($versionText -notmatch "v\d+\.\d+\.\d+") { throw "Could not read the current rclone version." }
        $version = $Matches[0]
        $arch = "amd64"
        if ($env:PROCESSOR_ARCHITECTURE -eq "ARM64") { $arch = "arm64" }
        $name = "rclone-$version-windows-$arch.zip"
        $base = "https://downloads.rclone.org/$version"
        $zip = Join-Path $temp $name
        $sums = Join-Path $temp "SHA256SUMS"
        Write-Host "Downloading rclone $version ..."
        Invoke-WebRequest -Uri "$base/$name" -OutFile $zip -UseBasicParsing
        Invoke-WebRequest -Uri "$base/SHA256SUMS" -OutFile $sums -UseBasicParsing
        $line = Get-Content -LiteralPath $sums | Where-Object { $_.EndsWith(" $name") } | Select-Object -First 1
        if (-not $line) { throw "rclone's checksum list does not mention $name." }
        $expected = ($line -split "\s+")[0]
        $actual = (Get-FileHash -LiteralPath $zip -Algorithm SHA256).Hash
        if ($actual -ne $expected) { throw "The rclone download failed its checksum. It was not installed." }
        Expand-Archive -LiteralPath $zip -DestinationPath $temp -Force
        Move-Item -LiteralPath (Join-Path $temp "rclone-$version-windows-$arch\rclone.exe") -Destination $RcloneExe
    } finally {
        $ProgressPreference = $oldProgress
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# ---------- 3. Password ----------
if ($isNewPassword) {
    # 20 picks from 32 easy-to-read characters: 100 random bits.
    $alphabet = "abcdefghijkmnpqrstuvwxyz23456789"
    $bytes = New-Object byte[] 20
    $random = [Security.Cryptography.RandomNumberGenerator]::Create()
    try { $random.GetBytes($bytes) } finally { $random.Dispose() }
    $letters = -join ($bytes | ForEach-Object { $alphabet[$_ % 32] })
    $password = ($letters -split "(.{5})" | Where-Object { $_ }) -join "-"
    ConvertTo-SecureString $password -AsPlainText -Force | ConvertFrom-SecureString |
        Set-Content -LiteralPath $PasswordPath -Encoding ASCII
} else {
    $secure = Get-Content -LiteralPath $PasswordPath | ConvertTo-SecureString
    $password = (New-Object Net.NetworkCredential("", $secure)).Password
}

# ---------- 4. Server ----------
@{ Folder = $Folder; Port = $Port; HttpsPort = $HttpsPort; Username = $Username } |
    ConvertTo-Json | Set-Content -LiteralPath $ConfigPath -Encoding UTF8
@'
$here = Split-Path -Parent $MyInvocation.MyCommand.Path
$config = Get-Content -LiteralPath (Join-Path $here "config.json") -Raw -Encoding UTF8 | ConvertFrom-Json
$secure = Get-Content -LiteralPath (Join-Path $here "password.dpapi") | ConvertTo-SecureString
# The environment keeps the password out of the process list.
$env:RCLONE_USER = $config.Username
$env:RCLONE_PASS = (New-Object Net.NetworkCredential("", $secure)).Password
$log = Join-Path $here "rclone.log"
while ($true) {
    if ((Test-Path -LiteralPath $log) -and (Get-Item -LiteralPath $log).Length -gt 5MB) { Remove-Item -LiteralPath $log -Force }
    & (Join-Path $here "rclone.exe") serve webdav $config.Folder --addr "127.0.0.1:$($config.Port)" --config NUL --log-file $log --log-level NOTICE
    Start-Sleep -Seconds 10
}
'@ | Set-Content -LiteralPath $LauncherPath -Encoding ASCII

Stop-IconiqServer
$powershell = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
$arguments = "-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$LauncherPath`""
New-Item -ItemType Directory -Path (Split-Path -Parent $ShortcutPath) -Force | Out-Null
$shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($ShortcutPath)
$shortcut.TargetPath = $powershell
$shortcut.Arguments = $arguments
$shortcut.WindowStyle = 7
$shortcut.Description = "Iconiq folder sync"
$shortcut.Save()
Start-Process -FilePath $powershell -ArgumentList $arguments -WindowStyle Hidden

$open = 0
for ($i = 0; $i -lt 30 -and $open -eq 0; $i++) {
    Start-Sleep -Seconds 1
    $open = Get-LocalStatus ""
}
$signedIn = 0
if ($open -eq 401) { $signedIn = Get-LocalStatus $password }
if ($signedIn -ne 200) {
    Stop-IconiqServer
    Remove-Item -LiteralPath $ShortcutPath -Force
    throw "The folder server did not pass its password check (without: $open, with: $signedIn). It was stopped and not shared. See $LogPath"
}

# ---------- 5. Tailscale ----------
Invoke-Tailscale serve --bg "--https=$HttpsPort" "http://127.0.0.1:$Port" | Out-Null
if ($LASTEXITCODE -ne 0) {
    throw "Tailscale could not share the folder. To see why, run: tailscale serve --bg --https=$HttpsPort http://127.0.0.1:$Port"
}

$address = "https://$($status.Self.DNSName.TrimEnd('.')):$HttpsPort"
Write-Host ""
Write-Host "Done. In Iconiq, open Settings, Sync, Tailscale and enter:" -ForegroundColor Green
Write-Host "  Address:  $address"
Write-Host "  Username: $Username"
Write-Host "  Password: $password"
Write-Host ""
Write-Host "Run this script again to see these details. Run uninstall.ps1 to undo everything."
