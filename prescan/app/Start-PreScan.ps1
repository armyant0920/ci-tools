# Start-PreScan.ps1 - the local web page of the CI pre-scan (http://127.0.0.1:<port>/ on the user's own PC).
#
# Started by PreScan.cmd on the shared folder, which first copies this app folder to
# %LOCALAPPDATA%\ci-prescan\app (development PCs only run local scripts) and then runs this file.
# It listens on 127.0.0.1 only, opens the browser, and runs every pre-scan as a separate process
# (Run-PreScan.ps1), so the page stays responsive. Close this window to stop it.
#
# The page calls these endpoints (all need the token that is put into the page when it is served):
#   GET  /api/info                     tools version, known projects, whether an Agent key is set
#   POST /api/job/new                  JSON request -> { id }
#   POST /api/job/upload?id=&path=     one uploaded file (raw bytes), path relative to the repo root
#   POST /api/job/start?id=            starts Run-PreScan.ps1 for that job
#   GET  /api/job/status?id=           { done, log, result }
#   POST /api/pick                     { kind: files|folder, start, title } -> { cancelled, paths }: opens the Windows
#                                      file or folder dialog on this PC (a web page alone cannot see full paths)
#   POST /api/fix/start?id=            { file, include_warn } -> { fix }: starts Fix-PreScan.ps1 for one file of a
#                                      finished pre-scan (the Agent proposes a corrected version)
#   GET  /api/fix/status?id=&fix=      { done, log, result }
#   GET  /api/fix/file?id=&fix=        the corrected file as bytes (same encoding as the original)
#
# Jobs live in %LOCALAPPDATA%\ci-prescan\jobs\<id> (fixes in <id>\fix\<fix id>); jobs older than one day are
# removed at start-up.
#
# Keep this file ASCII-only.

param(
  [string]$ShareDir = "",
  [int]$Port = 0,
  [switch]$NoBrowser
)

$ErrorActionPreference = "Stop"
$appDir = Split-Path -Parent $MyInvocation.MyCommand.Path
. (Join-Path $appDir "PreScanCommon.ps1")

try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

if (-not $ShareDir) { $ShareDir = $appDir }
$ShareDir     = $ShareDir.TrimEnd('\', '/')
$settingsPath = Join-Path $ShareDir "prescan-settings.json"
$runScript    = Join-Path $appDir "Run-PreScan.ps1"
$fixScript    = Join-Path $appDir "Fix-PreScan.ps1"
$pageFile     = Join-Path $appDir "index.html"

$dataDir = Join-Path $env:LOCALAPPDATA "ci-prescan"
$jobsDir = Join-Path $dataDir "jobs"
if (-not (Test-Path -LiteralPath $jobsDir)) { [void](New-Item -ItemType Directory -Path $jobsDir -Force) }
$limit = (Get-Date).AddDays(-1)
Get-ChildItem -LiteralPath $jobsDir -Directory -ErrorAction SilentlyContinue |
  Where-Object { $_.LastWriteTime -lt $limit } |
  ForEach-Object { Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction SilentlyContinue }

$script:Token = [System.Guid]::NewGuid().ToString("N")
$script:Procs = @{}          # job id -> Process
$script:MaxUpload = 10MB     # one file
$script:MaxFiles  = 3000     # files per job

# ---------------------------------------------------------------- HTTP over a plain TCP socket (no URL reservation needed)
function Read-Request($stream) {
  $buf = New-Object byte[] 16384
  $ms  = New-Object System.IO.MemoryStream
  $headerEnd = -1
  while ($headerEnd -lt 0) {
    $n = $stream.Read($buf, 0, $buf.Length)
    if ($n -le 0) { return $null }
    $ms.Write($buf, 0, $n)
    if ($ms.Length -gt 65536) { throw "request header too large" }
    # ASCII maps every byte to one character, so a character index is a byte index
    $headText  = [System.Text.Encoding]::ASCII.GetString($ms.GetBuffer(), 0, [int]$ms.Length)
    $headerEnd = $headText.IndexOf("`r`n`r`n")
  }
  $all   = $ms.ToArray()
  $lines = $headText.Substring(0, $headerEnd).Split(@("`r`n"), [System.StringSplitOptions]::None)
  $first = $lines[0].Split(' ')
  if ($first.Length -lt 2) { throw "bad request line" }
  $headers = @{}
  for ($i = 1; $i -lt $lines.Length; $i++) {
    $c = $lines[$i].IndexOf(':')
    if ($c -gt 0) { $headers[$lines[$i].Substring(0, $c).Trim().ToLowerInvariant()] = $lines[$i].Substring($c + 1).Trim() }
  }
  $len = 0
  if ($headers.ContainsKey("content-length")) { [void][int]::TryParse([string]$headers["content-length"], [ref]$len) }
  if ($len -lt 0 -or $len -gt $script:MaxUpload) { throw "request body too large" }
  $body = New-Object byte[] $len
  $have = $all.Length - ($headerEnd + 4)
  if ($have -gt $len) { $have = $len }
  if ($have -gt 0) { [System.Array]::Copy($all, $headerEnd + 4, $body, 0, $have) }
  while ($have -lt $len) {
    $n = $stream.Read($body, $have, $len - $have)
    if ($n -le 0) { throw "connection closed while reading the body" }
    $have += $n
  }
  $target = $first[1]
  $path   = $target
  $query  = @{}
  $q = $target.IndexOf('?')
  if ($q -ge 0) {
    $path = $target.Substring(0, $q)
    foreach ($pair in $target.Substring($q + 1).Split('&')) {
      if (-not $pair) { continue }
      $e = $pair.IndexOf('=')
      $k = $pair
      $v = ""
      if ($e -ge 0) { $k = $pair.Substring(0, $e); $v = $pair.Substring($e + 1) }
      $query[[System.Uri]::UnescapeDataString($k.Replace('+', ' '))] = [System.Uri]::UnescapeDataString($v.Replace('+', ' '))
    }
  }
  return @{ Method = $first[0].ToUpperInvariant(); Path = $path; Query = $query; Headers = $headers; Body = $body }
}

function Send-Response($stream, [int]$code, [string]$contentType, [byte[]]$body) {
  $reason = @{ 200 = "OK"; 400 = "Bad Request"; 403 = "Forbidden"; 404 = "Not Found"; 405 = "Method Not Allowed"; 409 = "Conflict"; 500 = "Internal Server Error" }[$code]
  if (-not $reason) { $reason = "Status" }
  if ($null -eq $body) { $body = New-Object byte[] 0 }
  $head = "HTTP/1.1 {0} {1}`r`nContent-Type: {2}`r`nContent-Length: {3}`r`nCache-Control: no-store`r`nX-Content-Type-Options: nosniff`r`nX-Frame-Options: DENY`r`nConnection: close`r`n`r`n" -f $code, $reason, $contentType, $body.Length
  $hb = [System.Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($hb, 0, $hb.Length)
  if ($body.Length -gt 0) { $stream.Write($body, 0, $body.Length) }
  $stream.Flush()
}

function Send-Json($stream, [int]$code, [string]$json) {
  Send-Response $stream $code "application/json; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($json))
}

function Send-Error($stream, [int]$code, [string]$message) {
  Send-Json $stream $code (ConvertTo-Json -Compress -InputObject @{ error = $message })
}

# A text file another process may be writing (the job log).
function Read-SharedText([string]$path) {
  if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return "" }
  $fs = New-Object System.IO.FileStream -ArgumentList $path, ([System.IO.FileMode]::Open), ([System.IO.FileAccess]::Read), ([System.IO.FileShare]::ReadWrite)
  try {
    $sr = New-Object System.IO.StreamReader -ArgumentList $fs, ([System.Text.Encoding]::UTF8)
    return $sr.ReadToEnd()
  } finally {
    $fs.Close()
  }
}

function Get-JobDir([string]$id) {
  if ($id -notmatch '^[0-9a-f]{32}$') { return "" }
  $d = Join-Path $jobsDir $id
  if (-not (Test-Path -LiteralPath $d -PathType Container)) { return "" }
  return $d
}

# A repo-relative path from the page: forward slashes, no drive, no "." or ".." parts. Empty when unusable.
function Get-SafeRelPath([string]$p) {
  $t = ([string]$p).Replace('\', '/').Trim().Trim('/')
  if (-not $t -or $t.Length -gt 400 -or $t.Contains(':')) { return "" }
  foreach ($part in $t.Split('/')) {
    if (-not $part -or $part -eq '.' -or $part -eq '..') { return "" }
    if ($part.IndexOfAny([System.IO.Path]::GetInvalidFileNameChars()) -ge 0) { return "" }
  }
  return $t
}

# ---------------------------------------------------------------- endpoints
function Invoke-Info($stream) {
  $settings = Get-PreScanSettings $settingsPath
  $tools    = Find-ToolsDir $settings
  $projects = @()
  if ($tools.Dir) { $projects = @(Get-KnownProjects $tools.Dir) }
  $info = [ordered]@{
    share          = $ShareDir
    settings_error = [string]$settings.Error
    tools_found    = [bool]$tools.Dir
    tools_label    = [string]$tools.Label
    tools_source   = [string]$tools.Source
    tools_tried    = @($tools.Tried)
    projects       = $projects
    key_source     = (Get-AgentKeySource $settings)
    ai_review      = [bool]$settings.AiReview
    ai_check       = [bool]$settings.AiCheck
    ai_check_found = [bool](Test-AiCheckTools ([string]$tools.Dir))
    ai_check_max_lines = [int]$settings.AiCheckMaxLines
    fix            = [bool]$settings.Fix
    fix_found      = [bool](Test-Path -LiteralPath $fixScript -PathType Leaf)
    fix_max_items  = [int]$settings.FixMaxItems
    user           = [string]$env:USERNAME
  }
  Send-Json $stream 200 (ConvertTo-Json -Compress -Depth 5 -InputObject $info)
}

function Invoke-NewJob($req, $stream) {
  $text = [System.Text.Encoding]::UTF8.GetString($req.Body)
  $in = $null
  try { $in = $text | ConvertFrom-Json } catch { Send-Error $stream 400 "bad JSON"; return }
  $mode = [string]$in.mode
  if (@("changes", "paths", "upload") -notcontains $mode) { Send-Error $stream 400 "unknown mode"; return }

  $paths = @()
  if ($in.paths) { $paths = @($in.paths | Where-Object { $_ } | ForEach-Object { ([string]$_).Trim() } | Where-Object { $_ } | Select-Object -First 500) }
  $project = ([string]$in.project).Trim()
  if ($project -and ($project -notmatch '^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$' -or $project.Contains(".."))) { Send-Error $stream 400 "bad project name"; return }
  $baseRef = ([string]$in.base).Trim()
  if ($baseRef -and ($baseRef -notmatch '^[A-Za-z0-9_./~^@{}-]+$' -or $baseRef.StartsWith("-"))) { Send-Error $stream 400 "bad base"; return }

  $request = [ordered]@{
    mode              = $mode
    repo              = ([string]$in.repo).Trim().Trim('"')
    base              = $baseRef
    include_untracked = ($in.include_untracked -ne $false)
    paths             = $paths
    project           = $project
    ai                = ($in.ai -ne $false)
    ai_check          = ($in.ai_check -eq $true)
    user              = [string]$env:USERNAME
  }
  $id  = [System.Guid]::NewGuid().ToString("N")
  $dir = Join-Path $jobsDir $id
  [void](New-Item -ItemType Directory -Path $dir -Force)
  if ($mode -eq "upload") { [void](New-Item -ItemType Directory -Path (Join-Path $dir "upload") -Force) }
  [System.IO.File]::WriteAllText((Join-Path $dir "request.json"), (ConvertTo-Json -Depth 5 -InputObject $request), $script:Utf8NoBom)
  Send-Json $stream 200 (ConvertTo-Json -Compress -InputObject @{ id = $id })
}

function Invoke-Upload($req, $stream) {
  $dir = Get-JobDir ([string]$req.Query["id"])
  if (-not $dir) { Send-Error $stream 404 "no such job"; return }
  $up = Join-Path $dir "upload"
  if (-not (Test-Path -LiteralPath $up -PathType Container)) { Send-Error $stream 409 "not an upload job"; return }
  if (Test-Path -LiteralPath (Join-Path $dir "started.txt")) { Send-Error $stream 409 "job already started"; return }
  $rel = Get-SafeRelPath ([string]$req.Query["path"])
  if (-not $rel) { Send-Error $stream 400 "bad path"; return }
  $count = @(Get-ChildItem -LiteralPath $up -Recurse -File -ErrorAction SilentlyContinue).Count
  if ($count -ge $script:MaxFiles) { Send-Error $stream 409 "too many files"; return }
  $target = Join-Path $up ($rel.Replace('/', '\'))
  $parent = Split-Path -Parent $target
  if (-not (Test-Path -LiteralPath $parent)) { [void](New-Item -ItemType Directory -Path $parent -Force) }
  [System.IO.File]::WriteAllBytes($target, $req.Body)
  Send-Json $stream 200 (ConvertTo-Json -Compress -InputObject @{ ok = $true; path = $rel })
}

function Invoke-Start($req, $stream) {
  $id  = [string]$req.Query["id"]
  $dir = Get-JobDir $id
  if (-not $dir) { Send-Error $stream 404 "no such job"; return }
  $marker = Join-Path $dir "started.txt"
  if (Test-Path -LiteralPath $marker) { Send-Error $stream 409 "job already started"; return }
  [System.IO.File]::WriteAllText($marker, (Get-Date).ToString("yyyy-MM-dd HH:mm:ss"))
  # quoted by hand: Start-Process joins the arguments with spaces (none of these paths ends with a backslash)
  $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -JobDir "{1}" -SettingsPath "{2}"' -f $runScript, $dir, $settingsPath
  $p = Start-Process -FilePath "powershell.exe" -ArgumentList $argLine -WindowStyle Hidden -PassThru
  $script:Procs[$id] = $p
  Write-Host ("[prescan] job {0} started" -f $id.Substring(0, 8))
  Send-Json $stream 200 (ConvertTo-Json -Compress -InputObject @{ ok = $true })
}

function Invoke-Status($req, $stream) {
  $id  = [string]$req.Query["id"]
  $dir = Get-JobDir $id
  if (-not $dir) { Send-Error $stream 404 "no such job"; return }
  $log        = Read-SharedText (Join-Path $dir "log.txt")
  $resultFile = Join-Path $dir "result.json"
  $done   = "false"
  $result = "null"
  if (Test-Path -LiteralPath $resultFile -PathType Leaf) {
    $done   = "true"
    $result = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8)
  } elseif ($script:Procs.ContainsKey($id) -and $script:Procs[$id].HasExited) {
    # the process ended without writing a result: it could not start, or it was killed
    $done   = "true"
    $result = ConvertTo-Json -Compress -InputObject @{ ok = $false; verdict = "error"; error_code = "process_ended"; error = ("the pre-scan process ended without a result (exit code " + $script:Procs[$id].ExitCode + ")") }
  }
  if (-not $log) { $log = "" }
  $json = '{"done":' + $done + ',"log":' + (ConvertTo-Json -InputObject ([string]$log)) + ',"result":' + $result + '}'
  Send-Json $stream 200 $json
}

# ---------------------------------------------------------------- the fix button (one file of a finished pre-scan)
function Get-FixDir([string]$jobDir, [string]$fix) {
  if ($fix -notmatch '^[0-9a-f]{32}$') { return "" }
  $d = Join-Path (Join-Path $jobDir "fix") $fix
  if (-not (Test-Path -LiteralPath $d -PathType Container)) { return "" }
  return $d
}

function Invoke-FixStart($req, $stream) {
  $dir = Get-JobDir ([string]$req.Query["id"])
  if (-not $dir) { Send-Error $stream 404 "no such job"; return }
  $resultFile = Join-Path $dir "result.json"
  if (-not (Test-Path -LiteralPath $resultFile -PathType Leaf)) { Send-Error $stream 409 "the pre-scan has not finished"; return }
  if (-not (Test-Path -LiteralPath $fixScript -PathType Leaf)) { Send-Error $stream 409 "Fix-PreScan.ps1 is missing"; return }
  $in = $null
  try { $in = [System.Text.Encoding]::UTF8.GetString($req.Body) | ConvertFrom-Json } catch { Send-Error $stream 400 "bad JSON"; return }
  $rel = Get-SafeRelPath ([string]$in.file)
  if (-not $rel) { Send-Error $stream 400 "bad file"; return }
  $scan = Read-JsonText $resultFile
  $known = @($scan.findings | Where-Object { $_ -and ([string]$_.file -eq $rel) })
  if ($known.Count -eq 0) { Send-Error $stream 400 "the pre-scan found nothing in this file"; return }
  $settings = Get-PreScanSettings $settingsPath
  if (-not [bool]$settings.Fix -or -not [bool]$settings.AiReview) { Send-Error $stream 409 "the fix is switched off in prescan-settings.json"; return }
  if (-not (Get-AgentKey $settings)) { Send-Error $stream 409 "no Agent key"; return }

  $fix = [System.Guid]::NewGuid().ToString("N")
  $fd  = Join-Path (Join-Path $dir "fix") $fix
  [void](New-Item -ItemType Directory -Path $fd -Force)
  $request = [ordered]@{ file = $rel; include_warn = ($in.include_warn -eq $true); user = [string]$env:USERNAME }
  [System.IO.File]::WriteAllText((Join-Path $fd "request.json"), (ConvertTo-Json -Depth 3 -InputObject $request), $script:Utf8NoBom)
  $argLine = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -JobDir "{1}" -FixDir "{2}" -SettingsPath "{3}"' -f $fixScript, $dir, $fd, $settingsPath
  $p = Start-Process -FilePath "powershell.exe" -ArgumentList $argLine -WindowStyle Hidden -PassThru
  $script:Procs["fix:" + $fix] = $p
  Write-Host ("[prescan] fix {0} started for {1}" -f $fix.Substring(0, 8), $rel)
  Send-Json $stream 200 (ConvertTo-Json -Compress -InputObject @{ fix = $fix })
}

function Invoke-FixStatus($req, $stream) {
  $dir = Get-JobDir ([string]$req.Query["id"])
  if (-not $dir) { Send-Error $stream 404 "no such job"; return }
  $fix = [string]$req.Query["fix"]
  $fd  = Get-FixDir $dir $fix
  if (-not $fd) { Send-Error $stream 404 "no such fix"; return }
  $log        = Read-SharedText (Join-Path $fd "log.txt")
  $resultFile = Join-Path $fd "result.json"
  $done   = "false"
  $result = "null"
  if (Test-Path -LiteralPath $resultFile -PathType Leaf) {
    $done   = "true"
    $result = [System.IO.File]::ReadAllText($resultFile, [System.Text.Encoding]::UTF8)
  } elseif ($script:Procs.ContainsKey("fix:" + $fix) -and $script:Procs["fix:" + $fix].HasExited) {
    $done   = "true"
    $result = ConvertTo-Json -Compress -InputObject @{ ok = $false; error_code = "process_ended"; error = ("the fix process ended without a result (exit code " + $script:Procs["fix:" + $fix].ExitCode + ")") }
  }
  if (-not $log) { $log = "" }
  Send-Json $stream 200 ('{"done":' + $done + ',"log":' + (ConvertTo-Json -InputObject ([string]$log)) + ',"result":' + $result + '}')
}

function Invoke-FixFile($req, $stream) {
  $dir = Get-JobDir ([string]$req.Query["id"])
  if (-not $dir) { Send-Error $stream 404 "no such job"; return }
  $fd = Get-FixDir $dir ([string]$req.Query["fix"])
  if (-not $fd) { Send-Error $stream 404 "no such fix"; return }
  $f = Join-Path $fd "fixed.out"
  if (-not (Test-Path -LiteralPath $f -PathType Leaf)) { Send-Error $stream 404 "no corrected file"; return }
  Send-Response $stream 200 "application/octet-stream" ([System.IO.File]::ReadAllBytes($f))
}

# Opens the Windows file or folder dialog and returns the chosen full paths. The dialog belongs to this window's
# thread, so the page waits until the user closes it. A hidden top-most owner keeps it in front of the browser.
function Invoke-Pick($req, $stream) {
  $in = $null
  try { $in = [System.Text.Encoding]::UTF8.GetString($req.Body) | ConvertFrom-Json } catch { Send-Error $stream 400 "bad JSON"; return }
  if ([System.Threading.Thread]::CurrentThread.GetApartmentState() -ne [System.Threading.ApartmentState]::STA) {
    Send-Error $stream 409 "dialogs need an STA thread; paste the paths instead"
    return
  }
  $kind  = [string]$in.kind
  $title = ([string]$in.title).Trim()
  if ($title.Length -gt 100) { $title = $title.Substring(0, 100) }
  $start = ([string]$in.start).Trim().Trim('"')
  try {
    if ($start -and (Test-Path -LiteralPath $start -PathType Leaf)) { $start = Split-Path -Parent $start }
    if ($start -and -not (Test-Path -LiteralPath $start -PathType Container)) { $start = "" }
  } catch { $start = "" }

  Add-Type -AssemblyName System.Windows.Forms
  $owner = New-Object System.Windows.Forms.Form
  $owner.TopMost = $true
  $owner.ShowInTaskbar = $false
  $paths = @()
  $cancelled = $true
  try {
    if ($kind -eq "files") {
      $dlg = New-Object System.Windows.Forms.OpenFileDialog
      $dlg.Multiselect = $true
      $dlg.Filter = "All files (*.*)|*.*"
      if ($title) { $dlg.Title = $title }
      if ($start) { $dlg.InitialDirectory = $start }
      if ($dlg.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) {
        $paths = @($dlg.FileNames)
        $cancelled = $false
      }
    } else {
      $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
      $dlg.ShowNewFolderButton = $false
      if ($title) { $dlg.Description = $title }
      if ($start) { $dlg.SelectedPath = $start }
      if ($dlg.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK -and $dlg.SelectedPath) {
        $paths = @($dlg.SelectedPath)
        $cancelled = $false
      }
    }
    $dlg.Dispose()
  } finally {
    $owner.Dispose()
  }
  Send-Json $stream 200 (ConvertTo-Json -Compress -Depth 3 -InputObject @{ cancelled = $cancelled; paths = $paths })
}

function Invoke-Route($req, $stream) {
  # only our own address (protects against pages that point a host name of theirs at 127.0.0.1)
  $hostHeader = [string]$req.Headers["host"]
  if ($hostHeader -ne ("127.0.0.1:" + $script:Port) -and $hostHeader -ne ("localhost:" + $script:Port)) {
    Send-Error $stream 403 "forbidden host"
    return
  }
  if ($req.Path -eq "/" -or $req.Path -eq "/index.html") {
    if ($req.Method -ne "GET") { Send-Error $stream 405 "GET only"; return }
    $html = [System.IO.File]::ReadAllText($pageFile, [System.Text.Encoding]::UTF8).Replace("__PRESCAN_TOKEN__", $script:Token)
    Send-Response $stream 200 "text/html; charset=utf-8" ([System.Text.Encoding]::UTF8.GetBytes($html))
    return
  }
  if ($req.Path -eq "/favicon.ico") { Send-Response $stream 404 "text/plain" $null; return }
  # every API call carries the token of the page; other web pages cannot read it
  if ([string]$req.Headers["x-prescan-token"] -ne $script:Token) { Send-Error $stream 403 "missing or wrong token"; return }
  $route = $req.Method + " " + $req.Path
  switch ($route) {
    "GET /api/info"         { Invoke-Info $stream; return }
    "POST /api/job/new"     { Invoke-NewJob $req $stream; return }
    "POST /api/job/upload"  { Invoke-Upload $req $stream; return }
    "POST /api/job/start"   { Invoke-Start $req $stream; return }
    "GET /api/job/status"   { Invoke-Status $req $stream; return }
    "POST /api/pick"        { Invoke-Pick $req $stream; return }
    "POST /api/fix/start"   { Invoke-FixStart $req $stream; return }
    "GET /api/fix/status"   { Invoke-FixStatus $req $stream; return }
    "GET /api/fix/file"     { Invoke-FixFile $req $stream; return }
  }
  Send-Error $stream 404 "not found"
}

# ---------------------------------------------------------------- listen on 127.0.0.1 only
$settings = Get-PreScanSettings $settingsPath
$first = $settings.Port
if ($Port -gt 0) { $first = $Port }
$listener = $null
for ($p = $first; $p -lt ($first + 10); $p++) {
  try {
    $l = New-Object System.Net.Sockets.TcpListener -ArgumentList ([System.Net.IPAddress]::Loopback), $p
    $l.Start()
    $listener = $l
    $script:Port = $p
    break
  } catch { }
}
if ($null -eq $listener) {
  Write-Host ("[prescan] ERROR: ports {0}-{1} are all in use." -f $first, ($first + 9))
  Read-Host "Press Enter to close"
  exit 2
}

$url = "http://127.0.0.1:{0}/" -f $script:Port
Write-Host "=================================================================="
Write-Host " CI pre-scan is running:  $url"
Write-Host " Settings: $settingsPath"
if ($settings.Error) { Write-Host (" WARN: " + $settings.Error) }
Write-Host " Keep this window open while you use the page; close it to stop."
Write-Host "=================================================================="
if (-not $NoBrowser) {
  try { Start-Process $url } catch { Write-Host "[prescan] open the address above in your browser." }
}

try {
  while ($true) {
    if (-not $listener.Pending()) {
      Start-Sleep -Milliseconds 50
      continue
    }
    $client = $listener.AcceptTcpClient()
    try {
      # browsers open spare connections that may never send anything: do not let one of them hold the loop up
      $waited = 0
      while ($client.Available -le 0 -and $waited -lt 2000) {
        Start-Sleep -Milliseconds 20
        $waited += 20
      }
      if ($client.Available -le 0) { continue }
      $client.ReceiveTimeout = 15000
      $client.SendTimeout    = 15000
      $stream = $client.GetStream()
      $req = Read-Request $stream
      if ($null -ne $req) {
        try {
          Invoke-Route $req $stream
        } catch {
          Write-Host ("[prescan] WARN: " + $req.Method + " " + $req.Path + ": " + $_.Exception.Message)
          try { Send-Error $stream 500 $_.Exception.Message } catch { }
        }
      }
    } catch {
      # a browser connection that sent nothing (timeout) or went away; nothing to do
    } finally {
      try { $client.Close() } catch { }
    }
  }
} finally {
  $listener.Stop()
}
