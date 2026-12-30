# Run-SecretScan.ps1 - the whole check of a project, before its deployment: secret rules, quality rules, AI check.
#
# Any finding of severity High or Critical, from any of the three, fails this job, and nothing is deployed.
#
# A project's .gitlab-ci.yml only calls the launcher (secret-scan.ps1 in the ci-tools folder of the Runner host);
# the launcher runs this file from the version folder that is in use. Everything else lives beside this file:
#   JobCommon.ps1, AiSwitch.ps1   helpers of this file
#   secret-scan-rules.json     the secret rules, shared by all projects
#   quality-rules.json         the maintainability rules (fixed rules too), shared by all projects
#   ai-check-rules.json        the AI check: which categories are asked for, which of them block, and its limits
#   ai-check-prompt.txt        the coding rules the AI check sends to the Agent (UTF-8, Chinese)
#   projects\<project>.json    per-project settings (explained in projects\_default.json)
#   mail-templates.json        all mail and webhook texts (UTF-8, Chinese)
#
# Steps:
#   1. guard      tell the managers when the project's .gitlab-ci.yml changed on a watched branch (never blocks)
#   2. secrets    Scan-Secrets.ps1 -Diff -WholeFiles with the secret rules
#   3. quality    Scan-Secrets.ps1 again with quality-rules.json: the same files, whole files (old code in a file
#                 you touch counts too). High findings block like secret findings; the rest are warnings.
#                 Rules marked "new_site" apply only to the projects listed in new_site_projects; rules marked
#                 "always" also where quality_scan or quality_scan_branches switches the others off.
#                 A failure of the quality scan itself never blocks.
#   4. AI check   Invoke-AiCodeCheck.ps1: the same files (source files only), whole files, shown to the Agent.
#                 An item blocks when its category is set to High in ai-check-rules.json and the Agent marked it as
#                 certain; the rest are warnings. Not run when the secret rules block this job (the files are sent
#                 as they are, not masked).
#                 AI switched off, the Agent in trouble, the time limit: that alone never blocks. What was found up
#                 to then counts, and the mail of this job says that the AI check was NOT COMPLETE.
#   5. override   an approver who retries the failed job in GitLab releases this commit (Resolve-Override.ps1)
#   6. blocked    mail the pusher, then exit with 1
#   7. passed     remember this commit as the last one that passed; mail the warnings, if any
#   8. review     the last thing: ask the code-review Agent to look at the new commits (Send-CodeReview.ps1). Only a
#                 request is sent; the Agent writes its report as a comment on the commit. Not part of the result.
#                 By hand, for any commit: Request-CodeReview.cmd in the ci-tools project.
#
# Limits of the AI check, so that a sick Agent cannot hold the Runner (ai-check-rules.json): call_timeout_sec, retry,
# stop_after_timeouts, stop_after_failures, max_minutes; one minute after max_minutes the process is ended from here.
# The parts that changed since the last passed commit are looked at first, so when the time is up it is old code that was not checked.
# A job gives up only its own check; the next job asks the Agent again. AI can be switched off by hand: AiSwitch.ps1.
#
# Two more AI calls remain in the code, off as delivered. Both can only clear findings of the fixed rules:
#   - secret findings    of rules marked "ai_review": true in secret-scan-rules.json (none is)
#   - quality findings   when quality_ai_review is true in the project settings (it is false)
# Both send the findings in calls of ai_review_batch_size, one after the other, for at most ai_review_max_minutes;
# what was not answered by then stays blocked (Invoke-AiReview.ps1).
#
# An old pipeline that is run again: when its commit is older than the last one that passed on this branch, the job
# stops at once and fails (so that the old commit is not deployed); nobody is mailed and nothing is recorded.
#
# Settings: the GitLab variables used so far still work (SMTP_SERVER, SMTP_PORT, SENDER_EMAIL, NOTIFY_WEBHOOK,
# PROJECT_EXTRA_EMAIL, ERP_AGENT_API_KEY and the other ERP_AGENT_* overrides, SECRET_SCAN_STATE_DIR).
# Branch lists, approvers, recipients and extra excludes come from the project settings file; where that file gives
# a value, it replaces the GitLab variable (SCAN_MAIN_BRANCHES, SCAN_GUARD_BRANCHES, SCAN_APPROVERS, ERP_EMAIL,
# MANAGER_EMAIL, ERP_AGENT_SKILL).
#
# Keep this file ASCII-only.
#
# Exit code: 0 = passed (or released by an approver), 1 = blocked, 2 = the scan itself failed,
#            3 = this commit is older than the last one that passed on this branch

param(
  [string]$ProjectDir = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Each scanner script runs in its own PowerShell process. Before a call, LASTEXITCODE is set to 99 so that a
# process that could not start is never mistaken for "passed"; during the call the error preference is
# "Continue", so that text on a child's error stream cannot abort this script.
$workDir  = ""
$exitCode = 2
try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
  . (Join-Path $scriptDir "Common.ps1")
  . (Join-Path $scriptDir "AiSwitch.ps1")
  . (Join-Path $scriptDir "JobCommon.ps1")

  if (-not $ProjectDir) { $ProjectDir = [string]$env:CI_PROJECT_DIR }
  if (-not $ProjectDir) { $ProjectDir = (Get-Location).ProviderPath }
  $ProjectDir = (Resolve-Path -LiteralPath $ProjectDir).ProviderPath.TrimEnd('\', '/')

  # ---------------------------------------------------------------- project settings
  Initialize-Job $scriptDir
  $isNewSite = [bool]$script:Job.IsNewSite

  # quality rules: on unless the project switches them off; quality_scan_branches: only on the branches it names
  $qualityOn  = Get-SettingBool "quality_scan" $true
  $qualityOff = "switched off in the project settings (quality_scan)"
  if ($qualityOn -and (-not (Test-RefInSetting "quality_scan_branches"))) {
    $qualityOn  = $false
    $qualityOff = "not switched on for this branch (quality_scan_branches)"
  }
  $qualityAi        = Get-SettingBool "quality_ai_review" $false
  $qualityAiProgram = Get-SettingProgram "quality_ai_program"
  # both AI reviews (secret findings, quality findings): findings per call, and minutes for the whole review.
  # The review stops by itself at the time limit; $aiReviewLimit is the moment it is ended from here.
  $aiReviewBatch   = Get-SettingInt "ai_review_batch_size" 8 1 50
  $aiReviewMinutes = Get-SettingInt "ai_review_max_minutes" 3 1 30
  $aiReviewArgs    = @("-BatchSize", [string]$aiReviewBatch, "-MaxMinutes", [string]$aiReviewMinutes)
  $aiReviewLimit   = $aiReviewMinutes * 60 + 90
  # the AI check: off unless the settings switch it on; ai_check_branches: only on those branches
  $aiCheckOn  = Get-SettingBool "ai_check" $false
  $aiCheckOff = "switched off in the project settings (ai_check)"
  if ($aiCheckOn -and (-not (Test-RefInSetting "ai_check_branches"))) {
    $aiCheckOn  = $false
    $aiCheckOff = "not switched on for this branch (ai_check_branches)"
  }

  Write-Host ("[run] ci-tools {0}; project settings: {1}; approvers from: {2}; new site: {3}" -f $script:Job.ToolsVersion, $script:Job.CfgSource, $script:Job.ApproverSource, $isNewSite)

  # ---------------------------------------------------------------- work files (outside the repo, removed at the end)
  $jobId = ([string]$env:CI_JOB_ID) -replace '[^0-9A-Za-z]', ''
  if (-not $jobId) { $jobId = [System.Guid]::NewGuid().ToString("N") }
  $workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("secret-scan-run-" + $jobId)
  if (Test-Path -LiteralPath $workDir) { Remove-Item -LiteralPath $workDir -Recurse -Force }
  [void](New-Item -ItemType Directory -Path $workDir -Force)
  $report    = Join-Path $workDir "report.txt"
  $findings  = Join-Path $workDir "findings.json"
  $warnFile  = Join-Path $workDir "warnings.txt"
  $guard     = Join-Path $workDir "guard.txt"
  $aiInfo    = Join-Path $workDir "ai-info.txt"
  $qReport   = Join-Path $workDir "quality-report.txt"
  $qFindings = Join-Path $workDir "quality-findings.json"
  $qWarnFile = Join-Path $workDir "quality-warnings.txt"
  $scopeFile = Join-Path $workDir "scope-files.txt"
  $rangeFile = Join-Path $workDir "changed-lines.txt"
  $aReport   = Join-Path $workDir "ai-check-report.txt"
  $aWarnFile = Join-Path $workDir "ai-check-warnings.txt"
  $aSkipFile = Join-Path $workDir "ai-check-skipped.txt"
  $aStatus   = Join-Path $workDir "ai-check-status.txt"

  # ---------------------------------------------------------------- rules: the shared file plus this project's excludes
  $commonRules = Join-Path $scriptDir "secret-scan-rules.json"
  $rulesPath   = $commonRules
  $extra = @(Get-SettingList "exclude")
  if ($extra.Count -gt 0) {
    try {
      $rulesDoc = Read-JsonFile $commonRules
      $merged   = @(@($rulesDoc.exclude | Where-Object { $_ }) + $extra)
      $rulesDoc.exclude = $merged
      # same file name as the shared one, so that the scanner keeps skipping files of that name
      $mergedPath = Join-Path $workDir "secret-scan-rules.json"
      [System.IO.File]::WriteAllText($mergedPath, ($rulesDoc | ConvertTo-Json -Depth 10), $utf8NoBom)
      $rulesPath = $mergedPath
      Write-Host ("[run] {0} project exclude(s) added to the shared rules." -f $extra.Count)
    } catch {
      $rulesPath = $commonRules
      Write-Host ("[run] WARN: could not add the project's excludes: " + $_.Exception.Message + ". Using the shared rules only.")
    }
  }

  # ---------------------------------------------------------------- quality rules: the shared file, fitted to this project
  #        new-site rules only for new sites; excludes = the shared ones + its own + the project's
  $qualityRules = Join-Path $scriptDir "quality-rules.json"
  $qPath = ""
  try {
    if (-not (Test-Path -LiteralPath $qualityRules -PathType Leaf)) {
      Write-Host "[quality] quality-rules.json not found; the quality rules are skipped."
    } else {
      $qDoc = Read-JsonFile $qualityRules
      $active = 0
      foreach ($qr in @($qDoc.rules)) {
        if ($null -eq $qr) { continue }
        # "always": the rule applies to every project and branch, also where the quality rules are switched off
        $use = $true
        if (($qr.new_site -eq $true) -and (-not $isNewSite)) { $use = $false }
        if ((-not $qualityOn) -and ($qr.always -ne $true))   { $use = $false }
        if (-not $use) {
          if ($qr.PSObject.Properties.Name -contains "enabled") { $qr.enabled = $false } else { $qr | Add-Member -NotePropertyName enabled -NotePropertyValue $false }
        }
        if ($qr.enabled -ne $false) { $active++ }
      }
      if (-not $qualityOn) { Write-Host ("[quality] " + $qualityOff + "; only the rules marked `"always`" are used.") }
      if ($active -eq 0) {
        Write-Host "[quality] no quality rule applies to this project."
      } else {
        $secretDoc = Read-JsonFile $commonRules
        $qExclude  = @(@($secretDoc.exclude | Where-Object { $_ }) + @($qDoc.exclude | Where-Object { $_ }) + $extra | Select-Object -Unique)
        if ($qDoc.PSObject.Properties.Name -contains "exclude") { $qDoc.exclude = $qExclude } else { $qDoc | Add-Member -NotePropertyName exclude -NotePropertyValue $qExclude }
        # same file name as the shared one, so that the scanner keeps skipping files of that name
        $qPath = Join-Path $workDir "quality-rules.json"
        [System.IO.File]::WriteAllText($qPath, ($qDoc | ConvertTo-Json -Depth 10), $utf8NoBom)
        Write-Host ("[quality] {0} quality rule(s) apply to this project." -f $active)
      }
    }
  } catch {
    $qPath = ""
    Write-Host ("[quality] WARN: the quality rules could not be prepared and are skipped: " + $_.Exception.Message)
  }

  # ---------------------------------------------------------------- 1. guard: only a notice to the managers
  $t = [System.Diagnostics.Stopwatch]::StartNew()
  $global:LASTEXITCODE = 99
  $ErrorActionPreference = "Continue"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptDir "Check-GuardFiles.ps1") -Root $ProjectDir -ResultPath $guard
  $ErrorActionPreference = "Stop"
  if ($LASTEXITCODE -eq 3 -and (Test-Path -LiteralPath $guard -PathType Leaf)) {
    $changes = @([System.IO.File]::ReadAllLines($guard))
    Send-JobNotice "guard" $script:Job.Managers @{ count = $changes.Count } @{ list = (Join-HtmlLines $changes 0) } $true
  }
  Add-StepTime "guard" $t

  # ---------------------------------------------------------------- 2. secret rules: files changed since the last passed commit
  $t = [System.Diagnostics.Stopwatch]::StartNew()
  $global:LASTEXITCODE = 99
  $ErrorActionPreference = "Continue"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptDir "Scan-Secrets.ps1") -Root $ProjectDir -RulesPath $rulesPath -Diff -WholeFiles -ReportPath $report -FindingsPath $findings -WarningsPath $warnFile -FilesPath $scopeFile -RangesPath $rangeFile
  $ErrorActionPreference = "Stop"
  $code = $LASTEXITCODE
  Add-StepTime "secret rules" $t

  # warning-level findings: they never block, they go into this job's mail
  $warns = @(Get-FileLines $warnFile)
  $warnSection = ""
  if ($warns.Count -gt 0) { $warnSection = Get-WarnSection "warn" $warns $commonRules }

  # ---------------------------------------------------------------- 2b. AI review of secret findings (off as delivered)
  $aiSection = ""
  if ($code -eq 1) {
    $canReview = 0
    try { $canReview = @((Read-JsonFile $commonRules).rules | Where-Object { $_ -and ($_.enabled -ne $false) -and ($_.ai_review -eq $true) }).Count } catch { }
    if ($canReview -gt 0) {
      $sw = Get-AiOff $script:Job.OffFile
      if ($sw.Off) {
        Write-Host ("[ai-review] not asked, AI is switched off (" + $sw.Why + "). The findings stay as they are.")
      } else {
        $t = [System.Diagnostics.Stopwatch]::StartNew()
        $rc = Invoke-Child (Join-Path $scriptDir "Invoke-AiReview.ps1") (@("-FindingsPath", $findings, "-ReportPath", $report, "-InfoPath", $aiInfo) + $aiReviewArgs) $aiReviewLimit
        if ($rc -eq 0) { $code = 0 }
        Add-StepTime "AI review" $t
      }
      # which review instructions the AI used (shown in the mails; the job log has it too)
      try {
        $info = @{}
        foreach ($ln in @(Get-FileLines $aiInfo)) {
          $i = $ln.IndexOf("=")
          if ($i -gt 0) { $info[$ln.Substring(0, $i)] = $ln.Substring($i + 1) }
        }
        if ($info["used"] -eq "true") {
          $aiVersion = [string]$info["version"]
          # the prompt file has no version of its own: it is part of this ci-tools version
          if (-not $aiVersion) { $aiVersion = "ci-tools " + $script:Job.ToolsVersion }
          $aiSection = Expand-Template (Get-TemplateText $script:Templates "sections" "ai") @{
            skill_name    = (ConvertTo-HtmlText ([string]$info["name"]))
            skill_version = (ConvertTo-HtmlText $aiVersion)
          }
        }
      } catch {
        Write-Host ("[run] WARN: could not read the AI review info: " + $_.Exception.Message)
      }
    }
  }

  # ---------------------------------------------------------------- 3. quality rules: the same files, whole files
  #        Whatever goes wrong in this step, it never blocks: only findings that were really found do.
  $qBlocks = @()
  $qWarns  = @()
  if ($qPath -and ($code -eq 0 -or $code -eq 1)) {
    $t = [System.Diagnostics.Stopwatch]::StartNew()
    try {
      Write-Host "[quality] running the quality rules (the [secret-scan] lines that follow belong to this run) ..."
      $global:LASTEXITCODE = 99
      $ErrorActionPreference = "Continue"
      & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptDir "Scan-Secrets.ps1") -Root $ProjectDir -RulesPath $qPath -Diff -WholeFiles -ReportPath $qReport -FindingsPath $qFindings -WarningsPath $qWarnFile -PlainSnippets -SnippetContext 6
      $ErrorActionPreference = "Stop"
      $qCode = $LASTEXITCODE
      if ($qCode -ne 0 -and $qCode -ne 1) {
        Write-Host ("[quality] WARN: the quality scan could not finish (exit code {0}); its result is ignored." -f $qCode)
      } else {
        $qWarns = @(Get-FileLines $qWarnFile)

        # AI confirmation of the findings of rules marked ai_review (off as delivered). It can only clear findings; any
        # failure keeps the rule's verdict. Not asked when the secret rules already block this job: the result would
        # not change, and the snippets of this step are not masked.
        if ($qCode -eq 1 -and $code -eq 0 -and $qualityAi) {
          $qPrompt = Join-Path $scriptDir "quality-review-prompt.txt"
          $sw = Get-AiOff $script:Job.OffFile
          if ($sw.Off) {
            Write-Host ("[quality] AI confirmation not asked, AI is switched off (" + $sw.Why + ").")
          } elseif (-not (Test-Path -LiteralPath $qPrompt -PathType Leaf)) {
            Write-Host "[quality] quality-review-prompt.txt not found; no AI confirmation."
          } else {
            $aiArgs = @("-FindingsPath", $qFindings, "-ReportPath", $qReport, "-PromptPath", $qPrompt, "-PromptOnly", "-PositiveVerdict", "violation")
            if ($qualityAiProgram) { $aiArgs += @("-ProgramCode", $qualityAiProgram) }
            $rc = Invoke-Child (Join-Path $scriptDir "Invoke-AiReview.ps1") ($aiArgs + $aiReviewArgs) $aiReviewLimit
            if ($rc -eq 0) { $qCode = 0 }
          }
        }

        if ($qCode -eq 1) { $qBlocks = @(Get-FileLines $qReport) }
        Write-Host ("[quality] {0} blocking, {1} warning." -f $qBlocks.Count, $qWarns.Count)
      }
    } catch {
      $ErrorActionPreference = "Stop"
      $qBlocks = @()
      Write-Host ("[quality] WARN: the quality check failed and is skipped: " + $_.Exception.Message)
    }
    Add-StepTime "quality rules" $t
  }

  # ---------------------------------------------------------------- 4. AI check: the same files, whole files, shown to the Agent
  #        $aiMissing: "" = everything that should be checked was checked; otherwise why it was not (off, agent, time,
  #        setup, large, error, secret: the why_... texts of mail-templates.json). It never blocks by itself.
  $aBlocks   = @()
  $aWarns    = @()
  $aSkipped  = @()
  $aiMissing = ""
  $aiDetail  = ""
  $aiMissedNew = 0       # how many of the parts that were not checked changed since the last passed commit
  $agentDown = $false
  $aiCheckRules  = Join-Path $scriptDir "ai-check-rules.json"
  $aiCheckScript = Join-Path $scriptDir "Invoke-AiCodeCheck.ps1"
  if ($code -ne 0 -and $code -ne 1) {
    Write-Host "[ai-check] not run: the scan itself did not finish."
  } elseif (-not $aiCheckOn) {
    Write-Host ("[ai-check] " + $aiCheckOff + ".")
  } else {
    try {
      $aiCfg = Read-JsonFile $aiCheckRules
      $sw = Get-AiOff $script:Job.OffFile
      if (-not (Test-AiFiles $scopeFile $aiCfg)) {
        Write-Host "[ai-check] nothing to do: no source file changed (or there is no earlier commit to compare with)."
      } elseif ($code -eq 1) {
        $aiMissing = "secret"
        $aiDetail  = "the secret rules did not pass; the files are not sent to the Agent"
      } elseif ($sw.Off) {
        $aiMissing = "off"
        $aiDetail  = $sw.Why
      } else {
        $t = [System.Diagnostics.Stopwatch]::StartNew()
        $maxMinutes  = Get-NumberSetting $aiCfg "max_minutes" 5 1 120
        $callTimeout = Get-NumberSetting $aiCfg "call_timeout_sec" 120 5 300
        $acArgs = @("-Root", $ProjectDir, "-FilesPath", $scopeFile, "-ConfigPath", $aiCheckRules,
                    "-ReportPath", $aReport, "-WarningsPath", $aWarnFile, "-SkippedPath", $aSkipFile, "-StatusPath", $aStatus,
                    "-KnownPaths", (@($warnFile, $qWarnFile, $qReport) -join ";"), "-ChangedPath", $rangeFile, "-OffFile", $script:Job.OffFile)
        $program = Get-SettingProgram "ai_check_program"
        if ($program)   { $acArgs += @("-ProgramCode", $program) }
        if ($isNewSite) { $acArgs += @("-NewSite") }
        $aCode = Invoke-Child $aiCheckScript $acArgs (($maxMinutes + 1) * 60)
        Add-StepTime "AI check" $t

        $aWarns   = @(Get-FileLines $aWarnFile)
        $aSkipped = @(Get-FileLines $aSkipFile)
        if ($aCode -eq 1) { $aBlocks = @(Get-FileLines $aReport) }
        $status    = Read-Pairs $aStatus
        $aiMissing = [string]$status["incomplete"]
        $aiDetail  = [string]$status["why"]
        [void][int]::TryParse([string]$status["not_checked_changed"], [ref]$aiMissedNew)
        if ((-not $aiMissing) -and ($aCode -ne 0) -and ($aCode -ne 1)) {
          $aiMissing = "error"
          $aiDetail  = "exit code " + $aCode
        }
        if ($status["alert"] -eq "true") {
          $agentDown = (@("timeout", "down", "stopped") -contains [string]$status["kind"])
          Send-AgentAlert $status ($callTimeout + 10)
        }
      }
    } catch {
      $aiMissing = "error"
      $aiDetail  = $_.Exception.Message
    }
  }
  $aiNote = ""
  if ($aiMissing) {
    $howMuch = "Nothing was checked by AI"
    if ($aSkipped.Count -gt 0) { $howMuch = ("{0} part(s) not checked, {1} of them changed since the last passed commit" -f $aSkipped.Count, $aiMissedNew) }
    Write-Host ("[ai-check] INCOMPLETE ({0}): {1}. {2}. The mail of this job says so." -f $aiMissing, $aiDetail, $howMuch)
    $aiNote = Get-IncompleteSection $aiMissing $aiDetail $aSkipped $aiMissedNew
  }

  # for the mails: what the quality rules named in the blocked items mean, and the quality warnings
  $qLegend = ""
  if ($qBlocks.Count -gt 0) { $qLegend = Get-RuleLegend $qBlocks $qualityRules }
  if ($qWarns.Count -gt 0)  { $warnSection = $warnSection + (Get-WarnSection "quality_warn" $qWarns $qualityRules) }

  # the same for the AI check
  if ($aBlocks.Count -gt 0) { $qLegend = $qLegend + (Get-RuleLegend $aBlocks $aiCheckRules) }
  if ($aWarns.Count -gt 0)  { $warnSection = $warnSection + (Get-WarnSection "ai_check_warn" $aWarns $aiCheckRules) }

  # the findings that still block (no secret values in here): secret findings, quality findings, items of the AI check
  $items = @(Get-FileLines $report)
  if ($code -eq 0) { $items = @() }
  if ($qBlocks.Count -gt 0) {
    $items = @(@($items) + @($qBlocks))
    if ($code -eq 0) { $code = 1 }
  }
  if ($aBlocks.Count -gt 0) {
    $items = @(@($items) + @($aBlocks))
    if ($code -eq 0) { $code = 1 }
  }
  if ($code -eq 0 -or $code -eq 1) {
    $secretCount = $items.Count - $qBlocks.Count - $aBlocks.Count
    Write-Host ("[run] blocking: {0} secret, {1} quality, {2} AI check." -f $secretCount, $qBlocks.Count, $aBlocks.Count)
  }
  $itemList = Join-HtmlLines $items 30

  # ---------------------------------------------------------------- 5. override: an approver retried this failed job
  #        An override does not move "the last passed commit", so the next push is blocked again until it is fixed.
  $released = $false
  if ($code -eq 1) {
    $global:LASTEXITCODE = 99
    $ErrorActionPreference = "Continue"
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptDir "Resolve-Override.ps1")
    $ErrorActionPreference = "Stop"
    if ($LASTEXITCODE -eq 0) {
      $code = 0
      $released = $true
      Send-JobNotice "released" $script:Job.Managers @{ count = $items.Count } @{ list = $itemList; ai_note = $aiNote; quality_legend = $qLegend; warn_section = $warnSection; ai_section = $aiSection } $true
      Write-Host "WARN: the remaining findings were released by an approver."
    }
  }

  if ($code -ne 0) {
    # ---------------------------------------------------------------- 6. still blocked (1 = findings; anything else = the scan failed)
    if ($code -eq 1) {
      Send-JobNotice "blocked" $script:Job.PusherTo @{ count = $items.Count } @{ list = $itemList; ai_note = $aiNote; quality_legend = $qLegend; warn_section = $warnSection; ai_section = $aiSection } $true
    }
    $exitCode = $code
  } else {
    # ---------------------------------------------------------------- 7. passed (not when released): record it for the next comparison
    if (-not $released) {
      $global:LASTEXITCODE = 99
      $ErrorActionPreference = "Continue"
      & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptDir "Scan-Secrets.ps1") -Root $ProjectDir -MarkPassed
      $ErrorActionPreference = "Stop"
      # nothing blocked: one mail when the AI check was not complete, or when there are warnings (no webhook, to keep
      # the channel quiet)
      if ($aiNote) {
        Send-JobNotice "incomplete" $script:Job.PusherTo $null @{ ai_note = $aiNote; warn_section = $warnSection } $false
      } elseif ($warnSection) {
        Send-JobNotice "warning" $script:Job.PusherTo $null @{ warn_section = $warnSection } $false
      }
    }
    Write-Host "OK: secret scan passed."
    $exitCode = 0

    # ---------------------------------------------------------------- 8. code review: only a request, the Agent works in the background
    #        Whatever happens here, the result of this job stays as it is.
    try {
      $sw = Get-AiOff $script:Job.OffFile
      $reviewScript = Join-Path $scriptDir "Send-CodeReview.ps1"
      if ($sw.Off) {
        Write-Host ("[review] not asked, AI is switched off (" + $sw.Why + ").")
      } elseif ($agentDown) {
        Write-Host "[review] not asked, the Agent is in trouble. The next push to this branch asks for these commits too."
      } elseif (Test-Path -LiteralPath $reviewScript -PathType Leaf) {
        $t = [System.Diagnostics.Stopwatch]::StartNew()
        [void](Invoke-Child $reviewScript @("-Root", $ProjectDir) 120)
        Add-StepTime "code review request" $t
      }
    } catch {
      $ErrorActionPreference = "Stop"
      Write-Host ("[run] WARN: the code review request could not be sent: " + $_.Exception.Message)
    }
    $exitCode = 0
  }
  Write-StepTimes
}
catch {
  Write-Host ("[run] ERROR: " + $_.Exception.Message)
  $exitCode = 2
}
finally {
  if ($workDir -and (Test-Path -LiteralPath $workDir)) {
    Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
  }
}
exit $exitCode
