# Run-PreScan.ps1 - one pre-scan: the blocking part of the CI job, run on the user's own PC before a push.
#
# Started by Start-PreScan.ps1 for one job folder (%LOCALAPPDATA%\ci-prescan\jobs\<id>):
#   request.json  what to scan (written by the page)       log.txt      what the scanners printed (shown live)
#   result.json   the outcome, read by the page             tools\       copy of the ci-tools secret-scan folder
#   stage\        the files to scan, at their repo paths    work\        rules and reports of this run
#
# It runs the same scripts as the CI job, from the ci-tools version found in prescan-settings.json, in the same order
# as steps 2, 3, 3b and 3c of Run-SecretScan.ps1:
#   1. secret rules    Scan-Secrets.ps1 with secret-scan-rules.json (+ the project's excludes)
#   2. secret AI       Invoke-AiReview.ps1: can only clear findings of rules marked ai_review
#   3. quality rules   Scan-Secrets.ps1 with quality-rules.json (new-site rules only for new sites). Follows the
#                      project settings as CI does: quality_scan, and quality_scan_branches when the branch is known;
#                      where they switch the quality rules off, the rules marked "always" are still used
#   4. quality AI      Invoke-AiReview.ps1 with quality-review-prompt.txt; only when the secret rules passed (as in CI)
#   5. AI check        Invoke-AiCodeCheck.ps1: whole source files sent to the Agent with the coding rules. Slow, so it
#                      runs only when the user ticks it on the page (request.json "ai_check"), whatever the project
#                      settings say; the result tells whether CI runs it for this project and branch (ai_check,
#                      ai_check_branches). Where CI does not run it, its blocking items are shown as warnings.
#                      As in CI: not run while the secret rules block (the files are sent unmasked), and whatever
#                      goes wrong with the Agent blocks nothing; the parts that were not checked are listed.
# Left out on purpose: the guard notice, approver override, mails, "last passed commit" record and the code review
# (GITLAB / CODE_REVIEW reads pushed commits from GitLab, so it cannot look at files before a push).
#
# Which files (request.json "mode"):
#   changes   what this push would bring: files changed (added, modified, renamed) between the comparison base and the
#             working copy, plus untracked files unless include_untracked is false. Base: "base" from the page, else
#             the merge base with origin/<current branch>, else (a branch not pushed yet) the merge base with the
#             remote branch it most recently diverged from, as the CI does for a new branch.
#   paths     the files and folders listed in "paths", full paths only (folders are expanded). The repository is
#             the git working copy of the first path that exists; paths outside it are not checked. No "repo" needed.
#   upload    the files the page uploaded into upload\, at the repo paths the user gave
# The files are copied to stage\ at their repo-relative paths and scanned whole (like -Diff -WholeFiles in CI).
#
# The Agent key: ERP_AGENT_API_KEY of the user, else agent_api_key of prescan-settings.json. Never logged.
#
# Keep this file ASCII-only.

param(
  [string]$JobDir = "",
  [string]$SettingsPath = ""
)

$ErrorActionPreference = "Stop"
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $appDir "PreScanCommon.ps1")

$script:LogPath    = Join-Path $JobDir "log.txt"
$script:ProjectCfg = $null
$script:DefaultCfg = $null
$script:Stage      = ""
$script:LineCache  = @{}

function Write-Log([string]$s) {
  try { [System.IO.File]::AppendAllText($script:LogPath, $s + "`r`n", $script:Utf8NoBom) } catch { }
}

# Runs git in a folder and returns its output lines; $script:GitOk tells whether git succeeded.
function Invoke-GitAt([string]$dir, [string[]]$gitArgs) {
  $script:GitOk = $false
  $ErrorActionPreference = "Continue"     # local to this function: text on git's stderr must not throw
  try {
    $o = & git -C $dir -c core.quotepath=false @gitArgs 2>$null
    if ($LASTEXITCODE -eq 0) { $script:GitOk = $true }
    if ($null -eq $o) { return }
    return $o
  } catch {
    return
  }
}

# Runs one ci-tools script in its own PowerShell process (as Run-SecretScan.ps1 does), copies its output to the log
# as it comes, and returns @{ Code; Lines }. Code 99 = the process could not start.
function Invoke-Child([string]$scriptFile, [string[]]$argList) {
  $lines = New-Object System.Collections.ArrayList
  $global:LASTEXITCODE = 99
  $ErrorActionPreference = "Continue"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $scriptFile @argList 2>&1 | ForEach-Object {
    $t = [string]$_
    [void]$lines.Add($t)
    Write-Log $t
  }
  $code = $LASTEXITCODE
  return @{ Code = $code; Lines = $lines.ToArray() }
}

# True when the project settings, or else the defaults, have this item (same as Run-SecretScan.ps1).
function Test-Setting([string]$name) {
  foreach ($src in @($script:ProjectCfg, $script:DefaultCfg)) {
    if ($null -ne $src -and ($src.PSObject.Properties.Name -contains $name)) { return $true }
  }
  return $false
}

function Get-Setting([string]$name) {
  foreach ($src in @($script:ProjectCfg, $script:DefaultCfg)) {
    if ($null -ne $src -and ($src.PSObject.Properties.Name -contains $name)) { return $src.$name }
  }
  return $null
}

# Always call it as  @(Get-SettingList "name").
function Get-SettingList([string]$name) {
  $v = Get-Setting $name
  if ($null -eq $v) { return }
  foreach ($item in @($v)) {
    $t = ([string]$item).Trim()
    if ($t) { $t }
  }
}

# How a setting that lists branches (quality_scan_branches, ai_check_branches) applies to this run; the same
# test as Run-SecretScan.ps1: "yes" (empty list, or the branch is on it), "no", or "unknown" (branch not known here).
function Get-RefMatch([string]$name, [string]$ref) {
  $list = @(Get-SettingList $name)
  if ($list.Count -eq 0) { return "yes" }
  if (-not $ref) { return "unknown" }
  foreach ($entry in $list) {
    try { if ($ref -like $entry) { return "yes" } } catch { }
  }
  return "no"
}

# GitLab project path from the origin URL: http(s)://host/group/name.git or git@host:group/name.git -> group/name
function Get-RemoteProject([string]$root) {
  $u = @(Invoke-GitAt $root @("config", "--get", "remote.origin.url"))
  if (-not $script:GitOk -or $u.Count -eq 0) { return "" }
  $m = [regex]::Match(([string]$u[0]).Trim(), '^(?:[A-Za-z][A-Za-z0-9+.-]*://[^/]+/|[^@/\s]+@[^:/\s]+:)(.+?)(?:\.git)?/*$')
  if ($m.Success) { return $m.Groups[1].Value.Trim('/') }
  return ""
}

# "<path>:<line>  <rule> ..." lines of a report or warnings file -> list of @{ File; Line; Rule }
function Read-FindingLines([string]$path) {
  $list = New-Object System.Collections.ArrayList
  if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
    foreach ($ln in [System.IO.File]::ReadAllLines($path)) {
      $m = [regex]::Match($ln, '^(.+?):(\d+)  (\S+)')
      if ($m.Success) { [void]$list.Add(@{ File = $m.Groups[1].Value; Line = [int]$m.Groups[2].Value; Rule = $m.Groups[3].Value }) }
    }
  }
  return ,$list
}

# What Invoke-AiReview.ps1 printed: the verdict on each finding, or why it did not ask / why the call failed.
function Read-AiOutput($lines) {
  $map  = @{}
  $skip = ""
  $fail = ""
  $stop = ""
  $http = ""
  $trace = ""
  foreach ($t in @($lines)) {
    $s = [string]$t
    $m = [regex]::Match($s, '^\s*(CLEARED|BLOCK)\s+(.+?):(\d+)  (\S+)(?:  \[[^\]]*\])?  \[(.*)\]\s*$')
    if ($m.Success) {
      $key = $m.Groups[2].Value + "|" + $m.Groups[3].Value + "|" + $m.Groups[4].Value
      $map[$key] = @{ Cleared = ($m.Groups[1].Value -eq "CLEARED"); Note = $m.Groups[5].Value }
      continue
    }
    $m = [regex]::Match($s, '^\[ai-review\] skipped: (.+?)\. Verdict unchanged\.')
    if ($m.Success) { $skip = $m.Groups[1].Value; continue }
    $m = [regex]::Match($s, '^\[ai-review\] (?:call failed|ERROR): (.+?)\. Verdict unchanged\.')
    if ($m.Success) { $fail = $m.Groups[1].Value; continue }
    # the review ended before every call was made: "<why>, <n> finding(s) not reviewed"
    $m = [regex]::Match($s, '^\[ai-review\] stopped: (.+?)\. Verdict unchanged')
    if ($m.Success) { $stop = $m.Groups[1].Value; continue }
    $m = [regex]::Match($s, '^\[ai-review\] HTTP (\d+ in [\d.,]+s)')
    if ($m.Success) { $http = $m.Groups[1].Value; continue }
    $m = [regex]::Match($s, '^\[ai-review\] status=\S+ trace_id=(\S+)')
    if ($m.Success) { $trace = $m.Groups[1].Value }
  }
  return @{ Map = $map; Skip = $skip; Fail = $fail; Stop = $stop; Http = $http; Trace = $trace }
}

# "<path>:<line>  AI-<CATEGORY>  <what the Agent wrote>" lines of the AI check (report, warnings) -> list of
# @{ File; Line; Rule; Note }. The files are UTF-8: the note is Chinese text.
function Read-AiCheckLines([string]$path) {
  $list = New-Object System.Collections.ArrayList
  if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) {
    foreach ($ln in [System.IO.File]::ReadAllLines($path, [System.Text.Encoding]::UTF8)) {
      $m = [regex]::Match($ln, '^(.+?):(\d+)  (AI-[A-Z0-9_]+)(?:  (.*))?$')
      if ($m.Success) {
        [void]$list.Add(@{ File = $m.Groups[1].Value; Line = [int]$m.Groups[2].Value; Rule = $m.Groups[3].Value; Note = $m.Groups[4].Value.Trim() })
      }
    }
  }
  return ,$list
}

# What Invoke-AiCodeCheck.ps1 printed: how much it sent and how much was answered, or why it did not ask.
function Read-AiCheckOutput($lines) {
  $o = @{ Files = 0; Lines = 0; Calls = 0; Answered = 0; Failed = 0; LeftOut = 0; Skip = ""; Error = ""; None = $false }
  foreach ($t in @($lines)) {
    $s = [string]$t
    $m = [regex]::Match($s, '^\[ai-check\] (\d+) file\(s\), (\d+) line\(s\), (\d+) call\(s\);')
    if ($m.Success) { $o.Files = [int]$m.Groups[1].Value; $o.Lines = [int]$m.Groups[2].Value; $o.Calls = [int]$m.Groups[3].Value; continue }
    $m = [regex]::Match($s, '^\[ai-check\] (\d+) call\(s\): (\d+) answered, (\d+) not checked')
    if ($m.Success) { $o.Answered = [int]$m.Groups[2].Value; $o.Failed = [int]$m.Groups[3].Value; continue }
    $m = [regex]::Match($s, '^\[ai-check\] (\d+) warning\(s\) left out')
    if ($m.Success) { $o.LeftOut = [int]$m.Groups[1].Value; continue }
    $m = [regex]::Match($s, '^\[ai-check\] skipped: (.+?)\. Nothing is blocked')
    if ($m.Success) { $o.Skip = $m.Groups[1].Value; continue }
    $m = [regex]::Match($s, '^\[ai-check\] ERROR: (.+?)\. Nothing is blocked')
    if ($m.Success) { $o.Error = $m.Groups[1].Value; continue }
    if ($s.StartsWith("[ai-check] none of the ")) { $o.None = $true }
  }
  return $o
}

# "[secret-scan] 12 file(s) scanned in 0s: ..." -> 12 (-1 when not printed)
function Get-ScannedCount($lines) {
  foreach ($t in @($lines)) {
    $m = [regex]::Match([string]$t, '^\[secret-scan\] (\d+) file\(s\) scanned')
    if ($m.Success) { return [int]$m.Groups[1].Value }
  }
  return -1
}

# One source line of a staged file, for the warnings (secret findings that block are shown only as masked snippets).
function Get-LineText([string]$rel, [int]$line) {
  if ($line -le 0 -or -not $script:Stage) { return "" }
  if (-not $script:LineCache.ContainsKey($rel)) {
    $arr = @()
    try { $arr = [System.IO.File]::ReadAllLines((Join-Path $script:Stage ($rel.Replace('/', '\')))) } catch { }
    $script:LineCache[$rel] = $arr
  }
  $arr = $script:LineCache[$rel]
  if ($line -gt $arr.Length) { return "" }
  $t = ([string]$arr[$line - 1]).Trim()
  if ($t.Length -gt 240) { $t = $t.Substring(0, 240) + " ..." }
  return $t
}

# A blocking finding of one scan (findings.json item) together with what the AI said about it.
function New-BlockItem([string]$group, $f, $aiMap, [string]$pendingState, $ruleInfo, [string]$root) {
  $file = [string]$f.file
  $line = [int]$f.line
  $rule = [string]$f.rule
  $state = "not_reviewable"
  $verdict = ""
  $confidence = ""
  $reason = ""
  $final = "block"
  if ($f.reviewable -eq $true) {
    $state = $pendingState
    $key = $file + "|" + $line + "|" + $rule
    if ($aiMap.ContainsKey($key)) {
      $a = $aiMap[$key]
      $nm = [regex]::Match([string]$a.Note, '^(\w+)/(\w+): (.*)$')
      if ($a.Cleared) {
        $state = "cleared"
        $final = "cleared"
      } elseif ($nm.Success) {
        $state = "kept"
      } elseif ([string]$a.Note -eq "no valid answer") {
        $state = "no_answer"
      } elseif ([string]$a.Note -eq "call failed") {
        $state = "pending_failed"       # the call that carried this finding failed; other calls may have worked
      } elseif ([string]$a.Note -eq "not reviewed") {
        $state = "not_reviewed"         # the review ended (time limit, Agent failing) before this finding was sent
      }
      if ($nm.Success) {
        $verdict    = $nm.Groups[1].Value
        $confidence = $nm.Groups[2].Value
        $reason     = $nm.Groups[3].Value
      }
    }
  }
  $desc = ""
  $sev  = ""
  if ($ruleInfo.ContainsKey($rule)) { $desc = $ruleInfo[$rule].Desc; $sev = $ruleInfo[$rule].Sev }
  $abs = ""
  if ($root) { $abs = Join-Path $root ($file.Replace('/', '\')) }
  return [ordered]@{
    group = $group; level = "block"; final = $final; file = $file; line = $line; rule = $rule; severity = $sev
    desc = $desc; snippet = [string]$f.snippet; text = ""; abs = $abs; reviewable = ($f.reviewable -eq $true)
    ai_state = $state; ai_verdict = $verdict; ai_confidence = $confidence; ai_reason = $reason
  }
}

function New-WarnItem([string]$group, $w, $ruleInfo, [string]$root) {
  $desc = ""
  $sev  = ""
  if ($ruleInfo.ContainsKey($w.Rule)) { $desc = $ruleInfo[$w.Rule].Desc; $sev = $ruleInfo[$w.Rule].Sev }
  $abs = ""
  if ($root) { $abs = Join-Path $root ([string]$w.File).Replace('/', '\') }
  return [ordered]@{
    group = $group; level = "warn"; final = "warn"; file = [string]$w.File; line = [int]$w.Line; rule = [string]$w.Rule; severity = $sev
    desc = $desc; snippet = ""; text = (Get-LineText ([string]$w.File) ([int]$w.Line)); abs = $abs; reviewable = $false
    ai_state = ""; ai_verdict = ""; ai_confidence = ""; ai_reason = ""
  }
}

# An item of the AI check. $level: "block" or "warn". The note is what the Agent wrote about the line. Where the
# script hid that message (the whole category, or a message about a password or a key) the source line may hold a
# secret value, so it is left out too.
function New-AiCheckItem($x, [string]$level, $ruleInfo, $hideRules, [string]$hiddenText, [string]$root) {
  $rule = [string]$x.Rule
  $desc = ""
  $sev  = ""
  if ($ruleInfo.ContainsKey($rule)) { $desc = $ruleInfo[$rule].Desc; $sev = $ruleInfo[$rule].Sev }
  $text = ""
  $note = [string]$x.Note
  $hidden = $hideRules.ContainsKey($rule)
  if ((-not $hidden) -and $hiddenText -and $note.Contains($hiddenText)) { $hidden = $true }
  if (-not $hidden) { $text = Get-LineText ([string]$x.File) ([int]$x.Line) }
  $abs = ""
  if ($root) { $abs = Join-Path $root ([string]$x.File).Replace('/', '\') }
  return [ordered]@{
    group = "ai"; level = $level; final = $level; file = [string]$x.File; line = [int]$x.Line; rule = $rule; severity = $sev
    desc = $desc; snippet = ""; text = $text; abs = $abs; reviewable = $false
    ai_state = ""; ai_verdict = ""; ai_confidence = ""; ai_reason = ""; note = $note
  }
}

# The blocking findings of one scan: findings.json when it is there, else the report lines (no snippets then).
function Get-BlockFindings([string]$findingsPath, [string]$reportPath) {
  $list = New-Object System.Collections.ArrayList
  if (Test-Path -LiteralPath $findingsPath -PathType Leaf) {
    $doc = Read-JsonText $findingsPath
    foreach ($f in @($doc.findings)) { if ($f) { [void]$list.Add($f) } }
  } else {
    foreach ($r in (Read-FindingLines $reportPath)) {
      [void]$list.Add([pscustomobject]@{ file = $r.File; line = $r.Line; rule = $r.Rule; reviewable = $false; snippet = "" })
    }
  }
  return ,$list
}

function New-Stage([string]$id) {
  return [ordered]@{ id = $id; status = "skip"; reason = ""; detail = ""; blocks = 0; warns = 0; scanned = -1; reviewable = 0; cleared = 0; http = ""; trace = "" }
}

# ================================================================ main
$timer  = [System.Diagnostics.Stopwatch]::StartNew()
$result = [ordered]@{
  ok = $false; verdict = "error"; error_code = ""; error = ""; blocked_at = @(); pending_ai = 0; seconds = 0
  started = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
  tools = [ordered]@{ label = ""; source = "" }
  project = [ordered]@{ name = ""; path = ""; source = ""; config = ""; new_site = $false }
  scope = [ordered]@{ mode = ""; root = ""; branch = ""; base = ""; base_note = ""; file_count = 0; files = @(); untracked = @(); missing = @(); rejected = @() }
  ai = [ordered]@{ wanted = $false; key_source = "" }
  stages = @()
  findings = @()
  ignore = [ordered]@{ secret = "secret-scan:ignore"; quality = "code-quality:ignore" }
}

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
  if (-not $JobDir -or -not (Test-Path -LiteralPath $JobDir -PathType Container)) { throw "job folder not found" }
  $req = Read-JsonText (Join-Path $JobDir "request.json")
  $mode = [string]$req.mode
  $result.scope.mode = $mode
  Write-Log ("[prescan] {0}  mode={1}  user={2}" -f $result.started, $mode, [string]$req.user)

  # ---------------------------------------------------------------- the ci-tools version to use
  $settings = Get-PreScanSettings $SettingsPath
  if ($settings.Error) { Write-Log ("[prescan] WARN: " + $settings.Error) }
  $found = Find-ToolsDir $settings
  if (-not $found.Dir) {
    $result.error_code = "no_tools"
    throw ("no ci-tools folder found; tried: " + (@($found.Tried) -join ", "))
  }
  $tools = Join-Path $JobDir "tools"
  Copy-Item -LiteralPath $found.Dir -Destination $tools -Recurse -Force
  try { Get-ChildItem -LiteralPath $tools -Recurse -File | Unblock-File -ErrorAction SilentlyContinue } catch { }
  $result.tools.label  = [string]$found.Label
  $result.tools.source = [string]$found.Source
  Write-Log ("[prescan] ci-tools: {0} ({1})" -f $found.Label, $found.Source)
  $work = Join-Path $JobDir "work"
  [void](New-Item -ItemType Directory -Path $work -Force)

  # ---------------------------------------------------------------- where the files are
  $root = ""
  $remoteProject = ""
  if ($mode -eq "upload") {
    $script:Stage = Join-Path $JobDir "upload"
  } elseif ($mode -eq "paths") {
    # the repository comes from the paths themselves: the git working copy of the first path that exists
    foreach ($p in @($req.paths)) {
      $t = ([string]$p).Trim().Trim('"')
      if (-not $t -or -not [System.IO.Path]::IsPathRooted($t)) { continue }
      $probe = ""
      if (Test-Path -LiteralPath $t -PathType Container) { $probe = $t }
      elseif (Test-Path -LiteralPath $t -PathType Leaf) { $probe = Split-Path -Parent $t }
      if (-not $probe) { continue }
      $probe = (Resolve-Path -LiteralPath $probe).ProviderPath.TrimEnd('\')
      $top = @(Invoke-GitAt $probe @("rev-parse", "--show-toplevel"))
      if ($script:GitOk -and $top.Count -gt 0 -and $top[0]) {
        $root = ([string]$top[0]).Trim().Replace('/', '\').TrimEnd('\')
        $remoteProject = Get-RemoteProject $root
      } else {
        $root = $probe
        Write-Log ("[prescan] WARN: not a git working copy; paths are taken relative to " + $root + ". Rules that look at the repo path (for example */Areas/*/Services/*.cs) may not apply.")
      }
      break
    }
    if (-not $root) {
      $result.error_code = "no_paths"
      throw "none of the paths exists (full paths are needed)"
    }
    $result.scope.root = $root
  } elseif ($mode -eq "changes") {
    $repo = [string]$req.repo
    if (-not $repo -or -not (Test-Path -LiteralPath $repo -PathType Container)) {
      $result.error_code = "repo_not_found"
      throw ("folder not found: " + $repo)
    }
    $repo = (Resolve-Path -LiteralPath $repo).ProviderPath.TrimEnd('\')
    $top = @(Invoke-GitAt $repo @("rev-parse", "--show-toplevel"))
    if ($script:GitOk -and $top.Count -gt 0 -and $top[0]) {
      $root = ([string]$top[0]).Trim().Replace('/', '\').TrimEnd('\')
      $remoteProject = Get-RemoteProject $root
    } else {
      $result.error_code = "not_git"
      throw ("not a git working copy (or git is not installed): " + $repo)
    }
    $result.scope.root = $root
  } else {
    throw ("unknown mode: " + $mode)
  }

  # the branch, for the settings that name branches (quality_scan_branches, ai_check_branches). Empty = not known
  # here: uploaded files, not a git working copy, or a detached HEAD.
  $refName = ""
  if ($root -and $mode -ne "upload") {
    $rb = @(Invoke-GitAt $root @("rev-parse", "--abbrev-ref", "HEAD"))
    if ($script:GitOk -and $rb.Count -gt 0) { $refName = ([string]$rb[0]).Trim() }
    if ($refName -eq "HEAD") { $refName = "" }
  }
  if ($refName) { $result.scope.branch = $refName }

  # ---------------------------------------------------------------- project settings (same lookup as Run-SecretScan.ps1)
  $candidates = New-Object System.Collections.ArrayList
  $projSource = ""
  $wanted = ([string]$req.project).Trim()
  if ($wanted) {
    $projSource = "page"
    [void]$candidates.Add($wanted)
  } elseif ($remoteProject) {
    $projSource = "remote"
    [void]$candidates.Add($remoteProject)
  }
  if ($candidates.Count -gt 0) {
    $segs = @(([string]$candidates[0]).Split('/') | Where-Object { $_ })
    if ($segs.Count -ge 3) { [void]$candidates.Add(($segs[-2] + "/" + $segs[-1])) }
    if ($segs.Count -ge 2) { [void]$candidates.Add($segs[-1]) }
  }
  $projectsDir = Join-Path $tools "projects"
  $defaultFile = Join-Path $projectsDir "_default.json"
  if (Test-Path -LiteralPath $defaultFile -PathType Leaf) { $script:DefaultCfg = Read-JsonText $defaultFile }
  $cfgSource = "_default.json only"
  foreach ($c in $candidates) {
    if ($c -notmatch '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' -or $c.Contains("..")) { continue }
    $file = Join-Path $projectsDir ($c.Replace('/', '\') + ".json")
    if (Test-Path -LiteralPath $file -PathType Leaf) {
      $script:ProjectCfg = Read-JsonText $file
      $cfgSource = $c + ".json"
      break
    }
  }
  $projName = ""
  if ($candidates.Count -gt 0) { $projName = @(([string]$candidates[0]).Split('/') | Where-Object { $_ })[-1] }
  $isNewSite = $false
  $newSites  = @(Get-SettingList "new_site_projects")
  foreach ($c in $candidates) { if ($newSites -contains $c) { $isNewSite = $true } }
  $result.project.name     = $projName
  $result.project.path     = $(if ($candidates.Count -gt 0) { [string]$candidates[0] } else { "" })
  $result.project.source   = $projSource
  $result.project.config   = $cfgSource
  $result.project.new_site = $isNewSite
  Write-Log ("[prescan] project: {0} (from {1}); settings: {2}; new site: {3}" -f $result.project.path, $projSource, $cfgSource, $isNewSite)

  # ---------------------------------------------------------------- rules, fitted to this project (same as Run-SecretScan.ps1)
  $commonRules = Join-Path $tools "secret-scan-rules.json"
  $rulesPath   = $commonRules
  $secretDoc   = Read-JsonText $commonRules
  $extra = @(Get-SettingList "exclude")
  if ($extra.Count -gt 0) {
    $merged = @(@($secretDoc.exclude | Where-Object { $_ }) + $extra)
    $secretDoc.exclude = $merged
    $rulesPath = Join-Path $work "secret-scan-rules.json"
    [System.IO.File]::WriteAllText($rulesPath, ($secretDoc | ConvertTo-Json -Depth 10), $script:Utf8NoBom)
    Write-Log ("[prescan] {0} project exclude(s) added to the shared rules." -f $extra.Count)
  }
  $ruleInfo = @{}
  foreach ($r in @($secretDoc.rules)) { if ($r -and $r.name) { $ruleInfo[[string]$r.name] = @{ Desc = [string]$r.description; Sev = [string]$r.severity } } }
  if ($secretDoc.ignore_marker) { $result.ignore.secret = [string]$secretDoc.ignore_marker }

  $qualityOn = $true
  if (Test-Setting "quality_scan") { $qualityOn = (([string](Get-Setting "quality_scan")).Trim().ToLowerInvariant() -ne "false") }
  # quality_scan_branches: when it lists anything, CI runs the quality rules only on the branches it names.
  # A branch that is not known here cannot be tested: the rules are run then.
  $qualityOffReason = "off_project"
  if ($qualityOn -and ((Get-RefMatch "quality_scan_branches" $refName) -eq "no")) {
    $qualityOn = $false
    $qualityOffReason = "off_branch"
  }
  $qualityAi = $true
  if (Test-Setting "quality_ai_review") { $qualityAi = (([string](Get-Setting "quality_ai_review")).Trim().ToLowerInvariant() -ne "false") }
  $qualityAiProgram = ([string](Get-Setting "quality_ai_program")).Trim()
  if ($qualityAiProgram -notmatch '^[A-Za-z0-9_-]+$') { $qualityAiProgram = "" }
  # both AI reviews: findings per call and minutes for the whole review (same items, defaults and bounds as
  # Run-SecretScan.ps1). An Invoke-AiReview.ps1 from before these limits existed does not get them.
  $aiReviewBatch   = 8
  $aiReviewMinutes = 3
  $n = 0
  if ((Test-Setting "ai_review_batch_size") -and [int]::TryParse(([string](Get-Setting "ai_review_batch_size")).Trim(), [ref]$n) -and $n -ge 1 -and $n -le 50) { $aiReviewBatch = $n }
  if ((Test-Setting "ai_review_max_minutes") -and [int]::TryParse(([string](Get-Setting "ai_review_max_minutes")).Trim(), [ref]$n) -and $n -ge 1 -and $n -le 30) { $aiReviewMinutes = $n }
  $aiReviewArgs = @()
  try {
    if ([System.IO.File]::ReadAllText((Join-Path $tools "Invoke-AiReview.ps1")) -match '\$BatchSize\b') {
      $aiReviewArgs = @("-BatchSize", [string]$aiReviewBatch, "-MaxMinutes", [string]$aiReviewMinutes)
    }
  } catch { }
  # the AI check in CI: "yes", "off_project" (ai_check is not true), "off_branch" (ai_check_branches) or "unknown"
  # (the list names branches and the branch is not known here). Here it runs when the user ticks it, either way.
  $aiCheckCi = "off_project"
  if ((Test-Setting "ai_check") -and ((([string](Get-Setting "ai_check")).Trim().ToLowerInvariant()) -eq "true")) {
    $aiCheckCi = Get-RefMatch "ai_check_branches" $refName
    if ($aiCheckCi -eq "no") { $aiCheckCi = "off_branch" }
  }
  $aiCheckProgram = ([string](Get-Setting "ai_check_program")).Trim()
  if ($aiCheckProgram -notmatch '^[A-Za-z0-9_-]+$') { $aiCheckProgram = "" }
  Write-Log ("[prescan] branch: {0}; quality rules in CI: {1}; AI check in CI: {2}" -f $(if ($refName) { $refName } else { "(not known)" }), $(if ($qualityOn) { "on" } else { $qualityOffReason }), $aiCheckCi)

  $qualityRules = Join-Path $tools "quality-rules.json"
  $qPath = ""
  $qSkipReason = ""
  $qExcludeAll = @()
  try {
    if (-not (Test-Path -LiteralPath $qualityRules -PathType Leaf)) {
      $qSkipReason = "no_rules_file"
      if (-not $qualityOn) { $qSkipReason = $qualityOffReason }
    } else {
      $qDoc = Read-JsonText $qualityRules
      $active = 0
      foreach ($qr in @($qDoc.rules)) {
        if ($null -eq $qr) { continue }
        if ($qr.name) { $ruleInfo[[string]$qr.name] = @{ Desc = [string]$qr.description; Sev = [string]$qr.severity } }
        # "always": the rule applies to every project and branch, also where the quality rules are switched off
        $use = $true
        if (($qr.new_site -eq $true) -and (-not $isNewSite)) { $use = $false }
        if ((-not $qualityOn) -and ($qr.always -ne $true))   { $use = $false }
        if (-not $use) {
          if ($qr.PSObject.Properties.Name -contains "enabled") { $qr.enabled = $false } else { $qr | Add-Member -NotePropertyName enabled -NotePropertyValue $false }
        }
        if ($qr.enabled -ne $false) { $active++ }
      }
      if ($qDoc.ignore_marker) { $result.ignore.quality = [string]$qDoc.ignore_marker }
      if ($active -eq 0) {
        $qSkipReason = "no_rule_applies"
        if (-not $qualityOn) { $qSkipReason = $qualityOffReason }
      } else {
        $baseSecret = Read-JsonText $commonRules
        $qExcludeAll = @(@($baseSecret.exclude | Where-Object { $_ }) + @($qDoc.exclude | Where-Object { $_ }) + $extra | Select-Object -Unique)
        if ($qDoc.PSObject.Properties.Name -contains "exclude") { $qDoc.exclude = $qExcludeAll } else { $qDoc | Add-Member -NotePropertyName exclude -NotePropertyValue $qExcludeAll }
        $qPath = Join-Path $work "quality-rules.json"
        [System.IO.File]::WriteAllText($qPath, ($qDoc | ConvertTo-Json -Depth 10), $script:Utf8NoBom)
        Write-Log ("[prescan] {0} quality rule(s) apply to this project." -f $active)
        if (-not $qualityOn) { Write-Log "[prescan] the quality rules are off here; only the rules marked 'always' are used (as in CI)." }
      }
    }
  } catch {
    $qPath = ""
    $qSkipReason = "prep_failed"
    Write-Log ("[prescan] WARN: the quality rules could not be prepared: " + $_.Exception.Message)
  }
  # paths that no scan looks at; used only to avoid copying them when a folder is expanded
  $skipPatterns = @(@($secretDoc.exclude | Where-Object { $_ }) + $qExcludeAll | ForEach-Object { ([string]$_).Replace('\', '/') } | Select-Object -Unique)

  # ---------------------------------------------------------------- the file list
  $files     = New-Object System.Collections.ArrayList
  $seenFile  = @{}
  $untracked = New-Object System.Collections.ArrayList
  $rejected  = New-Object System.Collections.ArrayList
  $addFile = {
    param([string]$rel)
    $r = $rel.Trim().Replace('\', '/')
    if ($r -and -not $seenFile.ContainsKey($r.ToLowerInvariant())) {
      $seenFile[$r.ToLowerInvariant()] = $true
      [void]$files.Add($r)
    }
  }

  if ($mode -eq "changes") {
    $br = @(Invoke-GitAt $root @("rev-parse", "--abbrev-ref", "HEAD"))
    $branch = ""
    if ($script:GitOk -and $br.Count -gt 0) { $branch = ([string]$br[0]).Trim() }
    $result.scope.branch = $branch
    $baseSha  = ""
    $baseNote = ""
    $given = ([string]$req.base).Trim()
    if ($given) {
      $v = @(Invoke-GitAt $root @("rev-parse", "--verify", "-q", ($given + "^{commit}")))
      if (-not $script:GitOk -or $v.Count -eq 0) {
        $result.error_code = "bad_base"
        throw ("comparison base not found: " + $given)
      }
      $baseSha  = ([string]$v[0]).Trim()
      $baseNote = "given:" + $given
    } else {
      $remotes = @(Invoke-GitAt $root @("for-each-ref", '--format=%(refname:short)', "refs/remotes/origin") | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
      # 1. the branch is on GitLab already: what is not pushed yet (plus uncommitted changes)
      if ($branch -and $branch -ne "HEAD" -and ($remotes -contains ("origin/" + $branch))) {
        $mb = @(Invoke-GitAt $root @("merge-base", "HEAD", ("origin/" + $branch)))
        if ($script:GitOk -and $mb.Count -gt 0 -and $mb[0]) {
          $baseSha  = ([string]$mb[0]).Trim()
          $baseNote = "remote:origin/" + $branch
        }
      }
      # 2. a branch not pushed yet: the remote branch it most recently diverged from (the CI rule for a new branch)
      if (-not $baseSha) {
        $mainList = @(Get-SettingList "main_branches")
        if ($mainList.Count -eq 0) { $mainList = @("develop", "master") }
        $best = ""
        $bestCount = -1
        $bestIsMain = $false
        foreach ($rbName in $remotes) {
          if ($rbName -eq "origin/HEAD" -or $rbName -eq "origin" -or $rbName -eq ("origin/" + $branch)) { continue }
          $cnt = @(Invoke-GitAt $root @("rev-list", "--count", "HEAD", "--not", $rbName))
          if (-not $script:GitOk -or $cnt.Count -eq 0) { continue }
          $ahead = 0
          if (-not [int]::TryParse(([string]$cnt[0]).Trim(), [ref]$ahead)) { continue }
          $rbIsMain = $mainList -contains ($rbName -replace '^origin/', '')
          if ($bestCount -lt 0 -or $ahead -lt $bestCount -or ($ahead -eq $bestCount -and $rbIsMain -and -not $bestIsMain)) {
            $bestCount = $ahead
            $best = $rbName
            $bestIsMain = $rbIsMain
          }
        }
        if ($best) {
          $mb = @(Invoke-GitAt $root @("merge-base", "HEAD", $best))
          if ($script:GitOk -and $mb.Count -gt 0 -and $mb[0]) {
            $baseSha  = ([string]$mb[0]).Trim()
            $baseNote = "new_branch:" + $best
          }
        }
      }
      if (-not $baseSha) {
        $result.error_code = "no_base"
        throw "no comparison base could be found (no origin branches); enter one on the page, for example origin/develop"
      }
    }
    $result.scope.base      = $baseSha.Substring(0, [Math]::Min(8, $baseSha.Length))
    $result.scope.base_note = $baseNote
    Write-Log ("[prescan] branch {0}; comparing the working copy with {1} ({2})" -f $branch, $result.scope.base, $baseNote)

    $names = @(Invoke-GitAt $root @("diff", "-M", "--name-only", "--diff-filter=ACMR", $baseSha))
    if (-not $script:GitOk) { throw ("git diff against " + $baseSha + " failed") }
    foreach ($n in $names) { & $addFile ([string]$n) }
    if ($req.include_untracked -ne $false) {
      foreach ($n in @(Invoke-GitAt $root @("ls-files", "--others", "--exclude-standard"))) {
        $t = ([string]$n).Trim()
        if ($t) { [void]$untracked.Add($t); & $addFile $t }
      }
    }
  } elseif ($mode -eq "paths") {
    foreach ($p in @($req.paths)) {
      # rejected entries are "<path>|<reason>": relative, outside (another repository / folder), missing
      $t = ([string]$p).Trim().Trim('"')
      if (-not $t) { continue }
      if (-not [System.IO.Path]::IsPathRooted($t)) { [void]$rejected.Add($t + "|relative"); continue }
      $abs = $t
      try { $abs = [System.IO.Path]::GetFullPath($abs).TrimEnd('\') } catch { [void]$rejected.Add($t + "|missing"); continue }
      $inside = ($abs -ieq $root) -or $abs.StartsWith($root + '\', [System.StringComparison]::OrdinalIgnoreCase)
      if (-not $inside) { [void]$rejected.Add($t + "|outside"); continue }
      if (Test-Path -LiteralPath $abs -PathType Leaf) {
        & $addFile $abs.Substring($root.Length).TrimStart('\')
      } elseif (Test-Path -LiteralPath $abs -PathType Container) {
        foreach ($fi in @(Get-ChildItem -LiteralPath $abs -Recurse -File -Force -ErrorAction SilentlyContinue)) {
          $rel = $fi.FullName.Substring($root.Length).TrimStart('\').Replace('\', '/')
          if ($rel -like ".git/*" -or $rel -like "*/.git/*") { continue }
          $skipIt = $false
          foreach ($pat in $skipPatterns) { if ($rel -like $pat) { $skipIt = $true; break } }
          if ($skipIt) { continue }
          & $addFile $rel
          if ($files.Count -gt 20000) { $result.error_code = "too_many_files"; throw "more than 20000 files; choose smaller folders" }
        }
      } else {
        [void]$rejected.Add($t + "|missing")
      }
    }
  } else {
    if (Test-Path -LiteralPath $script:Stage -PathType Container) {
      $stFull = (Resolve-Path -LiteralPath $script:Stage).ProviderPath.TrimEnd('\')
      foreach ($fi in @(Get-ChildItem -LiteralPath $script:Stage -Recurse -File -Force -ErrorAction SilentlyContinue)) {
        & $addFile $fi.FullName.Substring($stFull.Length).TrimStart('\')
      }
    }
  }

  # copy the files to stage\ at their repo paths (upload: they are there already)
  $missing = New-Object System.Collections.ArrayList
  if ($mode -ne "upload") {
    $script:Stage = Join-Path $JobDir "stage"
    [void](New-Item -ItemType Directory -Path $script:Stage -Force)
    $kept = New-Object System.Collections.ArrayList
    foreach ($rel in $files) {
      $src = Join-Path $root ($rel.Replace('/', '\'))
      if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { [void]$missing.Add($rel); continue }
      $dst = Join-Path $script:Stage ($rel.Replace('/', '\'))
      $dstDir = Split-Path -Parent $dst
      if (-not (Test-Path -LiteralPath $dstDir)) { [void](New-Item -ItemType Directory -Path $dstDir -Force) }
      Copy-Item -LiteralPath $src -Destination $dst -Force
      [void]$kept.Add($rel)
    }
    $files = $kept
  }
  $result.scope.file_count = $files.Count
  $result.scope.files      = @($files | Select-Object -First 1000)
  $result.scope.untracked  = $untracked.ToArray()
  $result.scope.missing    = $missing.ToArray()
  $result.scope.rejected   = $rejected.ToArray()
  Write-Log ("[prescan] {0} file(s) to check ({1} untracked, {2} missing, {3} not accepted)" -f $files.Count, $untracked.Count, $missing.Count, $rejected.Count)

  $sRules = New-Stage "secret_rules"
  $sAi    = New-Stage "secret_ai"
  $qRules = New-Stage "quality_rules"
  $qAi    = New-Stage "quality_ai"
  $aChk   = New-Stage "ai_check"
  $aChk["ci"]          = $aiCheckCi      # whether CI runs this stage for this project and branch
  $aChk["files"]       = 0               # source files and lines in scope
  $aChk["lines"]       = 0
  $aChk["max_lines"]   = [int]$settings.AiCheckMaxLines
  $aChk["calls"]       = 0               # calls to the Agent, and how many were answered
  $aChk["answered"]    = 0
  $aChk["not_checked"] = 0               # slices the Agent did not answer (nothing is blocked because of them)
  $aChk["unchecked"]   = @()
  $aChk["demoted"]     = 0               # blocking items shown as warnings because CI does not run this stage here
  $aChk["left_out"]    = 0               # warnings not listed again: a fixed rule reports the same line (covered_by)
  $aChk["seconds"]     = 0               # how long the stage took
  $result.stages = @($sRules, $sAi, $qRules, $qAi, $aChk)
  if ($files.Count -eq 0) {
    $result.ok = $true
    $result.verdict = "pass"
    $result.error_code = "no_files"
    foreach ($st in @($sRules, $sAi, $qRules, $qAi, $aChk)) { $st.reason = "no_files" }
    Write-Log "[prescan] nothing to check."
    return
  }

  # the scanners must never take the job folder for part of some git repository above it
  $env:GIT_CEILING_DIRECTORIES = $JobDir

  # ---------------------------------------------------------------- the Agent (only for the child processes of this run)
  $key = Get-AgentKey $settings
  $aiWanted = [bool]$settings.AiReview -and ($req.ai -ne $false)
  $result.ai.wanted     = $aiWanted
  $result.ai.key_source = (Get-AgentKeySource $settings)
  if ($key) { $env:ERP_AGENT_API_KEY = $key }
  foreach ($n in @($settings.AgentEnv.Keys)) { Set-Item -Path ("env:" + $n) -Value ([string]$settings.AgentEnv[$n]) }
  if (Test-Setting "ai_skill") {
    $env:ERP_AGENT_SKILL         = ([string](Get-Setting "ai_skill")).Trim()
    $env:ERP_AGENT_SKILL_VERSION = ([string](Get-Setting "ai_skill_version")).Trim()
  }
  $env:SCAN_PROJECT_DESCRIPTION = ([string](Get-Setting "description")).Trim()
  if ($projName) { $env:CI_PROJECT_NAME = $projName }
  # the same reasons as the page shows, for a review that is not asked
  $aiBlockedReason = ""
  if (-not $aiWanted) { $aiBlockedReason = "off" } elseif (-not $key) { $aiBlockedReason = "no_key" }

  $scanScript = Join-Path $tools "Scan-Secrets.ps1"
  $aiScript   = Join-Path $tools "Invoke-AiReview.ps1"
  $noBase     = Join-Path $work "no-baseline.txt"
  $items      = New-Object System.Collections.ArrayList

  # ---------------------------------------------------------------- 1. secret rules
  Write-Log ""
  Write-Log "==================== 1. secret rules ===================="
  $sReport = Join-Path $work "report.txt"
  $sFind   = Join-Path $work "findings.json"
  $sWarn   = Join-Path $work "warnings.txt"
  $sInfo   = Join-Path $work "ai-info.txt"
  $run = Invoke-Child $scanScript @("-Root", $script:Stage, "-RulesPath", $rulesPath, "-BaselinePath", $noBase, "-ReportPath", $sReport, "-FindingsPath", $sFind, "-WarningsPath", $sWarn)
  $sCode = $run.Code
  $sRules.scanned = Get-ScannedCount $run.Lines
  $sBlocks = New-Object System.Collections.ArrayList
  $sWarns  = Read-FindingLines $sWarn
  $sRules.warns = $sWarns.Count
  if ($sCode -eq 1) {
    $sBlocks = Get-BlockFindings $sFind $sReport
    $sRules.status = "block"
  } elseif ($sCode -eq 0) {
    $sRules.status = $(if ($sWarns.Count -gt 0) { "warn" } else { "pass" })
  } else {
    $sRules.status = "error"
    $sRules.detail = ("Scan-Secrets.ps1 exit code " + $sCode)
  }
  $sRules.blocks = $sBlocks.Count

  # ---------------------------------------------------------------- 2. secret AI review
  Write-Log ""
  Write-Log "==================== 2. secret AI review ===================="
  $sAiMap = @{}
  $sPending = "pending"
  if ($sCode -ne 1) {
    $sAi.status = "not_needed"
    Write-Log "[prescan] no blocking secret finding; not needed."
  } else {
    $rev = @($sBlocks | Where-Object { $_.reviewable -eq $true }).Count
    $sAi.reviewable = $rev
    if ($rev -eq 0) {
      $sAi.status = "no_reviewable"
      Write-Log "[prescan] no finding comes from a rule that AI may review."
    } elseif ($aiBlockedReason) {
      $sAi.status = $aiBlockedReason
      $sPending = "pending_" + $aiBlockedReason
      Write-Log ("[prescan] AI review not asked: " + $aiBlockedReason)
    } else {
      $a = Invoke-Child $aiScript (@("-FindingsPath", $sFind, "-ReportPath", $sReport, "-InfoPath", $sInfo) + $aiReviewArgs)
      $p = Read-AiOutput $a.Lines
      $sAiMap = $p.Map
      $sAi.http  = $p.Http
      $sAi.trace = $p.Trace
      if ($p.Skip)     { $sAi.status = "skipped"; $sAi.detail = $p.Skip; $sPending = "pending_skipped" }
      elseif ($p.Fail) { $sAi.status = "failed";  $sAi.detail = $p.Fail; $sPending = "pending_failed" }
      else             { $sAi.status = "done"; $sAi.detail = $p.Stop }
      if ($a.Code -eq 0) { $sCode = 0 }
    }
  }
  foreach ($f in $sBlocks) { [void]$items.Add((New-BlockItem "secret" $f $sAiMap $sPending $ruleInfo $root)) }
  $sAi.cleared = @($items | Where-Object { $_.group -eq "secret" -and $_.final -eq "cleared" }).Count
  foreach ($w in $sWarns) { [void]$items.Add((New-WarnItem "secret" $w $ruleInfo $root)) }

  # ---------------------------------------------------------------- 3. quality rules
  Write-Log ""
  Write-Log "==================== 3. quality rules ===================="
  $qCode = -1
  $qBlocks = New-Object System.Collections.ArrayList
  $qWarns  = New-Object System.Collections.ArrayList
  $qReport = Join-Path $work "quality-report.txt"
  $qFind   = Join-Path $work "quality-findings.json"
  $qWarn   = Join-Path $work "quality-warnings.txt"
  if (-not $qPath) {
    $qRules.status = "skip"
    $qRules.reason = $qSkipReason
    Write-Log ("[prescan] quality rules skipped: " + $qSkipReason)
  } elseif ($sCode -ne 0 -and $sCode -ne 1) {
    $qRules.status = "skip"
    $qRules.reason = "secret_error"
    Write-Log "[prescan] the secret scan failed, so the quality rules are not run (as in CI)."
  } else {
    $run = Invoke-Child $scanScript @("-Root", $script:Stage, "-RulesPath", $qPath, "-BaselinePath", $noBase, "-ReportPath", $qReport, "-FindingsPath", $qFind, "-WarningsPath", $qWarn, "-PlainSnippets", "-SnippetContext", "6")
    $qCode = $run.Code
    $qRules.scanned = Get-ScannedCount $run.Lines
    if ($qCode -ne 0 -and $qCode -ne 1) {
      # in CI a quality scan that cannot finish is ignored and never blocks
      $qRules.status = "error"
      $qRules.detail = ("Scan-Secrets.ps1 exit code " + $qCode + "; CI ignores this and does not block")
      $qCode = 0
    } else {
      $qWarns = Read-FindingLines $qWarn
      if ($qCode -eq 1) {
        $qBlocks = Get-BlockFindings $qFind $qReport
        $qRules.status = "block"
      } else {
        $qRules.status = $(if ($qWarns.Count -gt 0) { "warn" } else { "pass" })
      }
    }
    $qRules.blocks = $qBlocks.Count
    $qRules.warns  = $qWarns.Count
  }

  # ---------------------------------------------------------------- 4. quality AI confirmation
  Write-Log ""
  Write-Log "==================== 4. quality AI confirmation ===================="
  $qAiMap = @{}
  $qPending = "pending"
  if ($qCode -ne 1) {
    $qAi.status = "not_needed"
    Write-Log "[prescan] no blocking quality finding; not needed."
  } else {
    $rev = @($qBlocks | Where-Object { $_.reviewable -eq $true }).Count
    $qPrompt = Join-Path $tools "quality-review-prompt.txt"
    $qAi.reviewable = $rev
    if ($rev -eq 0) {
      $qAi.status = "no_reviewable"
      Write-Log "[prescan] no finding comes from a rule that AI may review."
    } elseif ($sCode -ne 0) {
      # CI asks only when the secret rules passed: the result would not change, and these snippets are not masked
      $qAi.status = "secret_blocked"
      $qPending = "pending_secret_blocked"
      Write-Log "[prescan] the secret rules still block, so CI does not ask the AI about quality findings."
    } elseif (-not $qualityAi) {
      $qAi.status = "off_project"
      $qPending = "pending_off_project"
      Write-Log "[prescan] the project settings switch the quality AI confirmation off (quality_ai_review)."
    } elseif ($aiBlockedReason) {
      $qAi.status = $aiBlockedReason
      $qPending = "pending_" + $aiBlockedReason
      Write-Log ("[prescan] AI confirmation not asked: " + $aiBlockedReason)
    } elseif (-not (Test-Path -LiteralPath $qPrompt -PathType Leaf)) {
      $qAi.status = "no_prompt"
      $qPending = "pending_no_prompt"
      Write-Log "[prescan] quality-review-prompt.txt not found; no AI confirmation (as in CI)."
    } else {
      $aiArgs = @("-FindingsPath", $qFind, "-ReportPath", $qReport, "-PromptPath", $qPrompt, "-PromptOnly", "-PositiveVerdict", "violation")
      if ($qualityAiProgram) { $aiArgs += @("-ProgramCode", $qualityAiProgram) }
      $a = Invoke-Child $aiScript ($aiArgs + $aiReviewArgs)
      $p = Read-AiOutput $a.Lines
      $qAiMap = $p.Map
      $qAi.http  = $p.Http
      $qAi.trace = $p.Trace
      if ($p.Skip)     { $qAi.status = "skipped"; $qAi.detail = $p.Skip; $qPending = "pending_skipped" }
      elseif ($p.Fail) { $qAi.status = "failed";  $qAi.detail = $p.Fail; $qPending = "pending_failed" }
      else             { $qAi.status = "done"; $qAi.detail = $p.Stop }
      if ($a.Code -eq 0) { $qCode = 0 }
    }
  }
  foreach ($f in $qBlocks) { [void]$items.Add((New-BlockItem "quality" $f $qAiMap $qPending $ruleInfo $root)) }
  $qAi.cleared = @($items | Where-Object { $_.group -eq "quality" -and $_.final -eq "cleared" }).Count
  foreach ($w in $qWarns) { [void]$items.Add((New-WarnItem "quality" $w $ruleInfo $root)) }

  # ---------------------------------------------------------------- 5. AI check (only when ticked on the page)
  #        Whatever goes wrong in this step, it never blocks and never fails the pre-scan (as in CI).
  Write-Log ""
  Write-Log "==================== 5. AI check ===================="
  try {
    $aiCheckScript = Join-Path $tools "Invoke-AiCodeCheck.ps1"
    $aiCheckRules  = Join-Path $tools "ai-check-rules.json"
    if ($req.ai_check -ne $true) {
      $aChk.reason = "not_asked"
    } elseif (-not [bool]$settings.AiCheck) {
      $aChk.reason = "off_admin"
    } elseif (-not (Test-AiCheckTools $tools)) {
      $aChk.reason = "no_script"
    } elseif (-not [bool]$settings.AiReview) {
      $aChk.reason = "ai_off"
    } elseif (-not $key) {
      $aChk.reason = "no_key"
    } elseif ($sCode -ne 0) {
      # CI runs it only when the secret rules let the job pass: the files go to the Agent as they are, not masked
      $aChk.reason = "secret_blocked"
    } else {
      $acDoc = Read-JsonText $aiCheckRules
      $hideRules = @{}
      $hiddenText = "(not shown)"
      if ($acDoc.texts -and $acDoc.texts.hidden) { $hiddenText = [string]$acDoc.texts.hidden }
      foreach ($ar in @($acDoc.rules)) {
        if ($null -eq $ar -or -not $ar.name) { continue }
        $ruleInfo[[string]$ar.name] = @{ Desc = [string]$ar.description; Sev = [string]$ar.severity }
        if ($ar.hide_message -eq $true) { $hideRules[[string]$ar.name] = $true }
      }
      # the files in scope: the staged files that the secret rules do not exclude (what Scan-Secrets.ps1 hands to
      # CI); of those, the script itself looks only at the file types of ai-check-rules.json (counted here)
      $sExclude  = @($secretDoc.exclude | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace('\', '/') })
      $acPaths   = @($acDoc.paths   | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace('\', '/') })
      if ($acPaths.Count -eq 0) { $acPaths = @("*.cs") }
      $acExclude = @($acDoc.exclude | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace('\', '/') })
      $scope    = New-Object System.Collections.ArrayList
      $srcFiles = 0
      $srcLines = 0
      foreach ($rel in $files) {
        $r = [string]$rel
        $excluded = $false
        foreach ($pat in $sExclude) { if ($r -like $pat) { $excluded = $true; break } }
        if ($excluded) { continue }
        [void]$scope.Add($r)
        $isSrc = $false
        foreach ($pat in $acPaths) { if ($r -like $pat) { $isSrc = $true; break } }
        if ($isSrc) { foreach ($pat in $acExclude) { if ($r -like $pat) { $isSrc = $false; break } } }
        if ($isSrc) {
          try {
            $srcLines += @([System.IO.File]::ReadAllLines((Join-Path $script:Stage ($r.Replace('/', '\'))))).Count
            $srcFiles++
          } catch { }
        }
      }
      $aChk.files = $srcFiles
      $aChk.lines = $srcLines
      $maxLines = [int]$settings.AiCheckMaxLines
      if ($srcFiles -eq 0) {
        $aChk.reason = "no_source"
      } elseif ($maxLines -gt 0 -and $srcLines -gt $maxLines) {
        $aChk.reason = "too_large"
      } else {
        Write-Log ("[prescan] AI check: {0} source file(s), {1} line(s). This can take minutes; the lines below show each answer as it comes." -f $srcFiles, $srcLines)
        $aList   = Join-Path $work "ai-check-files.txt"
        $aReport = Join-Path $work "ai-check-report.txt"
        $aWarnF  = Join-Path $work "ai-check-warnings.txt"
        $aSkipF  = Join-Path $work "ai-check-skipped.txt"
        [System.IO.File]::WriteAllLines($aList, [string[]]$scope.ToArray(), $script:Utf8NoBom)
        $acArgs = @("-Root", $script:Stage, "-FilesPath", $aList, "-ConfigPath", $aiCheckRules, "-ReportPath", $aReport, "-WarningsPath", $aWarnF, "-SkippedPath", $aSkipF, "-NoBlame")
        if ($aiCheckProgram) { $acArgs += @("-ProgramCode", $aiCheckProgram) }
        if ($isNewSite)      { $acArgs += @("-NewSite") }
        # what the fixed rules reported, so that the same line is not listed twice (ci-tools versions that know it)
        if ([System.IO.File]::ReadAllText($aiCheckScript).Contains('$KnownPaths')) {
          $acArgs += @("-KnownPaths", (@($sWarn, $qWarn, $qReport) -join ";"))
        }
        $aTimer = [System.Diagnostics.Stopwatch]::StartNew()
        $run = Invoke-Child $aiCheckScript $acArgs
        $aChk.seconds = [int]$aTimer.Elapsed.TotalSeconds
        $aCode = $run.Code
        $ao = Read-AiCheckOutput $run.Lines
        $aChk.left_out = $ao.LeftOut
        if ($ao.Calls -gt 0) { $aChk.files = $ao.Files; $aChk.lines = $ao.Lines }
        $aChk.calls       = $ao.Calls
        $aChk.answered    = $ao.Answered
        $aChk.not_checked = $ao.Failed
        if ($aCode -ne 0 -and $aCode -ne 1) {
          # in CI an AI check that cannot finish is ignored and never blocks
          $aChk.status = "error"
          $aChk.detail = ("Invoke-AiCodeCheck.ps1 exit code " + $aCode + $(if ($ao.Error) { ": " + $ao.Error } else { "" }))
        } elseif ($ao.Skip) {
          $aChk.status = "skipped"
          $aChk.detail = $ao.Skip
        } elseif ($ao.None) {
          $aChk.reason = "no_source"
        } else {
          $aBlocks = New-Object System.Collections.ArrayList
          if ($aCode -eq 1) { $aBlocks = Read-AiCheckLines $aReport }
          $aWarns = Read-AiCheckLines $aWarnF
          if (Test-Path -LiteralPath $aSkipF -PathType Leaf) {
            $un = @([System.IO.File]::ReadAllLines($aSkipF, [System.Text.Encoding]::UTF8) | Where-Object { $_ })
            $aChk.unchecked = @($un | Select-Object -First 200)
            if ($un.Count -gt $aChk.not_checked) { $aChk.not_checked = $un.Count }
          }
          # where CI does not run this stage, nothing of it can block there: shown as warnings
          $blockLevel = "block"
          if ($aiCheckCi -eq "off_project" -or $aiCheckCi -eq "off_branch") {
            $blockLevel = "warn"
            $aChk.demoted = $aBlocks.Count
          }
          foreach ($x in $aBlocks) { [void]$items.Add((New-AiCheckItem $x $blockLevel $ruleInfo $hideRules $hiddenText $root)) }
          foreach ($x in $aWarns)  { [void]$items.Add((New-AiCheckItem $x "warn" $ruleInfo $hideRules $hiddenText $root)) }
          $aChk.blocks = @($items | Where-Object { $_.group -eq "ai" -and $_.final -eq "block" }).Count
          $aChk.warns  = @($items | Where-Object { $_.group -eq "ai" -and $_.final -eq "warn" }).Count
          if ($aChk.calls -gt 0 -and $aChk.answered -eq 0) { $aChk.status = "no_answer" }
          elseif ($aChk.blocks -gt 0) { $aChk.status = "block" }
          elseif ($aChk.warns -gt 0)  { $aChk.status = "warn" }
          else                        { $aChk.status = "pass" }
        }
      }
    }
    if ($aChk.status -eq "skip") { Write-Log ("[prescan] AI check not run: " + $aChk.reason) }
  } catch {
    $aChk.status = "error"
    $aChk.detail = $_.Exception.Message
    Write-Log ("[prescan] WARN: the AI check failed and is skipped: " + $_.Exception.Message)
  }

  # ---------------------------------------------------------------- verdict (what the CI job would do)
  $result.findings = $items.ToArray()
  $sLeft = @($items | Where-Object { $_.group -eq "secret" -and $_.final -eq "block" }).Count
  $qLeft = @($items | Where-Object { $_.group -eq "quality" -and $_.final -eq "block" }).Count
  $aLeft = @($items | Where-Object { $_.group -eq "ai" -and $_.final -eq "block" }).Count
  # still blocking here, but the CI would ask the AI about them (not asked here, or the call failed): they may be cleared there
  $result.pending_ai = @($items | Where-Object { $_.final -eq "block" -and (@("pending_off", "pending_no_key", "pending_failed", "no_answer") -contains [string]$_.ai_state) }).Count
  $at = New-Object System.Collections.ArrayList
  if ($sRules.status -eq "error") {
    # in CI a secret scan that cannot finish fails the job
    $result.verdict    = "error"
    $result.error_code = "secret_scan_failed"
    $result.error      = $sRules.detail
    [void]$at.Add("secret")
  } else {
    if ($sLeft -gt 0) { [void]$at.Add("secret") }
    if ($qLeft -gt 0) { [void]$at.Add("quality") }
    if ($aLeft -gt 0) { [void]$at.Add("ai") }
    $result.verdict = $(if ($at.Count -gt 0) { "blocked" } else { "pass" })
  }
  $result.blocked_at = $at.ToArray()
  $result.ok = $true
  Write-Log ""
  Write-Log ("[prescan] verdict: {0}  (secret still blocking {1}, quality still blocking {2}, AI check blocking {3})" -f $result.verdict, $sLeft, $qLeft, $aLeft)
}
catch {
  if (-not $result.error_code) { $result.error_code = "failed" }
  $result.error   = $_.Exception.Message
  $result.verdict = "error"
  Write-Log ("[prescan] ERROR: " + $_.Exception.Message)
}
finally {
  $result.seconds = [int]$timer.Elapsed.TotalSeconds
  $out = Join-Path $JobDir "result.json"
  $tmp = Join-Path $JobDir "result.tmp"
  try {
    [System.IO.File]::WriteAllText($tmp, (ConvertTo-Json -Depth 8 -InputObject $result), $script:Utf8NoBom)
    Move-Item -LiteralPath $tmp -Destination $out -Force
  } catch {
    $msg = ($_.Exception.Message -replace '[\\"]', ' ')
    [System.IO.File]::WriteAllText($out, ('{"ok":false,"verdict":"error","error_code":"result_write","error":"' + $msg + '"}'), $script:Utf8NoBom)
  }
}
exit 0
