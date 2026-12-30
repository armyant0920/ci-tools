# Request-CodeReview.ps1 - asks the code-review Agent, by hand, to look at one or more commits.
#
# The same request that every CI job sends at its end (Send-CodeReview.ps1), for commits of your choice: only a
# request is sent, the Agent reads the commit from GitLab by itself and writes its report as a comment on it.
# Nothing is remembered here, so the same commit can be asked for again (it then gets another comment).
#
# Easiest: double-click Request-CodeReview.cmd in the ci-tools project; it asks for everything it needs.
#   -ProjectId   the number GitLab shows for the project (Settings > General)
#   -Sha         one or more commit ids, separated by , ; or a space. With -RepoDir short ids and names (HEAD) work too
#   -RepoDir     optional: your working copy of that project
#   -ProgramCode optional: another Agent program (default: the one Send-CodeReview.ps1 uses)
#
# A merge commit has no changes of its own: name the commits that were merged instead.
#
# The key of the Agent system GITLAB: GITLAB_AGENT_API_KEY, or it is asked for (not shown, never written to a file).
#
# Keep this file ASCII-only. The text of the request (Chinese) is in code-review-prompt.txt (UTF-8).
#
# Exit code: 0 = every commit was sent, 1 = at least one was not

param(
  [string]$ProjectId = "",
  [string]$Sha = "",
  [string]$RepoDir = "",
  [string]$ProgramCode = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# One HTTP call to the Agent server. Returns the status code and the body; an answer that is not 2xx does not throw.
function Invoke-AgentHttp([string]$method, [string]$address, [string]$key, $bytes) {
  $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($address)
  $req.Method           = $method
  $req.Accept           = "application/json"
  $req.Headers.Add("X-Api-Key", $key)
  $req.Proxy            = $null            # internal service: never go through the outbound proxy
  $req.Timeout          = 20000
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

# git in $RepoDir: the first line of its output, "" when it failed.
function Get-GitLine([string[]]$gitArgs) {
  $ErrorActionPreference = "Continue"
  $o = & git -C $RepoDir @gitArgs 2>$null
  if ($LASTEXITCODE -ne 0) { return "" }
  return ([string](@($o) | Select-Object -First 1)).Trim()
}

# The default that Send-CodeReview.ps1 has for this name, so that both always ask the same Agent program.
function Get-CiDefault([string]$name, [string]$fallback) {
  $file = Join-Path $scriptDir "Send-CodeReview.ps1"
  if (Test-Path -LiteralPath $file -PathType Leaf) {
    $m = [regex]::Match([System.IO.File]::ReadAllText($file), '(?m)^\$' + $name + '\s*=\s*"([^"]+)"')
    if ($m.Success) { return $m.Groups[1].Value }
  }
  return $fallback
}

$failed = 0
try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  if (-not $ProjectId) { $ProjectId = Read-Host "GitLab project ID (a number)" }
  $ProjectId = $ProjectId.Trim()
  if ($ProjectId -notmatch '^\d+$') { throw "the project ID must be a number" }
  if (-not $Sha) { $Sha = Read-Host "commit id(s), separated by a space" }

  $path = ""
  if ($RepoDir) {
    $RepoDir = $RepoDir.Trim().Trim('"').TrimEnd('\')
    $m = [regex]::Match((Get-GitLine @("config", "--get", "remote.origin.url")), '[:/]([^:/]+/[^/]+?)(?:\.git)?/?$')
    if ($m.Success) { $path = $m.Groups[1].Value }
  }

  $list = New-Object System.Collections.ArrayList
  foreach ($c in @($Sha -split '[,;\s]+' | Where-Object { $_ })) {
    $full = $c.Trim().ToLowerInvariant()
    if ($RepoDir) { $full = Get-GitLine @("rev-parse", "--verify", "-q", ($c + "^{commit}")) }
    if ($full -notmatch '^[0-9a-f]{40}$') { throw ("'" + $c + "' is not a full commit id (40 characters); short ids need -RepoDir") }
    [void]$list.Add($full)
  }
  if ($list.Count -eq 0) { throw "no commit was given" }

  $key = ([string]$env:GITLAB_AGENT_API_KEY).Trim()
  if (-not $key) {
    $secure = Read-Host "Agent key of GITLAB (not shown)" -AsSecureString
    $key = (New-Object System.Net.NetworkCredential -ArgumentList "", $secure).Password.Trim()
  }
  if (-not $key) { throw "no key was given" }

  $url = [string]$env:CODE_REVIEW_AGENT_URL
  if (-not $url) { $url = Get-CiDefault "defaultUrl" "http://erppy1.cht-pt.com.tw:8000/api/v1/agent/jobs" }
  $systemCode = [string]$env:CODE_REVIEW_SYSTEM_CODE
  if (-not $systemCode) { $systemCode = Get-CiDefault "defaultSystemCode" "GITLAB" }
  if (-not $ProgramCode) { $ProgramCode = [string]$env:CODE_REVIEW_PROGRAM_CODE }
  if (-not $ProgramCode) { $ProgramCode = Get-CiDefault "defaultProgramCode" "CODE_REVIEW" }
  $userId = ([string]$env:USERNAME).Trim()
  if (-not $userId) { $userId = "manual" }

  $template = "Review commit {sha} of project ID {project_id} ({project_path})."
  $promptFile = Join-Path $scriptDir "code-review-prompt.txt"
  if (Test-Path -LiteralPath $promptFile -PathType Leaf) {
    $t = ([System.IO.File]::ReadAllText($promptFile)).Trim()
    if ($t.Contains("{sha}") -and $t.Contains("{project_id}")) { $template = $t }
  }
  $schema = [ordered]@{
    "type"       = "object"
    "properties" = [ordered]@{ "summary" = [ordered]@{ "type" = "string" } }
    "required"   = @("summary")
  }

  Write-Host ("[review] Agent called: system_code={0}, program_code={1}" -f $systemCode, $ProgramCode)
  foreach ($full in $list) {
    $short = $full.Substring(0, 8)
    try {
      $payload = [ordered]@{
        "system_code"   = $systemCode
        "program_code"  = $ProgramCode
        "user_token"    = ""
        "prompt"        = $template.Replace("{sha}", $full).Replace("{project_id}", $ProjectId).Replace("{project_path}", $path)
        "output_schema" = $schema
        "user_context"  = [ordered]@{ "user_id" = $userId }
        "file_ids"      = @()
      }
      # Send bytes, not a string: Windows PowerShell would otherwise encode a string body as ISO-8859-1 and break Chinese.
      $res = Invoke-AgentHttp "POST" $url $key ([System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 8)))
      if ($res.Status -lt 200 -or $res.Status -ge 300) { throw ("HTTP " + $res.Status + " " + $res.Body) }
      $jobId = ""
      try { $jobId = [string](($res.Body | ConvertFrom-Json).job_id) } catch { }
      if ($jobId -notmatch '^[A-Za-z0-9_-]+$') { throw ("the Agent gave no job id: " + $res.Body) }

      # The Agent takes a job first and checks the key and the program afterwards: look once whether it was refused.
      Start-Sleep -Seconds 2
      $state = "unknown"
      $why   = ""
      try {
        $j = (Invoke-AgentHttp "GET" ($url.TrimEnd('/') + "/" + $jobId) $key $null).Body | ConvertFrom-Json
        if ($j.status) { $state = [string]$j.status }
        if ($j.error)  { $why = ([string]$j.error.code + " " + [string]$j.error.message).Trim() }
      } catch { }
      if ($state -eq "failed" -or $state -eq "cancelled") { throw ("the Agent refused the job: " + $state + " " + $why) }
      Write-Host ("[review]   sent {0}: job_id={1} status={2}. The report will be a comment on that commit." -f $short, $jobId, $state)
    } catch {
      $failed++
      Write-Host ("[review]   NOT SENT {0}: {1}" -f $short, $_.Exception.Message)
    }
  }
}
catch {
  $failed++
  Write-Host ("[review] ERROR: " + $_.Exception.Message)
}
if ($failed -gt 0) { exit 1 }
exit 0
