@echo off
rem CI pre-scan: copies the app folder to %LOCALAPPDATA%\ci-prescan\app (development PCs only run local
rem scripts), then starts the local page. Keep this window open while using the page.
setlocal
set "PRESCAN_SHARE=%~dp0"
set "PRESCAN_APP=%LOCALAPPDATA%\ci-prescan\app"
powershell.exe -NoProfile -ExecutionPolicy Bypass -Command "$ErrorActionPreference='Stop'; try { $s = $env:PRESCAN_SHARE.TrimEnd('\'); $d = $env:PRESCAN_APP; if (Test-Path -LiteralPath $d) { Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction SilentlyContinue }; New-Item -ItemType Directory -Path $d -Force | Out-Null; Copy-Item -Path (Join-Path $s 'app\*') -Destination $d -Recurse -Force; Get-ChildItem -LiteralPath $d -Recurse -File | Unblock-File; & (Join-Path $d 'Start-PreScan.ps1') -ShareDir $s } catch { Write-Host ('ERROR: ' + $_.Exception.Message); Read-Host 'Press Enter to close' }"
endlocal
