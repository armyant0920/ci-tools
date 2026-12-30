# PreScanCommon.ps1 - helpers shared by Start-PreScan.ps1 and Run-PreScan.ps1 (dot-sourced by both).
#
# The pre-scan never has rules of its own. It uses the secret-scan folder of ci-tools, found through
# "tools_sources" in prescan-settings.json (first one that works wins):
#   a Runner share   <root>\current.txt names the version in use -> <root>\versions\<version>\secret-scan
#   a plain copy     <root>\secret-scan\Scan-Secrets.ps1, or <root>\Scan-Secrets.ps1
# A relative source is relative to the folder of prescan-settings.json.
# When none of them works and this folder is the prescan folder of a ci-tools working copy, the secret-scan folder
# beside it is used (<repo>\prescan + <repo>\secret-scan), so PreScan.cmd runs from the repository with no setup.
#
# Keep this file ASCII-only.

$script:Utf8NoBom = New-Object System.Text.UTF8Encoding -ArgumentList $false

# Reads a UTF-8 JSON file (a BOM is accepted).
function Read-JsonText([string]$path) {
  return ([System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8) | ConvertFrom-Json)
}

# prescan-settings.json as a hashtable. A missing file or item means the default.
function Get-PreScanSettings([string]$path) {
  $s = @{ Path = $path; ToolsSources = @(); Port = 8765; ApiKey = ""; AgentEnv = @{}; AiReview = $true; AiCheck = $true; AiCheckMaxLines = 20000
          Fix = $true; FixProgram = "CODEQC"; FixItemsPerCall = 6; FixMaxItems = 40; FixMaxMinutes = 15; Error = "" }
  try {
    if (-not $path -or -not (Test-Path -LiteralPath $path -PathType Leaf)) {
      $s.Error = "settings file not found: " + $path
      return $s
    }
    $doc   = Read-JsonText $path
    $names = @($doc.PSObject.Properties.Name)
    if ($names -contains "tools_sources") {
      $s.ToolsSources = @($doc.tools_sources | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ })
    }
    if ($names -contains "port") {
      $p = 0
      if ([int]::TryParse([string]$doc.port, [ref]$p) -and $p -ge 1024 -and $p -le 65000) { $s.Port = $p }
    }
    if ($names -contains "agent_api_key") { $s.ApiKey = ([string]$doc.agent_api_key).Trim() }
    if ($names -contains "ai_review") { $s.AiReview = (([string]$doc.ai_review).Trim().ToLowerInvariant() -ne "false") }
    # the AI check (stage 5): false = nobody can tick it on the page; ai_check_max_lines: 0 = no limit
    if ($names -contains "ai_check") { $s.AiCheck = (([string]$doc.ai_check).Trim().ToLowerInvariant() -ne "false") }
    if ($names -contains "ai_check_max_lines") {
      $n = 0
      if ([int]::TryParse([string]$doc.ai_check_max_lines, [ref]$n) -and $n -ge 0) { $s.AiCheckMaxLines = $n }
    }
    # the fix button (Fix-PreScan.ps1): fix = false hides it for everybody; the rest are limits of one run
    if ($names -contains "fix") { $s.Fix = (([string]$doc.fix).Trim().ToLowerInvariant() -ne "false") }
    if ($names -contains "fix_program") {
      $fp = ([string]$doc.fix_program).Trim()
      if ($fp -match '^[A-Za-z0-9_-]+$') { $s.FixProgram = $fp }
    }
    foreach ($pair in @(@("fix_items_per_call", "FixItemsPerCall", 1, 20), @("fix_max_items", "FixMaxItems", 1, 200), @("fix_max_minutes", "FixMaxMinutes", 1, 60))) {
      if ($names -contains $pair[0]) {
        $n = 0
        if ([int]::TryParse([string]$doc.($pair[0]), [ref]$n) -and $n -ge $pair[2] -and $n -le $pair[3]) { $s[$pair[1]] = $n }
      }
    }
    if (($names -contains "agent_env") -and $doc.agent_env) {
      foreach ($pp in @($doc.agent_env.PSObject.Properties)) {
        $n = [string]$pp.Name
        $v = ([string]$pp.Value).Trim()
        if (($n -match '^ERP_AGENT_[A-Z_]+$') -and ($n -ne "ERP_AGENT_API_KEY") -and $v) { $s.AgentEnv[$n] = $v }
      }
    }
  } catch {
    $s.Error = "settings file could not be read: " + $_.Exception.Message
  }
  return $s
}

# The Agent key: the user's own environment variable wins over the settings file. Never printed anywhere.
function Get-AgentKey($settings) {
  $k = ([string]$env:ERP_AGENT_API_KEY).Trim()
  if ($k) { return $k }
  return [string]$settings.ApiKey
}

# Where the key comes from, for the page: "env", "settings" or "" (none). The key itself never leaves this machine.
function Get-AgentKeySource($settings) {
  if (([string]$env:ERP_AGENT_API_KEY).Trim()) { return "env" }
  if ([string]$settings.ApiKey) { return "settings" }
  return ""
}

# The secret-scan folder to use. Returns @{ Dir; Label; Source; Tried } (Dir is empty when nothing was found).
function Find-ToolsDir($settings) {
  $base = ""
  if ($settings.Path) { $base = Split-Path -Parent ([string]$settings.Path) }
  $tried = New-Object System.Collections.ArrayList
  foreach ($src in @($settings.ToolsSources)) {
    $root = [string]$src
    if ((-not [System.IO.Path]::IsPathRooted($root)) -and $base) { $root = Join-Path $base $root }
    [void]$tried.Add($root)
    try {
      # a Runner share: current.txt names the version folder in use
      $cur = Join-Path $root "current.txt"
      if (Test-Path -LiteralPath $cur -PathType Leaf) {
        $ver = ([System.IO.File]::ReadAllText($cur)).Trim()
        if ($ver -match '^[A-Za-z0-9_.-]+$') {
          $dir = Join-Path (Join-Path (Join-Path $root "versions") $ver) "secret-scan"
          if (Test-Path -LiteralPath (Join-Path $dir "Scan-Secrets.ps1") -PathType Leaf) {
            return @{ Dir = $dir; Label = ("Runner " + $ver); Source = $root; Tried = $tried.ToArray() }
          }
        }
        continue
      }
      # a plain copy of the secret-scan folder
      foreach ($dir in @((Join-Path $root "secret-scan"), $root)) {
        if (Test-Path -LiteralPath (Join-Path $dir "Scan-Secrets.ps1") -PathType Leaf) {
          $newest = Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue |
                    Sort-Object LastWriteTime -Descending | Select-Object -First 1
          $label = "copy"
          if ($newest) { $label = "copy, last change " + $newest.LastWriteTime.ToString("yyyy-MM-dd HH:mm") }
          return @{ Dir = $dir; Label = $label; Source = $root; Tried = $tried.ToArray() }
        }
      }
    } catch { }
  }
  # last: run from a ci-tools working copy -> the rules of that working copy
  try {
    $repo = ""
    if ($base) { $repo = [string](Split-Path -Parent $base) }
    if ($repo) {
      $dir = Join-Path $repo "secret-scan"
      if (Test-Path -LiteralPath (Join-Path $dir "Scan-Secrets.ps1") -PathType Leaf) {
        $newest = Get-ChildItem -LiteralPath $dir -Recurse -File -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 1
        $label = "ci-tools working copy"
        if ($newest) { $label = "ci-tools working copy, last change " + $newest.LastWriteTime.ToString("yyyy-MM-dd HH:mm") }
        return @{ Dir = $dir; Label = $label; Source = $repo; Tried = $tried.ToArray() }
      }
    }
  } catch { }
  return @{ Dir = ""; Label = ""; Source = ""; Tried = $tried.ToArray() }
}

# True when this ci-tools version has the AI check (Invoke-AiCodeCheck.ps1 and its settings file).
function Test-AiCheckTools([string]$toolsDir) {
  if (-not $toolsDir) { return $false }
  return ((Test-Path -LiteralPath (Join-Path $toolsDir "Invoke-AiCodeCheck.ps1") -PathType Leaf) -and
          (Test-Path -LiteralPath (Join-Path $toolsDir "ai-check-rules.json") -PathType Leaf))
}

# The project names that have settings in <tools>\projects (group/name.json -> "group/name"), plus new_site_projects.
function Get-KnownProjects([string]$toolsDir) {
  $list = New-Object System.Collections.ArrayList
  try {
    $pd = Join-Path $toolsDir "projects"
    if (Test-Path -LiteralPath $pd -PathType Container) {
      $pdFull = (Resolve-Path -LiteralPath $pd).ProviderPath.TrimEnd('\')
      foreach ($f in @(Get-ChildItem -LiteralPath $pd -Recurse -File -Filter "*.json" -ErrorAction SilentlyContinue)) {
        if ($f.Name -eq "_default.json") { continue }
        $rel = $f.FullName.Substring($pdFull.Length).TrimStart('\').Replace('\', '/')
        [void]$list.Add($rel.Substring(0, $rel.Length - 5))
      }
      $df = Join-Path $pd "_default.json"
      if (Test-Path -LiteralPath $df -PathType Leaf) {
        $d = Read-JsonText $df
        if ($d.PSObject.Properties.Name -contains "new_site_projects") {
          foreach ($n in @($d.new_site_projects)) { if ($n) { [void]$list.Add(([string]$n).Trim()) } }
        }
      }
    }
  } catch { }
  return @($list | Where-Object { $_ } | Sort-Object -Unique)
}
