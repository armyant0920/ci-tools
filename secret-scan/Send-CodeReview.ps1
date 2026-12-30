# Send-CodeReview.ps1 - asks the code-review Agent to look at the commits of this push. A request only, no waiting.
#
# Called at the end of Run-SecretScan.ps1, and only when the secret scan let the job pass. The Agent works in the
# background (a job on the Agent server), reads the commit from GitLab by itself and writes its report as a
# comment on that commit. This script never waits for it and can never change the result of the CI job.
#
# Which commits: the Agent looks at one commit at a time, and only at that commit's own changes. A pipeline runs
# on the newest commit of a push. That one is often a merge commit, which has no changes of its own, and the other
# commits of the same push never get a pipeline. So this script lists the commits that are new on this branch
# since its previous run, leaves out merge commits and the commits it has already sent (on any branch), and
# sends the newest ones, at most CODE_REVIEW_MAX_COMMITS. The others are only written to the log.
#   first run on a branch : the newest commit; when that is a merge commit, the commits the merge brought in
#   tags                  : nothing is sent (their commits were sent when they were pushed to a branch)
#
# Settings:
#   GITLAB_AGENT_API_KEY      REQUIRED (GitLab variable). X-Api-Key of the Agent system the review Agent belongs
#                             to. Not set = this step is skipped. Never put the key in a file.
#   CODE_REVIEW_ENABLED       "false" switches this step off (Run-SecretScan.ps1 sets it from the project settings)
#   CODE_REVIEW_MAX_COMMITS   the most commits sent per run (default 3)
#   CODE_REVIEW_MAX_ITERATIONS  optional: max_iterations for the job, 1..40 (0 is refused by the Agent, so it is
#                             clamped to 1). Not set = the Agent's own default, which on this Runner keeps the
#                             review reading until it runs out of tool rounds (40 observed).
#   CODE_REVIEW_TIMEOUT_SEC   optional: timeout_sec for the job. Not set = the Agent's own default.
#                             "options" is sent only when at least one of these two is set: while neither variable
#                             exists the request body is exactly what it was before.
#   CODE_REVIEW_AGENT_URL     optional override of the URL that creates a job
#   CODE_REVIEW_SYSTEM_CODE, CODE_REVIEW_PROGRAM_CODE   optional overrides (default GITLAB / CODE_REVIEW)
#   SECRET_SCAN_STATE_DIR     optional: folder on the Runner host for state files (the same one the scan uses)
#
# State (on the Runner host, in the project's state folder):
#   review-base-<branch>.txt  the newest commit of the previous run on this branch
#   review-sent.txt           the commits already sent, one per line
#
# A commit counts as sent when the Agent took the job and did not refuse it within the first two seconds
# (a wrong key or an unknown program is refused right away).
#
# -DryRun   show which commits would be sent; nothing is sent and nothing is remembered
#
# Keep this file ASCII-only. The text of the request (Chinese) is in code-review-prompt.txt (UTF-8).
#
# Exit code: always 0

param(
  [string]$Root = "",
  [switch]$DryRun
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Call target. Each default can be overridden by the environment variable named beside it.
$defaultUrl         = "http://erppy1.cht-pt.com.tw:8000/api/v1/agent/jobs"   # CODE_REVIEW_AGENT_URL
$defaultSystemCode  = "GITLAB"                                              # CODE_REVIEW_SYSTEM_CODE
$defaultProgramCode = "CODE_REVIEW"                                         # CODE_REVIEW_PROGRAM_CODE

# Runs git in the repository and returns its output lines. $script:GitOk tells whether git succeeded.
function Invoke-GitText([string[]]$gitArgs) {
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

# One HTTP call to the Agent server. Returns the status code and the body; an answer that is not 2xx does not throw.
function Invoke-AgentHttp([string]$method, [string]$url, [string]$key, $bytes) {
  $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($url)
  $req.Method           = $method
  $req.Accept           = "application/json"
  $req.Headers.Add("X-Api-Key", $key)
  $req.Proxy            = $null            # internal service: never go through the outbound proxy
  $req.Timeout          = 20000            # these calls answer at once; never hold the CI job up
  $req.ReadWriteTimeout = 20000
  $resp = $null
  try {
    if ($null -ne $bytes) {
      $req.ContentType   = "application/json; charset=utf-8"
      $req.ServicePoint.Expect100Continue = $false
      $req.ContentLength = $bytes.Length
      $rs = $req.GetRequestStream()
      $rs.Write($bytes, 0, $bytes.Length)
      $rs.Close()
    }
    $resp = $req.GetResponse()
  } catch {
    # A non-2xx answer arrives as a WebException; keep its body so the reason is visible.
    $ex = $_.Exception
    while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
    if ($ex -and $ex.Response) { $resp = $ex.Response } else { throw }
  }
  $status = [int]$resp.StatusCode
  $reader = New-Object System.IO.StreamReader -ArgumentList $resp.GetResponseStream(), ([System.Text.Encoding]::UTF8)
  $body = $reader.ReadToEnd()
  $reader.Close()
  $resp.Close()
  return @{ Status = $status; Body = $body }
}

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  # ---------------------------------------------------------------- is there anything to do?
  if (([string]$env:CODE_REVIEW_ENABLED).Trim().ToLowerInvariant() -eq "false") {
    Write-Host "[review] switched off in the project settings; skipped."
    exit 0
  }
  $projectId = ([string]$env:CI_PROJECT_ID).Trim()
  $head      = ([string]$env:CI_COMMIT_SHA).Trim().ToLowerInvariant()
  $ref       = ([string]$env:CI_COMMIT_REF_NAME).Trim()
  if (($projectId -notmatch '^\d+$') -or ($head -notmatch '^[0-9a-f]{40}$') -or (-not $ref)) {
    Write-Host "[review] not running in GitLab CI; skipped."
    exit 0
  }
  if ($env:CI_COMMIT_TAG) {
    Write-Host "[review] this is a tag; its commits were sent when they were pushed to a branch. Skipped."
    exit 0
  }
  $key = [string]$env:GITLAB_AGENT_API_KEY
  if (-not $key -and -not $DryRun) {
    Write-Host "[review] GITLAB_AGENT_API_KEY is not set; skipped."
    exit 0
  }

  if (-not $Root) { $Root = [string]$env:CI_PROJECT_DIR }
  if (-not $Root) { $Root = (Get-Location).ProviderPath }
  $script:RepoDir = (Resolve-Path -LiteralPath $Root).ProviderPath.TrimEnd('\', '/')

  $max = 3
  $n = 0
  if ([int]::TryParse(([string]$env:CODE_REVIEW_MAX_COMMITS).Trim(), [ref]$n)) { $max = $n }
  if ($max -lt 1)  { $max = 1 }
  if ($max -gt 20) { $max = 20 }

  # ---------------------------------------------------------------- limits for the job itself
  # Invoke-AiReview.ps1 sends "options" and its calls stay short and repeatable; this step never did, so the Agent
  # answered with its own defaults. Both variables are opt-in - with neither set nothing is added to the body, so
  # an Agent that does not accept "options" for jobs keeps receiving exactly what it accepted before.
  $jobOptions = $null
  $maxIter    = ([string]$env:CODE_REVIEW_MAX_ITERATIONS).Trim()
  $jobTimeout = ([string]$env:CODE_REVIEW_TIMEOUT_SEC).Trim()
  if (($maxIter -match '^\d+$') -or ($jobTimeout -match '^\d+$')) {
    $jobOptions = [ordered]@{}
    if ($maxIter -match '^\d+$') {
      $v = [int]$maxIter
      # the Agent checks this itself and answers HTTP 422 "Input should be greater than or equal to 1" for 0, and a
      # refused request means the commit never gets a review, so the low end is clamped rather than passed through
      if ($v -lt 1)  { $v = 1 }
      if ($v -gt 40) { $v = 40 }
      $jobOptions["max_iterations"] = $v
    }
    if ($jobTimeout -match '^\d+$') {
      $v = [int]$jobTimeout
      if ($v -lt 30)   { $v = 30 }
      if ($v -gt 3600) { $v = 3600 }
      $jobOptions["timeout_sec"] = $v
    }
  }
  if ($jobOptions) {
    Write-Host ("[review] job options: " + ($jobOptions | ConvertTo-Json -Compress))
  } else {
    Write-Host "[review] job options: none sent, the Agent uses its own defaults."
  }

  # ---------------------------------------------------------------- state folder (outside the repo, on the Runner host)
  $stateRoot = [string]$env:SECRET_SCAN_STATE_DIR
  if (-not $stateRoot) { $stateRoot = Join-Path ([System.IO.Path]::GetTempPath()) "secret-scan-state" }
  $stateDir = Join-Path $stateRoot ("project-" + $projectId)
  if (-not (Test-Path -LiteralPath $stateDir)) { [void](New-Item -ItemType Directory -Path $stateDir -Force) }
  $baseFile = Join-Path $stateDir ("review-base-branch-" + ($ref -replace '[^A-Za-z0-9_.-]', '_') + ".txt")
  $sentFile = Join-Path $stateDir "review-sent.txt"

  # ---------------------------------------------------------------- the commits that are new on this branch
  $base = ""
  if (Test-Path -LiteralPath $baseFile -PathType Leaf) {
    $rec = ([System.IO.File]::ReadAllText($baseFile)).Trim().ToLowerInvariant()
    if ($rec -match '^[0-9a-f]{40}$') {
      [void]@(Invoke-GitText @("cat-file", "-e", ($rec + "^{commit}")))
      if ($script:GitOk) { $base = $rec }
    }
  }

  $found = @()
  $note  = ""
  if ($base) {
    if ($base -ne $head) {
      $found = @(Invoke-GitText @("rev-list", "--no-merges", "--max-count=200", ($base + ".." + $head)))
      if (-not $script:GitOk) { throw "git rev-list failed" }
    }
    $note = "since the previous run on this branch (" + $base.Substring(0, 8) + ")"
  } else {
    # first run on this branch: the newest commit, or what a merge commit brought in
    $parentLine = @(Invoke-GitText @("rev-list", "--parents", "-n", "1", $head))
    if (-not $script:GitOk -or $parentLine.Count -eq 0) { throw "git rev-list failed" }
    $words = @(([string]$parentLine[0]).Trim() -split '\s+' | Where-Object { $_ })
    if ($words.Count -ge 3) {
      $found = @(Invoke-GitText @("rev-list", "--no-merges", "--max-count=200", ([string]$words[1] + ".." + $head)))
      if (-not $script:GitOk) { throw "git rev-list failed" }
      $note = "first run on this branch, brought in by the merge commit"
    } else {
      $found = @($head)
      $note = "first run on this branch, the newest commit"
    }
  }
  $commits = @($found | ForEach-Object { ([string]$_).Trim().ToLowerInvariant() } | Where-Object { $_ -match '^[0-9a-f]{40}$' })

  # leave out what was already sent (on any branch), then keep the newest ones
  $sent = @{}
  $sentLines = @()
  if (Test-Path -LiteralPath $sentFile -PathType Leaf) {
    $sentLines = @([System.IO.File]::ReadAllLines($sentFile) | ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
    foreach ($s in $sentLines) { $sent[$s] = $true }
  }
  $todo    = New-Object System.Collections.ArrayList      # newest first, as git lists them
  $already = 0
  foreach ($c in $commits) {
    if ($sent.ContainsKey($c)) { $already++ } else { [void]$todo.Add($c) }
  }
  $take = [Math]::Min($todo.Count, $max)
  $over = $todo.Count - $take
  Write-Host ("[review] {0} commit(s) {1}: {2} to send, {3} sent before, {4} over the limit of {5}." -f $commits.Count, $note, $take, $already, $over, $max)
  for ($i = $take; $i -lt $todo.Count; $i++) {
    Write-Host ("[review]   not sent (over the limit): " + ([string]$todo[$i]).Substring(0, 8))
  }

  # ---------------------------------------------------------------- send them, oldest first
  $failed  = 0
  $newSent = New-Object System.Collections.ArrayList
  if ($take -gt 0) {
    $url = [string]$env:CODE_REVIEW_AGENT_URL
    if (-not $url) { $url = $defaultUrl }
    $systemCode = [string]$env:CODE_REVIEW_SYSTEM_CODE
    if (-not $systemCode) { $systemCode = $defaultSystemCode }
    $programCode = [string]$env:CODE_REVIEW_PROGRAM_CODE
    if (-not $programCode) { $programCode = $defaultProgramCode }
    $userId = ([string]$env:GITLAB_USER_LOGIN).Trim()
    if (-not $userId) { $userId = "ci" }
    Write-Host ("[review] Agent called: system_code={0}, program_code={1}" -f $systemCode, $programCode)

    # the text of the request; the file is UTF-8 and may be Chinese
    $template = "Review commit {sha} of project ID {project_id} ({project_path})."
    $promptFile = Join-Path $scriptDir "code-review-prompt.txt"
    if (Test-Path -LiteralPath $promptFile -PathType Leaf) {
      $t = ([System.IO.File]::ReadAllText($promptFile)).Trim()
      if ($t -and $t.Contains("{sha}") -and $t.Contains("{project_id}")) { $template = $t }
    }

    $schema = [ordered]@{
      "type"       = "object"
      "properties" = [ordered]@{ "summary" = [ordered]@{ "type" = "string" } }
      "required"   = @("summary")
    }

    for ($i = $take - 1; $i -ge 0; $i--) {
      $sha   = [string]$todo[$i]
      $short = $sha.Substring(0, 8)
      if ($DryRun) {
        Write-Host ("[review]   would send " + $short)
        continue
      }
      try {
        $prompt = $template.Replace("{sha}", $sha).Replace("{project_id}", $projectId).Replace("{project_path}", [string]$env:CI_PROJECT_PATH)
        $payload = [ordered]@{
          "system_code"   = $systemCode
          "program_code"  = $programCode
          "user_token"    = ""
          "prompt"        = $prompt
          "output_schema" = $schema
          "user_context"  = [ordered]@{ "user_id" = $userId }
          "file_ids"      = @()
        }
        if ($jobOptions) { $payload["options"] = $jobOptions }
        # Send bytes, not a string: Windows PowerShell would otherwise encode a string body as ISO-8859-1 and break Chinese.
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 8))

        $res   = Invoke-AgentHttp "POST" $url $key $bytes
        $body  = [string]$res.Body
        $shown = $body
        if ($shown.Length -gt 300) { $shown = $shown.Substring(0, 300) + " ..." }
        if ($res.Status -lt 200 -or $res.Status -ge 300) { throw ("HTTP " + $res.Status + " " + $shown) }
        $jobId = ""
        try {
          $r = $body | ConvertFrom-Json
          $jobId = [string]$r.job_id
        } catch { }
        if ($jobId -notmatch '^[A-Za-z0-9_-]+$') { throw ("the Agent gave no job id: " + $shown) }

        # The Agent takes a job first and checks the key and the program afterwards. So look once, shortly after,
        # whether the job was refused. A job that is waiting or running counts as sent.
        Start-Sleep -Seconds 2
        $state   = "unknown"
        $refused = ""
        try {
          $chk = Invoke-AgentHttp "GET" ($url.TrimEnd('/') + "/" + $jobId) $key $null
          $j = ([string]$chk.Body) | ConvertFrom-Json
          if ($j.status) { $state = [string]$j.status }
          if ($state -eq "failed" -or $state -eq "cancelled") {
            $refused = $state
            if ($j.error) { $refused = ([string]$j.error.code + " " + [string]$j.error.message).Trim() }
          }
        } catch { }
        if ($refused) { throw ("the Agent refused the job: " + $refused) }
        [void]$newSent.Add($sha)
        Write-Host ("[review]   sent {0}: job_id={1} status={2}" -f $short, $jobId, $state)
      } catch {
        $failed++
        Write-Host ("[review]   WARN: {0} was not sent: {1}" -f $short, $_.Exception.Message)
      }
    }
  }

  # ---------------------------------------------------------------- remember (not in a dry run)
  if (-not $DryRun) {
    if ($newSent.Count -gt 0) {
      $all = @($sentLines) + @($newSent.ToArray())
      if ($all.Count -gt 3000) { $all = @($all | Select-Object -Last 2000) }
      [System.IO.File]::WriteAllLines($sentFile, [string[]]$all, $utf8NoBom)
    }
    # the branch moves forward only when nothing failed, so that a failed request is tried again on the next push
    if ($failed -eq 0) {
      [System.IO.File]::WriteAllText($baseFile, $head, $utf8NoBom)
    } else {
      Write-Host ("[review] {0} request(s) failed; they are tried again with the next push to this branch." -f $failed)
    }
  }
  exit 0
}
catch {
  Write-Host ("[review] WARN: " + $_.Exception.Message + ". Skipped.")
  exit 0
}
