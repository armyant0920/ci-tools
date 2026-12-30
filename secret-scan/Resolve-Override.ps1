# Resolve-Override.ps1 - lets a named approver release a blocked secret scan by retrying the job in GitLab.
#
# CI calls this only when the scan still blocks after AI review.
#   first run in a pipeline : remembers "this pipeline was blocked" and keeps blocking
#   a later run (a retry)   : if the GitLab user who retried is listed in SCAN_APPROVERS, the block is released,
#                             for this pipeline (this commit) only
# Identity = GITLAB_USER_LOGIN, the GitLab account that started the job. A retry by anyone else changes nothing.
#
# Settings (GitLab Secret Variables):
#   SCAN_APPROVERS           GitLab user names allowed to override, separated by ; or ,   (empty = feature off)
#   SECRET_SCAN_STATE_DIR    optional: folder on the Runner host for small state files
#                            (default: <temp folder of the Runner account>\secret-scan-state)
#
# Keep this file ASCII-only.
#
# Exit code: 0 = override granted, 1 = not granted

param(
  [string]$Approvers = "",
  [int]$KeepDays = 30
)

$ErrorActionPreference = "Stop"

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  $pipelineId = [string]$env:CI_PIPELINE_ID
  $projectId  = [string]$env:CI_PROJECT_ID
  $user       = [string]$env:GITLAB_USER_LOGIN
  if (-not $pipelineId -or -not $projectId -or -not $user) {
    Write-Host "[override] not running in GitLab CI; no override."
    exit 1
  }

  if (-not $Approvers) { $Approvers = [string]$env:SCAN_APPROVERS }
  $list = @($Approvers -split "[;,]" | ForEach-Object { $_.Trim() } | Where-Object { $_ })

  # ---------------------------------------------------------------- state folder (outside the repo, on the Runner host)
  $stateRoot = [string]$env:SECRET_SCAN_STATE_DIR
  if (-not $stateRoot) { $stateRoot = Join-Path ([System.IO.Path]::GetTempPath()) "secret-scan-state" }
  $stateDir = Join-Path $stateRoot ("project-" + ($projectId -replace '[^A-Za-z0-9_.-]', '_'))
  if (-not (Test-Path -LiteralPath $stateDir)) { [void](New-Item -ItemType Directory -Path $stateDir -Force) }

  # forget pipelines that are long gone
  $limit = (Get-Date).AddDays(-$KeepDays)
  Get-ChildItem -LiteralPath $stateDir -Filter "blocked-*.txt" -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -lt $limit } |
    ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }

  $marker = Join-Path $stateDir ("blocked-" + ($pipelineId -replace '[^0-9A-Za-z]', '_') + ".txt")
  $stamp  = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")

  # ---------------------------------------------------------------- first blocked run of this pipeline
  if (-not (Test-Path -LiteralPath $marker -PathType Leaf)) {
    [System.IO.File]::WriteAllText($marker, ("blocked   {0}  first run by {1}`r`n" -f $stamp, $user))
    if ($list.Count -gt 0) {
      Write-Host "[override] blocked. An approver can release this commit by retrying this job in GitLab."
    } else {
      Write-Host "[override] blocked. SCAN_APPROVERS is not set, so override is disabled."
    }
    exit 1
  }

  # ---------------------------------------------------------------- a retry
  if ($list -contains $user) {
    [System.IO.File]::AppendAllText($marker, ("override  {0}  by {1}`r`n" -f $stamp, $user))
    Write-Host ("[override] GRANTED: this job was retried by approver '{0}'. The findings above are released for this commit only." -f $user)
    exit 0
  }

  Write-Host ("[override] retried by '{0}', who is not an approver. Still blocked." -f $user)
  exit 1
}
catch {
  Write-Host ("[override] ERROR: " + $_.Exception.Message + ". No override.")
  exit 1
}
