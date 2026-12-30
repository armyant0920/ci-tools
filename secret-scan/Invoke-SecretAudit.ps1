# Invoke-SecretAudit.ps1 - one-off inventory of what the secret scan would find in a whole project.
#
# Use it before a project switches the scan on, so that nobody is surprised by old findings later.
# It is run by hand, from one place, for any project: nothing has to be put into the project itself.
# It scans every tracked file (not only changed ones), applies the project's extra excludes from
# projects\<project>.json, and writes one CSV row per finding: where it is, which rule, and who wrote that line.
# Secret values are never written anywhere. AI review is not involved: findings of rules marked "ai_reviewable"
# may still turn out to be false positives.
#
# Usage:
#   an existing working copy (check out and pull the branch you want first):
#     powershell -ExecutionPolicy Bypass -File Invoke-SecretAudit.ps1 -Path D:\Work\Project\ERP_MVC -OutDir D:\audit
#   or let it clone a branch into a temporary folder (removed afterwards):
#     powershell -ExecutionPolicy Bypass -File Invoke-SecretAudit.ps1 -RepoUrl http://server/group/project.git -Branch develop -OutDir D:\audit
#
#   -Project   name used to find projects\<name>.json (default: the folder name, or the last part of the URL)
#   -OutDir    where the CSV goes (default: the current folder)
#   -KeepClone keep the temporary clone
#
# Output: <OutDir>\secret-audit-<project>-<date>.csv  (UTF-8 with BOM, opens in Excel)
#   level (block / warn), rule, ai_reviewable, area (the folder after "Areas/"), file, line, author, email, date, commit
#
# Keep this file ASCII-only.
#
# Exit code: 0 = done (whatever was found), 2 = it could not run

param(
  [string]$Path = "",
  [string]$RepoUrl = "",
  [string]$Branch = "develop",
  [string]$Project = "",
  [string]$OutDir = "",
  [switch]$KeepClone
)

$ErrorActionPreference = "Stop"
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Runs git in a repository and returns its output lines; $script:GitOk tells whether git succeeded.
function Invoke-GitText([string]$repo, [string[]]$gitArgs) {
  $script:GitOk = $false
  $ErrorActionPreference = "Continue"     # local to this function: text on git's stderr must not throw
  Push-Location -LiteralPath $repo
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

$workDir  = ""
$exitCode = 2
try {
  try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }
  . (Join-Path $scriptDir "Common.ps1")

  if (-not $Path -and -not $RepoUrl) { throw "give -Path (a working copy) or -RepoUrl (a repository to clone)" }
  if (-not $OutDir) { $OutDir = (Get-Location).ProviderPath }
  $OutDir = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutDir)
  if (-not (Test-Path -LiteralPath $OutDir)) { [void](New-Item -ItemType Directory -Path $OutDir -Force) }

  $workDir = Join-Path ([System.IO.Path]::GetTempPath()) ("secret-audit-" + [System.Guid]::NewGuid().ToString("N"))
  [void](New-Item -ItemType Directory -Path $workDir -Force)

  # ---------------------------------------------------------------- what to scan
  $root = ""
  if ($RepoUrl) {
    if (-not $Project) { $Project = (($RepoUrl.TrimEnd('/') -split '/')[-1]) -replace '\.git$', '' }
    $root = Join-Path $workDir "repo"
    Write-Host ("[audit] cloning {0} (branch {1}) ..." -f $RepoUrl, $Branch)
    $global:LASTEXITCODE = 99
    $ErrorActionPreference = "Continue"
    & git clone --quiet --branch $Branch --single-branch $RepoUrl $root
    $cloneCode = $LASTEXITCODE
    $ErrorActionPreference = "Stop"
    if ($cloneCode -ne 0) { throw ("git clone failed (exit code " + $cloneCode + ")") }
  } else {
    $root = (Resolve-Path -LiteralPath $Path).ProviderPath.TrimEnd('\', '/')
    if (-not $Project) { $Project = Split-Path -Leaf $root }
  }
  $head = @(Invoke-GitText $root @("rev-parse", "--abbrev-ref", "HEAD"))
  $headName = "unknown"
  if ($script:GitOk -and $head.Count -gt 0) { $headName = ([string]$head[0]).Trim() }
  Write-Host ("[audit] project {0}, branch {1}, folder {2}" -f $Project, $headName, $root)

  # ---------------------------------------------------------------- rules: the shared file plus this project's excludes
  $commonRules = Join-Path $scriptDir "secret-scan-rules.json"
  $rulesDoc    = Read-JsonFile $commonRules
  $rulesPath   = $commonRules
  $reviewable  = @{}
  foreach ($r in @($rulesDoc.rules)) {
    if ($r -and $r.ai_review -eq $true) { $reviewable[[string]$r.name] = $true }
  }
  $extra = @()
  if ($Project -match '^[A-Za-z0-9_.-]+$') {
    $cfgFile = Join-Path (Join-Path $scriptDir "projects") ($Project + ".json")
    if (Test-Path -LiteralPath $cfgFile -PathType Leaf) {
      $cfg = Read-JsonFile $cfgFile
      if ($cfg.PSObject.Properties.Name -contains "exclude") {
        $extra = @($cfg.exclude | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
      }
    }
  }
  if ($extra.Count -gt 0) {
    $merged = @(@($rulesDoc.exclude | Where-Object { $_ }) + $extra)
    $rulesDoc.exclude = $merged
    $rulesPath = Join-Path $workDir "secret-scan-rules.json"
    [System.IO.File]::WriteAllText($rulesPath, ($rulesDoc | ConvertTo-Json -Depth 10), $utf8NoBom)
  }
  Write-Host ("[audit] {0} project exclude(s) from projects\{1}.json" -f $extra.Count, $Project)

  # ---------------------------------------------------------------- full scan (every tracked file, no baseline)
  $blockFile = Join-Path $workDir "block.txt"
  $warnFile  = Join-Path $workDir "warn.txt"
  $noBase    = Join-Path $workDir "no-baseline.txt"
  $global:LASTEXITCODE = 99
  $ErrorActionPreference = "Continue"
  & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $scriptDir "Scan-Secrets.ps1") -Root $root -RulesPath $rulesPath -BaselinePath $noBase -ReportPath $blockFile -WarningsPath $warnFile
  $scanCode = $LASTEXITCODE
  $ErrorActionPreference = "Stop"
  if ($scanCode -ne 0 -and $scanCode -ne 1) { throw ("the scan failed (exit code " + $scanCode + ")") }

  # ---------------------------------------------------------------- one row per finding, with the author of that line
  $found = New-Object System.Collections.ArrayList
  $lineRx = New-Object System.Text.RegularExpressions.Regex -ArgumentList '^(.+?):(\d+)  (\S+)'
  $sets = @(@("block", $blockFile), @("warn", $warnFile))
  foreach ($set in $sets) {
    if (-not (Test-Path -LiteralPath $set[1] -PathType Leaf)) { continue }
    foreach ($ln in [System.IO.File]::ReadAllLines($set[1])) {
      $m = $lineRx.Match($ln)
      if ($m.Success) {
        [void]$found.Add(@($set[0], $m.Groups[1].Value, [int]$m.Groups[2].Value, $m.Groups[3].Value))
      }
    }
  }
  Write-Host ("[audit] {0} finding(s); looking up who wrote each line ..." -f $found.Count)

  $rows    = New-Object System.Collections.ArrayList
  $epoch   = New-Object System.DateTime -ArgumentList 1970, 1, 1, 0, 0, 0, ([System.DateTimeKind]::Utc)
  $tabChar = [string][char]9
  $done    = 0
  foreach ($f in $found) {
    $done++
    if (($done % 25) -eq 0) { Write-Host ("[audit]   {0} / {1}" -f $done, $found.Count) }
    $level = [string]$f[0]
    $file  = [string]$f[1]
    $line  = [int]$f[2]
    $rule  = [string]$f[3]

    $author = ""
    $mail   = ""
    $when   = ""
    $sha    = ""
    $time   = ""
    if ($line -gt 0) {                      # file-name findings (key files) have no line to blame
      $bl = @(Invoke-GitText $root @("blame", "--porcelain", "-L", ("{0},{0}" -f $line), "--", $file))
      foreach ($b in $bl) {
        $bs = [string]$b
        if ($bs.StartsWith($tabChar)) { break }          # the source line itself comes last: never read
        if (-not $sha) {
          $bm = [regex]::Match($bs, '^([0-9a-f]{40}) ')
          if ($bm.Success) { $sha = $bm.Groups[1].Value }
          continue
        }
        if ($bs.StartsWith("author ")) {
          $author = $bs.Substring(7).Trim()
        } elseif ($bs.StartsWith("author-mail ")) {
          $mail = $bs.Substring(12).Trim().Trim('<', '>')
        } elseif ($bs.StartsWith("committer-time ")) {
          $time = $bs.Substring(15).Trim()
        }
      }
      [long]$secs = 0
      if ([long]::TryParse($time, [ref]$secs)) { $when = $epoch.AddSeconds($secs).ToLocalTime().ToString("yyyy-MM-dd") }
      if ($sha -match '^0+$') {
        $author = "(not committed yet)"
        $sha = ""
      }
      if ($sha.Length -gt 8) { $sha = $sha.Substring(0, 8) }
    }

    $area = ""
    $am = [regex]::Match($file, '(?:^|/)Areas/([^/]+)/')
    if ($am.Success) { $area = $am.Groups[1].Value }
    $canReview = "no"
    if ($level -eq "block" -and $reviewable.ContainsKey($rule)) { $canReview = "yes" }

    [void]$rows.Add([pscustomobject][ordered]@{
      level         = $level
      rule          = $rule
      ai_reviewable = $canReview
      area          = $area
      file          = $file
      line          = $line
      author        = $author
      email         = $mail
      date          = $when
      commit        = $sha
    })
  }

  # ---------------------------------------------------------------- result
  $safe  = $Project -replace '[^A-Za-z0-9_.-]', '_'
  $stamp = (Get-Date).ToString("yyyyMMdd-HHmm")
  $csv   = Join-Path $OutDir ("secret-audit-{0}-{1}.csv" -f $safe, $stamp)
  $blocks = @($rows | Where-Object { $_.level -eq "block" })
  $warns  = @($rows | Where-Object { $_.level -eq "warn" })
  Write-Host ""
  Write-Host ("[audit] {0} ({1}): {2} blocking, {3} warning" -f $Project, $headName, $blocks.Count, $warns.Count)
  if ($rows.Count -eq 0) {
    Write-Host "[audit] nothing found; no file written."
  } else {
    $rows | Export-Csv -LiteralPath $csv -NoTypeInformation -Encoding UTF8
    Write-Host "[audit] by rule:"
    $rows | Group-Object level, rule | Sort-Object Count -Descending | ForEach-Object { Write-Host ("  {0,5}  {1}" -f $_.Count, $_.Name) }
    if ($blocks.Count -gt 0) {
      Write-Host "[audit] blocking findings by area:"
      $blocks | Group-Object area | Sort-Object Count -Descending | ForEach-Object {
        $label = $_.Name
        if (-not $label) { $label = "(outside Areas)" }
        Write-Host ("  {0,5}  {1}" -f $_.Count, $label)
      }
      Write-Host ("[audit] files with blocking findings: {0}" -f @($blocks | Group-Object file).Count)
    }
    Write-Host ("[audit] written: " + $csv)
  }
  $exitCode = 0
}
catch {
  Write-Host ("[audit] ERROR: " + $_.Exception.Message)
  $exitCode = 2
}
finally {
  if ($workDir -and (Test-Path -LiteralPath $workDir)) {
    if ($KeepClone -and $RepoUrl) {
      Write-Host ("[audit] clone kept in " + $workDir)
    } else {
      Remove-Item -LiteralPath $workDir -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}
exit $exitCode
