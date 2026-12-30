# JobCommon.ps1 - the helpers of Run-SecretScan.ps1: settings, time limits, step times, mails.
#
# Dot-sourced by Run-SecretScan.ps1, after Common.ps1 and AiSwitch.ps1.
#
# Keep this file ASCII-only.

$script:ProjectCfg = $null     # projects\<project>.json, when there is one
$script:DefaultCfg = $null     # projects\_default.json
$script:Templates  = $null     # mail-templates.json
$script:BaseText   = @{}       # values every notice of this job uses
$script:Job        = @{}       # what Initialize-Job found out about this job
$script:StepTimes  = New-Object System.Collections.ArrayList
$script:JobTimer   = [System.Diagnostics.Stopwatch]::StartNew()

# ---------------------------------------------------------------- project settings

# True when the project settings, or else the defaults, have this item (even with an empty value).
function Test-Setting([string]$name) {
  foreach ($src in @($script:ProjectCfg, $script:DefaultCfg)) {
    if ($null -ne $src -and ($src.PSObject.Properties.Name -contains $name)) { return $true }
  }
  return $false
}

# An item of the project settings; when the project file does not have it, the item of the defaults.
function Get-Setting([string]$name) {
  foreach ($src in @($script:ProjectCfg, $script:DefaultCfg)) {
    if ($null -ne $src -and ($src.PSObject.Properties.Name -contains $name)) { return $src.$name }
  }
  return $null
}

# A list item (JSON array) as trimmed, non-empty strings. Always call it as  @(Get-SettingList "name").
function Get-SettingList([string]$name) {
  $v = Get-Setting $name
  if ($null -eq $v) { return }
  foreach ($item in @($v)) {
    $t = ([string]$item).Trim()
    if ($t) { $t }
  }
}

# A true / false item. $default is used when neither file has it.
function Get-SettingBool([string]$name, [bool]$default) {
  if (-not (Test-Setting $name)) { return $default }
  $t = ([string](Get-Setting $name)).Trim().ToLowerInvariant()
  if ($default) { return ($t -ne "false") }
  return ($t -eq "true")
}

# A whole number between $min and $max. $default is used when neither file has it or the value is not such a number.
function Get-SettingInt([string]$name, [int]$default, [int]$min, [int]$max) {
  if (-not (Test-Setting $name)) { return $default }
  $n = 0
  if (-not [int]::TryParse(([string](Get-Setting $name)).Trim(), [ref]$n)) { return $default }
  if ($n -lt $min -or $n -gt $max) { return $default }
  return $n
}

# The name of an Agent program, or "" when it is empty or holds anything unexpected.
function Get-SettingProgram([string]$name) {
  $t = ([string](Get-Setting $name)).Trim()
  if ($t -notmatch '^[A-Za-z0-9_-]+$') { return "" }
  return $t
}

# True when the branch (or tag) of this job is named in the list item $name. An empty or missing list names every
# branch. Entries may use the wildcards * and ?.
function Test-RefInSetting([string]$name) {
  $list = @(Get-SettingList $name)
  if ($list.Count -eq 0) { return $true }
  $ref   = [string]$env:CI_COMMIT_REF_NAME
  $isTag = [bool]$env:CI_COMMIT_TAG
  foreach ($entry in $list) {
    # "@tags" stands for every Tag, whatever its name (a Tag cannot be left out by giving it another name)
    if (([string]$entry).Trim() -eq "@tags") {
      if ($isTag) { return $true }
      continue
    }
    try { if ($ref -like $entry) { return $true } } catch { }
  }
  return $false
}

# A whole number from a settings file, kept inside min..max; the default when it is missing or not a number.
function Get-NumberSetting($doc, [string]$name, [int]$default, [int]$min, [int]$max) {
  $v = $default
  if ($null -ne $doc -and ($doc.PSObject.Properties.Name -contains $name)) {
    $n = 0
    if ([int]::TryParse(([string]$doc.$name).Trim(), [ref]$n)) { $v = $n }
  }
  if ($v -lt $min) { $v = $min }
  if ($v -gt $max) { $v = $max }
  return $v
}

# Reads the settings of this project, passes on what the other scripts read from the environment, and works out the
# recipients. Fills $script:ProjectCfg, DefaultCfg, Templates, BaseText and Job.
function Initialize-Job([string]$toolsDir) {
  # projects\<group>\<project>.json, else projects\<project>.json, else only projects\_default.json
  $projectsDir = Join-Path $toolsDir "projects"
  $defaultFile = Join-Path $projectsDir "_default.json"
  if (Test-Path -LiteralPath $defaultFile -PathType Leaf) { $script:DefaultCfg = Read-JsonFile $defaultFile }
  $cfgSource = "_default.json only"
  foreach ($candidate in @([string]$env:CI_PROJECT_PATH, [string]$env:CI_PROJECT_NAME)) {
    if (-not $candidate) { continue }
    if ($candidate -notmatch '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$') { continue }
    if ($candidate.Contains("..")) { continue }
    $file = Join-Path $projectsDir ($candidate.Replace('/', '\') + ".json")
    if (Test-Path -LiteralPath $file -PathType Leaf) {
      $script:ProjectCfg = Read-JsonFile $file
      $cfgSource = $candidate + ".json"
      break
    }
  }

  # values the scanner scripts read from the environment (the child processes inherit them)
  $mains = @(Get-SettingList "main_branches")
  if ($mains.Count -gt 0) { $env:SCAN_MAIN_BRANCHES = ($mains -join ";") }
  $guards = @(Get-SettingList "guard_branches")
  if ($guards.Count -gt 0) { $env:SCAN_GUARD_BRANCHES = ($guards -join ";") }
  $approvers = @(Get-SettingList "approvers")
  $approverSource = "GitLab variable SCAN_APPROVERS"
  if ($approvers.Count -gt 0) {
    $env:SCAN_APPROVERS = ($approvers -join ";")
    $approverSource = "project settings"
  }
  if (Test-Setting "ai_skill") {
    # an empty value removes the variable: the review then uses the prompt file
    $env:ERP_AGENT_SKILL         = ([string](Get-Setting "ai_skill")).Trim()
    $env:ERP_AGENT_SKILL_VERSION = ([string](Get-Setting "ai_skill_version")).Trim()
  }
  $env:SCAN_PROJECT_DESCRIPTION = ([string](Get-Setting "description")).Trim()
  # the code review (Send-CodeReview.ps1 reads these)
  if (Test-Setting "code_review") {
    $env:CODE_REVIEW_ENABLED = ([string](Get-Setting "code_review")).Trim().ToLowerInvariant()
  }
  if (Test-Setting "code_review_max_commits") {
    $env:CODE_REVIEW_MAX_COMMITS = ([string](Get-Setting "code_review_max_commits")).Trim()
  }

  # new sites: the projects listed in new_site_projects also get the rules marked "new_site"
  $isNewSite = $false
  $newSites  = @(Get-SettingList "new_site_projects")
  foreach ($pk in @([string]$env:CI_PROJECT_PATH, [string]$env:CI_PROJECT_NAME)) {
    if ($pk -and ($newSites -contains $pk)) { $isNewSite = $true }
  }

  # recipients
  $mailProject = ([string](Get-Setting "mail_project")).Trim()
  if (-not $mailProject) { $mailProject = [string]$env:ERP_EMAIL }
  $managers = ([string](Get-Setting "mail_managers")).Trim()
  if (-not $managers) { $managers = [string]$env:MANAGER_EMAIL }
  if (-not $managers) { $managers = $mailProject }
  # blocked and warning notices: always the pusher; on the listed branches and on tags also the project recipients
  $pusherTo = [string]$env:GITLAB_USER_EMAIL
  $notifyBranches = @(Get-SettingList "notify_project_branches")
  if ($notifyBranches.Count -eq 0) { $notifyBranches = @("develop") }
  if ($env:CI_COMMIT_TAG -or ($notifyBranches -contains [string]$env:CI_COMMIT_REF_NAME)) {
    $pusherTo = $pusherTo + ";" + $mailProject
  }

  # texts and the values every notice uses
  try {
    $script:Templates = Read-JsonFile (Join-Path $toolsDir "mail-templates.json")
  } catch {
    Write-Host ("[run] WARN: mail-templates.json could not be read: " + $_.Exception.Message)
  }
  $sha = [string]$env:CI_COMMIT_SHA
  if ($sha.Length -gt 8) { $sha = $sha.Substring(0, 8) }
  $script:BaseText = @{
    project      = [string]$env:CI_PROJECT_NAME
    ref          = [string]$env:CI_COMMIT_REF_NAME
    sha          = $sha
    user         = [string]$env:GITLAB_USER_NAME
    login        = [string]$env:GITLAB_USER_LOGIN
    pipeline_url = ([string]$env:CI_PROJECT_URL + "/pipelines/" + [string]$env:CI_PIPELINE_ID)
  }

  $script:Job = @{
    ToolsVersion   = (Split-Path -Leaf (Split-Path -Parent $toolsDir))
    CfgSource      = $cfgSource
    ApproverSource = $approverSource
    IsNewSite      = $isNewSite
    Managers       = $managers
    PusherTo       = $pusherTo
    OffFile        = (Get-AiOffFile $toolsDir)
  }
}

# ---------------------------------------------------------------- child processes with a time limit

# One argument for a Windows command line.
function ConvertTo-Argument([string]$a) {
  if ($a -and ($a -notmatch '[\s"]')) { return $a }
  $s = [regex]::Replace($a, '(\\*)"', '$1$1\"')        # backslashes in front of a quote count double
  $s = [regex]::Replace($s, '(\\+)$', '$1$1')          # and so do those in front of the closing quote
  return ('"' + $s + '"')
}

# Runs one script in its own PowerShell process and waits for it at most $limitSec. Its output goes to the job log
# as it comes. Returns its exit code; 124 = it took too long and was ended, together with everything it started.
function Invoke-Child([string]$scriptFile, [string[]]$scriptArgs, [int]$limitSec) {
  $ErrorActionPreference = "Continue"                  # local to this function
  $all = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $scriptFile) + @($scriptArgs | Where-Object { $null -ne $_ })
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName         = "powershell.exe"
  $psi.Arguments        = (@($all | ForEach-Object { ConvertTo-Argument ([string]$_) }) -join " ")
  $psi.UseShellExecute  = $false                       # the child writes to the same output as this process
  $psi.WorkingDirectory = (Get-Location).ProviderPath
  $p = [System.Diagnostics.Process]::Start($psi)
  try {
    if ($p.WaitForExit($limitSec * 1000)) { return [int]$p.ExitCode }
    Write-Host ("[run] WARN: {0} did not finish within {1} s and is ended now." -f (Split-Path -Leaf $scriptFile), $limitSec)
    & taskkill.exe /PID $p.Id /T /F 2>&1 | Out-Null
    [void]$p.WaitForExit(10000)
    return 124
  } finally {
    $p.Close()
  }
}

# ---------------------------------------------------------------- how long each step took

# Notes the time since $timer was started under $name.
function Add-StepTime([string]$name, $timer) {
  [void]$script:StepTimes.Add(("{0} {1:N0}s" -f $name, $timer.Elapsed.TotalSeconds))
}

function Write-StepTimes {
  Write-Host ("[time] {0}; this job {1:N0}s." -f (@($script:StepTimes) -join ", "), $script:JobTimer.Elapsed.TotalSeconds)
}

# ---------------------------------------------------------------- mails

# Sends one notice of this job: the job's common values plus the given ones.
function Send-JobNotice([string]$kind, [string]$recipients, $extraText, $html, [bool]$useWebhook) {
  $text = @{}
  foreach ($k in @($script:BaseText.Keys)) { $text[$k] = $script:BaseText[$k] }
  if ($extraText) { foreach ($k in @($extraText.Keys)) { $text[$k] = $extraText[$k] } }
  Write-Host ("[mail] notice '" + $kind + "' for: " + $recipients)
  Send-Notice $script:Templates $kind $recipients $text $html $useWebhook
}

# The descriptions of the rules named in the lines ("<path>:<line>  <rule> ..."), as an HTML block for the mails.
# Empty when there is nothing to show.
function Get-RuleLegend($lines, [string]$rulesFile) {
  try {
    $itemTpl = Get-TemplateText $script:Templates "sections" "legend_item"
    $used = @($lines | ForEach-Object { if ([string]$_ -match '^.+?:\d+  (\S+)') { $Matches[1] } } | Sort-Object -Unique)
    if ((-not $itemTpl) -or ($used.Count -eq 0)) { return "" }
    $doc = Read-JsonFile $rulesFile
    $legendItems = @($doc.rules | Where-Object { $_ -and ($used -contains $_.name) } | ForEach-Object {
      Expand-Template $itemTpl @{ name = (ConvertTo-HtmlText $_.name); description = (ConvertTo-HtmlText $_.description) }
    })
    if ($legendItems.Count -eq 0) { return "" }
    return (Expand-Template (Get-TemplateText $script:Templates "sections" "legend") @{ legend = ($legendItems -join "<br>") })
  } catch {
    Write-Host ("[run] WARN: could not build the rule legend: " + $_.Exception.Message)
    return ""
  }
}

# The mail section for a list of warnings. $section = the text of mail-templates.json: warn, quality_warn, ai_check_warn
function Get-WarnSection([string]$section, $lines, [string]$rulesFile) {
  $s = ""
  try {
    $s = Expand-Template (Get-TemplateText $script:Templates "sections" $section) @{
      count        = @($lines).Count
      list         = (Join-HtmlLines $lines 30)
      legend_block = (Get-RuleLegend $lines $rulesFile)
    }
  } catch {
    Write-Host ("[run] WARN: could not prepare the mail section '" + $section + "': " + $_.Exception.Message)
  }
  if (-not $s) { $s = "<p>" + (Join-HtmlLines $lines 30) + "</p>" }
  return $s
}

# The lines of a text file, or nothing when it does not exist. Always call it as  @(Get-FileLines $path).
function Get-FileLines([string]$path) {
  if ($path -and (Test-Path -LiteralPath $path -PathType Leaf)) { return [System.IO.File]::ReadAllLines($path) }
}

# ---------------------------------------------------------------- the AI check: what is said when it was not complete

# The lines "name=value" of a small text file as a hashtable.
function Read-Pairs([string]$path) {
  $h = @{}
  foreach ($ln in @(Get-FileLines $path)) {
    $i = $ln.IndexOf("=")
    if ($i -gt 0) { $h[$ln.Substring(0, $i)] = $ln.Substring($i + 1) }
  }
  return $h
}

# True when at least one of the listed files is of a kind the AI check looks at ("paths" of ai-check-rules.json).
function Test-AiFiles([string]$listFile, $cfg) {
  $patterns = @($cfg.paths | Where-Object { $_ })
  if ($patterns.Count -eq 0) { $patterns = @("*.cs") }
  foreach ($f in @(Get-FileLines $listFile)) {
    foreach ($p in $patterns) { if ($f -like $p) { return $true } }
  }
  return $false
}

# The mail section that says that the AI check was not complete. $why: a why_... text of mail-templates.json.
# $lines: the parts that were not checked; $changedCount: how many of them changed since the last passed commit.
function Get-IncompleteSection([string]$why, [string]$detail, $lines, [int]$changedCount) {
  $count = @($lines).Count
  $scope = "ai_incomplete_all"
  if ($count -gt 0) { $scope = "ai_incomplete_part" }
  $which = "ai_incomplete_old"
  if ($changedCount -gt 0) { $which = "ai_incomplete_new" }
  $s = ""
  try {
    $s = Expand-Template (Get-TemplateText $script:Templates "sections" "ai_incomplete") @{
      why    = (ConvertTo-HtmlText (Get-TemplateText $script:Templates "sections" ("why_" + $why)))
      detail = (ConvertTo-HtmlText $detail)
      scope  = (Expand-Template (Get-TemplateText $script:Templates "sections" $scope) @{ count = $count; list = (Join-HtmlLines $lines 30); which = (Expand-Template (Get-TemplateText $script:Templates "sections" $which) @{ changed = $changedCount }) })
    }
  } catch {
    Write-Host ("[run] WARN: could not prepare the mail section 'ai_incomplete': " + $_.Exception.Message)
  }
  if (-not $s) { $s = "<p>AI check INCOMPLETE: " + (ConvertTo-HtmlText $detail) + "</p>" }
  return $s
}

# Tells people that the Agent is in trouble. $status: what Invoke-AiCodeCheck.ps1 wrote with -StatusPath.
# Only the first job of a quiet time sends a mail, whatever project it is: they all ask the same Agent.
function Send-AgentAlert($status, [int]$waitSec) {
  $kind = [string]$status["kind"]
  if (@("timeout", "down", "refused", "bad", "stopped") -notcontains $kind) { $kind = "down" }
  $own   = New-Object PSObject -Property @{ ai_alert_quiet_minutes = (Get-Setting "ai_alert_quiet_minutes") }
  $quiet = Get-NumberSetting $own "ai_alert_quiet_minutes" 30 0 1440
  $to    = ([string](Get-Setting "ai_alert_mail")).Trim()
  if (-not $to) { $to = $script:Job.Managers }

  $mark = Join-Path (Get-StateRoot) ("ai-alert-" + $kind + ".txt")
  try {
    if (Test-Path -LiteralPath $mark -PathType Leaf) {
      $last = (Get-Item -LiteralPath $mark).LastWriteTime
      if ($last -gt (Get-Date).AddMinutes(-$quiet)) {
        Write-Host ("[ai] ALERT ({0}): no mail, one about this was sent at {1:HH:mm} (ai_alert_quiet_minutes: {2})." -f $kind, $last, $quiet)
        return
      }
    }
    [System.IO.File]::WriteAllText($mark, ([string]$env:CI_PROJECT_NAME + " " + [string]$env:CI_JOB_ID))
  } catch {
    Write-Host ("[ai] WARN: could not write " + $mark + ": " + $_.Exception.Message)
  }

  Write-Host ("[ai] ALERT ({0}): a mail goes to: {1}" -f $kind, $to)
  Send-JobNotice "ai_alert" $to @{
    job         = ([string]$env:CI_JOB_NAME + " #" + [string]$env:CI_JOB_ID)
    what        = (Get-TemplateText $script:Templates "ai_alert" ("what_" + $kind))
    timeouts    = [string]$status["timeouts"]
    failures    = [string]$status["failures"]
    not_checked = [string]$status["not_checked"]
    reason      = [string]$status["reason"]
    wait        = $waitSec
    quiet       = $quiet
    file        = $script:Job.OffFile
  } $null $false
}
