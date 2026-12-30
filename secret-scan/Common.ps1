# Common.ps1 - helpers shared by Run-SecretScan.ps1 and Deploy-CiTools.ps1 (dot-sourced by both).
#
# Mail and webhook texts are not in the scripts: they come from mail-templates.json (UTF-8, Chinese).
# Settings used here (the same GitLab variables as before):
#   SMTP_SERVER, SMTP_PORT, SENDER_EMAIL   mail server and sender
#   PROJECT_EXTRA_EMAIL                    optional: extra recipients added to every mail
#   NOTIFY_WEBHOOK                         optional: Teams / Slack incoming webhook
#
# Keep this file ASCII-only.

# Reads a UTF-8 JSON file.
function Read-JsonFile([string]$path) {
  return ([System.IO.File]::ReadAllText($path) | ConvertFrom-Json)
}

# A value as text that is safe inside an HTML mail body.
function ConvertTo-HtmlText($value) {
  $s = [string]$value
  if (-not $s) { return "" }
  return [string][System.Security.SecurityElement]::Escape($s)
}

# HTML for a list of text lines: escaped, one per line, at most $max lines (0 = all of them).
function Join-HtmlLines($lines, [int]$max) {
  $use = @($lines | Where-Object { $null -ne $_ })
  if ($max -gt 0) { $use = @($use | Select-Object -First $max) }
  return (@($use | ForEach-Object { ConvertTo-HtmlText $_ }) -join "<br>")
}

# Replaces {name} tokens in one pass. Unknown tokens stay as they are; values are inserted exactly as given.
function Expand-Template([string]$template, $values) {
  if (-not $template) { return "" }
  $sb  = New-Object System.Text.StringBuilder
  $pos = 0
  foreach ($m in [regex]::Matches($template, '\{(\w+)\}')) {
    [void]$sb.Append($template.Substring($pos, $m.Index - $pos))
    $key = $m.Groups[1].Value
    if ($values -and $values.ContainsKey($key)) {
      [void]$sb.Append([string]$values[$key])
    } else {
      [void]$sb.Append($m.Value)
    }
    $pos = $m.Index + $m.Length
  }
  [void]$sb.Append($template.Substring($pos))
  return $sb.ToString()
}

# One text of mail-templates.json (section.name); empty when it is missing.
function Get-TemplateText($templates, [string]$section, [string]$name) {
  if ($null -eq $templates) { return "" }
  if (-not ($templates.PSObject.Properties.Name -contains $section)) { return "" }
  $sec = $templates.$section
  if ($null -eq $sec) { return "" }
  if (-not ($sec.PSObject.Properties.Name -contains $name)) { return "" }
  return [string]$sec.$name
}

# Sends an HTML mail. Never throws: a notification problem must not change the result of a job.
function Send-Mail([string]$subject, [string]$bodyHtml, [string]$recipients) {
  if (-not $env:SMTP_SERVER -or -not $env:SENDER_EMAIL -or -not $recipients) {
    Write-Host "WARN: mail settings or recipients are missing; mail skipped."
    return
  }
  try {
    $all = $recipients + ";" + [string]$env:PROJECT_EXTRA_EMAIL
    $to  = @($all -split "[;,]" | ForEach-Object { $_.Trim() } | Where-Object { $_ } | Select-Object -Unique)
    if ($to.Count -eq 0) {
      Write-Host "WARN: no mail recipient; mail skipped."
      return
    }
    $port = 25
    if ($env:SMTP_PORT) { $port = [int]$env:SMTP_PORT }
    $p = @{
      From       = [string]$env:SENDER_EMAIL
      To         = $to
      Subject    = $subject
      Body       = $bodyHtml
      BodyAsHtml = $true
      SmtpServer = [string]$env:SMTP_SERVER
      Port       = $port
      Encoding   = [System.Text.Encoding]::UTF8
    }
    Send-MailMessage @p
    Write-Host ("OK: mail sent to " + ($to -join ", "))
  } catch {
    Write-Host ("WARN: mail failed: " + $_.Exception.Message)
  }
}

# Posts a text message to the webhook in NOTIFY_WEBHOOK, if it is set. Never throws.
function Send-Webhook([string]$message) {
  if (-not $env:NOTIFY_WEBHOOK -or -not $message) { return }
  try {
    $json  = @{ text = $message } | ConvertTo-Json -Compress
    # Send bytes, not a string: Windows PowerShell would otherwise encode a string body as ISO-8859-1 and break Chinese.
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    Invoke-RestMethod -Uri $env:NOTIFY_WEBHOOK -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" | Out-Null
  } catch {
    Write-Host ("WARN: webhook failed: " + $_.Exception.Message)
  }
}

# Builds one kind of notice from mail-templates.json and sends it. Never throws.
#   $kind        section of mail-templates.json: its "subject", "body" and (optional) "webhook" texts are used
#   $text        hashtable of plain values for the {tokens}; inside the mail body they are HTML-escaped
#   $html        hashtable of ready-made HTML fragments for {tokens} of the mail body (inserted as they are)
#   $useWebhook  also post the "webhook" text
# The {table} token of a body is filled from common.table.
function Send-Notice($templates, [string]$kind, [string]$recipients, $text, $html, [bool]$useWebhook) {
  try {
    $plain = @{}
    if ($text) { foreach ($k in @($text.Keys)) { $plain[[string]$k] = [string]$text[$k] } }
    $rich = @{}
    foreach ($k in @($plain.Keys)) { $rich[$k] = ConvertTo-HtmlText $plain[$k] }
    $rich["table"] = Expand-Template (Get-TemplateText $templates "common" "table") $rich
    if ($html) { foreach ($k in @($html.Keys)) { $rich[[string]$k] = [string]$html[$k] } }

    $subject = Expand-Template (Get-TemplateText $templates $kind "subject") $plain
    $body    = Expand-Template (Get-TemplateText $templates $kind "body") $rich
    # the templates should always be there (the deployment checks them); these plain texts are the last resort
    if (-not $subject) { $subject = ("[CI] {0}: {1} ({2})" -f $kind, $plain["project"], $plain["ref"]) }
    if (-not $body) {
      $body = "<p>" + (ConvertTo-HtmlText $subject) + "</p><p>" + [string]$rich["list"] + "</p><p>" + [string]$rich["pipeline_url"] + "</p>"
    }
    $head = Get-TemplateText $templates "common" "head"
    $tail = Get-TemplateText $templates "common" "tail"
    if (-not $head) { $head = "<html><body>" }
    if (-not $tail) { $tail = "</body></html>" }

    if ($useWebhook) {
      $hook = Expand-Template (Get-TemplateText $templates $kind "webhook") $plain
      if (-not $hook) { $hook = $subject }
      Send-Webhook $hook
    }
    Send-Mail $subject ($head + $body + $tail) $recipients
  } catch {
    Write-Host ("WARN: notice '" + $kind + "' failed: " + $_.Exception.Message)
  }
}
