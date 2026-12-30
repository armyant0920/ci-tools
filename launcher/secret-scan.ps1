# secret-scan.ps1 - launcher. This is the only file a project's .gitlab-ci.yml calls:
#
#   secret_scan:
#     stage: check
#     cache: {}
#     script:
#       - '& powershell.exe -NoProfile -ExecutionPolicy Bypass -File C:\ci-tools\secret-scan.ps1; if ($LASTEXITCODE -ne 0) { exit $LASTEXITCODE }'
#
# It lives in the root of the ci-tools folder on the Runner host. It reads current.txt (the name of the version
# folder in use) once, and runs versions\<name>\secret-scan\Run-SecretScan.ps1. A job therefore runs one version
# from start to end, even when a new version is deployed in the middle of it.
#
# To go back to an older version: put its folder name into current.txt (one line). Nothing else is needed.
#
# This file is put in place by the ci-tools pipeline (Deploy-CiTools.ps1). Keep it small and ASCII-only.
#
# Exit code: the exit code of Run-SecretScan.ps1; 2 when the version in use cannot be found.

$ErrorActionPreference = "Stop"
$entry = ""
try {
  $root    = Split-Path -Parent $MyInvocation.MyCommand.Path
  $pointer = Join-Path $root "current.txt"
  if (-not (Test-Path -LiteralPath $pointer -PathType Leaf)) { throw ("not found: " + $pointer) }
  $version = ([System.IO.File]::ReadAllText($pointer)).Trim()
  if ($version -notmatch '^[A-Za-z0-9._-]+$') { throw "current.txt does not hold the name of a version folder" }
  $entry = Join-Path (Join-Path (Join-Path $root "versions") $version) "secret-scan\Run-SecretScan.ps1"
  if (-not (Test-Path -LiteralPath $entry -PathType Leaf)) { throw ("not found: " + $entry) }
} catch {
  Write-Host ("[ci-tools] ERROR: " + $_.Exception.Message)
  exit 2
}

$global:LASTEXITCODE = 2
& $entry
exit $LASTEXITCODE
