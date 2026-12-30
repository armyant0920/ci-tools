# Scan-Secrets.ps1 - hardcoded secret scanner for CI (Windows PowerShell 3.0+, no dependencies)
#
# Rules and settings live in secret-scan-rules.json (same folder). This script contains no rules.
#
# Two modes:
#   -Diff      (what CI uses) checks only the lines added or modified since the last commit that passed on this
#              branch. That commit is remembered on the Runner host and moves forward only with -MarkPassed, so a
#              blocked change stays in scope until it is fixed. A branch seen for the first time is compared with
#              the branch it most recently diverged from. No baseline file is involved.
#   full scan  (no -Diff) checks every tracked file; meant for a periodic audit. Uses the baseline file.
#
#   -WholeFiles (with -Diff; what CI uses) the same set of files, but every line of them is checked, not only the
#              changed lines. Old findings in a file you touch therefore block too, until they are fixed.
#
# The same script runs the maintainability rules: Run-SecretScan.ps1 calls it a second time with quality-rules.json.
# Options that the quality rules use (all optional; the secret rules do not use them):
#   rule "paths" / "skip_paths"    wildcards (relative to the repo root, separator /): the rule looks only at files
#                                  matching one of "paths", and never at files matching "skip_paths"
#   rule "skip_if_file"            a regex; when the content of a file matches it, the rule does not apply to that file
#   rule "skip_name"               a regex; a hit is dropped when the name the value is assigned to matches it
#   rule "label_name" + "label_value"  two regexes; when the name matches "label_name" (tokenFieldName, passwordParam:
#                                  usually a label, not the secret), the hit counts only if the value matches "label_value"
#   file "comment_line_pattern"    a regex; a hit on a line that matches it (a comment line) is dropped, unless the
#                                  rule says "in_comments": true
#   file "fix_hint"                the text printed after the blocking findings instead of the secret-scan hint
#   -PlainSnippets                 the snippets written with -FindingsPath are not masked (never use it with the
#                                  secret rules); -SnippetContext <n> = lines before and after the hit (default 2)
#
# Usage (at repo root):
#   powershell -ExecutionPolicy Bypass -File ci\Scan-Secrets.ps1 -Diff -BaseCommit origin/develop   my changes vs develop
#   powershell -ExecutionPolicy Bypass -File ci\Scan-Secrets.ps1                    full scan, exit 1 on new blocking findings
#   powershell -ExecutionPolicy Bypass -File ci\Scan-Secrets.ps1 -UpdateBaseline    full scan: accept all current findings
#   powershell -ExecutionPolicy Bypass -File ci\Scan-Secrets.ps1 -Root C:\temp\x    full scan of another folder
#
# CI adds  -ReportPath <txt>  (blocking findings, one per line),  -FindingsPath <json>  (the same findings
# with masked snippets, input for Invoke-AiReview.ps1) and  -WarningsPath <txt>  (warning-level findings, one per
# line; they never block, the job mails them), and calls  -MarkPassed  once the job has passed.
# With  -RangesPath <txt>  (-Diff only) it writes which lines of which file changed since the base commit: the AI check looks at
# those parts first.
# With  -FilesPath <txt>  (-Diff only) it also writes the files that were in scope, one path per line (relative to
# the repo root, excluded files left out): the list of files Invoke-AiCodeCheck.ps1 sends to the Agent.
#
# Settings for -Diff (GitLab Secret Variables, all optional):
#   SCAN_MAIN_BRANCHES       long-lived branches, separated by ; or ,  (default: develop;master). Seen for the
#                            first time, they are compared with their previous commit, not with another branch.
#   SECRET_SCAN_STATE_DIR    folder on the Runner host for state files (default: <temp>\secret-scan-state)
#
# Suppress:
#   one line     put  secret-scan:ignore  in a comment on that line
#   files/dirs   add a wildcard to "exclude" in secret-scan-rules.json
#   full scan    -UpdateBaseline writes secret-scan-baseline.txt (a clean-up list of legacy findings)
#
# Notes:
#   - Prints file:line and rule name only. Secret values never reach the job log.
#   - Looks at the files as they are in this commit, not at git history: a value added and removed again
#     inside the same push is not seen.
#   - Keep this file ASCII-only: PowerShell 5.1 reads a BOM-less .ps1 as ANSI (Big5 on zh-TW).
#     The JSON rules file is read as UTF-8 and may contain Chinese.
#
# Exit code: 0 = no new blocking findings, 1 = new blocking findings, 2 = script or rules-file error,
#            3 = (-Diff, branches only) this commit is older than the last one that passed on this branch: an old
#                pipeline was run again. Its content is part of the newer one already; nothing is checked.

param(
  [string]$Root = "",
  [string]$RulesPath = "",
  [string]$BaselinePath = "",
  [string]$ReportPath = "",
  [string]$FindingsPath = "",
  [string]$WarningsPath = "",
  [string]$FilesPath = "",
  [string]$RangesPath = "",
  [switch]$UpdateBaseline,
  [switch]$Diff,
  [switch]$WholeFiles,
  [string]$BaseCommit = "",
  [switch]$MarkPassed,
  [switch]$PlainSnippets,
  [int]$SnippetContext = 2
)

$ErrorActionPreference = "Stop"
$scriptPath = $MyInvocation.MyCommand.Path
$sha256     = New-Object System.Security.Cryptography.SHA256CryptoServiceProvider
$utf8NoBom  = New-Object System.Text.UTF8Encoding -ArgumentList $false

function Get-LineHash([string]$s) {
  $bytes = $sha256.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($s))
  return [System.BitConverter]::ToString($bytes).Replace("-", "").Substring(0, 16).ToLowerInvariant()
}

# Compiled regexes cost a little at start-up and run faster over thousands of files.
function New-Rx([string]$pattern) {
  return New-Object System.Text.RegularExpressions.Regex -ArgumentList $pattern, ([System.Text.RegularExpressions.RegexOptions]::Compiled)
}

# "Shape" of a value without its content: a = lower case, A = upper case, 9 = digit, ? = non-ASCII, symbols kept.
function Get-Shape([string]$s) {
  $t = $s -creplace '[a-z]', 'a' -creplace '[A-Z]', 'A' -creplace '[0-9]', '9' -creplace '[^\x20-\x7E]', '?'
  if ($t.Length -gt 40) { $t = $t.Substring(0, 40) + "..." }
  return $t
}

# Runs git in the repository and returns its output lines. $script:GitOk tells whether git succeeded.
function Invoke-Git([string[]]$gitArgs) {
  $script:GitOk = $false
  $ErrorActionPreference = "Continue"     # local to this function: text on git's stderr must not throw
  Push-Location -LiteralPath $script:RepoDir
  try {
    $o = & git -c core.quotepath=false @gitArgs 2>$null
    if ($LASTEXITCODE -eq 0) { $script:GitOk = $true }
    if ($null -eq $o) { return }
    return $o
  } catch {
    return
  } finally {
    Pop-Location
  }
}

# Folder on the Runner host (outside the repo) where the last passed commit of each branch is remembered.
function Get-StateDir {
  $rootDir = [string]$env:SECRET_SCAN_STATE_DIR
  if (-not $rootDir) { $rootDir = Join-Path ([System.IO.Path]::GetTempPath()) "secret-scan-state" }
  $dir = Join-Path $rootDir ("project-" + (([string]$env:CI_PROJECT_ID) -replace '[^A-Za-z0-9_.-]', '_'))
  if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
  return $dir
}

# True when rule $r applies to the repo-relative path $rel ("paths" / "skip_paths" of the rule).
function Test-RulePath($r, [string]$rel) {
  if ($r.Paths.Count -gt 0) {
    $ok = $false
    foreach ($p in $r.Paths) { if ($rel -like $p) { $ok = $true; break } }
    if (-not $ok) { return $false }
  }
  foreach ($p in $r.SkipPaths) { if ($rel -like $p) { return $false } }
  return $true
}

# One record per branch; all tags share a single record.
function Get-RefKey {
  if ($env:CI_COMMIT_TAG) { return "tags" }
  return ("branch-" + (([string]$env:CI_COMMIT_REF_NAME) -replace '[^A-Za-z0-9_.-]', '_'))
}

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  # ---------------------------------------------------------------- paths
  $scriptDir = Split-Path -Parent $scriptPath
  if (-not $Root) { $Root = Split-Path -Parent $scriptDir }
  $Root = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\', '/')
  if (-not $RulesPath)    { $RulesPath    = Join-Path $scriptDir "secret-scan-rules.json" }
  if (-not $BaselinePath) { $BaselinePath = Join-Path $scriptDir "secret-scan-baseline.txt" }
  $RulesPath    = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RulesPath)
  $BaselinePath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BaselinePath)
  if ($ReportPath) {
    $ReportPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath)
    if (Test-Path -LiteralPath $ReportPath) { Remove-Item -LiteralPath $ReportPath -Force }
  }
  if ($FindingsPath) {
    $FindingsPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FindingsPath)
    if (Test-Path -LiteralPath $FindingsPath) { Remove-Item -LiteralPath $FindingsPath -Force }
  }
  if ($WarningsPath) {
    $WarningsPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($WarningsPath)
    if (Test-Path -LiteralPath $WarningsPath) { Remove-Item -LiteralPath $WarningsPath -Force }
  }
  if ($FilesPath) {
    $FilesPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FilesPath)
    if (Test-Path -LiteralPath $FilesPath) { Remove-Item -LiteralPath $FilesPath -Force }
  }
  if ($RangesPath) {
    $RangesPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($RangesPath)
    if (Test-Path -LiteralPath $RangesPath) { Remove-Item -LiteralPath $RangesPath -Force }
  }
  # the scanner's own files are never scanned
  $selfNames = @([System.IO.Path]::GetFileName($scriptPath),
                 [System.IO.Path]::GetFileName($RulesPath),
                 [System.IO.Path]::GetFileName($BaselinePath))
  $script:RepoDir = $Root

  # ---------------------------------------------------------------- -MarkPassed: remember this commit as the last one that passed
  if ($MarkPassed) {
    if (-not $env:CI_PROJECT_ID -or -not $env:CI_COMMIT_SHA -or -not $env:CI_COMMIT_REF_NAME) {
      Write-Host "[secret-scan] -MarkPassed only works inside GitLab CI; nothing recorded."
      exit 0
    }
    $stateDir = Get-StateDir
    $passedSha = [string]$env:CI_COMMIT_SHA
    [System.IO.File]::WriteAllText((Join-Path $stateDir ("base-" + (Get-RefKey) + ".txt")), $passedSha)

    # forget branches that have not been seen for a long time
    $limit = (Get-Date).AddDays(-180)
    Get-ChildItem -LiteralPath $stateDir -Filter "base-*.txt" -ErrorAction SilentlyContinue |
      Where-Object { $_.LastWriteTime -lt $limit } |
      ForEach-Object { Remove-Item -LiteralPath $_.FullName -Force -ErrorAction SilentlyContinue }

    if ($passedSha.Length -gt 8) { $passedSha = $passedSha.Substring(0, 8) }
    Write-Host ("[secret-scan] recorded {0} as the last passed commit of '{1}'." -f $passedSha, $env:CI_COMMIT_REF_NAME)
    exit 0
  }

  # ---------------------------------------------------------------- -Diff: only what changed since the last passed commit
  # $changedRanges stays $null for a full scan. In diff mode it maps a path to the list of
  # (first line, last line) ranges that were added or modified.
  $changedRanges = $null
  $changedFiles  = @()
  $touched       = @{}       # -RangesPath: the same, plus the lines around a place where lines were only removed
  if ($Diff -and -not $UpdateBaseline) {
    $base = ""
    $baseNote = ""
    if ($BaseCommit) {
      $base = $BaseCommit
      $baseNote = "given with -BaseCommit"
    } elseif ($env:CI_PROJECT_ID -and $env:CI_COMMIT_REF_NAME) {
      $ref = [string]$env:CI_COMMIT_REF_NAME

      # 1. the last passed commit recorded for this branch
      $stateFile = Join-Path (Get-StateDir) ("base-" + (Get-RefKey) + ".txt")
      if (Test-Path -LiteralPath $stateFile -PathType Leaf) {
        $rec = ([System.IO.File]::ReadAllText($stateFile)).Trim()
        if ($rec -match '^[0-9a-f]{40}$') {
          [void]@(Invoke-Git @("cat-file", "-e", ($rec + "^{commit}")))
          if ($script:GitOk) { $base = $rec; $baseNote = "last passed commit of this branch" }
        }
      }

      # an old pipeline of this branch that is run again: comparing backwards would report what was fixed since, and
      # letting it pass would deploy old code. Not for tags: an older commit may be tagged on purpose, to go back to it.
      if ($base -and -not $env:CI_COMMIT_TAG) {
        $headSha = @(Invoke-Git @("rev-parse", "HEAD"))
        if ($script:GitOk -and $headSha.Count -gt 0 -and (([string]$headSha[0]).Trim() -ne $base)) {
          [void]@(Invoke-Git @("merge-base", "--is-ancestor", "HEAD", $base))
          if ($script:GitOk) {
            Write-Host ("[secret-scan] this commit ({0}) is older than the last one that passed on '{1}' ({2}). It is replaced already; run the newest pipeline instead." -f ([string]$headSha[0]).Substring(0, 8), $ref, $base.Substring(0, 8))
            exit 3
          }
        }
      }

      # 2. a branch seen for the first time: compare with the branch it most recently diverged from,
      #    i.e. the remote branch that leaves the fewest commits unique to this one
      if (-not $base -and -not $env:CI_COMMIT_TAG) {
        $mains = [string]$env:SCAN_MAIN_BRANCHES
        if (-not $mains) { $mains = "develop;master" }
        $mainList = @($mains -split "[;,]" | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if ($mainList -notcontains $ref) {
          $own = "origin/" + $ref
          $best = ""
          $bestCount = -1
          $bestIsMain = $false
          foreach ($rb in @(Invoke-Git @("for-each-ref", '--format=%(refname:short)', "refs/remotes/origin"))) {
            $rbName = ([string]$rb).Trim()
            if (-not $rbName -or $rbName -eq $own -or $rbName -eq "origin/HEAD" -or $rbName -eq "origin") { continue }
            $cnt = @(Invoke-Git @("rev-list", "--count", "HEAD", "--not", $rbName))
            if (-not $script:GitOk -or $cnt.Count -eq 0) { continue }
            $ahead = 0
            if (-not [int]::TryParse(([string]$cnt[0]).Trim(), [ref]$ahead)) { continue }
            # on a tie, prefer a main branch (develop / master) over another feature branch
            $rbIsMain = $mainList -contains ($rbName -replace '^origin/', '')
            if ($bestCount -lt 0 -or $ahead -lt $bestCount -or ($ahead -eq $bestCount -and $rbIsMain -and -not $bestIsMain)) {
              $bestCount = $ahead
              $best = $rbName
              $bestIsMain = $rbIsMain
            }
          }
          if ($best) {
            $mb = @(Invoke-Git @("merge-base", "HEAD", $best))
            if ($script:GitOk -and $mb.Count -gt 0 -and $mb[0]) {
              $base = ([string]$mb[0]).Trim()
              $baseNote = "new branch, compared with " + $best
            }
          }
        }
      }

      # 3. otherwise the previous commit (for a merge commit: everything the merge brought in)
      if (-not $base) {
        $prev = @(Invoke-Git @("rev-parse", "--verify", "-q", "HEAD~1"))
        if ($script:GitOk -and $prev.Count -gt 0 -and $prev[0]) {
          $base = ([string]$prev[0]).Trim()
          $baseNote = "previous commit, no record for this branch yet"
        }
      }
    }

    if (-not $base) {
      Write-Host "[secret-scan] diff mode: no base commit could be determined; doing a full scan instead."
    } else {
      $names   = @(Invoke-Git @("diff", "-M", "--name-only", "--diff-filter=ACMR", $base, "HEAD"))
      $namesOk = $script:GitOk
      $patch   = @(Invoke-Git @("diff", "-M", "-U0", "--diff-filter=ACMR", $base, "HEAD"))
      if (-not $namesOk -or -not $script:GitOk) { throw ("git diff against " + $base + " failed") }

      $changedFiles  = @($names | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
      $changedRanges = @{}
      $cur = ""
      $inHeader = $false
      foreach ($pl in $patch) {
        $s = [string]$pl
        if ($s.StartsWith("diff --git ")) { $inHeader = $true; $cur = ""; continue }
        if ($inHeader -and $s.StartsWith("+++ ")) {
          # "+++ b/<path>"; git adds a trailing tab when the path has spaces and quotes unusual paths
          if ($s.StartsWith("+++ b/")) {
            $cur = $s.Substring(6).TrimEnd([char]9)
          } elseif ($s.StartsWith('+++ "b/')) {
            $cur = $s.Substring(7).TrimEnd([char]9).TrimEnd('"').Replace('\"', '"').Replace('\\', '\')
          }
          continue
        }
        if ($s.StartsWith("@@")) {
          # "@@ -a,b +c,d @@": lines c .. c+d-1 of the new file were added or modified (d = 0: only deletions)
          $inHeader = $false
          $hm = [regex]::Match($s, '^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@')
          if ($hm.Success -and $cur) {
            $first = [int]$hm.Groups[1].Value
            $count = 1
            if ($hm.Groups[2].Success) { $count = [int]$hm.Groups[2].Value }
            $end = $first + $count - 1
            if ($count -eq 0) { $end = $first + 1 }
            if (-not $touched.ContainsKey($cur)) { $touched[$cur] = New-Object System.Collections.ArrayList }
            [void]$touched[$cur].Add(("{0}-{1}" -f $first, $end))
            if ($count -gt 0) {
              if (-not $changedRanges.ContainsKey($cur)) { $changedRanges[$cur] = New-Object System.Collections.ArrayList }
              [void]$changedRanges[$cur].Add(@($first, ($first + $count - 1)))
            }
          }
        }
      }

      $shortBase = $base
      if ($shortBase.Length -gt 12) { $shortBase = $shortBase.Substring(0, 8) }
      $scope = "changed lines only"
      if ($WholeFiles) { $scope = "whole files" }
      Write-Host ("[secret-scan] diff mode: {0} changed file(s) since {1} ({2}); checking {3}." -f $changedFiles.Count, $shortBase, $baseNote, $scope)
      if ($changedFiles.Count -eq 0) {
        Write-Host "[secret-scan] nothing changed, nothing to check."
        exit 0
      }
    }
  }

  # ---------------------------------------------------------------- rules file
  if (-not (Test-Path -LiteralPath $RulesPath -PathType Leaf)) { throw ("rules file not found: " + $RulesPath) }
  $cfg = [System.IO.File]::ReadAllText($RulesPath) | ConvertFrom-Json

  $ignoreMarker = "secret-scan:ignore"
  if ($cfg.ignore_marker) { $ignoreMarker = [string]$cfg.ignore_marker }
  $maxBytes = 1024 * 1024
  if ($cfg.max_file_size_kb) { $maxBytes = [int]$cfg.max_file_size_kb * 1024 }
  $exclude  = @($cfg.exclude | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace('\', '/') })
  $blockSev = @($cfg.block_severity | Where-Object { $_ })
  $placeholder = $null
  if ($cfg.placeholder_pattern) { $placeholder = New-Rx ([string]$cfg.placeholder_pattern) }
  # "comment_line_pattern": a hit on a line matching it is dropped (unless the rule says "in_comments": true)
  $commentRx = $null
  if ($cfg.comment_line_pattern) {
    try { $commentRx = New-Rx ([string]$cfg.comment_line_pattern) } catch { throw ("comment_line_pattern: " + $_.Exception.Message) }
  }
  # lines of context in the snippets, before and after the hit
  $ctxLines = $SnippetContext
  if ($ctxLines -lt 0)  { $ctxLines = 0 }
  if ($ctxLines -gt 20) { $ctxLines = 20 }

  # Compile the enabled rules. A broken rule stops the scan (exit 2) instead of being skipped silently.
  $blockRules = New-Object System.Collections.ArrayList
  $warnRules  = New-Object System.Collections.ArrayList
  foreach ($d in @($cfg.rules)) {
    if ($null -eq $d -or $d.enabled -eq $false) { continue }
    $ruleName = [string]$d.name
    if (-not $ruleName) { throw "a rule has no name" }
    $ruleType = "regex"
    if ($d.type) { $ruleType = ([string]$d.type).ToLowerInvariant() }

    $rule = @{ Id = $ruleName; Type = $ruleType; Rx = $null; Ctx = $null; Skip = $null; Ext = @(); Names = @(); Block = $true; Review = $false; SelfNamed = $false;
               Paths = @(); SkipPaths = @(); SkipFile = $null; InComments = $false;
               SkipName = $null; LabelName = $null; LabelValue = $null }
    # "paths" / "skip_paths": wildcards that limit the files this rule looks at
    $rule.Paths     = @($d.paths      | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace('\', '/') })
    $rule.SkipPaths = @($d.skip_paths | Where-Object { $_ } | ForEach-Object { ([string]$_).Replace('\', '/') })
    # "in_comments": true keeps the hits of this rule on comment lines (see comment_line_pattern)
    if ($d.in_comments -eq $true) { $rule.InComments = $true }
    # "ai_review": true marks a rule whose findings the AI reviewer is allowed to clear
    if ($d.ai_review -eq $true) { $rule.Review = $true }
    # "skip_self_named": true drops a hit whose value is identical to the name it is assigned to
    if ($d.skip_self_named -eq $true) { $rule.SelfNamed = $true }
    try {
      # "skip_if_file": the rule does not apply to a file whose content matches this regex
      if ($d.skip_if_file) { $rule.SkipFile = New-Rx ([string]$d.skip_if_file) }
      # "skip_name", "label_name" + "label_value": decide by the name the value is assigned to
      if ($d.skip_name) { $rule.SkipName = New-Rx ([string]$d.skip_name) }
      if ($d.label_name) {
        if (-not $d.label_value) { throw "label_name needs label_value" }
        $rule.LabelName  = New-Rx ([string]$d.label_name)
        $rule.LabelValue = New-Rx ([string]$d.label_value)
      }
      if ($ruleType -eq "regex") {
        if (-not $d.pattern) { throw "pattern is empty" }
        $rule.Rx = New-Rx ([string]$d.pattern)
        if ($d.context) { $rule.Ctx  = New-Rx ([string]$d.context) }
        if ($d.skip)    { $rule.Skip = New-Rx ([string]$d.skip) }
      } elseif ($ruleType -eq "keyword_list") {
        $words = @($d.keywords | Where-Object { $_ } | ForEach-Object { [regex]::Escape([string]$_) })
        if ($words.Count -eq 0) { throw "keywords is empty" }
        $pat = '(?:' + ($words -join '|') + ')'
        if ($d.match_whole_word) { $pat = '(?<!\w)' + $pat + '(?!\w)' }
        $rule.Rx = New-Rx ('(?i)' + $pat)
      } elseif ($ruleType -eq "file_name") {
        $rule.Ext   = @($d.extensions | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() })
        $rule.Names = @($d.names      | Where-Object { $_ } | ForEach-Object { ([string]$_).ToLowerInvariant() })
      } else {
        throw ("unknown type '" + $ruleType + "'")
      }
    } catch {
      throw ("rule '{0}': {1}" -f $ruleName, $_.Exception.Message)
    }

    # severity listed in block_severity -> blocks the pipeline; otherwise warning only
    $rule.Block = ($blockSev.Count -eq 0) -or ($blockSev -contains [string]$d.severity)
    if ($rule.Block) { [void]$blockRules.Add($rule) } else { [void]$warnRules.Add($rule) }
  }
  # blocking rules first: when two rules hit the same line, the first one is reported
  $rules = @($blockRules) + @($warnRules)
  if ($rules.Count -eq 0) { throw "no enabled rules in the rules file" }

  $binaryExt = @('.dll', '.exe', '.pdb', '.obj', '.lib', '.snk', '.cache', '.suo',
                 '.png', '.jpg', '.jpeg', '.gif', '.bmp', '.ico', '.webp', '.tif', '.tiff', '.psd',
                 '.woff', '.woff2', '.ttf', '.eot', '.otf',
                 '.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx',
                 '.zip', '.7z', '.rar', '.gz', '.tar', '.nupkg',
                 '.mp3', '.mp4', '.avi', '.mov', '.wav', '.swf',
                 '.mdf', '.ldf', '.bak', '.rpt', '.frx')

  # ---------------------------------------------------------------- baseline (full scan only)
  $baseline = @{}
  if (($null -eq $changedRanges) -and (Test-Path -LiteralPath $BaselinePath -PathType Leaf)) {
    foreach ($ln in [System.IO.File]::ReadAllLines($BaselinePath)) {
      $t = $ln.Trim()
      if ($t -eq "" -or $t.StartsWith("#")) { continue }
      $p = $t.Split('|')
      if ($p.Length -ge 2) {
        $baseline[("{0}|{1}" -f $p[0].Trim(), $p[1].Trim()).ToLowerInvariant()] = $true
      }
    }
  }

  # ---------------------------------------------------------------- file list
  $files = $null
  if ($null -ne $changedRanges) {
    # diff mode: only the files this change touched
    $files = $changedFiles
  } else {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    Push-Location -LiteralPath $Root
    try {
      $gitOut = & git -c core.quotepath=false ls-files 2>$null
      if ($LASTEXITCODE -eq 0 -and $gitOut) { $files = @($gitOut) }
    } catch {
      $files = $null
    } finally {
      Pop-Location
      $ErrorActionPreference = $eap
    }
    if ($null -eq $files) {
      Write-Host "[secret-scan] git ls-files unavailable; walking the directory instead."
      $files = @(Get-ChildItem -LiteralPath $Root -Recurse -File -Force |
                 ForEach-Object { $_.FullName.Substring($Root.Length).TrimStart('\', '/') })
    }
  }

  # ---------------------------------------------------------------- scan
  $findings = New-Object System.Collections.ArrayList
  $seen     = @{}
  $scanned  = 0
  $inScope  = New-Object System.Collections.ArrayList     # -FilesPath: the changed files that are not excluded
  $visited  = 0
  $timer    = [System.Diagnostics.Stopwatch]::StartNew()
  Write-Host ("[secret-scan] scanning {0} file(s) under {1} ..." -f $files.Count, $Root)

  foreach ($f in $files) {
    # results are printed after the whole scan, so show that it is still running
    $visited++
    if (($visited % 500) -eq 0) { Write-Host ("[secret-scan]   {0} / {1}" -f $visited, $files.Count) }

    $rel = ([string]$f).Trim().Replace('\', '/')
    if (-not $rel) { continue }

    $skip = $false
    foreach ($pat in $exclude) { if ($rel -like $pat) { $skip = $true; break } }
    if ($skip) { continue }

    $full = Join-Path $Root ($rel.Replace('/', '\'))
    if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { continue }

    $name  = [System.IO.Path]::GetFileName($rel)
    $lname = $name.ToLowerInvariant()
    $ext   = [System.IO.Path]::GetExtension($rel).ToLowerInvariant()
    if ($selfNames -contains $name) { continue }
    if ($FilesPath -and ($null -ne $changedRanges)) { [void]$inScope.Add($rel) }

    # file_name rules: flagged by name alone, content is not read
    $byName = $false
    foreach ($r in $rules) {
      if ($r.Type -ne "file_name") { continue }
      if (-not (Test-RulePath $r $rel)) { continue }
      if (($r.Ext -contains $ext) -or ($r.Names -contains $lname)) {
        $key = ("{0}|{1}" -f $rel, (Get-LineHash "file_name")).ToLowerInvariant()
        [void]$findings.Add((New-Object PSObject -Property @{ Path = $rel; Line = 0; Rule = $r.Id; Block = $r.Block; Key = $key;
                                                              Review = $false; ValLen = 0; ValShape = ""; Snippet = ""; Who = "" }))
        $byName = $true
        break
      }
    }
    if ($byName) { continue }

    if ($binaryExt -contains $ext) { continue }
    $info = New-Object System.IO.FileInfo -ArgumentList $full
    if ($info.Length -gt $maxBytes) { continue }
    $text = [System.IO.File]::ReadAllText($full)
    if ($text.IndexOf([char]0) -ge 0) { continue }
    $scanned++

    # used only with -FindingsPath: where every candidate value sits in this file, and this file's new blocking findings
    $spans   = New-Object System.Collections.ArrayList
    $fileNew = New-Object System.Collections.ArrayList

    foreach ($r in $rules) {
      if ($null -eq $r.Rx) { continue }
      if (-not (Test-RulePath $r $rel)) { continue }
      if ($r.SkipFile -and $r.SkipFile.IsMatch($text)) { continue }
      foreach ($m in $r.Rx.Matches($text)) {
        $idx = $m.Index
        $valStart = $m.Index
        $valText  = $m.Value
        $g = $m.Groups["secret"]
        if ($g.Success) {
          if ($placeholder -and $placeholder.IsMatch($g.Value)) { continue }
          if ($r.Skip -and $r.Skip.IsMatch($g.Value)) { continue }
          if ($r.SelfNamed -or $r.SkipName -or $r.LabelName) {
            # the whole identifier around the start of the match (the pattern starts inside the name)
            $na = $m.Index
            while ($na -gt 0 -and ([char]::IsLetterOrDigit($text[$na - 1]) -or $text[$na - 1] -eq '_')) { $na-- }
            $nb = $m.Index
            while ($nb -lt $text.Length -and ([char]::IsLetterOrDigit($text[$nb]) -or $text[$nb] -eq '_')) { $nb++ }
            $nameText = $text.Substring($na, $nb - $na)
            if ($r.SelfNamed -and ($nameText -eq $g.Value)) { continue }
            if ($r.SkipName -and $r.SkipName.IsMatch($nameText)) { continue }
            if ($r.LabelName -and $r.LabelName.IsMatch($nameText) -and (-not $r.LabelValue.IsMatch($g.Value))) { continue }
          }
          $idx = $g.Index
          $valStart = $g.Index
          $valText  = $g.Value
        }
        if ($FindingsPath) { [void]$spans.Add((New-Object PSObject -Property @{ S = $valStart; L = $valText.Length })) }

        # the line that contains the hit
        $ls = 0
        if ($idx -gt 0) { $ls = $text.LastIndexOf([char]10, $idx - 1) + 1 }
        $le = $text.IndexOf([char]10, $idx)
        if ($le -lt 0) { $le = $text.Length }
        $line = $text.Substring($ls, $le - $ls)

        if ($line.IndexOf($ignoreMarker, [System.StringComparison]::OrdinalIgnoreCase) -ge 0) { continue }
        if ($commentRx -and (-not $r.InComments) -and $commentRx.IsMatch($line)) { continue }
        if ($r.Ctx -and -not $r.Ctx.IsMatch($line)) { continue }

        $lineNo = $text.Substring(0, $ls).Split([char]10).Length

        # diff mode: keep the hit only when its line was added or modified by this change
        # (-WholeFiles: every line of a changed file counts)
        if ($null -ne $changedRanges -and -not $WholeFiles) {
          $inChange = $false
          if ($changedRanges.ContainsKey($rel)) {
            foreach ($rg in $changedRanges[$rel]) {
              if ($lineNo -ge $rg[0] -and $lineNo -le $rg[1]) { $inChange = $true; break }
            }
          }
          if (-not $inChange) { continue }
        }

        $dedupe = "{0}|{1}" -f $rel, $lineNo
        if ($seen.ContainsKey($dedupe)) { continue }
        $seen[$dedupe] = $true

        # fingerprint = path + hash of the whitespace-normalised line (stable when lines move)
        $norm = ($line -replace '\s+', ' ').Trim()
        $key  = ("{0}|{1}" -f $rel, (Get-LineHash $norm)).ToLowerInvariant()
        $item = New-Object PSObject -Property @{ Path = $rel; Line = $lineNo; Rule = $r.Id; Block = $r.Block; Key = $key;
                                                 Review = $r.Review; ValLen = $valText.Length; ValShape = (Get-Shape $valText); Snippet = ""; Who = "" }
        [void]$findings.Add($item)
        if ($FindingsPath -and $r.Block -and -not $baseline.ContainsKey($key)) { [void]$fileNew.Add($item) }
      }
    }

    # Snippets for this file's new blocking findings: every candidate value is replaced (not with -PlainSnippets),
    # with a few lines of context. A failure here must never break the scan itself.
    if ($fileNew.Count -gt 0) {
      try {
        $masked = $text
        if (-not $PlainSnippets) {
          $lastStart = [int]::MaxValue
          foreach ($sp in @($spans | Sort-Object S -Descending)) {
            if (($sp.S + $sp.L) -gt $lastStart) { continue }       # overlaps a value that is already masked
            $masked = $masked.Remove($sp.S, $sp.L).Insert($sp.S, "__MASKED__")
            $lastStart = $sp.S
          }
        }
        $mlines = $masked.Split([char]10)
        foreach ($fd in $fileNew) {
          $from  = [Math]::Max(1, $fd.Line - $ctxLines)
          $to    = [Math]::Min($mlines.Length, $fd.Line + $ctxLines)
          $parts = New-Object System.Collections.ArrayList
          for ($n = $from; $n -le $to; $n++) {
            $lt = $mlines[$n - 1].TrimEnd()
            if ($lt.Length -gt 200) { $lt = $lt.Substring(0, 200) + " ..." }
            [void]$parts.Add(("{0}: {1}" -f $n, $lt))
          }
          $fd.Snippet = ($parts.ToArray() -join "`n")
        }
      } catch {
        Write-Host ("[secret-scan] WARN: could not build snippets for {0}: {1}" -f $rel, $_.Exception.Message)
      }
    }
  }

  $all = @($findings | Sort-Object Path, Line)

  # -FilesPath: the files of this change that were in scope (diff mode only; a full scan writes nothing)
  if ($FilesPath -and $inScope.Count -gt 0) {
    try {
      [System.IO.File]::WriteAllLines($FilesPath, [string[]]$inScope.ToArray(), $utf8NoBom)
    } catch {
      Write-Host ("[secret-scan] WARN: could not write the list of files: " + $_.Exception.Message)
    }
  }

  # -RangesPath: the lines that changed since the base commit, one file per line: "<path><tab><first>-<last>,<first>-<last>"
  if ($RangesPath -and ($null -ne $changedRanges)) {
    try {
      $rangeLines = @($touched.Keys | Sort-Object | ForEach-Object { ([string]$_) + "`t" + (@($touched[$_]) -join ",") })
      [System.IO.File]::WriteAllLines($RangesPath, [string[]]$rangeLines, $utf8NoBom)
    } catch {
      Write-Host ("[secret-scan] WARN: could not write the changed lines: " + $_.Exception.Message)
    }
  }

  # ---------------------------------------------------------------- -UpdateBaseline
  if ($UpdateBaseline) {
    $outLines = New-Object System.Collections.ArrayList
    [void]$outLines.Add("# secret-scan baseline: findings accepted for now. Treat this file as a clean-up list.")
    [void]$outLines.Add("# Generated file, do not edit by hand. Regenerate with:")
    [void]$outLines.Add("#   powershell -ExecutionPolicy Bypass -File ci\Scan-Secrets.ps1 -UpdateBaseline")
    [void]$outLines.Add("# Format: <path>|<line hash>|<rule>")
    $done = @{}
    foreach ($x in $all) {
      if ($done.ContainsKey($x.Key)) { continue }
      $done[$x.Key] = $true
      $hash = $x.Key.Substring($x.Key.LastIndexOf('|') + 1)
      [void]$outLines.Add(("{0}|{1}|{2}" -f $x.Path, $hash, $x.Rule))
    }
    [System.IO.File]::WriteAllLines($BaselinePath, [string[]]$outLines.ToArray(), $utf8NoBom)
    Write-Host ("[secret-scan] {0} file(s) scanned in {1}s, baseline written with {2} entries: {3}" -f $scanned, [int]$timer.Elapsed.TotalSeconds, $done.Count, $BaselinePath)
    exit 0
  }

  # ---------------------------------------------------------------- report
  $new      = @($all | Where-Object { -not $baseline.ContainsKey($_.Key) })
  $blocking = @($new | Where-Object { $_.Block })
  $warnings = @($new | Where-Object { -not $_.Block })
  Write-Host ("[secret-scan] {0} file(s) scanned in {1}s: {2} blocking, {3} warning, {4} in baseline." -f $scanned, [int]$timer.Elapsed.TotalSeconds, $blocking.Count, $warnings.Count, ($all.Count - $new.Count))

  # Who committed each reported line, and when (git blame on that one line). Information only:
  # on any failure, outside a git repository, or past the time budget the note simply stays empty.
  # Blocking findings come first, so they get the time budget before the warnings do.
  $whoTimer = [System.Diagnostics.Stopwatch]::StartNew()
  $whoLeft  = 50
  $whoFail  = 0
  $epoch    = New-Object System.DateTime -ArgumentList 1970, 1, 1, 0, 0, 0, ([System.DateTimeKind]::Utc)
  $tabChar  = [string][char]9
  foreach ($x in (@($blocking) + @($warnings))) {
    # three failures in a row: not a git repository (or no git here), stop asking
    if ($whoLeft -le 0 -or $whoFail -ge 3 -or $whoTimer.Elapsed.TotalSeconds -gt 20) { break }
    if ([int]$x.Line -le 0) { continue }             # file_name findings have no line to blame
    $whoLeft--
    try {
      $bl = @(Invoke-Git @("blame", "--porcelain", "-L", ("{0},{0}" -f $x.Line), "--", [string]$x.Path))
      if (-not $script:GitOk -or $bl.Count -eq 0) { $whoFail++; continue }
      $whoFail = 0
      $bSha = ""
      $bName = ""
      $bMail = ""
      $bTime = ""
      foreach ($b in $bl) {
        $bs = [string]$b
        if ($bs.StartsWith($tabChar)) { break }          # the source line itself comes last: never read
        if (-not $bSha) {
          $bm = [regex]::Match($bs, '^([0-9a-f]{40}) ')
          if ($bm.Success) { $bSha = $bm.Groups[1].Value }
          continue
        }
        if ($bs.StartsWith("author "))         { $bName = $bs.Substring(7).Trim() }
        elseif ($bs.StartsWith("author-mail ")) { $bMail = $bs.Substring(12).Trim().Trim('<', '>') }
        elseif ($bs.StartsWith("committer-time ")) { $bTime = $bs.Substring(15).Trim() }
      }
      if (-not $bSha) { continue }
      if ($bSha -match '^0+$') { $x.Who = "not committed yet"; continue }
      $when = ""
      [long]$secs = 0
      if ([long]::TryParse($bTime, [ref]$secs)) { $when = $epoch.AddSeconds($secs).ToLocalTime().ToString("yyyy-MM-dd HH:mm") }
      $person = $bName
      if ($bMail) { $person = ("{0} <{1}>" -f $bName, $bMail).Trim() }
      $x.Who = ("by {0}, {1}, commit {2}" -f $person, $when, $bSha.Substring(0, 8))
    } catch { }
  }

  # warning-level findings never block. With -WarningsPath they are also written to a file for the job to mail.
  $warnLines = @($warnings | ForEach-Object {
    $l = "{0}:{1}  {2}" -f $_.Path, $_.Line, $_.Rule
    if ($_.Who) { $l = $l + "  [" + $_.Who + "]" }
    $l
  })
  foreach ($l in $warnLines) { Write-Host ("  warn   " + $l) }
  if ($WarningsPath -and $warnLines.Count -gt 0) {
    try {
      [System.IO.File]::WriteAllLines($WarningsPath, [string[]]$warnLines, $utf8NoBom)
    } catch {
      Write-Host ("[secret-scan] WARN: could not write the warnings file: " + $_.Exception.Message)
    }
  }

  $lines = @($blocking | ForEach-Object {
    $l = "{0}:{1}  {2}" -f $_.Path, $_.Line, $_.Rule
    if ($_.Who) { $l = $l + "  [" + $_.Who + "]" }
    $l
  })
  foreach ($l in $lines) { Write-Host ("  BLOCK  " + $l) }
  if ($blocking.Count -eq 0) { exit 0 }

  if ($ReportPath) { [System.IO.File]::WriteAllLines($ReportPath, [string[]]$lines, $utf8NoBom) }

  # -FindingsPath: the new blocking findings as JSON for Invoke-AiReview.ps1 (masked snippets only, never the values)
  if ($FindingsPath) {
    try {
      $list = New-Object System.Collections.ArrayList
      $seq = 0
      foreach ($x in $blocking) {
        $seq++
        [void]$list.Add([ordered]@{
          "id"         = $seq
          "key"        = [string]$x.Key
          "rule"       = [string]$x.Rule
          "file"       = [string]$x.Path
          "line"       = [int]$x.Line
          "reviewable" = [bool]$x.Review
          "by"         = [string]$x.Who
          "snippet"    = [string]$x.Snippet
          "value"      = [ordered]@{ "len" = [int]$x.ValLen; "shape" = [string]$x.ValShape }
        })
      }
      $doc = [ordered]@{ "findings" = $list.ToArray() }
      [System.IO.File]::WriteAllText($FindingsPath, ($doc | ConvertTo-Json -Depth 6), $utf8NoBom)
    } catch {
      Write-Host ("[secret-scan] WARN: could not write the findings file: " + $_.Exception.Message)
    }
  }
  Write-Host ""
  $fixHint = "move the value to GitLab Secret Variables or config outside the repo; rotate it if it was ever pushed."
  if ($cfg.fix_hint) { $fixHint = [string]$cfg.fix_hint }
  Write-Host ("Fix            : " + $fixHint)
  Write-Host ("False positive : add a comment containing  " + $ignoreMarker + "  on that line.")
  exit 1
}
catch {
  Write-Host ("[secret-scan] ERROR: " + $_.Exception.Message)
  exit 2
}
