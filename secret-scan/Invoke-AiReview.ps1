# Invoke-AiReview.ps1 - second opinion from the internal ERP Agent on the scanner's new blocking findings.
#
# Input  : the JSON written by  Scan-Secrets.ps1 -FindingsPath  (values are already masked there).
# Rule   : a finding is cleared ONLY when the Agent answers  false_positive  with  high  confidence.
#          In every other case the scanner's verdict stands: Agent not configured, call failed, timeout, bad reply,
#          any other answer, a rule without "ai_review": true, or a finding that was not reached in time.
# Calls  : the reviewable findings are sent in calls of at most -BatchSize findings, one after the other, so a
#          long list is reviewed too and a call that fails costs only its own findings. The review ends when
#          -MaxMinutes is used up, or after two calls in a row failed; what was not sent by then stays blocked.
#          Both limits come from the project settings (ai_review_batch_size, ai_review_max_minutes).
# Output : rewrites the report file so that it lists only the findings that still block.
#          With -InfoPath it also writes which review instructions were used (shown in the mails).
#
# Where the review instructions come from (two modes):
#   prompt file  (default) secret-review-prompt.txt is sent with every call. The request is exactly what it was
#                before skills existed.
#   skill        -SkillName or ERP_AGENT_SKILL names the review skill kept on the Agent. Only the masked findings
#                are sent, and the reply must say which skill and version it applied: at the top level of the
#                reply when the Agent service fills that in, otherwise in result.skill as copied by the model
#                from the skill text. A different name, a missing version, or a version other than the expected
#                one means the skill on the Agent is not the one this CI was set up for: nothing is cleared.
#
# The same script confirms the findings of the quality rules (Run-SecretScan.ps1 calls it a second time):
#   -PromptOnly              always send the prompt file (-PromptPath), whatever skill the secret review uses
#   -PositiveVerdict <word>  the verdict that means "confirmed" (default: secret; the quality review uses violation).
#                            The clearing rule stays the same: only  false_positive  with  high  confidence clears.
#
# Settings (GitLab Secret Variables / environment variables):
#   ERP_AGENT_API_KEY        REQUIRED. Value for the X-Api-Key header. Never put the key in a file.
#   ERP_AGENT_URL            optional override of the invoke URL
#   ERP_AGENT_SYSTEM_CODE    optional override of system_code
#   ERP_AGENT_PROGRAM_CODE   optional override of program_code
#   ERP_AGENT_USER_ID        optional override of user_context.user_id
#   ERP_AGENT_SKILL          optional: name of the review skill on the Agent; turns on skill mode
#   ERP_AGENT_SKILL_VERSION  optional: the skill version this CI expects (empty = any version, but one must be stated)
#   SCAN_PROJECT_DESCRIPTION optional: a short description of the project, sent as background in skill mode
#
# Keep this file ASCII-only. The review instructions (Chinese) live in secret-review-prompt.txt (UTF-8).
#
# Exit code: 0 = nothing blocks any more, 1 = at least one finding still blocks

param(
  [string]$FindingsPath = "",
  [string]$ReportPath = "",
  [string]$PromptPath = "",
  [string]$ProgramCode = "",
  [string]$UserId = "",
  [string]$SkillName = "",
  [string]$SkillVersion = "",
  [string]$InfoPath = "",
  [int]$BatchSize = 8,
  [int]$MaxMinutes = 3,
  [int]$TimeoutSec = 60,
  [switch]$PromptOnly,
  [string]$PositiveVerdict = "secret"
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Call target. Each default can be overridden by the environment variable named beside it.
$defaultUrl         = "http://erppy1.cht-pt.com.tw:8000/api/v1/agent/invoke"   # ERP_AGENT_URL
$defaultSystemCode  = "ERP_DEV"                                                 # ERP_AGENT_SYSTEM_CODE
$defaultProgramCode = "CICD"                                                    # ERP_AGENT_PROGRAM_CODE
$defaultUserId      = "admin-test"                                              # ERP_AGENT_USER_ID

# Text reported by the Agent that is only shown to people (log, mail): control characters removed, one line,
# limited length. An empty value becomes "unknown".
function Get-InfoText($value) {
  $t = [string]$value
  $t = ($t -replace '[\x00-\x1F\x7F]', ' ').Trim()
  if (-not $t) { return "unknown" }
  if ($t.Length -gt 60) { $t = $t.Substring(0, 60) + "..." }
  return $t
}

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  # ---------------------------------------------------------------- input
  if (-not $FindingsPath) { throw "-FindingsPath is required" }
  $FindingsPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($FindingsPath)
  if (-not (Test-Path -LiteralPath $FindingsPath -PathType Leaf)) { throw ("findings file not found: " + $FindingsPath) }
  if ($ReportPath) { $ReportPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($ReportPath) }
  if (-not $PromptPath) { $PromptPath = Join-Path $scriptDir "secret-review-prompt.txt" }
  $PromptPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PromptPath)
  if ($InfoPath) {
    $InfoPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($InfoPath)
    if (Test-Path -LiteralPath $InfoPath) { Remove-Item -LiteralPath $InfoPath -Force }
  }

  # review instructions: a skill kept on the Agent (skill mode), or the prompt file sent with the call
  if (-not $SkillName) { $SkillName = [string]$env:ERP_AGENT_SKILL }
  if (-not $SkillVersion) { $SkillVersion = [string]$env:ERP_AGENT_SKILL_VERSION }
  $SkillName    = $SkillName.Trim()
  $SkillVersion = $SkillVersion.Trim()
  # -PromptOnly: this call sends its own prompt file, whatever skill the secret review is set up with
  if ($PromptOnly) {
    $SkillName    = ""
    $SkillVersion = ""
  }
  # the verdict that means "confirmed"; anything unusable falls back to the default
  $PositiveVerdict = $PositiveVerdict.Trim()
  if (($PositiveVerdict -notmatch '^[a-z_]{3,30}$') -or (@("false_positive", "uncertain") -contains $PositiveVerdict)) { $PositiveVerdict = "secret" }
  $skillMode    = [bool]$SkillName
  $aiUsed       = $false                        # $true once a valid reply has been taken into account
  $usedName     = [System.IO.Path]::GetFileName($PromptPath)   # what the mail shows: the prompt file, or the skill the reply named
  $usedVersion  = ""

  $doc    = [System.IO.File]::ReadAllText($FindingsPath) | ConvertFrom-Json
  $all    = @($doc.findings | Where-Object { $_ })
  $review = @($all | Where-Object { $_.reviewable -eq $true })
  Write-Host ("[ai-review] {0} blocking finding(s), {1} from rules that AI may review." -f $all.Count, $review.Count)

  $cleared = @{}      # finding id -> $true
  $answers = @{}      # finding id -> text for the log
  $unasked = @{}      # finding id -> why a reviewable finding has no answer: "call failed" or "not reviewed"

  # ---------------------------------------------------------------- reasons not to ask at all
  $skip = ""
  if ($review.Count -eq 0) {
    $skip = "no finding comes from a rule that AI may review"
  } elseif (-not $env:ERP_AGENT_API_KEY) {
    $skip = "ERP_AGENT_API_KEY is not set"
  } elseif ((-not $skillMode) -and (-not (Test-Path -LiteralPath $PromptPath -PathType Leaf))) {
    $skip = ("prompt file not found: " + $PromptPath)
  }

  if ($skip) {
    Write-Host ("[ai-review] skipped: " + $skip + ". Verdict unchanged.")
  } else {
    # limits: a value that cannot work falls back to one that can
    if ($BatchSize -lt 1)   { $BatchSize = 1 }
    if ($BatchSize -gt 50)  { $BatchSize = 50 }
    if ($MaxMinutes -lt 1)  { $MaxMinutes = 1 }
    if ($TimeoutSec -lt 10) { $TimeoutSec = 10 }

    $agentUrl = $env:ERP_AGENT_URL
    if (-not $agentUrl) { $agentUrl = $defaultUrl }
    $systemCode = $env:ERP_AGENT_SYSTEM_CODE
    if (-not $systemCode) { $systemCode = $defaultSystemCode }
    if (-not $ProgramCode) { $ProgramCode = $env:ERP_AGENT_PROGRAM_CODE }
    if (-not $ProgramCode) { $ProgramCode = $defaultProgramCode }
    if (-not $UserId) { $UserId = $env:ERP_AGENT_USER_ID }
    if (-not $UserId) { $UserId = $defaultUserId }

    # the prompt file is read once; every call sends it again with its own findings
    $promptText = ""
    if (-not $skillMode) { $promptText = [System.IO.File]::ReadAllText($PromptPath).TrimEnd() }

    $schema = [ordered]@{
      "type"       = "object"
      "properties" = [ordered]@{
        "items" = [ordered]@{
          "type"  = "array"
          "items" = [ordered]@{
            "type"       = "object"
            "properties" = [ordered]@{
              "id"         = [ordered]@{ "type" = "integer" }
              "verdict"    = [ordered]@{ "type" = "string"; "enum" = @($PositiveVerdict, "false_positive", "uncertain") }
              "confidence" = [ordered]@{ "type" = "string"; "enum" = @("high", "medium", "low") }
              "reason"     = [ordered]@{ "type" = "string" }
            }
            "required"             = @("id", "verdict", "confidence", "reason")
            "additionalProperties" = $false
          }
        }
        "Remark" = [ordered]@{ "type" = "string" }
      }
      "required" = @("items", "Remark")
    }
    if ($skillMode) {
      # the reply must also say which review skill was applied; the request never mentions the expected name
      $schema["properties"]["skill"] = [ordered]@{
        "type"        = "object"
        "description" = "The review skill (instruction set) that was actually applied to this request. Copy its name and version exactly as they are stated in the skill. Use the word none for a value that is not stated. Never guess."
        "properties"  = [ordered]@{
          "name"    = [ordered]@{ "type" = "string" }
          "version" = [ordered]@{ "type" = "string" }
        }
        "required"             = @("name", "version")
        "additionalProperties" = $false
      }
      $schema["required"] = @("items", "Remark", "skill")
    }

    # the reviewable findings in calls of at most $BatchSize, in the order of the report
    $batches = New-Object System.Collections.ArrayList
    for ($i = 0; $i -lt $review.Count; $i += $BatchSize) {
      $n = [Math]::Min($BatchSize, $review.Count - $i)
      $part = New-Object System.Collections.ArrayList
      for ($j = $i; $j -lt ($i + $n); $j++) { [void]$part.Add($review[$j]) }
      [void]$batches.Add($part)
    }

    if ($skillMode) {
      Write-Host ("[ai-review] review instructions: skill on the Agent (expected: '{0}', version '{1}')" -f $SkillName, $SkillVersion)
    } else {
      Write-Host "[ai-review] review instructions: prompt file sent with the call"
    }
    Write-Host ("[ai-review] asking the Agent about {0} finding(s) in {1} call(s) of up to {2}; time limit {3} min, {4} s a call; system_code={5}, program_code={6}, user_id={7}" -f $review.Count, $batches.Count, $BatchSize, $MaxMinutes, $TimeoutSec, $systemCode, $ProgramCode, $UserId)

    $verdicts    = @($PositiveVerdict, "false_positive", "uncertain")
    $confidences = @("high", "medium", "low")
    $clock       = [System.Diagnostics.Stopwatch]::StartNew()
    $budgetSec   = $MaxMinutes * 60
    $failRun     = 0        # calls that failed one after the other
    $okCalls     = 0
    $lastError   = ""
    $stop        = ""       # why the review ended before every call was made

    $b = 0
    for (; $b -lt $batches.Count; $b++) {
      $batch = @($batches[$b])
      $left  = [int]($budgetSec - $clock.Elapsed.TotalSeconds)
      if ($failRun -ge 2) { $stop = "the Agent failed 2 calls in a row"; break }
      if ($left -lt 10)   { $stop = ("the time limit of {0} min was reached" -f $MaxMinutes); break }
      # the last call gets what is left of the time, so the whole review ends within the limit
      $callSec = [Math]::Min($TimeoutSec, $left)
      $fatal   = $false     # $true: the next call would fail the same way
      try {
        # ---------------------------------------------------------- what the Agent gets (this call's findings only)
        $send = New-Object System.Collections.ArrayList
        foreach ($f in $batch) {
          [void]$send.Add([ordered]@{
            "id"      = [int]$f.id
            "rule"    = [string]$f.rule
            "file"    = [string]$f.file
            "line"    = [int]$f.line
            "snippet" = [string]$f.snippet
            "value"   = [ordered]@{ "length" = [int]$f.value.len; "shape" = [string]$f.value.shape }
          })
        }

        if ($skillMode) {
          # only data is sent: the instructions are the skill on the Agent
          $data = [ordered]@{}
          $note = ([string]$env:SCAN_PROJECT_DESCRIPTION).Trim()
          if ($note) { $data["project"] = [ordered]@{ "name" = [string]$env:CI_PROJECT_NAME; "description" = $note } }
          $data["findings"] = $send.ToArray()
          $prompt = "Review the findings in the JSON below with your review skill and answer in the required output format.`n" + ($data | ConvertTo-Json -Depth 10)
        } else {
          $data   = [ordered]@{ "findings" = $send.ToArray() }
          $prompt = $promptText + "`n" + ($data | ConvertTo-Json -Depth 10)
        }

        $payload = [ordered]@{
          "system_code"   = $systemCode
          "program_code"  = $ProgramCode
          "user_token"    = ""
          "prompt"        = $prompt
          "output_schema" = $schema
          "user_context"  = [ordered]@{ "user_id" = $UserId }
          "file_ids"      = @()
          "options"       = [ordered]@{ "max_iterations" = 4; "enable_thinking" = $false; "timeout_sec" = $callSec }
          "mode"          = "sync"
        }
        # Send bytes, not a string: Windows PowerShell would otherwise encode a string body as ISO-8859-1 and break Chinese.
        $bytes = [System.Text.Encoding]::UTF8.GetBytes(($payload | ConvertTo-Json -Depth 12))

        # ---------------------------------------------------------- HTTP call
        $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($agentUrl)
        $req.Method           = "POST"
        $req.ContentType      = "application/json; charset=utf-8"
        $req.Accept           = "application/json"
        $req.Headers.Add("X-Api-Key", $env:ERP_AGENT_API_KEY)
        $req.Proxy            = $null                     # internal service: never go through the outbound proxy
        $req.Timeout          = ($callSec + 30) * 1000    # must be longer than the Agent's own timeout_sec
        $req.ReadWriteTimeout = ($callSec + 30) * 1000
        $req.ServicePoint.Expect100Continue = $false
        $req.ContentLength    = $bytes.Length

        Write-Host ("[ai-review] call {0}/{1}: {2} finding(s), {3} bytes" -f ($b + 1), $batches.Count, $batch.Count, $bytes.Length)
        $timer = [System.Diagnostics.Stopwatch]::StartNew()
        $resp = $null
        try {
          $rs = $req.GetRequestStream()
          $rs.Write($bytes, 0, $bytes.Length)
          $rs.Close()
          $resp = $req.GetResponse()
        } catch {
          # A non-2xx answer arrives as a WebException; keep its body so the reason is visible.
          $ex = $_.Exception
          while ($ex -and -not ($ex -is [System.Net.WebException])) { $ex = $ex.InnerException }
          if ($ex -and $ex.Response) { $resp = $ex.Response } else { throw }
        }
        $status = [int]$resp.StatusCode
        # Decode the reply as UTF-8 ourselves, whatever charset the server declares.
        $reader = New-Object System.IO.StreamReader -ArgumentList $resp.GetResponseStream(), ([System.Text.Encoding]::UTF8)
        $text = $reader.ReadToEnd()
        $reader.Close()
        $resp.Close()
        $timer.Stop()

        Write-Host ("[ai-review] HTTP {0} in {1:N1}s" -f $status, $timer.Elapsed.TotalSeconds)
        if ($status -lt 200 -or $status -ge 300) {
          Write-Host $text
          throw ("HTTP " + $status)
        }
        $r = $text | ConvertFrom-Json
        Write-Host ("[ai-review] status={0} trace_id={1} tokens={2}" -f $r.status, $r.trace_id, $r.usage.tokens)
        if ($r.status -ne "succeeded") {
          Write-Host $text
          throw "the Agent did not report status=succeeded"
        }

        # ---------------------------------------------------------- skill mode: which review skill was applied
        if ($skillMode) {
          # what the Agent service states at the top level of the reply wins over what the model reported
          $skillObj = $null
          $skillBy  = "nobody"
          if (($r.PSObject.Properties.Name -contains "skill") -and $r.skill) {
            $skillObj = $r.skill
            $skillBy  = "the Agent service"
          } elseif ($r.result -and ($r.result.PSObject.Properties.Name -contains "skill") -and $r.result.skill) {
            $skillObj = $r.result.skill
            $skillBy  = "the model"
          }
          $gotName    = "unknown"
          $gotVersion = "unknown"
          if ($skillObj) {
            $gotName    = Get-InfoText ($skillObj.name)
            $gotVersion = Get-InfoText ($skillObj.version)
          }
          Write-Host ("[ai-review] skill={0} version={1} (stated by {2})" -f $gotName, $gotVersion, $skillBy)

          $mismatch = ""
          if ($gotName -ne $SkillName) {
            $mismatch = ("the reply names skill '{0}', expected '{1}'" -f $gotName, $SkillName)
          } elseif ($gotVersion -eq "unknown" -or $gotVersion -eq "none") {
            $mismatch = "the reply does not state the skill version"
          } elseif ($SkillVersion -and ($gotVersion -cne $SkillVersion)) {
            $mismatch = ("the reply states skill version '{0}', expected '{1}'" -f $gotVersion, $SkillVersion)
          }
          if ($mismatch) {
            $fatal = $true
            throw ($mismatch + ": the skill on the Agent is not the one this CI is set up for")
          }
          $usedName    = $gotName
          $usedVersion = $gotVersion
        }

        # ---------------------------------------------------------- accept only well-formed answers to ids of this call
        $sentIds = @{}
        foreach ($f in $batch) { $sentIds[[int]$f.id] = $true }
        $gotAnswers = @{}
        $gotCleared = @{}
        foreach ($it in @($r.result.items)) {
          if ($null -eq $it) { continue }
          $id = 0
          if (-not [int]::TryParse([string]$it.id, [ref]$id)) { continue }
          if (-not $sentIds.ContainsKey($id)) { continue }
          $v = [string]$it.verdict
          $c = [string]$it.confidence
          if (($verdicts -notcontains $v) -or ($confidences -notcontains $c)) { continue }
          $gotAnswers[$id] = ("{0}/{1}: {2}" -f $v, $c, [string]$it.reason)
          if ($v -eq "false_positive" -and $c -eq "high") { $gotCleared[$id] = $true }
        }
        # the answers of a call count only when the whole call went through
        foreach ($k in @($gotAnswers.Keys)) { $answers[$k] = $gotAnswers[$k] }
        foreach ($k in @($gotCleared.Keys)) { $cleared[$k] = $true }
        $okCalls++
        $failRun = 0
        $aiUsed  = $true
      } catch {
        $failRun++
        $lastError = $_.Exception.Message
        foreach ($f in $batch) { $unasked[[int]$f.id] = "call failed" }
        Write-Host ("[ai-review] call {0}/{1} failed: {2}. Verdict unchanged for its {3} finding(s)." -f ($b + 1), $batches.Count, $lastError, $batch.Count)
        if ($fatal) {
          $stop = "the review skill on the Agent is not the expected one"
          $b++
          break
        }
      }
    }

    # the calls that were never made
    $notReviewed = 0
    for ($k = $b; $k -lt $batches.Count; $k++) {
      foreach ($f in @($batches[$k])) {
        $unasked[[int]$f.id] = "not reviewed"
        $notReviewed++
      }
    }
    if ($stop -and $notReviewed -gt 0) {
      Write-Host ("[ai-review] stopped: {0}, {1} finding(s) not reviewed. Verdict unchanged for them." -f $stop, $notReviewed)
    }
    # no call was answered at all: the line Run-PreScan.ps1 reads as "the review failed"
    if ($okCalls -eq 0 -and $lastError) {
      Write-Host ("[ai-review] call failed: " + $lastError + ". Verdict unchanged.")
    }
  }

  # ---------------------------------------------------------------- result
  $remaining = New-Object System.Collections.ArrayList
  foreach ($f in $all) {
    $id  = [int]$f.id
    $loc = ("{0}:{1}  {2}" -f $f.file, $f.line, $f.rule)
    # who committed the line and when (from the scanner; shown in the log and the report, never sent to the Agent)
    $by = ""
    if ($f.PSObject.Properties.Name -contains "by") { $by = [string]$f.by }
    if ($by) { $loc = $loc + "  [" + $by + "]" }
    $note = "not sent to AI"
    if ($answers.ContainsKey($id)) {
      $note = $answers[$id]
    } elseif ($unasked.ContainsKey($id)) {
      $note = $unasked[$id]
    } elseif (($f.reviewable -eq $true) -and (-not $skip)) {
      $note = "no valid answer"
    }
    if ($cleared.ContainsKey($id)) {
      Write-Host ("  CLEARED  {0}  [{1}]" -f $loc, $note)
    } else {
      Write-Host ("  BLOCK    {0}  [{1}]" -f $loc, $note)
      [void]$remaining.Add($loc)
    }
  }
  Write-Host ("[ai-review] result: {0} cleared by AI, {1} still blocking." -f $cleared.Count, $remaining.Count)

  # -InfoPath: which review instructions were used, for the mails (only meaningful when used=true)
  if ($InfoPath) {
    try {
      $modeName = "prompt"
      if ($skillMode) { $modeName = "skill" }
      $infoLines = @(("used=" + $aiUsed.ToString().ToLowerInvariant()), ("mode=" + $modeName), ("name=" + $usedName), ("version=" + $usedVersion))
      [System.IO.File]::WriteAllLines($InfoPath, [string[]]$infoLines, $utf8NoBom)
    } catch {
      Write-Host ("[ai-review] WARN: could not write the info file: " + $_.Exception.Message)
    }
  }

  if ($ReportPath) {
    if ($remaining.Count -gt 0) {
      [System.IO.File]::WriteAllLines($ReportPath, [string[]]$remaining.ToArray(), $utf8NoBom)
    } elseif (Test-Path -LiteralPath $ReportPath) {
      Remove-Item -LiteralPath $ReportPath -Force
    }
  }
  if ($remaining.Count -eq 0) { exit 0 }
  exit 1
}
catch {
  Write-Host ("[ai-review] ERROR: " + $_.Exception.Message + ". Verdict unchanged.")
  exit 1
}
