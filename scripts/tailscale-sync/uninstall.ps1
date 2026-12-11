<#
.SYNOPSIS
  Undoes setup.ps1. Your lecture files stay where they are.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"

$RuntimeDir   = Join-Path $env:LOCALAPPDATA "IconiqSync"
$RcloneExe    = Join-Path $RuntimeDir "rclone.exe"
$ConfigPath   = Join-Path $RuntimeDir "config.json"
$LauncherPath = Join-Path $RuntimeDir "run-rclone.ps1"
$ShortcutPath = Join-Path $env:APPDATA "Microsoft\Windows\Start Menu\Programs\Startup\Iconiq Sync.lnk"

if (-not (Test-Path -LiteralPath $RuntimeDir)) { Write-Host "Iconiq sync is not set up here."; exit 0 }
$config = $null
if (Test-Path -LiteralPath $ConfigPath) {
    $config = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
}

Write-Host "This will:"
if ($config) { Write-Host "  - Stop sharing port $($config.HttpsPort) through Tailscale. Other Tailscale settings stay" }
Write-Host "  - Stop the folder server and remove it from sign-in"
Write-Host "  - Delete $RuntimeDir, including the saved password"
if ($config) { Write-Host "Your lectures stay in $($config.Folder)" }
if ((Read-Host "Type YES to continue") -cne "YES") { Write-Host "Cancelled. Nothing was changed."; exit 0 }

if ($config -and (Get-Command tailscale -ErrorAction SilentlyContinue)) {
    $ErrorActionPreference = "Continue"
    & tailscale serve "--https=$($config.HttpsPort)" off 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        Write-Host "Tailscale sharing was already off or could not be changed. Check with: tailscale serve status" -ForegroundColor Yellow
    }
    $ErrorActionPreference = "Stop"
}

Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" |
    Where-Object { $_.CommandLine -and $_.CommandLine.Contains($LauncherPath) } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" |
    Where-Object { $_.ExecutablePath -eq $RcloneExe } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
if (Test-Path -LiteralPath $ShortcutPath) { Remove-Item -LiteralPath $ShortcutPath -Force }
Start-Sleep -Seconds 1
Remove-Item -LiteralPath $RuntimeDir -Recurse -Force
Write-Host "Done." -ForegroundColor Green
