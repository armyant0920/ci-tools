# Test-AiReview.ps1 - trial run: send two masked sample findings to the internal ERP Agent and print its verdicts.
#
# Purpose: prove that a CI step can call the Agent (network, encoding, timeout, reply shape) before building the real thing.
#          With -SkillName (or ERP_AGENT_SKILL) it tests skill mode instead: no prompt file is sent, and the reply
#          must name that review skill and its version (see Invoke-AiReview.ps1).
#
# -SourceFile switches to the other question: one source file, sent whole, in one call - so the Agent never has to
#          read anything by itself. The file is sent with its real line numbers ("129: code ...", the same shape as
#          the snippets Invoke-AiReview.ps1 sends), and -SourceStart/-SourceLines take a slice of it while keeping
#          the line numbers of the original file, so several slices can be compared with each other.
#          What this mode is for is the measurement, not the verdict: the log shows the payload size, the seconds,
#          the token count and the reply length, which is what tells an Agent-side limit apart from a weak answer.
#          Nothing is masked in this mode - the file goes out as it is. Only point it at a file you may send.
# Keep this file ASCII-only (same reason as Scan-Secrets.ps1). Chinese text lives in secret-review-prompt.txt (UTF-8).
#
# Settings (GitLab Secret Variables / environment variables):
#   ERP_AGENT_API_KEY        REQUIRED. Value for the X-Api-Key header. Never put the key in a file.
#   ERP_AGENT_URL            optional override of the invoke URL
#   ERP_AGENT_SYSTEM_CODE    optional override of system_code
#   ERP_AGENT_PROGRAM_CODE   optional override of program_code
#   ERP_AGENT_USER_ID        optional override of user_context.user_id
#   ERP_AGENT_SKILL          optional: name of the review skill on the Agent; turns on skill mode
#   ERP_AGENT_SKILL_VERSION  optional: the skill version expected (empty = any version, but one must be stated)
#
# Local run:
#   $env:ERP_AGENT_API_KEY = "..."
#   powershell -ExecutionPolicy Bypass -File Test-AiReview.ps1
#   powershell -ExecutionPolicy Bypass -File Test-AiReview.ps1 -SkillName secret-review
#   # one file, one call (the Agent wants max_iterations >= 1; -OutputPath keeps the whole answer):
#   powershell -ExecutionPolicy Bypass -File Test-AiReview.ps1 -SourceFile D:\temp\SA55PService.cs -PromptPath D:\temp\erp-code-quality-review.md -MaxIterations 4 -TimeoutSec 600 -OutputPath D:\temp\r1.json
#   # the same file in 300-line slices (line numbers stay those of the whole file): add -SourceStart 1 -SourceLines 300
#   # -OnlyRules splits the ANSWER, since a whole-file report is what overruns the reply limit: -OnlyRules "R3,R5,R6"
#   # -SchemaPath sends a schema of our own instead of the built-in one: -SchemaPath D:\temp\quality-report-schema.json
#   # -NoSchema asks for a text answer instead of a tool call, which is the path a long answer survives on
#
# Exit code: 0 = the call worked and the reply has the expected shape, 1 = anything else

param(
  [string]$PromptPath = "",
  [string]$ProgramCode = "",
  [string]$UserId = "",
  [string]$SkillName = "",
  [string]$SkillVersion = "",
  [int]$TimeoutSec = 60,
  [string]$SourceFile = "",
  [int]$SourceStart = 0,
  [int]$SourceLines = 0,
  [string]$OnlyRules = "",
  [int]$MaxIterations = 4,
  [string]$SchemaPath = "",
  [switch]$NoSchema,
  [string]$OutputPath = ""
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

  # ---------------------------------------------------------------- settings
  # Call target. Each default can be overridden by the environment variable named beside it.
  $url = $env:ERP_AGENT_URL
  if (-not $url) { $url = "http://erppy1.cht-pt.com.tw:8000/api/v1/agent/invoke" }
  $systemCode = $env:ERP_AGENT_SYSTEM_CODE
  if (-not $systemCode) { $systemCode = "ERP_DEV" }
  if (-not $ProgramCode) { $ProgramCode = $env:ERP_AGENT_PROGRAM_CODE }
  if (-not $ProgramCode) { $ProgramCode = "CICD" }
  if (-not $UserId) { $UserId = $env:ERP_AGENT_USER_ID }
  if (-not $UserId) { $UserId = "admin-test" }

  $key = $env:ERP_AGENT_API_KEY
  if (-not $key) { throw "ERP_AGENT_API_KEY is not set" }

  # The Agent checks this itself and answers HTTP 422 "Input should be greater than or equal to 1" for 0, so a call
  # where it may not touch a tool does not exist. max_iterations counts the Agent's rounds, and a round spent
  # calling a tool is a round not spent answering (measured: 1 round, 2 tool calls, completion_tokens=57, no answer).
  # 1 is only meaningful together with the "do not use any tool" line that source mode puts in the request.
  if ($MaxIterations -lt 1) {
    Write-Host ("[ai-review] max_iterations {0} is refused by the Agent; sending 1 instead." -f $MaxIterations)
    $MaxIterations = 1
  }

  if (-not $PromptPath) { $PromptPath = Join-Path $scriptDir "secret-review-prompt.txt" }
  $PromptPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PromptPath)
  if (-not $SkillName) { $SkillName = [string]$env:ERP_AGENT_SKILL }
  if (-not $SkillVersion) { $SkillVersion = [string]$env:ERP_AGENT_SKILL_VERSION }
  $SkillName    = $SkillName.Trim()
  $SkillVersion = $SkillVersion.Trim()
  $skillMode    = [bool]$SkillName
  $instructions = ""
  if (-not $skillMode) {
    if (-not (Test-Path -LiteralPath $PromptPath -PathType Leaf)) { throw ("prompt file not found: " + $PromptPath) }
    $instructions = [System.IO.File]::ReadAllText($PromptPath)
  }

  # ---------------------------------------------------------------- -SourceFile: one file, one call, no reading by the Agent
  $rawMode    = [bool]$SourceFile
  $sourceText = ""
  if ($rawMode) {
    $src = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SourceFile)
    if (-not (Test-Path -LiteralPath $src -PathType Leaf)) { throw ("source file not found: " + $src) }
    $allLines = @([System.IO.File]::ReadAllLines($src))
    $from = $SourceStart
    if ($from -lt 1) { $from = 1 }
    if ($from -gt $allLines.Count) { throw ("-SourceStart " + $from + " is past the end of a " + $allLines.Count + "-line file") }
    $take = $SourceLines
    if ($take -lt 1 -or ($from + $take - 1) -gt $allLines.Count) { $take = $allLines.Count - $from + 1 }

    # numbered the way Invoke-AiReview.ps1 numbers a snippet, so a slice and a snippet can be read the same way
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $take; $i++) {
      [void]$sb.Append(("{0}: {1}`n" -f ($from + $i), [string]$allLines[($from - 1) + $i]))
    }
    $sourceText = $sb.ToString()

    Write-Host ("[ai-review] source mode: line(s) {0}..{1} of {2} ({3} line(s) of {4} in the file), {5} chars" -f `
      $from, ($from + $take - 1), [System.IO.Path]::GetFileName($src), $take, $allLines.Count, $sourceText.Length)
    if ($skillMode) {
      Write-Host "[ai-review] source mode: the instructions are the skill on the Agent"
    } else {
      Write-Host ("[ai-review] source mode: instructions from " + $PromptPath)
    }
    Write-Host "[ai-review] source mode: nothing is masked, the lines go out exactly as they are in the file."
  }

  # ---------------------------------------------------------------- sample findings (values already masked; unused in source mode)
  # 1 = a download id built at run time  -> expected: false_positive
  # 2 = a fixed database password        -> expected: secret
  $snippet1 = @(
    '128: ',
    '129: let token = ''__MASKED__'' + Date.now();',
    '130: params.append(''downloadToken'', token);'
  ) -join "`n"
  $snippet2 = @(
    '39: var conn = new SqlConnection();',
    '40: string dbPassword = "__MASKED__";',
    '41: conn.ConnectionString = BuildConnStr("sa", dbPassword);'
  ) -join "`n"

  $findings = @(
    [ordered]@{
      "id"      = 1
      "rule"    = "Secret-Assignment"
      "file"    = "ERP_MVC/Areas/MT/Views/ME03P/Index.cshtml"
      "line"    = 129
      "snippet" = $snippet1
      "value"   = [ordered]@{ "length" = 8; "shape" = "aaaaaaa_" }
    },
    [ordered]@{
      "id"      = 2
      "rule"    = "Password-Assignment"
      "file"    = "ERP_MVC/Areas/XX/Services/SampleService.cs"
      "line"    = 40
      "snippet" = $snippet2
      "value"   = [ordered]@{ "length" = 10; "shape" = "Aaa@999999" }
    }
  )

  # ---------------------------------------------------------------- expected reply (JSON Schema)
  $schema = [ordered]@{
    "type"       = "object"
    "properties" = [ordered]@{
      "items" = [ordered]@{
        "type"  = "array"
        "items" = [ordered]@{
          "type"       = "object"
          "properties" = [ordered]@{
            "id"         = [ordered]@{ "type" = "integer" }
            "verdict"    = [ordered]@{ "type" = "string"; "enum" = @("secret", "false_positive", "uncertain") }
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
  # -SchemaPath: ask for the shape written in a file of your own instead of the sample one (plain JSON, not nested too deep)
  if ($SchemaPath) {
    $sp = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($SchemaPath)
    if (-not (Test-Path -LiteralPath $sp -PathType Leaf)) { throw ("schema file not found: " + $sp) }
    try {
      $schema = [System.IO.File]::ReadAllText($sp) | ConvertFrom-Json
    } catch {
      throw ("-SchemaPath is not valid JSON: " + $_.Exception.Message)
    }
    Write-Host ("[ai-review] output_schema: read from " + $sp)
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

  # ---------------------------------------------------------------- request body (same envelope as the OCR call)
  $data = [ordered]@{ "findings" = $findings }
  if ($rawMode) {
    # Source mode sends no findings JSON: the numbered file is the data being reviewed.
    # The sentence below is measured, not cautious. With the whole file already inside the request (a 7,462 line
    # file arrived as 119,667 prompt tokens, so nothing was cut at the door) and max_iterations=1, the Agent spent
    # its one round on 2 tool calls and answered nothing: MAX_ITERATIONS_EXCEEDED, completion_tokens=57. It has
    # tools available and uses them unless told that the text below is everything there is.
    $sentinel = "The complete file is below, every line numbered. Do not use any tool and do not look anything up: the text below is all there is, and everything you need to answer is in it."
    # -OnlyRules splits the ANSWER, not the file. The reply travels as the arguments of one tool call, and an answer
    # past the Agent's reply limit came back as HTTP 502 LLM_GATEWAY_ERROR ("the arguments of the tool final_answer
    # are not valid JSON", the reply was cut at 8000 chars). Asking for all 13 rules at once overruns that limit
    # while the input side fits easily, so the answer is what has to be split.
    $head = $sentinel
    if ($OnlyRules) { $head = $sentinel + "`n`nCheck only these rules: " + $OnlyRules + ". Say nothing about the other rules." }
    if ($skillMode) {
      $prompt = "Apply your review skill to the numbered source file below and answer in the required output format.`n`n" + $head + "`n`n" + $sourceText
      Write-Host ("[ai-review] review instructions: skill on the Agent (expected: '{0}', version '{1}')" -f $SkillName, $SkillVersion)
    } else {
      $prompt = $instructions.TrimEnd() + "`n`n" + $head + "`n`n" + $sourceText
      Write-Host "[ai-review] review instructions: prompt file sent with the call"
    }
    if ($OnlyRules) { Write-Host ("[ai-review] source mode: only these rules were asked for: " + $OnlyRules) }
  } elseif ($skillMode) {
    # only data is sent: the instructions are the skill on the Agent
    $prompt = "Review the findings in the JSON below with your review skill and answer in the required output format.`n" + ($data | ConvertTo-Json -Depth 10)
    Write-Host ("[ai-review] review instructions: skill on the Agent (expected: '{0}', version '{1}')" -f $SkillName, $SkillVersion)
  } else {
    $prompt = $instructions.TrimEnd() + "`n" + ($data | ConvertTo-Json -Depth 10)
    Write-Host "[ai-review] review instructions: prompt file sent with the call"
  }

  $payload = [ordered]@{
    "system_code"   = $systemCode
    "program_code"  = $ProgramCode
    "user_token"    = ""
    "prompt"        = $prompt
    "output_schema" = $schema
    "user_context"  = [ordered]@{ "user_id" = $UserId }
    "file_ids"      = @()
    "options"       = [ordered]@{ "max_iterations" = $MaxIterations; "enable_thinking" = $false; "timeout_sec" = $TimeoutSec }
    "mode"          = "sync"
  }
  # -NoSchema: make the answer come back as text. Everything the Agent answers travels as the arguments of one
  # final_answer tool call, and that is where long answers break: one ~6 KB report came back whole, the next run of
  # the same size died with only 43 of its characters surviving. Text has nothing that needs reassembling.
  if ($NoSchema) {
    [void]$payload.Remove("output_schema")
    Write-Host "[ai-review] output_schema: not sent (-NoSchema), the answer should come back as text."
  }
  # -Depth 20 so that a schema read from -SchemaPath cannot be cut short and sent as a type name
  $json  = $payload | ConvertTo-Json -Depth 20
  # Send bytes, not a string: Windows PowerShell would otherwise encode a string body as ISO-8859-1 and break Chinese.
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)

  # ---------------------------------------------------------------- HTTP call
  $req = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($url)
  $req.Method           = "POST"
  $req.ContentType      = "application/json; charset=utf-8"
  $req.Accept           = "application/json"
  $req.Headers.Add("X-Api-Key", $key)
  $req.Proxy            = $null                        # internal service: never go through the outbound proxy
  $req.Timeout          = ($TimeoutSec + 30) * 1000    # must be longer than the Agent's own timeout_sec
  $req.ReadWriteTimeout = ($TimeoutSec + 30) * 1000
  $req.ServicePoint.Expect100Continue = $false
  $req.ContentLength    = $bytes.Length

  $what = ("{0} finding(s)" -f $findings.Count)
  if ($rawMode) { $what = "one source file" }
  Write-Host ("[ai-review] sending {0}: prompt {1} chars, body {2} bytes, max_iterations={3}, timeout_sec={4}, system_code={5}, program_code={6}, user_id={7}" -f `
    $what, $prompt.Length, $bytes.Length, $MaxIterations, $TimeoutSec, $systemCode, $ProgramCode, $UserId)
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

  Write-Host ("[ai-review] HTTP {0} in {1:N1}s, {2} chars received" -f $status, $timer.Elapsed.TotalSeconds, $text.Length)
  # -OutputPath: keep the answer as it arrived, also when it failed - the shape of a refusal is part of the measurement
  if ($OutputPath) {
    try {
      $op = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputPath)
      # Never overwrite. Every run is evidence, and a retried run usually fails - that failure must not erase the
      # answer of the run before it (observed: three runs into one name, the only complete report was the first one).
      if (Test-Path -LiteralPath $op -PathType Leaf) {
        $outDir  = Split-Path -Parent $op
        $outBase = [System.IO.Path]::GetFileNameWithoutExtension($op)
        $outExt  = [System.IO.Path]::GetExtension($op)
        $outN = 1
        while ((Test-Path -LiteralPath $op -PathType Leaf) -and ($outN -lt 100)) {
          $op = Join-Path $outDir ("{0}-{1:d2}{2}" -f $outBase, $outN, $outExt)
          $outN++
        }
      }
      [System.IO.File]::WriteAllText($op, ("// HTTP {0}, {1:N1}s, {2} chars`n" -f $status, $timer.Elapsed.TotalSeconds, $text.Length) + $text, $utf8NoBom)
      Write-Host ("[ai-review] answer written to " + $op)
    } catch {
      Write-Host ("[ai-review] WARN: could not write -OutputPath: " + $_.Exception.Message)
    }
  }
  if ($status -lt 200 -or $status -ge 300) {
    Write-Host $text
    throw ("HTTP " + $status)
  }

  # ---------------------------------------------------------------- reply
  $r = $text | ConvertFrom-Json
  Write-Host ("[ai-review] status={0} trace_id={1} tokens={2} (prompt {3}, completion {4}, cached {5}) iterations={6} tool_calls={7} delegations={8} llm_ms={9}" -f `
    $r.status, $r.trace_id, $r.usage.tokens, $r.usage.prompt_tokens, $r.usage.completion_tokens, $r.usage.cached_tokens, `
    $r.usage.iterations, $r.usage.tool_calls, $r.usage.delegations, $r.usage.llm_ms)
  if ($r.status -ne "succeeded") {
    Write-Host $text
    throw "the Agent did not report status=succeeded"
  }

  $verdicts    = @("secret", "false_positive", "uncertain")
  $confidences = @("high", "medium", "low")
  $items = @($r.result.items)
  $bad = 0
  foreach ($it in $items) {
    $okShape = ($verdicts -contains [string]$it.verdict) -and ($confidences -contains [string]$it.confidence)
    if ((-not $rawMode) -and (-not $okShape)) { $bad++ }
    if ($rawMode) {
      # -SchemaPath chooses the field names, so print the item as it arrived (the sample's four fields were all empty)
      Write-Host ("  " + ($it | ConvertTo-Json -Compress -Depth 5))
    } else {
      Write-Host ("  id={0}  verdict={1}  confidence={2}  reason={3}" -f $it.id, $it.verdict, $it.confidence, $it.reason)
    }
  }
  Write-Host ("[ai-review] Remark: " + $r.result.Remark)

  # skill mode: the reply must say which review skill and version it applied
  $skillProblem = ""
  if ($skillMode) {
    $skillObj = $null
    $skillBy  = "nobody"
    if (($r.PSObject.Properties.Name -contains "skill") -and $r.skill) {
      $skillObj = $r.skill
      $skillBy  = "the Agent service"
    } elseif ($r.result -and ($r.result.PSObject.Properties.Name -contains "skill") -and $r.result.skill) {
      $skillObj = $r.result.skill
      $skillBy  = "the model"
    }
    $gotName    = ""
    $gotVersion = ""
    if ($skillObj) {
      $gotName    = ([string]$skillObj.name).Trim()
      $gotVersion = ([string]$skillObj.version).Trim()
    }
    Write-Host ("[ai-review] skill: name={0} version={1} (stated by {2})" -f $gotName, $gotVersion, $skillBy)
    if ($gotName -ne $SkillName) {
      $skillProblem = ("the reply names skill '{0}', expected '{1}'" -f $gotName, $SkillName)
    } elseif (-not $gotVersion -or $gotVersion -eq "none") {
      $skillProblem = "the reply does not state the skill version"
    } elseif ($SkillVersion -and ($gotVersion -cne $SkillVersion)) {
      $skillProblem = ("the reply states skill version '{0}', expected '{1}'" -f $gotVersion, $SkillVersion)
    }
  }

  if ($rawMode) {
    # source mode: the answer is the report, and its shape is whatever -SchemaPath asked for, so nothing to assert here
    $cov = ""
    if ($r.result -and ($r.result.PSObject.Properties.Name -contains "coverage_last_line")) {
      $cov = (" coverage_last_line={0}" -f [string]$r.result.coverage_last_line)
      if ($allLines -and ([int]$r.result.coverage_last_line -lt $allLines.Count)) {
        Write-Host ("[ai-review] WARN: it only read up to line " + [string]$r.result.coverage_last_line + " of " + $allLines.Count + ".")
      }
    }
    $clean = ""
    if ($r.result -and ($r.result.PSObject.Properties.Name -contains "rules_clean")) {
      $clean = (" rules_clean=" + (@($r.result.rules_clean) -join ","))
    }
    Write-Host ("[ai-review] source mode reply: {0} item(s), {1} chars, {2:N1}s, tokens={3}, llm_ms={4}{5}{6}" -f `
      $items.Count, $text.Length, $timer.Elapsed.TotalSeconds, $r.usage.tokens, $r.usage.llm_ms, $cov, $clean)
    if ($items.Count -eq 0) {
      # with -NoSchema there are no items by design, and an answer that ignored the format is the other reason; in
      # both cases the report is there as text, so show its head instead of only warning
      $asText = ""
      if ($null -ne $r.result) {
        if ($r.result -is [string]) { $asText = [string]$r.result } else { $asText = ($r.result | ConvertTo-Json -Compress -Depth 6) }
      }
      if ($asText) {
        $shown = $asText
        if ($shown.Length -gt 700) { $shown = $shown.Substring(0, 700) + " ..." }
        Write-Host ("[ai-review] the answer is text, {0} chars. First 700 (all of it is in -OutputPath):" -f $asText.Length)
        Write-Host $shown
      } else {
        Write-Host "[ai-review] WARN: no items in the answer - the Agent replied in free text or was cut short; read what -OutputPath saved."
      }
    }
  } elseif ($items.Count -ne $findings.Count -or $bad -gt 0) {
    throw ("unexpected reply shape: {0} item(s) for {1} finding(s), {2} with an invalid verdict or confidence" -f $items.Count, $findings.Count, $bad)
  }
  if ($skillProblem) { throw ("skill check failed: " + $skillProblem) }
  if ($rawMode) {
    Write-Host "[ai-review] OK: the call worked. Run it again before believing one answer - repeatable is the thing being tested."
  } else {
    Write-Host "[ai-review] OK: the call works and the reply has the expected shape."
    Write-Host "[ai-review] Expected verdicts: id=1 false_positive, id=2 secret."
  }
  exit 0
}
catch {
  Write-Host ("[ai-review] FAILED: " + $_.Exception.Message)
  exit 1
}