#requires -Version 5.1
<#
  pr.ps1 - Adobe Premiere Pro automation adapter for the local DSH video production plugin.

  Actions:
    probe              Versions, paths, CEP state, bridge heartbeat, process state (no launch).
    install_bridge     Install the hidden CEP bridge into the current user's CEP extensions folder.
    uninstall_bridge   Remove only our own CEP extension folder.
    start              Launch Premiere (if needed) and wait for the bridge heartbeat.
    stop               Quit Premiere (graceful first; -Force kills remaining processes).
    status             Snapshot of processes + bridge heartbeat.
    run_script         Execute a JSX file inside Premiere; -JsonArgs is exposed as __DSH_ARGS__.
    smoke_edit         New project -> import clips -> 1080p25 sequence -> hard cuts -> save .prproj -> H.264 export -> ffprobe verify.
    render             Open .prproj, select sequence by name, export H.264 mp4, verify with ffprobe.
    help               Print action list.

  stdout: exactly one JSON object on the last line. Exit code 0 on success, 1 on failure.
  Logs:   tools\apps\premiere\.state\logs\pr-<time>-<pid>-<action>.log
#>
[CmdletBinding()]
param(
  [Parameter(Position = 0)]
  [string]$Action = '',

  [string]$Script = '',
  [string]$JsonArgs = '{}',
  [string]$JsonArgsFile = '',

  [string]$Output = '',
  [string]$Project = '',
  [string]$ProjectPath = '',
  [string]$Sequence = '',
  [string]$Clips = '',
  [string]$InputDir = '',
  [int]$ClipCount = 3,

  [string]$Preset = '',
  [string]$SeqPreset = '',
  [string]$PremiereExe = '',
  [string]$InstallDir = '',

  [int]$TimeoutSec = 0,
  [int]$StartTimeoutSec = 240,

  [switch]$NoLaunch,
  [switch]$NoInstall,
  [switch]$NoExport,
  [switch]$Force,
  [switch]$AllowCloseOther,
  [switch]$KeepOpen,
  [switch]$CloseApp,
  [switch]$Purge,

  [switch]$GpuLock,
  [int]$GpuLockWaitSec = 1800,
  [string]$GpuLockLabel = 'premiere',
  [string]$PythonExe = ''
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

$script:ToolVersion = '1.0.0'
$script:StartedAt = Get-Date
$script:ActionName = $Action
$script:ToolDir = Split-Path -Parent $PSCommandPath
$script:StateDir = Join-Path $script:ToolDir '.state'
$script:LogDir = Join-Path $script:StateDir 'logs'
$script:BridgeStateDir = Join-Path $script:StateDir 'bridge'
$script:InboxDir = Join-Path $script:BridgeStateDir 'inbox'
$script:OutboxDir = Join-Path $script:BridgeStateDir 'outbox'
$script:ArchiveDir = Join-Path $script:BridgeStateDir 'archive'
$script:BridgeId = 'com.local.dsh.videoprod.premiere'
$script:ExtRoot = Join-Path $env:APPDATA 'Adobe\CEP\extensions'
$script:BridgeSourceDir = Join-Path $script:ToolDir 'bridge'
$script:JsxDir = Join-Path $script:ToolDir 'jsx'
$script:DefaultExportPresetSmoke = Join-Path $script:ToolDir 'presets\H264_High_Quality_1080.epr'
$script:DefaultExportPresetRender = Join-Path $script:ToolDir 'presets\H264_MatchSource_HighBitrate.epr'
$script:DefaultSequencePreset = Join-Path $script:ToolDir 'presets\Sequence_HD_1080p_25.sqpreset'
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:LogPath = ''
$script:LogEnabled = $false

# Paths relative to the plugin build: <_plugin_build>\video-production-plugin\tools\apps\premiere
$script:PluginDir = Split-Path -Parent (Split-Path -Parent (Split-Path -Parent $script:ToolDir))
$script:BuildDir = Split-Path -Parent $script:PluginDir
$script:GpuLockScript = Join-Path $script:BuildDir 'gpu_lock.py'
$script:GpuLockDir = Join-Path $script:BuildDir '.gpu.lock'
# This file is intentionally ASCII-only (Windows PowerShell 5.1 reads BOM-less files as ANSI).
# Derive <deploy root>\venv\Scripts\python.exe from our location instead of hardcoding a non-ASCII path.
$script:DeployRoot = Split-Path -Parent (Split-Path -Parent $script:BuildDir)
$script:GpuLockPython = if ($PythonExe) { $PythonExe } else { Join-Path $script:DeployRoot 'venv\Scripts\python.exe' }
$script:GpuLockAcquired = $false
$script:LastGpuTouch = Get-Date

$script:WrapperTemplate = @'
(function () {
  try {
    var __DSH_ARGS__ = __DSH_ARGS_LITERAL__;
    var __dshJson = function (v) {
      if (v === null || typeof v === 'undefined') { return 'null'; }
      var t = typeof v;
      if (t === 'string') {
        var s = v.replace(/\\/g, '\\\\').replace(/"/g, '\\"').replace(/\r/g, '\\r').replace(/\n/g, '\\n').replace(/\t/g, '\\t');
        s = s.replace(/[\u0000-\u001f]/g, function (c) {
          var h = c.charCodeAt(0).toString(16);
          while (h.length < 4) { h = '0' + h; }
          return '\\u' + h;
        });
        return '"' + s + '"';
      }
      if (t === 'number') { return isFinite(v) ? String(v) : 'null'; }
      if (t === 'boolean') { return v ? 'true' : 'false'; }
      var i, parts = [];
      if (v instanceof Array) {
        for (i = 0; i < v.length; i++) { parts.push(__dshJson(v[i])); }
        return '[' + parts.join(',') + ']';
      }
      for (var k in v) {
        if (!v.hasOwnProperty(k)) { continue; }
        var vt = typeof v[k];
        if (vt === 'function' || vt === 'undefined') { continue; }
        parts.push(__dshJson(k) + ':' + __dshJson(v[k]));
      }
      return '{' + parts.join(',') + '}';
    };
    var __DSH_RESULT__ = (function () {
__DSH_SCRIPT_BODY__
    })();
    if (typeof __DSH_RESULT__ === 'undefined') { return 'null'; }
    if (typeof __DSH_RESULT__ === 'string') { return __DSH_RESULT__; }
    return __dshJson(__DSH_RESULT__);
  } catch (e) {
    var m = String(e);
    try { if (e && e.message) { m = String(e.message); } } catch (e1) {}
    try { var ln = (e && (e.line || e.lineNumber)); if (ln) { m += ' | line=' + ln; } } catch (e2) {}
    try { if (e && e.fileName) { m += ' | file=' + e.fileName; } } catch (e3) {}
    return 'DSHPR_ERR:' + m;
  }
})()
'@

# ---------------------------------------------------------------------------
# Logging / small utilities
# ---------------------------------------------------------------------------
function Write-Log {
  param([string]$Message)
  if (-not $script:LogEnabled -or -not $script:LogPath) { return }
  $line = '[{0}] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff'), $Message
  try { [IO.File]::AppendAllText($script:LogPath, $line + "`r`n", $script:Utf8NoBom) } catch { }
}

function Initialize-Tool {
  foreach ($d in @($script:StateDir, $script:LogDir, $script:BridgeStateDir, $script:InboxDir, $script:OutboxDir, $script:ArchiveDir)) {
    [void][IO.Directory]::CreateDirectory($d)
  }
  $actionLabel = if ($Action) { $Action } else { 'noaction' }
  $actionLabel = $actionLabel -replace '[^A-Za-z0-9_\-]', '_'
  $script:LogPath = Join-Path $script:LogDir ('pr-{0}-{1}-{2}.log' -f (Get-Date -Format 'yyyyMMdd-HHmmss'), $PID, $actionLabel)
  $script:LogEnabled = $true
  Write-Log ('==== pr.ps1 start action=' + $Action + ' toolVersion=' + $script:ToolVersion + ' powershell=' + $PSVersionTable.PSVersion.ToString() + ' pid=' + $PID)
  Write-Log ('args: ' + (($PSBoundParameters.GetEnumerator() | ForEach-Object { $_.Key + '=' + ($_.Value -join ',') }) -join ' ; '))
}

function Get-NowIso { return (Get-Date).ToString('o') }

function Get-EpochMs {
  return [int64]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds())
}

function Resolve-FullPath {
  param([string]$PathText)
  if (-not $PathText) { return '' }
  return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($PathText)
}

function Get-FileVersionText {
  param([string]$PathText)
  try { if ($PathText -and (Test-Path -LiteralPath $PathText -PathType Leaf)) { return (Get-Item -LiteralPath $PathText).VersionInfo.FileVersion } } catch { }
  return ''
}

function Get-JsonFile {
  param([string]$PathText)
  try {
    if (Test-Path -LiteralPath $PathText -PathType Leaf) {
      return ([IO.File]::ReadAllText($PathText, [Text.Encoding]::UTF8) | ConvertFrom-Json)
    }
  } catch { }
  return $null
}

function ConvertTo-AsciiEscaped {
  param([string]$Text)
  if ($null -eq $Text) { return '' }
  return [regex]::Replace($Text, '[^\x00-\x7F]', { param($m) '\u{0:x4}' -f [int][char]$m.Value })
}

function Assert-JsonObject {
  param([string]$Text)
  $t = if ($null -eq $Text) { '' } else { $Text.Trim() }
  $t = $t.TrimStart([char]0xFEFF).Trim()
  if (-not $t.StartsWith('{')) { throw 'JSON args must be a JSON object, for example {"key":"value"}.' }
  try { $null = $t | ConvertFrom-Json } catch { throw ('Invalid JSON args: ' + $_.Exception.Message) }
  return $t
}

function New-WrappedScript {
  param([string]$ScriptText, [string]$ArgsJsonLiteral)
  $t = Assert-JsonObject $ArgsJsonLiteral
  $argsEsc = ConvertTo-AsciiEscaped $t
  $scriptEsc = ConvertTo-AsciiEscaped $ScriptText
  return $script:WrapperTemplate.Replace('__DSH_ARGS_LITERAL__', $argsEsc).Replace('__DSH_SCRIPT_BODY__', $scriptEsc)
}

# ---------------------------------------------------------------------------
# Premiere / bridge state
# ---------------------------------------------------------------------------
function Resolve-PremiereExe {
  $candidates = @()
  if ($PremiereExe) { $candidates += $PremiereExe }
  $candidates += 'C:\Program Files\Adobe\Adobe Premiere Pro 2026\Adobe Premiere Pro.exe'
  $candidates += 'C:\Program Files\Adobe\Adobe Premiere Pro 2025\Adobe Premiere Pro.exe'
  foreach ($c in $candidates) {
    if ($c -and (Test-Path -LiteralPath $c -PathType Leaf)) {
      return (Resolve-Path -LiteralPath $c).Path
    }
  }
  return $null
}

function Get-InstallTarget {
  if ($InstallDir) { return (Resolve-FullPath $InstallDir) }
  return (Join-Path $script:ExtRoot $script:BridgeId)
}

function Get-PremiereProcessList {
  return @(Get-Process -Name 'Adobe Premiere Pro' -ErrorAction SilentlyContinue)
}

function Get-BridgeStatus {
  $hbPath = Join-Path $script:BridgeStateDir 'heartbeat.json'
  $hb = Get-JsonFile $hbPath
  $ageMs = $null
  if ($hb -and ($null -ne $hb.epochMs)) {
    try { $ageMs = [int64]((Get-EpochMs) - [int64]$hb.epochMs) } catch { $ageMs = $null }
  }
  $pp = @(Get-PremiereProcessList)
  $ph = @(Get-Process -Name 'PProHeadless' -ErrorAction SilentlyContinue)
  $alive = ($pp.Count -gt 0) -and ($null -ne $hb) -and ($null -ne $ageMs) -and ($ageMs -ge -5000) -and ($ageMs -lt 5000)
  $busy = $false
  $currentId = ''
  $label = ''
  if ($hb) {
    try { $busy = [bool]$hb.busy } catch { }
    try { $currentId = [string]$hb.currentId } catch { }
    try { $label = [string]$hb.lastCommandLabel } catch { }
  }
  $titles = @()
  foreach ($p in $pp) { try { if ($p.MainWindowTitle) { $titles += [string]$p.MainWindowTitle } } catch { } }
  return [ordered]@{
    Alive = [bool]$alive
    HeartbeatPresent = ($null -ne $hb)
    HeartbeatAgeMs = $ageMs
    Busy = $busy
    CurrentId = $currentId
    LastCommandLabel = $label
    BridgeVersion = if ($hb) { [string]$hb.bridgeVersion } else { '' }
    StartedAtIso = if ($hb) { [string]$hb.startedAtIso } else { '' }
    PremiereRunning = ($pp.Count -gt 0)
    PremierePids = @($pp | ForEach-Object { $_.Id })
    HeadlessPids = @($ph | ForEach-Object { $_.Id })
    MainWindowTitles = @($titles)
  }
}

function Get-GpuLockInfo {
  $owner = Get-JsonFile (Join-Path $script:GpuLockDir 'owner.json')
  $held = Test-Path -LiteralPath $script:GpuLockDir
  return [ordered]@{
    held = [bool]$held
    lockDir = $script:GpuLockDir
    owner = if ($owner) { [ordered]@{ label = [string]$owner.label; acquired_at = [string]$owner.acquired_at; touched_at = [string]$owner.touched_at } } else { $null }
  }
}

function Get-PythonExe {
  if ($script:GpuLockPython -and (Test-Path -LiteralPath $script:GpuLockPython -PathType Leaf)) { return $script:GpuLockPython }
  $cmd = Get-Command python.exe -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  $cmd2 = Get-Command py.exe -ErrorAction SilentlyContinue
  if ($cmd2) { return $cmd2.Source }
  return ''
}

function Update-GpuLockTouch {
  if (-not $script:GpuLockAcquired) { return }
  $now = Get-Date
  if (($now - $script:LastGpuTouch).TotalSeconds -lt 240) { return }
  $script:LastGpuTouch = $now
  $py = Get-PythonExe
  if ($py -and (Test-Path -LiteralPath $script:GpuLockScript -PathType Leaf)) {
    try {
      $touchOut = & $py $script:GpuLockScript touch 2>&1 | Out-String
      Write-Log ('gpu_lock touch: ' + $touchOut.Trim())
    } catch { Write-Log ('gpu_lock touch failed: ' + $_.Exception.Message) }
  }
}

function Acquire-GpuLockIfRequested {
  if (-not $GpuLock) { return }
  if (-not (Test-Path -LiteralPath $script:GpuLockScript -PathType Leaf)) {
    throw ('GPU lock requested but gpu_lock.py was not found at ' + $script:GpuLockScript)
  }
  $py = Get-PythonExe
  if (-not $py) { throw 'GPU lock requested but no python executable was found.' }
  Write-Log ('acquiring GPU lock: label=' + $GpuLockLabel + ' wait=' + $GpuLockWaitSec + ' python=' + $py + ' lockScript=' + $script:GpuLockScript)
  $out = & $py $script:GpuLockScript acquire $GpuLockLabel --wait $GpuLockWaitSec 2>&1 | Out-String
  $code = $LASTEXITCODE
  Write-Log ('gpu_lock acquire exit=' + $code + ' output=' + $out.Trim())
  if ($code -ne 0) { throw ('GPU lock acquisition failed (exit ' + $code + '): ' + $out.Trim()) }
  $script:GpuLockAcquired = $true
  $script:LastGpuTouch = Get-Date
}

function Release-GpuLockIfHeld {
  if (-not $script:GpuLockAcquired) { return }
  $py = Get-PythonExe
  if ($py -and (Test-Path -LiteralPath $script:GpuLockScript -PathType Leaf)) {
    try {
      $out = & $py $script:GpuLockScript release 2>&1 | Out-String
      Write-Log ('gpu_lock release output=' + $out.Trim())
    } catch { Write-Log ('gpu_lock release failed: ' + $_.Exception.Message) }
  }
  $script:GpuLockAcquired = $false
}

# ---------------------------------------------------------------------------
# Install / start / stop
# ---------------------------------------------------------------------------
function Install-Bridge {
  $target = Get-InstallTarget
  $target = [IO.Path]::GetFullPath($target)
  $extRoot = [IO.Path]::GetFullPath($script:ExtRoot)
  $leaf = Split-Path -Leaf $target
  if ($leaf -ne $script:BridgeId) {
    throw ("Refusing to install: target folder must be named '" + $script:BridgeId + "' (got '" + $leaf + "').")
  }
  if (-not $target.StartsWith($extRoot, [StringComparison]::OrdinalIgnoreCase)) {
    throw ('Refusing to install outside the CEP extensions folder: ' + $target)
  }
  if (-not (Test-Path -LiteralPath $script:BridgeSourceDir -PathType Container)) {
    throw ('Bridge source folder missing: ' + $script:BridgeSourceDir)
  }
  $running = @(Get-PremiereProcessList)
  if ($running.Count -gt 0 -and -not $Force) {
    throw 'Premiere is running; close it before (re)installing the bridge, or pass -Force after closing it.'
  }
  if (Test-Path -LiteralPath $target) {
    Write-Log ('removing previous bridge install: ' + $target)
    Remove-Item -LiteralPath $target -Recurse -Force
  }
  [void][IO.Directory]::CreateDirectory($target)
  Copy-Item -Path (Join-Path $script:BridgeSourceDir '*') -Destination $target -Recurse -Force
  foreach ($d in @($script:BridgeStateDir, $script:LogDir, $script:InboxDir, $script:OutboxDir, $script:ArchiveDir)) {
    [void][IO.Directory]::CreateDirectory($d)
  }
  $cfg = [ordered]@{
    bridgeId = $script:BridgeId
    stateDir = $script:BridgeStateDir
    logDir = $script:LogDir
    toolDir = $script:ToolDir
    installedAt = Get-NowIso
    installedByPid = $PID
  } | ConvertTo-Json -Depth 5
  [IO.File]::WriteAllText((Join-Path $target 'config.json'), $cfg, $script:Utf8NoBom)
  Write-Log ('bridge installed to ' + $target)
  return [ordered]@{
    ok = $true
    action = 'install_bridge'
    installed = $true
    installDir = $target
    stateDir = $script:BridgeStateDir
    configPath = (Join-Path $target 'config.json')
    manifestPath = (Join-Path $target 'CSXS\manifest.xml')
    requiresRestart = (@(Get-PremiereProcessList).Count -gt 0)
    note = 'Restart Premiere if it was already running. The invisible Custom extension starts on app activation; no menu click is needed.'
  }
}

function Uninstall-Bridge {
  $target = Get-InstallTarget
  $target = [IO.Path]::GetFullPath($target)
  $extRoot = [IO.Path]::GetFullPath($script:ExtRoot)
  $leaf = Split-Path -Leaf $target
  if ($leaf -ne $script:BridgeId) { throw ("Refusing to remove: target folder must be named '" + $script:BridgeId + "'.") }
  if (-not $target.StartsWith($extRoot, [StringComparison]::OrdinalIgnoreCase)) { throw ('Refusing to remove outside the CEP extensions folder: ' + $target) }
  $running = @(Get-PremiereProcessList)
  if ($running.Count -gt 0 -and -not $Force) { throw 'Premiere is running; close it before uninstalling the bridge (or pass -Force).' }
  $existed = Test-Path -LiteralPath $target
  if ($existed) { Remove-Item -LiteralPath $target -Recurse -Force }
  Write-Log ('bridge uninstalled: ' + $target + ' existed=' + $existed)
  return [ordered]@{
    ok = $true
    action = 'uninstall_bridge'
    removed = [bool]$existed
    installDir = $target
    stateDirKept = $script:BridgeStateDir
  }
}

function Start-PremiereAndWait {
  $exe = Resolve-PremiereExe
  if (-not $exe) { throw 'Adobe Premiere Pro executable was not found (expected 2026 under C:\Program Files\Adobe). Use -PremiereExe to override.' }
  $procs = @(Get-PremiereProcessList)
  $launched = $false
  $launchEpochMs = Get-EpochMs
  if ($procs.Count -eq 0) {
    Write-Log ('starting Premiere: ' + $exe)
    $startInfo = New-Object System.Diagnostics.ProcessStartInfo
    $startInfo.FileName = $exe
    $startInfo.WorkingDirectory = Split-Path -Parent $exe
    $startInfo.UseShellExecute = $true
    [void][System.Diagnostics.Process]::Start($startInfo)
    $launched = $true
  } else {
    Write-Log ('Premiere already running; pids=' + (($procs | ForEach-Object { $_.Id }) -join ','))
  }
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $deadline = (Get-Date).AddSeconds($StartTimeoutSec)
  $exitedDuringStartup = $false
  while ((Get-Date) -lt $deadline) {
    $bs = Get-BridgeStatus
    if ($bs.Alive) {
      if ((-not $launched) -or ($bs.HeartbeatAgeMs -ne $null -and $bs.HeartbeatAgeMs -le 5000 -and ((Get-Date) -ge $script:StartedAt))) {
        # If launched by us, make sure the heartbeat is fresh (it is, since Alive requires age < 5s).
        return [ordered]@{ launched = $launched; ready = $true; elapsedMs = [int]$sw.ElapsedMilliseconds; exe = $exe }
      }
    }
    if ($launched) {
      $nowProcs = @(Get-PremiereProcessList)
      if ($nowProcs.Count -eq 0 -and $sw.Elapsed.TotalSeconds -gt 6) {
        $exitedDuringStartup = $true
        break
      }
    }
    Update-GpuLockTouch
    Start-Sleep -Milliseconds 500
  }
  $bs = Get-BridgeStatus
  $diag = ''
  try {
    $titles = @($bs.MainWindowTitles)
    $diag = 'premiereRunning=' + $bs.PremiereRunning + ' bridgeHeartbeat=' + $bs.HeartbeatPresent + ' heartbeatAgeMs=' + $bs.HeartbeatAgeMs + ' windowTitles=' + ($titles -join ' | ')
  } catch { }
  Write-Log ('bridge not ready after ' + $sw.Elapsed.TotalSeconds + 's: ' + $diag)
  $reason = if ($exitedDuringStartup) { 'Premiere exited during startup' } else { 'Timed out waiting for the bridge heartbeat' }
  return [ordered]@{
    launched = $launched
    ready = $false
    elapsedMs = [int]$sw.ElapsedMilliseconds
    exe = $exe
    error = ($reason + ' after ' + [int]$sw.Elapsed.TotalSeconds + 's (' + $diag + '). If Premiere is showing a license/sign-in/first-run dialog, it needs manual attention; the bridge cannot run until Premiere opens normally.')
  }
}

function Ensure-Bridge {
  $info = [ordered]@{ installed = $false; installedNow = $false; launched = $false; ready = $false; installDir = ''; startElapsedMs = 0 }
  $target = Get-InstallTarget
  $manifest = Join-Path $target 'CSXS\manifest.xml'
  $info.installDir = $target
  if (-not (Test-Path -LiteralPath $manifest -PathType Leaf)) {
    if ($NoInstall) { throw ('Bridge is not installed at ' + $target + '; run -Action install_bridge first (or omit -NoInstall).') }
    Write-Log 'bridge not installed; installing'
    $null = Install-Bridge
    $info.installedNow = $true
    $info.installed = $true
  } else {
    $info.installed = $true
  }
  $bs = Get-BridgeStatus
  if ($bs.Alive) {
    $info.ready = $true
    return $info
  }
  if ($NoLaunch) { throw 'Premiere bridge is not running and -NoLaunch was specified. Start Premiere or omit -NoLaunch.' }
  if ($info.installedNow -and $bs.PremiereRunning) {
    throw 'Bridge was installed while Premiere was already running. Restart Premiere and retry.'
  }
  $start = Start-PremiereAndWait
  $info.launched = [bool]$start.launched
  $info.startElapsedMs = [int]$start.elapsedMs
  if (-not $start.ready) { throw ('Premiere bridge did not become ready: ' + $start.error) }
  $info.ready = $true
  return $info
}

function Stop-Premiere {
  param([bool]$AllowKill = $false, [int]$WaitSec = 12)
  $out = [ordered]@{ wasRunning = $false; exited = $true; method = 'none'; forced = $false }
  $procs = @(Get-PremiereProcessList)
  if ($procs.Count -eq 0) { return $out }
  $out.wasRunning = $true
  $bs = Get-BridgeStatus
  if ($bs.Alive) {
    Write-Log 'stop: requesting app.quit() through the bridge'
    $null = Invoke-BridgeCommand -BodyScript "try { if (typeof app.quit === 'function') { app.quit(); return 'quit-called'; } } catch (e) {} return 'quit-unavailable';" -ArgsJsonLiteral '{}' -Label 'stop:app.quit' -TimeoutSec 6
    $out.method = 'bridge:app.quit'
    $deadline = (Get-Date).AddSeconds($WaitSec)
    while ((Get-Date) -lt $deadline) {
      if (@(Get-PremiereProcessList).Count -eq 0) { $out.exited = $true; return $out }
      Start-Sleep -Milliseconds 500
    }
  }
  $out.method = (($out.method + '+CloseMainWindow').TrimStart('+'))
  Write-Log 'stop: CloseMainWindow fallback'
  foreach ($p in @(Get-PremiereProcessList)) {
    try { [void]$p.CloseMainWindow() } catch { }
  }
  $deadline = (Get-Date).AddSeconds(10)
  while ((Get-Date) -lt $deadline) {
    if (@(Get-PremiereProcessList).Count -eq 0) { $out.exited = $true; return $out }
    Start-Sleep -Milliseconds 500
  }
  if ($AllowKill) {
    Write-Log 'stop: force stopping Premiere processes'
    foreach ($p in @(Get-Process -Name 'Adobe Premiere Pro', 'PProHeadless' -ErrorAction SilentlyContinue)) {
      try { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue } catch { }
    }
    Start-Sleep -Milliseconds 1500
    $out.forced = $true
    $out.method = $out.method + '+kill'
    $out.exited = (@(Get-PremiereProcessList).Count -eq 0)
    return $out
  }
  $out.exited = $false
  return $out
}

# ---------------------------------------------------------------------------
# Bridge command channel
# ---------------------------------------------------------------------------
function Invoke-BridgeCommand {
  param([string]$BodyScript, [string]$ArgsJsonLiteral, [string]$Label, [int]$TimeoutSec)
  if (-not $ArgsJsonLiteral) { $ArgsJsonLiteral = '{}' }
  $wrapped = New-WrappedScript -ScriptText $BodyScript -ArgsJsonLiteral $ArgsJsonLiteral
  $id = [Guid]::NewGuid().ToString('N')
  $cmdPath = Join-Path $script:InboxDir ('cmd-' + $id + '.json')
  $tmpPath = $cmdPath + '.tmp'
  $cmdObj = [ordered]@{ id = $id; label = $Label; createdAt = Get-NowIso; sourcePid = $PID; script = $wrapped }
  $payload = $cmdObj | ConvertTo-Json -Depth 6 -Compress
  [IO.File]::WriteAllText($tmpPath, $payload, $script:Utf8NoBom)
  Move-Item -LiteralPath $tmpPath -Destination $cmdPath -Force
  Write-Log ('bridge command queued id=' + $id + ' label=' + $Label + ' wrappedChars=' + $wrapped.Length)
  $resPath = Join-Path $script:OutboxDir ('res-' + $id + '.json')
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $notified = $false
  while ((Get-Date) -lt $deadline) {
    if (Test-Path -LiteralPath $resPath -PathType Leaf) {
      try {
        $rawRes = [IO.File]::ReadAllText($resPath, [Text.Encoding]::UTF8)
        $res = $rawRes | ConvertFrom-Json
        Write-Log ('bridge result id=' + $id + ' ok=' + $res.ok + ' elapsedMs=' + $res.elapsedMs + ' error=' + $res.error)
        return [ordered]@{
          ok = [bool]$res.ok
          result = [string]$res.result
          error = [string]$res.error
          elapsedMs = [int64]$res.elapsedMs
          id = $id
          timeout = $false
        }
      } catch {
        # atomic rename on the bridge side should prevent partial reads; retry briefly
      }
    }
    Update-GpuLockTouch
    $bs = Get-BridgeStatus
    if ((-not $bs.PremiereRunning) -and $sw.Elapsed.TotalSeconds -gt 3) {
      Start-Sleep -Milliseconds 300
      if (Test-Path -LiteralPath $resPath -PathType Leaf) { continue }
      Write-Log ('Premiere not running while waiting for bridge result id=' + $id)
      return [ordered]@{ ok = $false; result = ''; error = 'Premiere process is not running while waiting for script result.'; elapsedMs = [int64]$sw.ElapsedMilliseconds; id = $id; timeout = $false }
    }
    if (-not $notified -and $sw.Elapsed.TotalSeconds -gt 20) {
      $notified = $true
      Write-Log ('still waiting id=' + $id + ' heartbeatAgeMs=' + $bs.HeartbeatAgeMs + ' busy=' + $bs.Busy + ' currentId=' + $bs.CurrentId)
    }
    Start-Sleep -Milliseconds 150
  }
  $bs = Get-BridgeStatus
  $extra = ''
  if ($bs.Busy -and $bs.CurrentId -eq $id) { $extra = ' The script is still executing inside Premiere; increase -TimeoutSec if it is a long export.' }
  Write-Log ('bridge timeout id=' + $id + ' after ' + $TimeoutSec + 's extra=' + $extra)
  return [ordered]@{ ok = $false; result = ''; error = ('Timeout after ' + $TimeoutSec + 's waiting for bridge result.' + $extra); elapsedMs = [int64]$sw.ElapsedMilliseconds; id = $id; timeout = $true }
}

function Invoke-JsxAction {
  param([string]$JsxPath, [System.Collections.IDictionary]$ArgsObject, [string]$Label, [int]$TimeoutSec)
  $body = [IO.File]::ReadAllText($JsxPath, [Text.Encoding]::UTF8)
  $argsJson = $ArgsObject | ConvertTo-Json -Depth 12 -Compress
  Write-Log ('jsx=' + $JsxPath + ' args=' + $argsJson)
  $r = Invoke-BridgeCommand -BodyScript $body -ArgsJsonLiteral $argsJson -Label $Label -TimeoutSec $TimeoutSec
  if (-not $r.ok) {
    return [ordered]@{ ok = $false; error = $r.error; stage = 'bridge'; elapsedMs = $r.elapsedMs; timeout = $r.timeout; bridge = $r; raw = ''; parsed = $null }
  }
  $raw = [string]$r.result
  if (-not $raw -or $raw.Trim() -eq '') {
    return [ordered]@{ ok = $false; error = 'ExtendScript returned an empty result.'; stage = 'extendscript'; elapsedMs = $r.elapsedMs; bridge = $r; raw = $raw; parsed = $null }
  }
  if ($raw.StartsWith('DSHPR_ERR:')) {
    return [ordered]@{ ok = $false; error = $raw.Substring(10); stage = 'extendscript'; elapsedMs = $r.elapsedMs; bridge = $r; raw = $raw; parsed = $null }
  }
  try { $parsed = $raw | ConvertFrom-Json } catch {
    $preview = $raw.Substring(0, [Math]::Min(300, $raw.Length))
    return [ordered]@{ ok = $false; error = ('ExtendScript returned non-JSON result: ' + $preview); stage = 'parse'; elapsedMs = $r.elapsedMs; bridge = $r; raw = $raw; parsed = $null }
  }
  $propNames = @($parsed.PSObject.Properties | ForEach-Object { $_.Name })
  if (($propNames -contains 'ok') -and (-not [bool]$parsed.ok)) {
    return [ordered]@{ ok = $false; error = [string]$parsed.error; stage = 'extendscript'; elapsedMs = $r.elapsedMs; bridge = $r; raw = $raw; parsed = $parsed }
  }
  return [ordered]@{ ok = $true; error = ''; stage = 'done'; elapsedMs = $r.elapsedMs; bridge = $r; raw = $raw; parsed = $parsed }
}

# ---------------------------------------------------------------------------
# ffmpeg / ffprobe helpers
# ---------------------------------------------------------------------------
function Get-Executable {
  param([string]$Name)
  $cmd = Get-Command $Name -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  return ''
}

function Get-FfprobeSummary {
  param([string]$PathText)
  $fp = Get-Executable 'ffprobe.exe'
  if (-not $fp) { return [ordered]@{ available = $false; ok = $false; error = 'ffprobe.exe not found on PATH' } }
  $rawOut = & $fp -v error -print_format json -show_format -show_streams $PathText 2>$null | Out-String
  $code = $LASTEXITCODE
  if ($code -ne 0) { return [ordered]@{ available = $true; ok = $false; error = ('ffprobe exit code ' + $code); path = $PathText } }
  $j = $rawOut | ConvertFrom-Json
  $v = @($j.streams | Where-Object { $_.codec_type -eq 'video' } | Select-Object -First 1)[0]
  $a = @($j.streams | Where-Object { $_.codec_type -eq 'audio' } | Select-Object -First 1)[0]
  $summary = [ordered]@{ available = $true; ok = ($null -ne $v); path = $PathText; formatName = ''; durationSec = $null; sizeBytes = $null; bitRate = $null; width = $null; height = $null; codec = ''; pixFmt = ''; frameRate = ''; nbFrames = $null; streamDurationSec = $null; hasAudio = $false; audioCodec = ''; audioChannels = $null; videoStreamCount = @($j.streams | Where-Object { $_.codec_type -eq 'video' }).Count; audioStreamCount = @($j.streams | Where-Object { $_.codec_type -eq 'audio' }).Count }
  if ($j.format) {
    try { $summary.formatName = [string]$j.format.format_name } catch { }
    try { $summary.durationSec = [double]$j.format.duration } catch { }
    try { $summary.sizeBytes = [int64]$j.format.size } catch { }
    try { $summary.bitRate = [int64]$j.format.bit_rate } catch { }
  }
  if ($v) {
    try { $summary.width = [int]$v.width } catch { }
    try { $summary.height = [int]$v.height } catch { }
    try { $summary.codec = [string]$v.codec_name } catch { }
    try { $summary.pixFmt = [string]$v.pix_fmt } catch { }
    try { $summary.frameRate = [string]$v.avg_frame_rate } catch { }
    try { $summary.nbFrames = [int64]$v.nb_frames } catch { }
    try { $summary.streamDurationSec = [double]$v.duration } catch { }
  }
  if ($a) {
    $summary.hasAudio = $true
    try { $summary.audioCodec = [string]$a.codec_name } catch { }
    try { $summary.audioChannels = [int]$a.channels } catch { }
  }
  return $summary
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------
function Invoke-ProbeAction {
  $exe = Resolve-PremiereExe
  $premiereDir = if ($exe) { Split-Path -Parent $exe } else { '' }
  $exeVersion = Get-FileVersionText $exe
  $headlessPath = if ($premiereDir) { Join-Path $premiereDir 'PProHeadless.exe' } else { '' }
  $cepExe = if ($premiereDir) { Join-Path $premiereDir 'CEPHtmlEngine\CEPHtmlEngine.exe' } else { '' }
  $cepVersion = Get-FileVersionText $cepExe
  $debugModes = [ordered]@{}
  foreach ($v in 11, 12, 13) {
    $val = $null
    try { $val = (Get-ItemProperty -Path ('HKCU:\Software\Adobe\CSXS.' + $v) -ErrorAction SilentlyContinue).PlayerDebugMode } catch { }
    $debugModes['CSXS.' + $v] = $val
  }
  $target = Get-InstallTarget
  $manifest = Join-Path $target 'CSXS\manifest.xml'
  $cfg = Get-JsonFile (Join-Path $target 'config.json')
  $installedAt = ''
  if ($cfg) { try { $installedAt = [string]$cfg.installedAt } catch { } }
  $bs = Get-BridgeStatus
  $ffmpeg = Get-Executable 'ffmpeg.exe'
  $ffprobe = Get-Executable 'ffprobe.exe'
  $candidatePaths = @(
    'C:\Program Files\Adobe\Adobe Premiere Pro 2026\Adobe Premiere Pro.exe',
    'C:\Program Files\Adobe\Adobe Premiere Pro 2025\Adobe Premiere Pro.exe'
  )
  $candidateInfo = @()
  foreach ($c in $candidatePaths) {
    $candidateInfo += [ordered]@{ path = $c; exists = (Test-Path -LiteralPath $c -PathType Leaf); version = Get-FileVersionText $c }
  }
  $out = [ordered]@{
    ok = [bool]$exe
    action = 'probe'
    tool = 'premiere'
    toolVersion = $script:ToolVersion
    timestamp = Get-NowIso
    host = $env:COMPUTERNAME
    premiere = [ordered]@{
      exe = $exe
      exists = [bool]$exe
      fileVersion = $exeVersion
      directory = $premiereDir
      pproHeadless = [ordered]@{ path = $headlessPath; exists = (Test-Path -LiteralPath $headlessPath -PathType Leaf); version = Get-FileVersionText $headlessPath }
      candidates = $candidateInfo
      previewNote = 'App Paths may point at 2025; this adapter always uses an absolute path (2026 preferred).'
    }
    cep = [ordered]@{
      cepHtmlEngineVersion = $cepVersion
      playerDebugMode = $debugModes
      unsignedExtensionsAllowed = (($debugModes['CSXS.12'] -eq '1') -or ($debugModes['CSXS.12'] -eq 1))
    }
    bridge = [ordered]@{
      id = $script:BridgeId
      installDir = $target
      installed = (Test-Path -LiteralPath $manifest -PathType Leaf)
      installedAt = $installedAt
      stateDir = $script:BridgeStateDir
      alive = $bs.Alive
      heartbeatAgeMs = $bs.HeartbeatAgeMs
      busy = $bs.Busy
      currentId = $bs.CurrentId
      lastCommandLabel = $bs.LastCommandLabel
    }
    processes = [ordered]@{
      premiereRunning = $bs.PremiereRunning
      premierePids = $bs.PremierePids
      headlessPids = $bs.HeadlessPids
      mainWindowTitles = $bs.MainWindowTitles
    }
    tools = [ordered]@{
      ffmpeg = $ffmpeg
      ffprobe = $ffprobe
      powershell = $PSVersionTable.PSVersion.ToString()
      defaultSmokeExportPreset = $script:DefaultExportPresetSmoke
      defaultRenderExportPreset = $script:DefaultExportPresetRender
      defaultSequencePreset = $script:DefaultSequencePreset
    }
    gpuLock = Get-GpuLockInfo
    licenseStatus = 'unknown (not queried; manual license dialogs cannot be bypassed)'
  }
  if (-not $exe) { $out.error = 'Premiere executable not found.' }
  return $out
}

function Invoke-RunScriptAction {
  $t0 = Get-Date
  if (-not $Script) { throw '-Script is required for -Action run_script.' }
  $scriptFull = Resolve-FullPath $Script
  if (-not (Test-Path -LiteralPath $scriptFull -PathType Leaf)) { throw ('Script file not found: ' + $scriptFull) }
  $effectiveArgs = $JsonArgs
  if ($JsonArgsFile) {
    $argsFileFull = Resolve-FullPath $JsonArgsFile
    if (-not (Test-Path -LiteralPath $argsFileFull -PathType Leaf)) { throw ('JSON args file not found: ' + $argsFileFull) }
    $effectiveArgs = [IO.File]::ReadAllText($argsFileFull, [Text.Encoding]::UTF8)
    Write-Log ('JsonArgsFile=' + $argsFileFull + ' chars=' + $effectiveArgs.Length)
  }
  $null = Assert-JsonObject $effectiveArgs
  Write-Log ('run_script file=' + $scriptFull)
  $ensure = Ensure-Bridge
  $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 300 }
  $body = [IO.File]::ReadAllText($scriptFull, [Text.Encoding]::UTF8)
  $r = Invoke-BridgeCommand -BodyScript $body -ArgsJsonLiteral $effectiveArgs -Label ('run_script:' + (Split-Path -Leaf $scriptFull)) -TimeoutSec $timeout
  $out = [ordered]@{
    ok = $false
    action = 'run_script'
    script = $scriptFull
    args = $effectiveArgs
    durationMs = [int64]((Get-Date) - $t0).TotalMilliseconds
    bridgeElapsedMs = $r.elapsedMs
    bridge = [ordered]@{ installedNow = $ensure.installedNow; launched = $ensure.launched; startElapsedMs = $ensure.startElapsedMs; commandId = $r.id }
    result = $null
    value = $null
  }
  if (-not $r.ok) {
    $out.error = $r.error
    $out.errorType = if ($r.timeout) { 'timeout' } else { 'bridge' }
    return $out
  }
  $raw = [string]$r.result
  if ($raw.StartsWith('DSHPR_ERR:')) {
    $out.error = $raw.Substring(10)
    $out.errorType = 'extendscript'
    return $out
  }
  $out.ok = $true
  $out.result = $raw
  $trim = if ($null -eq $raw) { '' } else { $raw.Trim() }
  if ($trim.StartsWith('{') -or $trim.StartsWith('[')) {
    try { $out.value = $trim | ConvertFrom-Json } catch { }
  }
  return $out
}

function Invoke-RenderAction {
  $t0 = Get-Date
  if (-not $Project) { throw '-Project is required for -Action render.' }
  if (-not $Output) { throw '-Output is required for -Action render.' }
  $projectFull = Resolve-FullPath $Project
  $outputFull = Resolve-FullPath $Output
  if (-not (Test-Path -LiteralPath $projectFull -PathType Leaf)) { throw ('Project file not found: ' + $projectFull) }
  $outDir = Split-Path -Parent $outputFull
  if (-not (Test-Path -LiteralPath $outDir -PathType Container)) { [void][IO.Directory]::CreateDirectory($outDir) }
  if (Test-Path -LiteralPath $outputFull) {
    if (-not $Force) { throw ('Output already exists: ' + $outputFull + ' ; pass -Force to overwrite it.') }
    if (Test-Path -LiteralPath $outputFull -PathType Container) { throw ('Output path is a directory: ' + $outputFull) }
    Remove-Item -LiteralPath $outputFull -Force
    Write-Log ('removed existing output (Force): ' + $outputFull)
  }
  $presetFull = if ($Preset) { Resolve-FullPath $Preset } else { $script:DefaultExportPresetRender }
  if (-not (Test-Path -LiteralPath $presetFull -PathType Leaf)) { throw ('Export preset not found: ' + $presetFull) }
  $jsx = Join-Path $script:JsxDir 'render.jsx'
  Write-Log ('render project=' + $projectFull + ' sequence=' + $Sequence + ' output=' + $outputFull + ' preset=' + $presetFull)
  $ensure = Ensure-Bridge
  $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 1800 }
  $argsObj = [ordered]@{
    projectPath = $projectFull
    sequenceName = $Sequence
    outputPath = $outputFull
    exportPresetPath = $presetFull
    allowCloseOther = [bool]$AllowCloseOther
  }
  $r = Invoke-JsxAction -JsxPath $jsx -ArgsObject $argsObj -Label 'render' -TimeoutSec $timeout
  $out = [ordered]@{
    ok = $false
    action = 'render'
    project = $projectFull
    requestedSequence = $Sequence
    output = $outputFull
    exportPreset = $presetFull
    durationMs = [int64]((Get-Date) - $t0).TotalMilliseconds
    exportMs = $r.elapsedMs
    bridge = [ordered]@{ installedNow = $ensure.installedNow; launched = $ensure.launched; startElapsedMs = $ensure.startElapsedMs }
    jsx = $r.parsed
    ffprobe = $null
  }
  if (-not $r.ok) {
    $out.error = $r.error
    $out.errorType = if ($r.timeout) { 'timeout' } else { $r.stage }
    return $out
  }
  if (-not (Test-Path -LiteralPath $outputFull -PathType Leaf)) {
    $out.error = 'Export reported success but output file is missing: ' + $outputFull
    $out.errorType = 'verify'
    return $out
  }
  $out.sequence = if ($r.parsed.sequence) { $r.parsed.sequence.name } else { $Sequence }
  $verifyT0 = Get-Date
  $probe = Get-FfprobeSummary $outputFull
  $out.ffprobe = $probe
  $out.verifyMs = [int64]((Get-Date) - $verifyT0).TotalMilliseconds
  $verifyErrors = @()
  if (-not $probe.available) { $verifyErrors += 'ffprobe not available' }
  elseif (-not $probe.ok) { $verifyErrors += ('ffprobe failed: ' + $probe.error) }
  else {
    if ($probe.codec -ne 'h264') { $verifyErrors += ('codec is not h264: ' + $probe.codec) }
    if ($probe.width -le 0 -or $probe.height -le 0) { $verifyErrors += 'video dimensions missing' }
    if ($probe.durationSec -le 0) { $verifyErrors += 'duration missing/zero' }
  }
  $out.warnings = @()
  $out.verified = ($verifyErrors.Count -eq 0)
  if ($verifyErrors.Count -gt 0) {
    $out.ok = $false
    $out.error = 'Output verification failed: ' + ($verifyErrors -join '; ')
    $out.errorType = 'verify'
    return $out
  }
  $out.ok = $true
  $out.outputBytes = (Get-Item -LiteralPath $outputFull).Length
  $out.durationMs = [int64]((Get-Date) - $t0).TotalMilliseconds
  if ($CloseApp -and -not $KeepOpen) {
    $stopT0 = Get-Date
    $stop = Stop-Premiere -AllowKill $true
    $out.appClosed = $stop
    $out.stopMs = [int64]((Get-Date) - $stopT0).TotalMilliseconds
  } else {
    $out.appClosed = $false
  }
  return $out
}

function Write-SmokeArtifacts {
  param([string]$OutDir, [System.Collections.IDictionary]$ResultObj)
  try {
    if (-not $OutDir) { return '' }
    if (-not (Test-Path -LiteralPath $OutDir -PathType Container)) { [void][IO.Directory]::CreateDirectory($OutDir) }
    $logsOut = Join-Path $OutDir 'logs'
    [void][IO.Directory]::CreateDirectory($logsOut)
    if ($script:LogPath -and (Test-Path -LiteralPath $script:LogPath -PathType Leaf)) {
      Copy-Item -LiteralPath $script:LogPath -Destination (Join-Path $logsOut 'cli.log') -Force
    }
    $bridgeLog = Join-Path $script:LogDir 'bridge.log'
    if (Test-Path -LiteralPath $bridgeLog -PathType Leaf) {
      Copy-Item -LiteralPath $bridgeLog -Destination (Join-Path $logsOut 'bridge.log') -Force
    }
    $reportPath = Join-Path $OutDir 'smoke_report.json'
    $report = [ordered]@{
      generatedAt = Get-NowIso
      toolVersion = $script:ToolVersion
      result = $ResultObj
      logPath = $script:LogPath
      bridgeLogPath = $bridgeLog
    }
    [IO.File]::WriteAllText($reportPath, ($report | ConvertTo-Json -Depth 20), $script:Utf8NoBom)
    return $reportPath
  } catch {
    Write-Log ('failed to write smoke artifacts: ' + $_.Exception.Message)
    return ''
  }
}

function Invoke-SmokeEditAction {
  $t0 = Get-Date
  if (-not $Output) { throw '-Output is required for -Action smoke_edit.' }
  $outputFull = Resolve-FullPath $Output
  if ([IO.Path]::GetExtension($outputFull).ToLowerInvariant() -ne '.mp4') { Write-Log 'warning: -Output does not end with .mp4' }
  $outDir = Split-Path -Parent $outputFull
  if (-not (Test-Path -LiteralPath $outDir -PathType Container)) { [void][IO.Directory]::CreateDirectory($outDir) }
  $projectFull = if ($ProjectPath) { Resolve-FullPath $ProjectPath } else { Join-Path $outDir ([IO.Path]::GetFileNameWithoutExtension($outputFull) + '.prproj') }
  $seqName = if ($Sequence) { $Sequence } else { 'SmokeSequence' }

  $out = [ordered]@{
    ok = $false
    action = 'smoke_edit'
    output = $outputFull
    project = $projectFull
    sequenceName = $seqName
    startedAt = $t0.ToString('o')
    clips = @()
    timings = [ordered]@{}
    ffprobe = $null
    reportPath = ''
  }
  $result = $null
  try {
    if (Test-Path -LiteralPath $projectFull) {
      if (-not $Force) { throw ('Project already exists: ' + $projectFull + ' ; pass -Force to replace it (smoke_edit only overwrites its own target project).') }
      if (Test-Path -LiteralPath $projectFull -PathType Container) { throw ('Project path is a directory: ' + $projectFull) }
      Remove-Item -LiteralPath $projectFull -Force
      Write-Log ('removed existing project (Force): ' + $projectFull)
    }
    if (Test-Path -LiteralPath $outputFull) {
      if (-not $Force) { throw ('Output already exists: ' + $outputFull + ' ; pass -Force to overwrite it.') }
      if (Test-Path -LiteralPath $outputFull -PathType Container) { throw ('Output path is a directory: ' + $outputFull) }
      Remove-Item -LiteralPath $outputFull -Force
      Write-Log ('removed existing output (Force): ' + $outputFull)
    }

    $exportPresetFull = if ($Preset) { Resolve-FullPath $Preset } else { $script:DefaultExportPresetSmoke }
    $seqPresetFull = if ($SeqPreset) { Resolve-FullPath $SeqPreset } else { $script:DefaultSequencePreset }
    if (-not (Test-Path -LiteralPath $exportPresetFull -PathType Leaf)) { throw ('Export preset not found: ' + $exportPresetFull) }
    if (-not (Test-Path -LiteralPath $seqPresetFull -PathType Leaf)) { throw ('Sequence preset not found: ' + $seqPresetFull) }

    # Resolve or generate input clips.
    $clipList = @()
    if ($Clips) {
      foreach ($c in ($Clips -split ';')) {
        $ct = $c.Trim()
        if (-not $ct) { continue }
        $cf = Resolve-FullPath $ct
        if (-not (Test-Path -LiteralPath $cf -PathType Leaf)) { throw ('Clip not found: ' + $cf) }
        $clipList += $cf
      }
    } elseif ($InputDir) {
      $inputFull = Resolve-FullPath $InputDir
      if (-not (Test-Path -LiteralPath $inputFull -PathType Container)) { throw ('InputDir not found: ' + $inputFull) }
      $exts = @('.mp4', '.mov', '.mxf', '.avi', '.mkv', '.m4v')
      $found = @(Get-ChildItem -LiteralPath $inputFull -File | Where-Object { $exts -contains $_.Extension.ToLowerInvariant() } | Sort-Object Name | Select-Object -First ([Math]::Max(1, $ClipCount)))
      foreach ($f in $found) { $clipList += $f.FullName }
      if ($clipList.Count -eq 0) { throw ('No video files found in InputDir: ' + $inputFull) }
    } else {
      $ffmpeg = Get-Executable 'ffmpeg.exe'
      if (-not $ffmpeg) { throw 'No -Clips/-InputDir given and ffmpeg.exe was not found on PATH to generate test clips.' }
      $assetsDir = Join-Path $outDir 'assets'
      [void][IO.Directory]::CreateDirectory($assetsDir)
      $specs = @(
        @{ file = 'smoke_01_testsrc2.mp4'; v = 'testsrc2=size=1920x1080:rate=25:duration=2'; freq = 440 },
        @{ file = 'smoke_02_smptehdbars.mp4'; v = 'smptehdbars=size=1920x1080:rate=25:duration=2'; freq = 550 },
        @{ file = 'smoke_03_testsrc.mp4'; v = 'testsrc=size=1920x1080:rate=25:duration=2'; freq = 660 }
      )
      $want = [Math]::Max(1, [Math]::Min(3, $ClipCount))
      $assetT0 = Get-Date
      for ($i = 0; $i -lt $want; $i++) {
        $spec = $specs[$i]
        $target = Join-Path $assetsDir $spec.file
        if (-not (Test-Path -LiteralPath $target -PathType Leaf) -or ((Get-Item -LiteralPath $target).Length -le 0)) {
          Write-Log ('generating test clip: ' + $target)
          $sine = 'sine=frequency=' + $spec.freq + ':sample_rate=48000:duration=2'
          & $ffmpeg -y -hide_banner -loglevel error -f lavfi -i $spec.v -f lavfi -i $sine -c:v libx264 -preset veryfast -crf 18 -pix_fmt yuv420p -c:a aac -b:a 128k -shortest $target
          if ($LASTEXITCODE -ne 0) { throw ('ffmpeg failed to generate test clip (exit ' + $LASTEXITCODE + '): ' + $target) }
        } else {
          Write-Log ('reusing existing test clip: ' + $target)
        }
        $clipList += $target
      }
      $out.timings.assetMs = [int64]((Get-Date) - $assetT0).TotalMilliseconds
    }
    $out.clips = @($clipList)
    Write-Log ('smoke clips: ' + ($clipList -join ' | '))

    # Start/verify bridge.
    $ensureT0 = Get-Date
    $ensure = Ensure-Bridge
    $out.timings.bridgeReadyMs = [int64]((Get-Date) - $ensureT0).TotalMilliseconds
    $out.bridge = [ordered]@{
      installedNow = $ensure.installedNow
      launched = $ensure.launched
      startElapsedMs = $ensure.startElapsedMs
      installDir = $ensure.installDir
    }

    $jsx = Join-Path $script:JsxDir 'smoke_edit.jsx'
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 600 }
    $argsObj = [ordered]@{
      projectPath = $projectFull
      sequenceName = $seqName
      sequencePresetPath = $seqPresetFull
      exportPresetPath = $exportPresetFull
      outputPath = $outputFull
      clips = @($clipList)
      skipExport = [bool]$NoExport
    }
    $r = Invoke-JsxAction -JsxPath $jsx -ArgsObject $argsObj -Label ('smoke_edit:' + $seqName) -TimeoutSec $timeout
    $out.timings.editAndExportMs = $r.elapsedMs
    $out.jsx = $r.parsed
    $out.exportPreset = $exportPresetFull
    $out.sequencePreset = $seqPresetFull
    if (-not $r.ok) {
      $out.error = $r.error
      $out.errorType = if ($r.timeout) { 'timeout' } else { $r.stage }
      $out.timings.totalMs = [int64]((Get-Date) - $t0).TotalMilliseconds
      $out.reportPath = Write-SmokeArtifacts -OutDir $outDir -ResultObj $out
      return $out
    }
    $out.sequence = $r.parsed.sequence.name
    $out.sequenceId = $r.parsed.sequence.id
    $out.projectBytes = $r.parsed.projectBytes
    $out.exportReturn = $r.parsed.exportReturn
    $out.exported = [bool]$r.parsed.exported

    if (-not (Test-Path -LiteralPath $projectFull -PathType Leaf)) {
      throw ('Project file missing after save: ' + $projectFull)
    }
    $out.projectBytes = (Get-Item -LiteralPath $projectFull).Length

    if (-not $NoExport) {
      $verifyT0 = Get-Date
      $probe = Get-FfprobeSummary $outputFull
      $out.ffprobe = $probe
      $verifyErrors = @()
      $verifyWarnings = @()
      if (-not $probe.available) { $verifyErrors += 'ffprobe not available' }
      elseif (-not $probe.ok) { $verifyErrors += ('ffprobe failed: ' + $probe.error) }
      else {
        if ($probe.codec -ne 'h264') { $verifyErrors += ('codec is not h264: ' + $probe.codec) }
        if ($probe.width -ne 1920 -or $probe.height -ne 1080) { $verifyErrors += ('resolution is ' + $probe.width + 'x' + $probe.height + ', expected 1920x1080') }
        if ($probe.durationSec -lt 1.0) { $verifyErrors += ('duration too short: ' + $probe.durationSec) }
        if ($probe.durationSec -lt 5.5 -and $clipList.Count -ge 3) { $verifyWarnings += ('duration ' + $probe.durationSec + 's is shorter than the expected 3x2s timeline') }
        if (-not $probe.hasAudio) { $verifyWarnings += 'no audio stream in export (source clips have AAC audio)' }
      }
      $out.timings.verifyMs = [int64]((Get-Date) - $verifyT0).TotalMilliseconds
      $out.warnings = @($verifyWarnings)
      $out.verified = ($verifyErrors.Count -eq 0)
      if (-not $out.verified) {
        $out.ok = $false
        $out.error = 'Output verification failed: ' + ($verifyErrors -join '; ')
        $out.errorType = 'verify'
        $out.timings.totalMs = [int64]((Get-Date) - $t0).TotalMilliseconds
        $out.reportPath = Write-SmokeArtifacts -OutDir $outDir -ResultObj $out
        return $out
      }
      $out.outputBytes = (Get-Item -LiteralPath $outputFull).Length
    } else {
      $out.verified = $false
      $out.warnings = @('export skipped by -NoExport')
    }

    $out.ok = $true
    $out.error = ''
    # Close Premiere by default only if this invocation launched it, or -CloseApp was given.
    $shouldStop = $false
    if (-not $KeepOpen) {
      if ($CloseApp -or ($Action -eq 'smoke_edit' -and $ensure.launched)) { $shouldStop = $true }
    }
    if ($shouldStop) {
      $stopT0 = Get-Date
      $stop = Stop-Premiere -AllowKill $true
      $out.appClosed = $stop
      $out.timings.stopMs = [int64]((Get-Date) - $stopT0).TotalMilliseconds
    } else {
      $out.appClosed = $false
    }
    $out.timings.totalMs = [int64]((Get-Date) - $t0).TotalMilliseconds
    $out.reportPath = Write-SmokeArtifacts -OutDir $outDir -ResultObj $out
    return $out
  } catch {
    $out.ok = $false
    if (-not $out.error) { $out.error = $_.Exception.Message }
    if (-not $out.errorType) { $out.errorType = 'exception' }
    $out.timings.totalMs = [int64]((Get-Date) - $t0).TotalMilliseconds
    $out.reportPath = Write-SmokeArtifacts -OutDir $outDir -ResultObj $out
    return $out
  }
}

function Invoke-StopAction {
  $allowKill = [bool]$Force.IsPresent
  $stop = Stop-Premiere -AllowKill $allowKill
  return [ordered]@{
    ok = [bool]$stop.exited
    action = 'stop'
    wasRunning = $stop.wasRunning
    exited = $stop.exited
    method = $stop.method
    forced = $stop.forced
    error = if ($stop.exited) { '' } else { 'Premiere did not exit. Close any save/confirm dialog, or pass -Force to terminate it (unsaved changes may be lost).' }
  }
}

function Invoke-StatusAction {
  $bs = Get-BridgeStatus
  $exe = Resolve-PremiereExe
  return [ordered]@{
    ok = $true
    action = 'status'
    timestamp = Get-NowIso
    premiere = [ordered]@{ exe = $exe; exists = [bool]$exe; version = Get-FileVersionText $exe }
    processes = [ordered]@{ premiereRunning = $bs.PremiereRunning; premierePids = $bs.PremierePids; headlessPids = $bs.HeadlessPids; mainWindowTitles = $bs.MainWindowTitles }
    bridge = [ordered]@{ installed = (Test-Path -LiteralPath (Join-Path (Get-InstallTarget) 'CSXS\manifest.xml') -PathType Leaf); installDir = Get-InstallTarget; alive = $bs.Alive; heartbeatAgeMs = $bs.HeartbeatAgeMs; busy = $bs.Busy; currentId = $bs.CurrentId; lastCommandLabel = $bs.LastCommandLabel; bridgeVersion = $bs.BridgeVersion; startedAt = $bs.StartedAtIso }
    gpuLock = Get-GpuLockInfo
    activeProject = 'unknown unless you run jsx/get_state.jsx; status does not send a command to Premiere'
  }
}

function Get-HelpAction {
  return [ordered]@{
    ok = $true
    action = 'help'
    tool = 'premiere'
    toolVersion = $script:ToolVersion
    actions = @(
      [ordered]@{ name = 'probe'; description = 'Report Premiere path/version, CEP state, bridge install/heartbeat, running processes. Never launches Premiere.' },
      [ordered]@{ name = 'install_bridge'; description = 'Copy bridge/ into %APPDATA%\Adobe\CEP\extensions\com.local.dsh.videoprod.premiere and write config.json.' },
      [ordered]@{ name = 'uninstall_bridge'; description = 'Remove only the com.local.dsh.videoprod.premiere extension folder.' },
      [ordered]@{ name = 'start'; description = 'Launch Premiere with an absolute path and wait for the bridge heartbeat.' },
      [ordered]@{ name = 'stop'; description = 'Quit Premiere gracefully; -Force terminates remaining processes.' },
      [ordered]@{ name = 'status'; description = 'Show Premiere processes, bridge heartbeat, GPU lock.' },
      [ordered]@{ name = 'run_script'; description = '-Script <jsx> [-JsonArgs <json>] inside Premiere; -JsonArgs becomes __DSH_ARGS__. Script returns JSON via __dshJson().' },
      [ordered]@{ name = 'smoke_edit'; description = '-Output <mp4> [-ProjectPath <prproj>] [-Clips "a.mp4;b.mp4"] [-InputDir <dir>] [-NoExport] [-Force]. Default generates 3 test clips via ffmpeg.' },
      [ordered]@{ name = 'render'; description = '-Project <prproj> -Sequence <name> -Output <mp4> [-Preset <epr>] [-Force] [-AllowCloseOther] [-CloseApp].' }
    )
    commonOptions = @('-TimeoutSec', '-StartTimeoutSec', '-PremiereExe', '-InstallDir', '-NoLaunch', '-NoInstall', '-KeepOpen', '-CloseApp', '-GpuLock', '-GpuLockWaitSec', '-GpuLockLabel', '-PythonExe', '-JsonArgsFile')
  }
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
$result = $null
$exitCode = 0
try {
  Initialize-Tool
  $validActions = @('probe', 'install_bridge', 'uninstall_bridge', 'start', 'stop', 'status', 'run_script', 'smoke_edit', 'render', 'help')
  if (-not $Action) { throw ('Missing -Action. Valid actions: ' + ($validActions -join ', ')) }
  if ($validActions -notcontains $Action) { throw ('Unknown -Action "' + $Action + '". Valid actions: ' + ($validActions -join ', ')) }

  if ($GpuLock -and ($validActions -notcontains $Action -or @('start', 'run_script', 'smoke_edit', 'render') -contains $Action)) {
    Acquire-GpuLockIfRequested
  }

  switch ($Action) {
    'probe' { $result = Invoke-ProbeAction }
    'help' { $result = Get-HelpAction }
    'status' { $result = Invoke-StatusAction }
    'install_bridge' { $result = Install-Bridge }
    'uninstall_bridge' { $result = Uninstall-Bridge }
    'start' {
      $ensure = Ensure-Bridge
      $result = [ordered]@{
        ok = $true
        action = 'start'
        ready = $ensure.ready
        installedNow = $ensure.installedNow
        launched = $ensure.launched
        startElapsedMs = $ensure.startElapsedMs
        installDir = $ensure.installDir
        gpuLockHeld = [bool]$script:GpuLockAcquired
      }
    }
    'stop' { $result = Invoke-StopAction }
    'run_script' { $result = Invoke-RunScriptAction }
    'smoke_edit' { $result = Invoke-SmokeEditAction }
    'render' { $result = Invoke-RenderAction }
    default { throw ('Unhandled action: ' + $Action) }
  }
  if (-not ($result -is [System.Collections.IDictionary])) {
    $result = [ordered]@{ ok = $true; action = $Action; value = $result }
  }
  if (-not $result.Contains('action')) { $result['action'] = $Action }
  if (-not $result.Contains('ok')) { $result['ok'] = $true }
  if ($script:LogPath) {
    if (-not $result.Contains('logPath')) { $result['logPath'] = $script:LogPath }
    if (-not $result.Contains('durationMs')) { $result['durationMs'] = [int64]((Get-Date) - $script:StartedAt).TotalMilliseconds }
  }
  if (-not [bool]$result['ok']) { $exitCode = 1 }
  Write-Log ('==== done action=' + $Action + ' ok=' + $result['ok'] + ' exitCode=' + $exitCode)
} catch {
  $err = $_.Exception.Message
  Write-Log ('FATAL: ' + $_.Exception.ToString())
  $result = [ordered]@{
    ok = $false
    action = $Action
    error = $err
    errorType = 'exception'
    logPath = $script:LogPath
    durationMs = [int64]((Get-Date) - $script:StartedAt).TotalMilliseconds
  }
  $exitCode = 1
} finally {
  Release-GpuLockIfHeld
}

$json = ''
try {
  $json = $result | ConvertTo-Json -Depth 20 -Compress
} catch {
  $json = ([ordered]@{ ok = $false; action = $Action; error = ('Failed to serialize result JSON: ' + $_.Exception.Message); logPath = $script:LogPath } | ConvertTo-Json -Compress)
  $exitCode = 1
}
[Console]::Out.WriteLine($json)
exit $exitCode
