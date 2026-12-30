# Deploy-CiTools.ps1 - checks this repository's shared CI scripts and puts them in use on the Runner host.
#
# Run by this repository's own pipeline (.gitlab-ci.yml):
#   other branches :  -ValidateOnly   checks only, nothing is copied
#   master         :  checks, copies, switches, tells the managers what changed
#
# Checks (any problem stops the deployment; the version in use stays as it is):
#   - the files the scan needs are all there
#   - every .ps1 is ASCII-only and has no syntax error
#   - the scanner scripts have the parameters Run-SecretScan.ps1 passes to them (an older copy would not)
#   - every .json under secret-scan\ is valid JSON; the mail texts the scripts need are present
#   - every enabled rule of secret-scan-rules.json and quality-rules.json compiles as a regular expression
#   - the rule names of ai-check-rules.json are AI-<CATEGORY_CODE>, each once
#
# Layout on the Runner host (default root C:\ci-tools, or the variable CI_TOOLS_ROOT):
#   <root>\secret-scan.ps1                   launcher: the only file the projects call
#   <root>\current.txt                       name of the version folder in use
#   <root>\versions\<date-time>-<commit>\    one folder per deployment (the newest -Keep are kept)
#
# Going back to an older version: put its folder name into current.txt.
#
# Settings (GitLab variables of the ci-tools project):
#   CI_TOOLS_ROOT                            optional: the root folder on the Runner host
#   MANAGER_EMAIL                            who is told about every deployment (or mail_managers in projects\_default.json)
#   SMTP_SERVER, SMTP_PORT, SENDER_EMAIL, NOTIFY_WEBHOOK   as in the other projects
#
# Keep this file ASCII-only.
#
# Exit code: 0 = done (or checks passed with -ValidateOnly), 1 = a check failed or the deployment failed

param(
  [string]$TargetRoot = "",
  [int]$Keep = 5,
  [switch]$ValidateOnly
)

$ErrorActionPreference = "Stop"
$repoDir   = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Puts $source in the place of $target in one step, so that a job reading $target never sees half a file.
function Move-IntoPlace([string]$source, [string]$target) {
  if (Test-Path -LiteralPath $target -PathType Leaf) {
    [System.IO.File]::Replace($source, $target, [NullString]::Value)
  } else {
    [System.IO.File]::Move($source, $target)
  }
}

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  $srcScan     = Join-Path $repoDir "secret-scan"
  $srcLauncher = Join-Path $repoDir "launcher\secret-scan.ps1"
  $commonFile  = Join-Path $srcScan "Common.ps1"
  if (-not (Test-Path -LiteralPath $commonFile -PathType Leaf)) { throw "secret-scan\Common.ps1 is missing" }
  . $commonFile

  # ---------------------------------------------------------------- 1. checks
  $problems = New-Object System.Collections.ArrayList

  $required = @("Run-SecretScan.ps1", "Common.ps1", "Scan-Secrets.ps1", "Invoke-AiReview.ps1", "Resolve-Override.ps1",
                "Check-GuardFiles.ps1", "secret-scan-rules.json", "secret-review-prompt.txt", "mail-templates.json",
                "projects\_default.json", "quality-rules.json", "quality-review-prompt.txt",
                "Invoke-AiCodeCheck.ps1", "ai-check-rules.json", "ai-check-prompt.txt",
                "AiSwitch.ps1", "JobCommon.ps1")
  foreach ($name in $required) {
    if (-not (Test-Path -LiteralPath (Join-Path $srcScan $name) -PathType Leaf)) {
      [void]$problems.Add("missing file: secret-scan\" + $name)
    }
  }
  if (-not (Test-Path -LiteralPath $srcLauncher -PathType Leaf)) { [void]$problems.Add("missing file: launcher\secret-scan.ps1") }

  # .ps1: ASCII only (PowerShell 5.1 reads a BOM-less file as ANSI), no syntax error, and - for the scripts that
  # Run-SecretScan.ps1 calls - the parameters it passes. An older copy of a script would not have them all.
  $neededParams = @{
    "Scan-Secrets.ps1"     = @("Root", "RulesPath", "Diff", "WholeFiles", "ReportPath", "FindingsPath", "WarningsPath", "MarkPassed", "PlainSnippets", "SnippetContext", "FilesPath", "RangesPath")
    "Check-GuardFiles.ps1" = @("Root", "ResultPath")
    "Invoke-AiReview.ps1"  = @("FindingsPath", "ReportPath", "InfoPath", "PromptPath", "ProgramCode", "PromptOnly", "PositiveVerdict", "BatchSize", "MaxMinutes")
    "Invoke-AiCodeCheck.ps1" = @("Root", "FilesPath", "ConfigPath", "ReportPath", "WarningsPath", "SkippedPath", "StatusPath", "KnownPaths", "ChangedPath", "OffFile", "ProgramCode", "NewSite")
  }
  $latin1  = [System.Text.Encoding]::GetEncoding(28591)
  $scripts = @(Get-ChildItem -LiteralPath $repoDir -Recurse -File -Filter "*.ps1" | Where-Object { $_.FullName -notlike "*\.git\*" })
  foreach ($f in $scripts) {
    $rel = $f.FullName.Substring($repoDir.Length).TrimStart('\')
    $raw = [System.IO.File]::ReadAllText($f.FullName, $latin1)
    if ($raw -match '[^\x00-\x7F]') {
      [void]$problems.Add($rel + ": contains non-ASCII characters; .ps1 files must be ASCII-only")
      continue
    }
    $tokens = $null
    $errors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
    foreach ($e in @($errors)) {
      if ($null -eq $e) { continue }
      [void]$problems.Add(("{0}:{1} {2}" -f $rel, $e.Extent.StartLineNumber, $e.Message))
    }
    if (($f.DirectoryName -eq $srcScan) -and $neededParams.ContainsKey($f.Name)) {
      $have = @()
      if ($ast -and $ast.ParamBlock) {
        $have = @($ast.ParamBlock.Parameters | ForEach-Object { $_.Name.VariablePath.UserPath })
      }
      foreach ($pn in $neededParams[$f.Name]) {
        if ($have -notcontains $pn) {
          [void]$problems.Add(("{0}: parameter -{1} is missing; this is an older version of the script" -f $rel, $pn))
        }
      }
    }
  }

  # .json: valid JSON
  $jsonFiles = @(Get-ChildItem -LiteralPath $srcScan -Recurse -File -Filter "*.json")
  foreach ($f in $jsonFiles) {
    $rel = $f.FullName.Substring($repoDir.Length).TrimStart('\')
    try {
      [void](Read-JsonFile $f.FullName)
    } catch {
      [void]$problems.Add($rel + ": not valid JSON: " + $_.Exception.Message)
    }
  }

  # mail texts the scripts rely on
  $templates = $null
  try { $templates = Read-JsonFile (Join-Path $srcScan "mail-templates.json") } catch { }
  if ($null -ne $templates) {
    $needed = @("common.head", "common.tail", "common.table",
                "guard.subject", "guard.body", "released.subject", "released.body", "blocked.subject", "blocked.body",
                "warning.subject", "warning.body", "sections.warn", "sections.legend", "sections.legend_item", "sections.ai",
                "sections.quality_warn", "sections.ai_check_warn", "sections.ai_incomplete", "sections.ai_incomplete_all",
                "sections.ai_incomplete_part", "sections.ai_incomplete_new", "sections.ai_incomplete_old",
                "incomplete.subject", "incomplete.body", "ai_alert.subject", "ai_alert.body",
                "deploy.subject", "deploy.body")
    foreach ($need in $needed) {
      $parts = $need.Split('.')
      if (-not (Get-TemplateText $templates $parts[0] $parts[1])) { [void]$problems.Add("mail-templates.json: missing text " + $need) }
    }
  }

  # rules: every enabled pattern must compile, otherwise the scan of every project would stop with an error
  foreach ($rulesName in @("secret-scan-rules.json", "quality-rules.json")) {
    $rulesDoc = $null
    try { $rulesDoc = Read-JsonFile (Join-Path $srcScan $rulesName) } catch { }
    if ($null -eq $rulesDoc) { continue }
    $enabled = 0
    foreach ($d in @($rulesDoc.rules)) {
      if ($null -eq $d -or $d.enabled -eq $false) { continue }
      $enabled++
      foreach ($field in @("pattern", "context", "skip", "skip_if_file", "skip_name", "label_name", "label_value")) {
        if (($d.PSObject.Properties.Name -contains $field) -and $d.$field) {
          try {
            [void](New-Object System.Text.RegularExpressions.Regex -ArgumentList ([string]$d.$field))
          } catch {
            [void]$problems.Add(("{0}: rule '{1}': {2} is not a valid regular expression" -f $rulesName, $d.name, $field))
          }
        }
      }
    }
    # the quality rules may all be switched off; the secret rules may not
    if ($enabled -eq 0 -and $rulesName -eq "secret-scan-rules.json") { [void]$problems.Add($rulesName + ": no enabled rule") }
    foreach ($field in @("placeholder_pattern", "comment_line_pattern")) {
      if (($rulesDoc.PSObject.Properties.Name -contains $field) -and $rulesDoc.$field) {
        try {
          [void](New-Object System.Text.RegularExpressions.Regex -ArgumentList ([string]$rulesDoc.$field))
        } catch {
          [void]$problems.Add($rulesName + ": " + $field + " is not a valid regular expression")
        }
      }
    }
  }

  # ai-check-rules.json: every rule name must be AI-<CATEGORY_CODE> and appear once, otherwise the AI check of every
  # project would stop with an error (it never blocks then, but it would not check anything either)
  $aiDoc = $null
  try { $aiDoc = Read-JsonFile (Join-Path $srcScan "ai-check-rules.json") } catch { }
  if ($null -ne $aiDoc) {
    $aiNames = @{}
    foreach ($d in @($aiDoc.rules)) {
      if ($null -eq $d) { continue }
      $an = ([string]$d.name).Trim()
      if ($an -cnotmatch '^AI-[A-Z][A-Z0-9_]*$') {
        [void]$problems.Add("ai-check-rules.json: rule name '" + $an + "' must be AI-<CATEGORY_CODE>")
      } elseif ($aiNames.ContainsKey($an)) {
        [void]$problems.Add("ai-check-rules.json: " + $an + " is listed twice")
      }
      $aiNames[$an] = $true
    }
    if (($aiDoc.PSObject.Properties.Name -contains "hide_message_pattern") -and $aiDoc.hide_message_pattern) {
      try {
        [void](New-Object System.Text.RegularExpressions.Regex -ArgumentList ([string]$aiDoc.hide_message_pattern))
      } catch {
        [void]$problems.Add("ai-check-rules.json: hide_message_pattern is not a valid regular expression")
      }
    }
  }

  if ($problems.Count -gt 0) {
    Write-Host ("[deploy] {0} problem(s) found; nothing was deployed:" -f $problems.Count)
    foreach ($p in $problems) { Write-Host ("  " + $p) }
    exit 1
  }
  Write-Host ("[deploy] checks passed: {0} script(s), {1} JSON file(s)." -f $scripts.Count, $jsonFiles.Count)
  if ($ValidateOnly) { exit 0 }

  # ---------------------------------------------------------------- 2. copy into a new version folder
  if (-not $TargetRoot) { $TargetRoot = [string]$env:CI_TOOLS_ROOT }
  if (-not $TargetRoot) { $TargetRoot = "C:\ci-tools" }
  $versionsDir = Join-Path $TargetRoot "versions"
  if (-not (Test-Path -LiteralPath $versionsDir)) { [void](New-Item -ItemType Directory -Path $versionsDir -Force) }

  $sha  = [string]$env:CI_COMMIT_SHA
  $sha8 = $sha
  if ($sha8.Length -gt 8) { $sha8 = $sha8.Substring(0, 8) }
  if (-not $sha8) { $sha8 = "manual" }
  $version = (Get-Date).ToString("yyyyMMdd-HHmmss") + "-" + $sha8
  $dest    = Join-Path $versionsDir $version
  if (Test-Path -LiteralPath $dest) { throw ("the version folder already exists: " + $dest) }
  [void](New-Item -ItemType Directory -Path $dest -Force)
  Copy-Item -LiteralPath $srcScan -Destination $dest -Recurse -Force

  # the version that was in use until now, and the commit it was made from
  $pointer     = Join-Path $TargetRoot "current.txt"
  $previous    = ""
  $previousSha = ""
  if (Test-Path -LiteralPath $pointer -PathType Leaf) { $previous = ([System.IO.File]::ReadAllText($pointer)).Trim() }
  if ($previous -match '^[A-Za-z0-9._-]+$') {
    $previousInfo = Join-Path (Join-Path $versionsDir $previous) "version.txt"
    if (Test-Path -LiteralPath $previousInfo -PathType Leaf) {
      foreach ($ln in [System.IO.File]::ReadAllLines($previousInfo)) {
        if ($ln.StartsWith("commit=")) { $previousSha = $ln.Substring(7).Trim() }
      }
    }
  } else {
    $previous = ""
  }

  $infoLines = @(
    ("version=" + $version),
    ("commit=" + $sha),
    ("deployed=" + (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")),
    ("pipeline=" + [string]$env:CI_PIPELINE_ID),
    ("by=" + [string]$env:GITLAB_USER_LOGIN),
    ("previous=" + $previous)
  )
  [System.IO.File]::WriteAllLines((Join-Path $dest "version.txt"), [string[]]$infoLines, $utf8NoBom)

  # ---------------------------------------------------------------- 3. launcher, then switch to the new version
  # Both are written beside the target first and then put in its place in one step.
  $launcher = Join-Path $TargetRoot "secret-scan.ps1"
  $sameLauncher = $false
  if (Test-Path -LiteralPath $launcher -PathType Leaf) {
    $sameLauncher = ([System.IO.File]::ReadAllText($launcher) -ceq [System.IO.File]::ReadAllText($srcLauncher))
  }
  if (-not $sameLauncher) {
    $tmp = $launcher + ".new"
    Copy-Item -LiteralPath $srcLauncher -Destination $tmp -Force
    Move-IntoPlace $tmp $launcher
    Write-Host "[deploy] launcher updated."
  }

  $tmp = $pointer + ".new"
  [System.IO.File]::WriteAllText($tmp, $version, $utf8NoBom)
  Move-IntoPlace $tmp $pointer
  $previousShown = $previous
  if (-not $previousShown) { $previousShown = "none" }
  Write-Host ("[deploy] now in use: {0} (before: {1}) under {2}" -f $version, $previousShown, $TargetRoot)

  # ---------------------------------------------------------------- 4. remove old versions (never the one in use or the one before it)
  $kept = 0
  foreach ($d in @(Get-ChildItem -LiteralPath $versionsDir -Directory | Sort-Object Name -Descending)) {
    $kept++
    if ($kept -le $Keep -or $d.Name -eq $version -or $d.Name -eq $previous) { continue }
    try {
      Remove-Item -LiteralPath $d.FullName -Recurse -Force
      Write-Host ("[deploy] removed old version " + $d.Name)
    } catch {
      Write-Host ("[deploy] WARN: could not remove " + $d.Name + ": " + $_.Exception.Message)
    }
  }

  # ---------------------------------------------------------------- 5. tell the managers what changed (never fails the deployment)
  try {
    $changed = @()
    if ($previousSha -match '^[0-9a-f]{40}$') {
      $gitOut = $null
      $eap = $ErrorActionPreference
      $ErrorActionPreference = "Continue"
      Push-Location -LiteralPath $repoDir
      try {
        $gitOut = & git -c core.quotepath=false diff --name-status $previousSha HEAD 2>$null
        if ($LASTEXITCODE -ne 0) { $gitOut = $null }
      } finally {
        Pop-Location
        $ErrorActionPreference = $eap
      }
      $changed = @($gitOut | Where-Object { $_ } | ForEach-Object { ([string]$_) -replace "`t", "  " })
    }
    if ($changed.Count -eq 0) { $changed = @("(no file list: first deployment, or the previous commit is not in this clone)") }
    foreach ($c in $changed) { Write-Host ("  " + $c) }

    $managers = ""
    try {
      $defaults = Read-JsonFile (Join-Path $srcScan "projects\_default.json")
      if ($defaults.PSObject.Properties.Name -contains "mail_managers") { $managers = ([string]$defaults.mail_managers).Trim() }
    } catch { }
    if (-not $managers) { $managers = [string]$env:MANAGER_EMAIL }

    $text = @{
      project      = [string]$env:CI_PROJECT_NAME
      ref          = [string]$env:CI_COMMIT_REF_NAME
      sha          = $sha8
      user         = [string]$env:GITLAB_USER_NAME
      login        = [string]$env:GITLAB_USER_LOGIN
      pipeline_url = ([string]$env:CI_PROJECT_URL + "/pipelines/" + [string]$env:CI_PIPELINE_ID)
      version      = $version
      previous     = $previousShown
      root         = $TargetRoot
      count        = $changed.Count
    }
    Send-Notice $templates "deploy" $managers $text @{ list = (Join-HtmlLines $changed 100) } $true
  } catch {
    Write-Host ("[deploy] WARN: the notice could not be sent: " + $_.Exception.Message)
  }

  exit 0
}
catch {
  Write-Host ("[deploy] ERROR: " + $_.Exception.Message)
  exit 1
}
