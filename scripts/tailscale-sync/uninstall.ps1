<#
.SYNOPSIS
  Undoes scripts/tailscale-sync/setup.ps1 on this computer.

  Removes the IconiqSync logon task, stops the local rclone WebDAV server, removes this
  device's Tailscale Serve config, and deletes the protected runtime files (rclone copy and
  saved password) under %LOCALAPPDATA%\IconiqSync.

  Your synced lecture files themselves are NOT deleted.
  Requires Windows PowerShell 5.1.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = "Stop"

$RuntimeDir = Join-Path $env:LOCALAPPDATA "IconiqSync"
$RcloneExe  = Join-Path $RuntimeDir "rclone\rclone.exe"
$TaskName   = "IconiqSync WebDAV"

$plan = @(
    "Iconiq sync uninstall plan:",
    "",
    "  1. Stop the local rclone WebDAV server started by setup.",
    "  2. Remove the '$TaskName' logon task.",
    "  3. Remove Tailscale Serve settings from this device",
    "     (this removes ALL 'tailscale serve' config on this computer, not just Iconiq's).",
    "  4. Delete the runtime folder $RuntimeDir",
    "     (the rclone copy we downloaded and the saved password).",
    "",
    "Your synced lecture files in the folder you chose during setup are NOT deleted.",
    ""
)
$plan | ForEach-Object { Write-Host $_ }
$confirm = Read-Host "Undo the setup? Type YES to continue"
if ($confirm -ne "YES") { Write-Host "Cancelled. Nothing was changed."; exit 0 }

# 1. Stop our rclone process.
Get-CimInstance Win32_Process -Filter "Name='rclone.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.ExecutablePath -eq $RcloneExe -or $_.CommandLine -match "serve webdav" } |
    ForEach-Object {
        Write-Host "Stopping rclone (pid $($_.ProcessId)) ..."
        Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue
    }

# 2. Remove the logon task.
if (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue) {
    Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
    Write-Host "Removed logon task '$TaskName'."
} else {
    Write-Host "Logon task '$TaskName' was not present."
}

# 3. Remove Serve config from this device.
if (Get-Command tailscale -ErrorAction SilentlyContinue) {
    & tailscale serve reset
    if ($LASTEXITCODE -eq 0) { Write-Host "Tailscale Serve settings removed from this device." }
    else { Write-Host "WARNING: 'tailscale serve reset' failed (exit $LASTEXITCODE). Remove Serve settings in the Tailscale admin console if needed." }
}

# 4. Delete only our runtime folder.
if (Test-Path -LiteralPath $RuntimeDir) {
    Remove-Item -LiteralPath $RuntimeDir -Recurse -Force
    Write-Host "Deleted $RuntimeDir"
}

Write-Host ""
Write-Host "Done. Iconiq sync on this computer is off. Your lecture files were left where they were." -ForegroundColor Green
