# Check-GuardFiles.ps1 - reports when a project's CI settings file has changed on a watched branch.
#
# Watched files : the project's .gitlab-ci.yml (git tracked). It decides whether the secret scan runs at all.
#                 The scan scripts, rules, approvers and mail texts live in the ci-tools project; the ci-tools
#                 pipeline reports every change to them, so they are not watched here any more.
# Watched refs  : branches named in SCAN_GUARD_BRANCHES (default: develop;master) and all tags.
#
# It remembers, per watched branch (one shared memory for all tags), what those files looked like at the previous
# pipeline, and lists what is different now. It never blocks anything: CI only sends a notification.
# The memory is a small state file on the Runner host, outside the repo.
#
# -Root : the project's working copy (default: CI_PROJECT_DIR, else the current folder).
#
# Settings (GitLab Secret Variables):
#   SCAN_GUARD_BRANCHES      optional: branch names to watch, separated by ; or ,
#   SECRET_SCAN_STATE_DIR    optional: folder on the Runner host for state files
#                            (default: <temp folder of the Runner account>\secret-scan-state)
#
# Keep this file ASCII-only.
#
# Exit code: 3 = something changed (listed in -ResultPath)
#            0 = no change, not a watched ref, first run for this ref, or an error (never fails the job)

param(
  [string]$Root = "",
  [string]$ResultPath = "",
  [string]$Branches = "",
  [string]$Paths = ".gitlab-ci.yml"
)

$ErrorActionPreference = "Stop"
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  if ($ResultPath) {
    $ResultPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ResultPath)
    if (Test-Path -LiteralPath $ResultPath) { Remove-Item -LiteralPath $ResultPath -Force }
  }

  $ref       = [string]$env:CI_COMMIT_REF_NAME
  $projectId = [string]$env:CI_PROJECT_ID
  if (-not $ref -or -not $projectId) {
    Write-Host "[guard] not running in GitLab CI; skipped."
    exit 0
  }

  # ---------------------------------------------------------------- is this ref watched?
  if (-not $Branches) { $Branches = [string]$env:SCAN_GUARD_BRANCHES }
  if (-not $Branches) { $Branches = "develop;master" }
  $watch = @($Branches -split "[;,]" | ForEach-Object { $_.Trim() } | Where-Object { $_ })

  $key = ""
  if ($env:CI_COMMIT_TAG) { $key = "tags" } elseif ($watch -contains $ref) { $key = "branch-" + $ref }
  if (-not $key) {
    Write-Host ("[guard] '{0}' is not a watched branch; skipped." -f $ref)
    exit 0
  }

  # ---------------------------------------------------------------- state file (outside the repo, on the Runner host)
  $stateRoot = [string]$env:SECRET_SCAN_STATE_DIR
  if (-not $stateRoot) { $stateRoot = Join-Path ([System.IO.Path]::GetTempPath()) "secret-scan-state" }
  $stateDir = Join-Path $stateRoot ("project-" + ($projectId -replace '[^A-Za-z0-9_.-]', '_'))
  if (-not (Test-Path -LiteralPath $stateDir)) { [void](New-Item -ItemType Directory -Path $stateDir -Force) }
  $stateFile = Join-Path $stateDir ("guard-" + ($key -replace '[^A-Za-z0-9_.-]', '_') + ".txt")

  # ---------------------------------------------------------------- what the guard files look like now
  # "git ls-files -s" prints the content id (blob hash) of every tracked file: identical content = identical id.
  $repoRoot = $Root
  if (-not $repoRoot) { $repoRoot = [string]$env:CI_PROJECT_DIR }
  if (-not $repoRoot) { $repoRoot = (Get-Location).ProviderPath }
  $pathList = @($Paths -split "[;,]" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
  $gitOut  = $null
  $gitCode = 1
  $eap = $ErrorActionPreference
  $ErrorActionPreference = "Continue"
  Push-Location -LiteralPath $repoRoot
  try {
    $gitOut  = & git -c core.quotepath=false ls-files -s -- $pathList 2>$null
    $gitCode = $LASTEXITCODE
  } finally {
    Pop-Location
    $ErrorActionPreference = $eap
  }
  if ($gitCode -ne 0) { throw "git ls-files failed" }

  $current = @{}
  foreach ($ln in @($gitOut)) {
    $m = [regex]::Match([string]$ln, '^\d+ ([0-9a-f]{40}) \d+\t(.+)$')
    if ($m.Success) { $current[$m.Groups[2].Value] = $m.Groups[1].Value }
  }
  if ($current.Count -eq 0) { throw "no guard files found" }

  # ---------------------------------------------------------------- what they looked like last time
  $previous = $null
  if (Test-Path -LiteralPath $stateFile -PathType Leaf) {
    $previous = @{}
    foreach ($ln in [System.IO.File]::ReadAllLines($stateFile)) {
      $i = $ln.IndexOf(" ")
      if ($i -gt 0) { $previous[$ln.Substring($i + 1)] = $ln.Substring(0, $i) }
    }
  }

  $changes = New-Object System.Collections.ArrayList
  if ($null -ne $previous) {
    foreach ($k in @($current.Keys | Sort-Object)) {
      if (-not $previous.ContainsKey($k)) {
        [void]$changes.Add("added    " + $k)
      } elseif ($previous[$k] -ne $current[$k]) {
        [void]$changes.Add("changed  " + $k)
      }
    }
    foreach ($k in @($previous.Keys | Sort-Object)) {
      if (-not $current.ContainsKey($k)) { [void]$changes.Add("removed  " + $k) }
    }
  }

  # remember the current state for the next pipeline
  $lines = @($current.Keys | Sort-Object | ForEach-Object { $current[$_] + " " + $_ })
  [System.IO.File]::WriteAllLines($stateFile, [string[]]$lines, $utf8NoBom)

  # ---------------------------------------------------------------- result
  if ($null -eq $previous) {
    Write-Host ("[guard] first run for '{0}': recorded {1} entries, nothing to compare yet." -f $key, $current.Count)
    exit 0
  }
  if ($changes.Count -eq 0) {
    Write-Host ("[guard] no change in the {0} guard entries of '{1}'." -f $current.Count, $key)
    exit 0
  }

  Write-Host ("[guard] {0} change(s) in the guard files of '{1}':" -f $changes.Count, $key)
  foreach ($c in $changes) { Write-Host ("  " + $c) }
  if ($ResultPath) { [System.IO.File]::WriteAllLines($ResultPath, [string[]]$changes.ToArray(), $utf8NoBom) }
  exit 3
}
catch {
  Write-Host ("[guard] WARN: " + $_.Exception.Message + ". Skipped.")
  exit 0
}
