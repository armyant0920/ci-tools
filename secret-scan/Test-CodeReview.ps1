# Test-CodeReview.ps1 - trial run of the code-review Agent on one commit: send the request, WAIT for the answer,
# then show the report, the category codes it contains, and what a CI gate would do with them.
#
# Purpose: Send-CodeReview.ps1 (what CI runs) only sends the request and never reads the answer. This script sends
#          the same request, waits for the job, and reads the report - so that a change of the Agent's prompt or
#          skill can be checked from a developer machine, and so that the same commit can be asked several times
#          to see whether the answer is repeatable. Nothing here is used by CI.
#
# What it needs: the commit must already be pushed to GitLab (the Agent reads it from there by itself).
# Side effect  : every run makes the Agent write one comment on that commit. Use a test branch.
#
# How the report is read (the Agent answers with a Markdown report, see its skill code_review_report):
#   - an item is a list line ("- ...") that contains a category code (BUG, SQL_IN_CONTROLLER, ...)
#   - the heading above it gives the level: high / medium / low
#   - an item marked as "to be confirmed" is uncertain: it never blocks
#   - BLOCK = the code is listed in -BlockCategories and the item is not uncertain; everything else is a warning
#
# Parameters:
#   -Sha              REQUIRED. The full 40-character commit id (git rev-parse HEAD).
#   -ProjectId        REQUIRED (or CI_PROJECT_ID). The numeric GitLab project id.
#   -ProjectPath      optional: group/project, only shown in the request text.
#   -Expect           category codes the report must contain, separated by , or ;   (missing one = FAIL)
#   -ExpectOnly       also FAIL when the report contains a code that is not in -Expect
#   -BlockCategories  category codes that would block CI (only shown as BLOCK / warn; this script blocks nothing)
#   -Categories       all known category codes (default: the nine codes of the rules skill)
#   -Runs             ask the same commit this many times, one after the other (default 1)
#   -WaitSec          the longest time to wait for one job (default 900); -PollSec = seconds between looks (default 10)
#   -SystemCode, -ProgramCode   optional: another Agent program, for example a copy used for trying a new prompt
#   -OutDir           where the raw answers and the reports are kept (default: <temp>\code-review-test)
#
# Settings (environment variables):
#   GITLAB_AGENT_API_KEY      REQUIRED. X-Api-Key of the Agent system the review Agent belongs to. Never in a file.
#   CODE_REVIEW_AGENT_URL, CODE_REVIEW_SYSTEM_CODE, CODE_REVIEW_PROGRAM_CODE   optional overrides, as in Send-CodeReview.ps1
#
# Example:
#   $env:GITLAB_AGENT_API_KEY = "..."
#   powershell -ExecutionPolicy Bypass -File Test-CodeReview.ps1 -ProjectId 1366 -Sha <40 chars> `
#     -Expect "SQL_IN_CONTROLLER,SQL_CONCAT" -BlockCategories "SQL_IN_CONTROLLER" -Runs 3
#
# Keep this file ASCII-only. The text of the request (Chinese) is in code-review-prompt.txt (UTF-8).
#
# Exit code: 0 = every run answered and contained what -Expect asks for, 1 = anything else

param(
  [string]$Sha = "",
  [string]$ProjectId = "",
  [string]$ProjectPath = "",
  [string]$Expect = "",
  [switch]$ExpectOnly,
  [string]$BlockCategories = "",
  [string]$Categories = "BUG,OBSOLETE_API,SQL_IN_CONTROLLER,SQL_CONCAT,SECURITY,SQL_SMELL,DUPLICATE_CODE,DEAD_CODE,HARDCODE",
  [int]$Runs = 1,
  [int]$WaitSec = 900,
  [int]$PollSec = 10,
  [string]$SystemCode = "",
  [string]$ProgramCode = "",
  [string]$OutDir = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Call target. Each default can be overridden by the environment variable named beside it (same as Send-CodeReview.ps1).
$defaultUrl         = "http://erppy1.cht-pt.com.tw:8000/api/v1/agent/jobs"   # CODE_REVIEW_AGENT_URL
$defaultSystemCode  = "GITLAB"                                              # CODE_REVIEW_SYSTEM_CODE
$defaultProgramCode = "CODE_REVIEW"                                         # CODE_REVIEW_PROGRAM_CODE

# One HTTP call to the Agent server. Returns the status code and the body; an answer that is not 2xx does not throw.
function Invoke-AgentHttp([string]$method, [string]$url, [string]$key, $bytes) {
  $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($url)
  $req.Method           = $method
  $req.Accept           = "application/json"
  $req.Headers.Add("X-Api-Key", $key)
  $req.Proxy            = $null            # internal service: never go through the outbound proxy
  $req.Timeout          = 30000
  $req.ReadWriteTimeout = 30000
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

# A list given as "a,b;c" as trimmed, non-empty, upper-case items. Always call it as  @(Split-Codes "...").
function Split-Codes([string]$s) {
  foreach ($item in @($s -split "[;,]")) {
    $t = ([string]$item).Trim().ToUpperInvariant()
    if ($t) { $t }
  }
}

# Collects every text value found anywhere inside a parsed JSON answer.
function Add-Strings($node, $list, [int]$depth) {
  if ($null -eq $node -or $depth -gt 12) { return }
  if ($node -is [string]) {
    [void]$list.Add([string]$node)
    return
  }
  if ($node -is [System.Array]) {
    foreach ($x in $node) { Add-Strings $x $list ($depth + 1) }
    return
  }
  if ($node -is [System.Management.Automation.PSCustomObject]) {
    foreach ($p in $node.PSObject.Properties) { Add-Strings $p.Value $list ($depth + 1) }
  }
}

$exitCode = 1
try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  # ---------------------------------------------------------------- settings
  $key = [string]$env:GITLAB_AGENT_API_KEY
  if (-not $key) { throw "GITLAB_AGENT_API_KEY is not set" }
  if (-not $ProjectId) { $ProjectId = [string]$env:CI_PROJECT_ID }
  $ProjectId = $ProjectId.Trim()
  if ($ProjectId -notmatch '^\d+$') { throw "-ProjectId is required: the numeric GitLab project id" }
  $Sha = $Sha.Trim().ToLowerInvariant()
  if ($Sha -notmatch '^[0-9a-f]{40}$') { throw "-Sha is required: the full 40-character commit id (git rev-parse HEAD)" }
  $short = $Sha.Substring(0, 8)

  $url = [string]$env:CODE_REVIEW_AGENT_URL
  if (-not $url) { $url = $defaultUrl }
  if (-not $SystemCode) { $SystemCode = [string]$env:CODE_REVIEW_SYSTEM_CODE }
  if (-not $SystemCode) { $SystemCode = $defaultSystemCode }
  if (-not $ProgramCode) { $ProgramCode = [string]$env:CODE_REVIEW_PROGRAM_CODE }
  if (-not $ProgramCode) { $ProgramCode = $defaultProgramCode }
  $userId = ([string]$env:USERNAME).Trim()
  if (-not $userId) { $userId = "ci-test" }

  if ($Runs -lt 1)    { $Runs = 1 }
  if ($Runs -gt 10)   { $Runs = 10 }
  if ($PollSec -lt 2) { $PollSec = 2 }
  if ($WaitSec -lt 30) { $WaitSec = 30 }

  $codeList   = @(Split-Codes $Categories)
  $expectList = @(Split-Codes $Expect)
  $blockList  = @(Split-Codes $BlockCategories)
  if ($codeList.Count -eq 0) { throw "-Categories is empty" }
  foreach ($c in (@($expectList) + @($blockList))) {
    if ($codeList -notcontains $c) { throw ("'" + $c + "' is not one of the category codes in -Categories") }
  }
  $codeRx = New-Object System.Text.RegularExpressions.Regex -ArgumentList ('(?<![A-Za-z_])(' + (@($codeList | ForEach-Object { [regex]::Escape($_) }) -join '|') + ')(?![A-Za-z_])')
  # "to be confirmed" / "confirm by a person", as the Agent writes them (Chinese, written as code points)
  $uncertainRx = New-Object System.Text.RegularExpressions.Regex -ArgumentList '\u5F85\u78BA\u8A8D|\u4EBA\u5DE5\u78BA\u8A8D'
  # headings of the report: (high) (medium) (low), and the "not reviewed" section
  $highRx = New-Object System.Text.RegularExpressions.Regex -ArgumentList '[\uFF08(]\u9AD8[\uFF09)]'
  $midRx  = New-Object System.Text.RegularExpressions.Regex -ArgumentList '[\uFF08(]\u4E2D[\uFF09)]'
  $lowRx  = New-Object System.Text.RegularExpressions.Regex -ArgumentList '[\uFF08(]\u4F4E[\uFF09)]'
  $skipRx = New-Object System.Text.RegularExpressions.Regex -ArgumentList '\u672A\u6AA2\u8996'

  if (-not $OutDir) { $OutDir = Join-Path ([System.IO.Path]::GetTempPath()) "code-review-test" }
  $OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
  if (-not (Test-Path -LiteralPath $OutDir)) { [void](New-Item -ItemType Directory -Path $OutDir -Force) }

  # the text of the request: the same file CI uses
  $template = "Review commit {sha} of project ID {project_id} ({project_path})."
  $promptFile = Join-Path $scriptDir "code-review-prompt.txt"
  if (Test-Path -LiteralPath $promptFile -PathType Leaf) {
    $t = ([System.IO.File]::ReadAllText($promptFile)).Trim()
    if ($t -and $t.Contains("{sha}") -and $t.Contains("{project_id}")) { $template = $t }
  }
  $prompt = $template.Replace("{sha}", $Sha).Replace("{project_id}", $ProjectId).Replace("{project_path}", $ProjectPath)

  $schema = [ordered]@{
    "type"       = "object"
    "properties" = [ordered]@{ "summary" = [ordered]@{ "type" = "string" } }
    "required"   = @("summary")
  }
  $payload = [ordered]@{
    "system_code"   = $SystemCode
    "program_code"  = $ProgramCode
    "user_token"    = ""
    "prompt"        = $prompt
    "output_schema" = $schema
    "user_context"  = [ordered]@{ "user_id" = $userId }
    "file_ids"      = @()
  }
  # Send bytes, not a string: Windows PowerShell would otherwise encode a string body as ISO-8859-1 and break Chinese.
  $bytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 8))

  Write-Host ("[review-test] commit {0}, project {1}, system_code={2}, program_code={3}, {4} run(s)" -f $short, $ProjectId, $SystemCode, $ProgramCode, $Runs)
  Write-Host ("[review-test] expect: {0}; block: {1}" -f ($expectList -join ","), ($blockList -join ","))
  Write-Host "[review-test] every run adds one comment to this commit in GitLab."

  # job states that end the waiting; any other word keeps it waiting until -WaitSec
  $endStates = @("succeeded", "success", "completed", "complete", "done", "finished", "failed", "error", "cancelled", "canceled", "timeout", "timed_out")
  $okStates  = @("succeeded", "success", "completed", "complete", "done", "finished")

  $summary = New-Object System.Collections.ArrayList
  $stamp   = (Get-Date).ToString("yyyyMMdd-HHmmss")

  for ($run = 1; $run -le $Runs; $run++) {
    Write-Host ""
    Write-Host ("[review-test] ---- run {0} of {1} ----" -f $run, $Runs)
    $runOk   = $false
    $state   = "not-sent"
    $found   = @()
    $missing = @($expectList)
    $extra   = @()
    $blocks  = 0
    $warns   = 0
    $timer   = [System.Diagnostics.Stopwatch]::StartNew()
    try {
      # ------------------------------------------------------------ send
      $res  = Invoke-AgentHttp "POST" $url $key $bytes
      $body = [string]$res.Body
      $shown = $body
      if ($shown.Length -gt 300) { $shown = $shown.Substring(0, 300) + " ..." }
      if ($res.Status -lt 200 -or $res.Status -ge 300) { throw ("HTTP " + $res.Status + " " + $shown) }
      $jobId = ""
      try { $jobId = [string](($body | ConvertFrom-Json).job_id) } catch { }
      if ($jobId -notmatch '^[A-Za-z0-9_-]+$') { throw ("the Agent gave no job id: " + $shown) }
      Write-Host ("[review-test] sent: job_id=" + $jobId)

      # ------------------------------------------------------------ wait
      $state    = "unknown"
      $last     = ""
      $raw      = ""
      $errors   = 0
      $deadline = (Get-Date).AddSeconds($WaitSec)
      while ($true) {
        Start-Sleep -Seconds $PollSec
        try {
          $chk = Invoke-AgentHttp "GET" ($url.TrimEnd('/') + "/" + $jobId) $key $null
          $raw = [string]$chk.Body
          if ($chk.Status -lt 200 -or $chk.Status -ge 300) { throw ("HTTP " + $chk.Status) }
          $errors = 0
          $j = $raw | ConvertFrom-Json
          if ($j.status) { $state = ([string]$j.status).Trim().ToLowerInvariant() }
        } catch {
          $errors++
          Write-Host ("[review-test]   WARN: could not read the job: " + $_.Exception.Message)
          if ($errors -ge 5) { $state = "unreadable"; break }
        }
        if ($state -ne $last) {
          Write-Host ("[review-test]   {0,4:N0}s  status={1}" -f $timer.Elapsed.TotalSeconds, $state)
          $last = $state
        }
        if ($endStates -contains $state) { break }
        if ((Get-Date) -gt $deadline) { $state = "wait-timeout (last: " + $state + ")"; break }
      }
      $timer.Stop()

      # keep the answer as it arrived, whatever it is
      $rawFile = Join-Path $OutDir ("review-{0}-{1}-run{2}.json" -f $short, $stamp, $run)
      [System.IO.File]::WriteAllText($rawFile, $raw, $utf8NoBom)
      Write-Host ("[review-test] raw answer: " + $rawFile)
      if ($okStates -notcontains $state) { throw ("the job ended with status '" + $state + "'") }

      # ------------------------------------------------------------ the report = the longest text in the answer
      $texts = New-Object System.Collections.ArrayList
      Add-Strings ($raw | ConvertFrom-Json) $texts 0
      $report = ""
      foreach ($s in $texts) { if ($s.Length -gt $report.Length) { $report = $s } }
      if ($report.Length -lt 100) {
        throw ("no report in the job answer (longest text: " + $report.Length + " chars). Look at the raw answer: the report may be delivered another way.")
      }
      $mdFile = Join-Path $OutDir ("review-{0}-{1}-run{2}.md" -f $short, $stamp, $run)
      [System.IO.File]::WriteAllText($mdFile, $report, $utf8NoBom)
      Write-Host ("[review-test] report ({0} chars): {1}" -f $report.Length, $mdFile)
      if ($report.Contains("[REVIEW_FAILED]")) { throw "the Agent answered [REVIEW_FAILED]" }

      # ------------------------------------------------------------ items: level, category code, certain or not
      $level = "-"
      $foundSet = @{}
      foreach ($ln in @($report -split "`n")) {
        $line = ([string]$ln).Trim()
        if (-not $line) { continue }
        if ($line.StartsWith("#")) {
          if     ($highRx.IsMatch($line)) { $level = "high" }
          elseif ($midRx.IsMatch($line))  { $level = "medium" }
          elseif ($lowRx.IsMatch($line))  { $level = "low" }
          elseif ($skipRx.IsMatch($line)) { $level = "not-reviewed" }
          continue
        }
        $ms = $codeRx.Matches($line)
        if ($ms.Count -eq 0) { continue }
        $isItem = $line.StartsWith("-") -or $line.StartsWith("*")
        foreach ($m in $ms) {
          $code = $m.Groups[1].Value
          $foundSet[$code] = $true
          if (-not $isItem) { continue }
          $uncertain = $uncertainRx.IsMatch($line)
          $verdict = "warn "
          if (($blockList -contains $code) -and (-not $uncertain)) { $verdict = "BLOCK" }
          if ($verdict -eq "BLOCK") { $blocks++ } else { $warns++ }
          $sure = "certain  "
          if ($uncertain) { $sure = "uncertain" }
          $textShown = $line
          if ($textShown.Length -gt 140) { $textShown = $textShown.Substring(0, 140) + " ..." }
          Write-Host ("  {0}  {1,-12} {2}  {3,-18} {4}" -f $verdict, $level, $sure, $code, $textShown)
        }
      }
      $found   = @($foundSet.Keys | Sort-Object)
      $missing = @($expectList | Where-Object { $found -notcontains $_ })
      $extra   = @($found | Where-Object { $expectList -notcontains $_ })

      $runOk = ($missing.Count -eq 0)
      if ($ExpectOnly -and $extra.Count -gt 0) { $runOk = $false }
      Write-Host ("[review-test] run {0}: {1:N0}s, found: {2}" -f $run, $timer.Elapsed.TotalSeconds, ($found -join ","))
      if ($missing.Count -gt 0) { Write-Host ("[review-test]   MISSING (expected, not reported): " + ($missing -join ",")) }
      if ($expectList.Count -gt 0 -and $extra.Count -gt 0) { Write-Host ("[review-test]   extra (reported, not expected): " + ($extra -join ",")) }
      $gate = "would pass"
      if ($blocks -gt 0) { $gate = "WOULD BLOCK" }
      Write-Host ("[review-test]   gate: {0} ({1} blocking item(s), {2} warning item(s))" -f $gate, $blocks, $warns)
    } catch {
      $timer.Stop()
      $runOk = $false
      Write-Host ("[review-test] run {0} FAILED: {1}" -f $run, $_.Exception.Message)
    }
    [void]$summary.Add((New-Object PSObject -Property @{
      Run = $run; Ok = $runOk; Seconds = [int]$timer.Elapsed.TotalSeconds; Found = ($found -join ",")
      Missing = ($missing -join ","); Extra = ($extra -join ","); Blocks = $blocks
    }))
  }

  # ---------------------------------------------------------------- all runs side by side: is the answer repeatable?
  Write-Host ""
  Write-Host "[review-test] ---- summary ----"
  $allOk = $true
  $shapes = @{}
  foreach ($r in $summary) {
    $mark = "OK  "
    if (-not $r.Ok) { $mark = "FAIL"; $allOk = $false }
    $shapes[[string]$r.Found] = $true
    Write-Host ("  run {0}  {1}  {2,4}s  block={3}  found={4}  missing={5}" -f $r.Run, $mark, $r.Seconds, $r.Blocks, $r.Found, $r.Missing)
  }
  if ($Runs -gt 1) {
    if ($shapes.Count -eq 1) {
      Write-Host "[review-test] the same category codes in every run."
    } else {
      Write-Host ("[review-test] NOT repeatable: {0} different sets of category codes in {1} runs." -f $shapes.Count, $Runs)
    }
  }
  if ($allOk) {
    Write-Host "[review-test] OK"
    $exitCode = 0
  } else {
    Write-Host "[review-test] FAILED"
    $exitCode = 1
  }
}
catch {
  Write-Host ("[review-test] ERROR: " + $_.Exception.Message)
  $exitCode = 1
}
exit $exitCode
