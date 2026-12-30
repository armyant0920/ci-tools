# AiSwitch.ps1 - the switch that turns every AI step of CI off, for all projects, at once.
#
# Dot-sourced by Run-SecretScan.ps1 and Invoke-AiCodeCheck.ps1.
#
# Two ways to switch AI off:
#   1. a file on the Runner host: ai-off.txt in the ci-tools root (C:\ci-tools\ai-off.txt), beside current.txt.
#      It works for every project from the moment it exists, also for a job that is running right now, and a new
#      ci-tools version does not remove it. Delete it to switch AI on again. An empty file is enough; optional lines:
#        until=2026-12-31 18:00     AI comes back by itself after this time
#        reason=...                 shown in the job log
#   2. the GitLab variable CI_AI_OFF = 1, for one project (or one job, in its .gitlab-ci.yml)
#
# Only people switch AI off. CI never writes this file: when the Agent is in trouble, a job gives up its own check and
# sends a notice (Send-AgentAlert in JobCommon.ps1), and the next job asks the Agent again.
#
# While AI is off the fixed rules go on as usual, and the mail of every job whose AI check was left out says so.
#
# Not run from a version folder (a working copy, a test branch): the file is ai-off.txt in the state folder, so a
# test can never switch the real one. CI_TOOLS_AI_OFF_FILE names another file (used by the local test).
#
# Keep this file ASCII-only.

# The folder on this machine where CI keeps its small state files.
function Get-StateRoot {
  $r = ([string]$env:SECRET_SCAN_STATE_DIR).Trim()
  if (-not $r) { $r = Join-Path ([System.IO.Path]::GetTempPath()) "secret-scan-state" }
  return $r
}

# Where the switch file is. $toolsDir = the secret-scan folder the running script lives in.
function Get-AiOffFile([string]$toolsDir) {
  $f = ([string]$env:CI_TOOLS_AI_OFF_FILE).Trim()
  if ($f) { return $f }
  $versionDir = Split-Path -Parent $toolsDir                   # <root>\versions\<version>
  if ($versionDir) {
    $versionsDir = Split-Path -Parent $versionDir              # <root>\versions
    if ($versionsDir -and ((Split-Path -Leaf $versionsDir) -eq "versions")) {
      return (Join-Path (Split-Path -Parent $versionsDir) "ai-off.txt")
    }
  }
  return (Join-Path (Get-StateRoot) "ai-off.txt")
}

# Is AI switched off now? Returns @{ Off = $true / $false; Why = "text for the log" }. Never throws.
function Get-AiOff([string]$file) {
  $v = ([string]$env:CI_AI_OFF).Trim().ToLowerInvariant()
  if ($v -and (@("0", "false", "no") -notcontains $v)) {
    return @{ Off = $true; Why = "the variable CI_AI_OFF is set" }
  }
  if (-not $file) { return @{ Off = $false; Why = "" } }
  if (-not (Test-Path -LiteralPath $file -PathType Leaf)) { return @{ Off = $false; Why = "" } }

  $untilText = ""
  $reason    = ""
  try {
    foreach ($ln in @([System.IO.File]::ReadAllLines($file))) {
      $m = [regex]::Match([string]$ln, '^\s*(until|reason)\s*=\s*(.*?)\s*$', [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
      if (-not $m.Success) { continue }
      $name = $m.Groups[1].Value.ToLowerInvariant()
      if ($name -eq "until")  { $untilText = $m.Groups[2].Value }
      if ($name -eq "reason") { $reason    = $m.Groups[2].Value }
    }
  } catch {
    # it is there but cannot be read right now (being written): it counts as off
    return @{ Off = $true; Why = "ai-off.txt exists" }
  }

  if ($untilText) {
    $t = [System.DateTime]::MinValue
    $ok = [System.DateTime]::TryParse($untilText, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::None, [ref]$t)
    if ($ok -and ((Get-Date) -gt $t)) { return @{ Off = $false; Why = "" } }       # over; the file is left for the person who wrote it
    if (-not $ok) { $untilText = "" }          # unreadable time: off until the file is deleted
  }

  $why = "ai-off.txt"
  if ($untilText) { $why = $why + ", until " + $untilText } else { $why = $why + ", until the file is deleted" }
  if ($reason)    { $why = $why + ", reason: " + $reason }
  return @{ Off = $true; Why = $why }
}
