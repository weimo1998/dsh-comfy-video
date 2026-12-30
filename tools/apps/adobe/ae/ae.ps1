#requires -Version 5.1
<#
.SYNOPSIS
  DSH local AI video production line - Adobe After Effects 2026 CLI adapter (ae.ps1).

.DESCRIPTION
  Unified JSON CLI for After Effects 2026 (Windows, PowerShell 5.1+).

  Actions
    probe        Report install paths, versions, running processes, GPU-lock state.
    run_script   Run a JSX/ExtendScript inside a fresh After Effects instance.
                 JsonArgs is delivered as a parsed object ($.global.AE_GEN_ARGS),
                 the raw string ($.global.AE_GEN_ARGS_RAW) and an env var
                 (AE_GEN_ARGS), plus a UTF-8 JSON file (AE_GEN_ARGS_FILE).
    render       Render a .aep with aerender.exe (optionally a single comp) to a
                 video file. Always writes logs and enforces a timeout.
    templates    List comps + output-module / render-settings template names of a
                 .aep (so callers can discover valid -OutputModule values).

  Output contract
    The LAST (and only) stdout line is one JSON object: { "ok": true, ... } or
    { "ok": false, "error": "..." }. Non-ASCII characters are emitted as \uXXXX
    so the line is pure ASCII regardless of the console code page.
    Exit code 0 = success, non-zero = failure.

  GPU mutex
    Only render acquires the shared GPU lock automatically
    (gpu_lock.py acquire ae-ps --wait 1800; released in a finally block).
    run_script / templates do NOT take the lock by default: they only author
    projects and must not block other render jobs. Pass -GpuLock when the JSX
    itself renders heavy content. -NoGpuLock disables automatic locking too.

  Notes
    * After the script returns, the runner writes its result, closes the project
      without saving and calls app.quit(). On this machine AE 2026 sometimes
      stays alive afterwards (main window, no visible dialog). The adapter
      therefore polls for the result file: once it exists it waits at most
      Settings.quitGraceSec (default 6 s) for AE to exit, then kills the AE
      process tree it started and still reports success with a warning.
    * run_script REFUSES to run while an After Effects or aerender process is
      already running, because the runner owns and quits the instance it starts.
      Scripts run through run_script must NOT call app.quit() themselves.
    * The runner closes the project with CloseOptions.DO_NOT_SAVE_CHANGES before
      quitting: scripts must save whatever they want to keep (app.project.save).
    * render launches its own aerender/AE instance (never reuses a running AE
      unless Settings.reuse = true), so it can run while the AE GUI is open.
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('probe', 'run_script', 'render', 'templates')]
    [string]$Action,

    [string]$Script = '',
    [string]$JsonArgs = '',
    [string]$JsonArgsFile = '',

    [string]$Project = '',
    [string]$Comp = '',
    [string]$Output = '',
    [string]$OutputModule = '',
    [string]$Settings = '',
    [string]$SettingsFile = '',

    [string]$AfterFxPath = '',
    [string]$AerenderPath = '',

    [int]$TimeoutSec = 0,
    [int]$LockWaitSec = 1800,
    [switch]$NoGpuLock,
    [switch]$GpuLock
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:AdapterVersion = '1.0.0'
$script:DefaultAeDir = 'C:\Program Files\Adobe\Adobe After Effects 2026\Support Files'
if ([string]::IsNullOrWhiteSpace($AfterFxPath)) {
    $script:AfterFxExe = Join-Path $script:DefaultAeDir 'AfterFX.exe'
} else {
    $script:AfterFxExe = [System.IO.Path]::GetFullPath($AfterFxPath)
}
if ([string]::IsNullOrWhiteSpace($AerenderPath)) {
    $script:AerenderExe = Join-Path $script:DefaultAeDir 'aerender.exe'
} else {
    $script:AerenderExe = [System.IO.Path]::GetFullPath($AerenderPath)
}
$script:AppDir = $PSScriptRoot
$script:LibFile = Join-Path $PSScriptRoot 'adobe_json.jsx'
if ($env:DSH_GPU_LOCK_PYTHON) { $script:GpuLockPython = $env:DSH_GPU_LOCK_PYTHON } else { $script:GpuLockPython = 'python' }
if ($env:DSH_GPU_LOCK_SCRIPT) { $script:GpuLockScript = $env:DSH_GPU_LOCK_SCRIPT } else { $script:GpuLockScript = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\gpu_lock.py')) }
$script:GpuLockLabel = 'ae-ps'
$script:Utf8NoBom = [System.Text.UTF8Encoding]::new($false)

# ---------------------------------------------------------------------------
# Generic helpers
# ---------------------------------------------------------------------------

function ConvertTo-AsciiJson {
    param($Object)
    $json = ConvertTo-Json -InputObject $Object -Depth 14 -Compress
    if ($null -eq $json) { $json = 'null' }
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt $json.Length; $i++) {
        $ch = $json[$i]
        $code = [int]$ch
        if ($code -lt 128) { [void]$sb.Append($ch) }
        else { [void]$sb.Append('\u' + $code.ToString('x4')) }
    }
    return $sb.ToString()
}

function Write-CliResult {
    param($Object, [int]$ExitCode)
    $json = ConvertTo-AsciiJson $Object
    Write-Output $json
    exit $ExitCode
}

function Fail-Cli {
    param([string]$Message, $Extra = $null)
    $obj = [ordered]@{}
    $obj['ok'] = $false
    $obj['action'] = $Action
    $obj['app'] = 'aftereffects'
    $obj['adapter'] = 'ae.ps1'
    $obj['error'] = $Message
    $obj['timestamp'] = (Get-Date).ToString('o')
    if ($null -ne $Extra) {
        foreach ($k in $Extra.Keys) { $obj[$k] = $Extra[$k] }
    }
    Write-CliResult -Object $obj -ExitCode 1
}

function Write-Utf8NoBom {
    param([string]$Path, [string]$Text)
    [System.IO.File]::WriteAllText($Path, $Text, $script:Utf8NoBom)
}

function Read-Utf8Text {
    param([string]$Path)
    return [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
}

function Resolve-FullPath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    $p = $Path
    if (-not [System.IO.Path]::IsPathRooted($p)) {
        $p = Join-Path (Get-Location).Path $p
    }
    return [System.IO.Path]::GetFullPath($p)
}

function ConvertTo-WinArgLine {
    param([string[]]$ArgumentList)
    $parts = @()
    foreach ($a in $ArgumentList) {
        $s = [string]$a
        if ($s -eq '') { $parts += '""'; continue }
        if ($s -notmatch '[\s"]') { $parts += $s; continue }
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('"')
        $bs = 0
        for ($i = 0; $i -lt $s.Length; $i++) {
            $ch = $s[$i]
            if ($ch -eq '\') { $bs++; [void]$sb.Append('\') }
            elseif ($ch -eq '"') {
                if ($bs -gt 0) { [void]$sb.Append(('\' * $bs)) }
                [void]$sb.Append('\"')
                $bs = 0
            } else {
                $bs = 0
                [void]$sb.Append($ch)
            }
        }
        if ($bs -gt 0) { [void]$sb.Append(('\' * $bs)) }
        [void]$sb.Append('"')
        $parts += $sb.ToString()
    }
    return ($parts -join ' ')
}

function Stop-ProcessTree {
    param([int]$ProcessId)
    try {
        $killer = Join-Path $env:SystemRoot 'System32\taskkill.exe'
        if (Test-Path -LiteralPath $killer) {
            & $killer '/PID' "$ProcessId" '/T' '/F' 2>&1 | Out-Null
        }
    } catch {}
    try {
        $p = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
        if ($p) { $p.Kill() }
    } catch {}
}

function Invoke-CapturedProcess {
    param(
        [string]$FilePath,
        [string[]]$Arguments,
        [int]$TimeoutMs,
        [switch]$Utf8Output
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = ConvertTo-WinArgLine -ArgumentList $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    if ($Utf8Output) {
        try { $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8 } catch {}
        try { $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8 } catch {}
    }
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $exited = $p.WaitForExit($TimeoutMs)
    $timedOut = $false
    if (-not $exited) {
        $timedOut = $true
        Stop-ProcessTree -ProcessId $p.Id
        try { [void]$p.WaitForExit(15000) } catch {}
    }
    $sw.Stop()
    $stdout = ''
    $stderr = ''
    try { if ($outTask.Wait(10000)) { $stdout = [string]$outTask.Result } } catch {}
    try { if ($errTask.Wait(10000)) { $stderr = [string]$errTask.Result } } catch {}
    $exitCode = $null
    if ($p.HasExited) { try { $exitCode = [int]$p.ExitCode } catch {} }
    return [pscustomobject]@{
        exitCode  = $exitCode
        timedOut  = $timedOut
        elapsedMs = [int64]$sw.ElapsedMilliseconds
        stdout    = $stdout
        stderr    = $stderr
        pid       = $p.Id
        arguments = $Arguments
    }
}

function ConvertFrom-JsonObjectText {
    param([string]$Text, [string]$What)
    if ([string]::IsNullOrWhiteSpace($Text)) { return @{} }
    try { $o = $Text | ConvertFrom-Json } catch { throw "$What is not valid JSON: $($_.Exception.Message)" }
    if ($null -eq $o) { return @{} }
    if ($o -is [string] -or $o -is [ValueType]) { throw "$What must be a JSON object" }
    $h = @{}
    foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = $p.Value }
    return $h
}

function Get-SettingValue {
    param($Hash, [string]$Name, $Default = $null)
    if ($null -ne $Hash -and $Hash.ContainsKey($Name)) {
        $v = $Hash[$Name]
        if ($null -ne $v) { return $v }
    }
    return $Default
}

function New-RunDirectory {
    param([string]$App)
    $base = Join-Path ([System.IO.Path]::GetTempPath()) 'dsh_adobe'
    $dir = Join-Path (Join-Path $base $App) ((Get-Date).ToString('yyyyMMdd_HHmmss') + '_' + ([guid]::NewGuid().ToString('N').Substring(0, 8)))
    [void][System.IO.Directory]::CreateDirectory($dir)
    return $dir
}

function Get-TailText {
    param([string]$Text, [int]$MaxChars = 4000)
    if ($null -eq $Text) { return '' }
    if ($Text.Length -le $MaxChars) { return $Text }
    return $Text.Substring($Text.Length - $MaxChars)
}

# ---------------------------------------------------------------------------
# GPU lock helpers
# ---------------------------------------------------------------------------

function Get-GpuLockDir {
    if ($env:DSH_GPU_LOCK_DIR) { return $env:DSH_GPU_LOCK_DIR }
    if ($env:VIDEO_GPU_LOCK) { return $env:VIDEO_GPU_LOCK }
    return (Join-Path ([System.IO.Path]::GetTempPath()) 'dsh-video-production-gpu.lock')
}

function Get-GpuLockOwner {
    try {
        $ownerFile = Join-Path (Get-GpuLockDir) 'owner.json'
        if (-not (Test-Path -LiteralPath $ownerFile)) { return $null }
        $raw = [System.IO.File]::ReadAllText($ownerFile, [System.Text.Encoding]::UTF8)
        $o = $raw | ConvertFrom-Json
        return [pscustomobject]@{ label = [string]$o.label; acquiredTs = [double]$o.acquired_ts; acquiredAt = [string]$o.acquired_at }
    } catch {
        return $null
    }
}

function Get-GpuLockStatusText {
    try {
        if (-not (Test-Path -LiteralPath $script:GpuLockScript)) { return 'gpu_lock.py not found' }
        if (-not (Test-Path -LiteralPath $script:GpuLockPython)) { return 'gpu_lock python not found' }
        $out = & $script:GpuLockPython $script:GpuLockScript status 2>&1 | Out-String
        return $out.Trim()
    } catch {
        return "status error: $($_.Exception.Message)"
    }
}

function Enter-GpuLock {
    param([int]$WaitSec, [int]$StaleMin)
    if ($NoGpuLock) { return $null }
    if (-not (Test-Path -LiteralPath $script:GpuLockPython)) { throw "GPU lock python not found: $($script:GpuLockPython)" }
    if (-not (Test-Path -LiteralPath $script:GpuLockScript)) { throw "GPU lock script not found: $($script:GpuLockScript)" }
    $out = & $script:GpuLockPython $script:GpuLockScript acquire $script:GpuLockLabel --wait $WaitSec --stale-min $StaleMin 2>&1 | Out-String
    $code = $LASTEXITCODE
    if ($code -ne 0) { throw "GPU lock acquire failed (exit $code): $($out.Trim())" }
    $owner = Get-GpuLockOwner
    $ts = $null
    if ($owner) { $ts = [double]$owner.acquiredTs }
    return [pscustomobject]@{ acquiredTs = $ts; raw = $out.Trim() }
}

function Exit-GpuLock {
    param($Token)
    if ($NoGpuLock -or $null -eq $Token) { return }
    try {
        $cur = Get-GpuLockOwner
        if ($null -eq $cur) { return }
        if ($null -ne $Token.acquiredTs) {
            $diff = [math]::Abs([double]$cur.acquiredTs - [double]$Token.acquiredTs)
            if ($diff -gt 0.001) {
                # The lock was re-acquired by somebody else (our acquisition went stale).
                return
            }
        }
        & $script:GpuLockPython $script:GpuLockScript release 2>&1 | Out-Null
    } catch {}
}

function Get-GpuLockInfo {
    $owner = Get-GpuLockOwner
    $dir = Get-GpuLockDir
    if ($null -eq $owner) {
        return [ordered]@{ held = $false; dir = $dir; status = 'GPU_LOCK_FREE' }
    }
    return [ordered]@{ held = $true; dir = $dir; label = $owner.label; acquiredAt = $owner.acquiredAt }
}

# ---------------------------------------------------------------------------
# After Effects process / runner helpers
# ---------------------------------------------------------------------------

function Get-AeProcessInfo {
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'AfterFX' -or $_.ProcessName -eq 'aerender' })
    $list = @()
    foreach ($p in $procs) {
        $list += [ordered]@{ name = $p.ProcessName; id = [int]$p.Id; title = [string]$p.MainWindowTitle }
    }
    return $list
}

$script:RunnerTemplate = @'
(function () {
    var CFG = __CONFIG__;
    var t0 = (new Date()).getTime();
    function appendLog(path, line) {
        try {
            var f = new File(path);
            f.encoding = "UTF-8";
            if (f.open("a")) { f.writeln(line); f.close(); }
        } catch (e) {}
    }
    function writeText(path, text) {
        try {
            var f = new File(path);
            f.encoding = "UTF-8";
            if (!f.open("w")) { return false; }
            f.write(text);
            f.close();
            return true;
        } catch (e) { return false; }
    }
    function quote(s) {
        s = String(s);
        var out = '"';
        for (var i = 0; i < s.length; i++) {
            var ch = s.charAt(i);
            var c = s.charCodeAt(i);
            if (ch === '"') { out += '\\"'; }
            else if (ch === '\\') { out += '\\\\'; }
            else if (ch === '\n') { out += '\\n'; }
            else if (ch === '\r') { out += '\\r'; }
            else if (ch === '\t') { out += '\\t'; }
            else if (c < 32) { out += '\\u' + ('0000' + c.toString(16)).slice(-4); }
            else { out += ch; }
        }
        return out + '"';
    }
    function buildResult(ok, resultJson, errMsg, errLine, errFile, elapsed, extra) {
        return '{"ok":' + (ok ? 'true' : 'false') +
            ',"result":' + resultJson +
            ',"error":' + quote(ok ? '' : (errMsg || 'unknown error')) +
            ',"errorLine":' + quote(ok ? '' : String(errLine || '')) +
            ',"errorFile":' + quote(ok ? '' : String(errFile || '')) +
            ',"elapsedMs":' + elapsed +
            ',"appVersion":' + quote(String(app.version)) +
            (extra ? ',' + extra : '') + '}';
    }
    try {
        appendLog(CFG.logFile, 'RUNNER START appVersion=' + app.version + ' script=' + CFG.script);
        var lib = null;
        var libError = '';
        try { lib = $.evalFile(new File(CFG.libFile)); } catch (le) { libError = le.toString(); }
        var argsRaw = CFG.argsRaw || '';
        var args = {};
        var argsError = '';
        if (argsRaw !== '') {
            try {
                if (lib && lib.parse) { args = lib.parse(argsRaw); }
                else if (typeof JSON !== 'undefined') { args = JSON.parse(argsRaw); }
                else { argsError = 'no JSON parser available'; }
            } catch (ae) { argsError = ae.toString(); }
        }
        if (args === null || args === undefined) { args = {}; }
        $.global.AE_GEN_SCRIPT = CFG.script;
        $.global.AE_GEN_ARGS_RAW = argsRaw;
        $.global.AE_GEN_ARGS_FILE = CFG.argsFile;
        $.global.AE_GEN_RESULT_FILE = CFG.resultFile;
        $.global.AE_GEN_LOG_FILE = CFG.logFile;
        $.global.AE_GEN_LIB = lib;
        $.global.AE_GEN_ARGS = args;
        if (argsError !== '') {
            writeText(CFG.resultFile, buildResult(false, 'null', 'JsonArgs parse failed: ' + argsError, '', '', (new Date()).getTime() - t0, ''));
            appendLog(CFG.logFile, 'ARGS ERROR ' + argsError + ' libError=' + libError);
            if (CFG.quitWhenDone) { try { app.quit(); } catch (q0) {} }
            return;
        }
        var ok = false;
        var resultJson = 'null';
        var errMsg = '';
        var errLine = '';
        var errFile = '';
        try {
            if (CFG.suppressDialogs) { try { app.beginSuppressDialogs(); } catch (sd) {} }
            appendLog(CFG.logFile, 'EVAL ' + CFG.script);
            var value = $.evalFile(new File(CFG.script));
            if (value === undefined) { value = null; }
            try {
                if (lib && lib.stringify) { resultJson = lib.stringify(value); }
                else if (typeof JSON !== 'undefined') { resultJson = JSON.stringify(value); }
                else if (value !== null) { resultJson = quote(value); }
            } catch (se) {
                resultJson = quote(String(value));
            }
            ok = true;
            appendLog(CFG.logFile, 'SCRIPT OK');
        } catch (err) {
            errMsg = err.toString();
            try { if (err.line) { errLine = String(err.line); } } catch (l1) {}
            try { if (err.fileName) { errFile = String(err.fileName); } } catch (l2) {}
            appendLog(CFG.logFile, 'SCRIPT ERROR ' + errMsg + ' line=' + errLine + ' file=' + errFile);
        }
        var elapsed = (new Date()).getTime() - t0;
        if (CFG.suppressDialogs) { try { app.endSuppressDialogs(false); } catch (ed) {} }
        var extra = '"libError":' + quote(libError) + ',"argsType":' + quote(typeof args);
        var written = writeText(CFG.resultFile, buildResult(ok, resultJson, errMsg, errLine, errFile, elapsed, extra));
        appendLog(CFG.logFile, 'RUNNER DONE ok=' + ok + ' elapsedMs=' + elapsed + ' resultWritten=' + written);
        if (CFG.quitWhenDone) {
            try { app.project.close(CloseOptions.DO_NOT_SAVE_CHANGES); } catch (c1) { appendLog(CFG.logFile, 'CLOSE WARN ' + c1.toString()); }
            try { app.quit(); } catch (q1) { appendLog(CFG.logFile, 'QUIT WARN ' + q1.toString()); }
        }
    } catch (fatal) {
        writeText(CFG.resultFile, '{"ok":false,"result":null,"error":' + quote('runner fatal: ' + fatal.toString()) + ',"elapsedMs":' + ((new Date()).getTime() - t0) + '}');
        try { app.quit(); } catch (q2) {}
    }
})();
'@

function Invoke-AeRunner {
    param(
        [string]$UserScriptPath,
        [string]$ArgsRaw,
        [int]$TimeoutSec,
        [bool]$SuppressDialogs = $true,
        [bool]$NoUi = $true,
        [int]$QuitGraceSec = 6
    )
    if (-not (Test-Path -LiteralPath $script:AfterFxExe)) { throw "AfterFX.exe not found: $($script:AfterFxExe)" }
    if (-not (Test-Path -LiteralPath $script:LibFile)) { throw "adobe_json.jsx not found: $($script:LibFile)" }
    $runDir = New-RunDirectory -App 'ae'
    $wrapper = Join-Path $runDir 'runner.jsx'
    $argsFile = Join-Path $runDir 'args.json'
    $resultFile = Join-Path $runDir 'result.json'
    $logFile = Join-Path $runDir 'runner.log'
    $stdoutLog = Join-Path $runDir 'stdout.log'
    $stderrLog = Join-Path $runDir 'stderr.log'
    $config = [ordered]@{
        mode            = 'eval'
        script          = $UserScriptPath
        argsRaw         = $ArgsRaw
        argsFile        = $argsFile
        resultFile      = $resultFile
        logFile         = $logFile
        libFile         = $script:LibFile
        suppressDialogs = $SuppressDialogs
        quitWhenDone    = $true
    }
    Write-Utf8NoBom -Path $wrapper -Text ($script:RunnerTemplate.Replace('__CONFIG__', (ConvertTo-AsciiJson $config)))
    Write-Utf8NoBom -Path $argsFile -Text $ArgsRaw
    $libFile = $script:LibFile
    $env:AE_GEN_ARGS = $ArgsRaw
    $env:AE_GEN_ARGS_RAW = $ArgsRaw
    $env:AE_GEN_ARGS_FILE = $argsFile
    $env:AE_GEN_RESULT_FILE = $resultFile
    $env:AE_GEN_LOG_FILE = $logFile
    $env:AE_GEN_SCRIPT = $UserScriptPath
    $env:AE_GEN_LIB_FILE = $libFile
    $env:ADOBE_GEN_ARGS = $ArgsRaw
    $env:ADOBE_GEN_ARGS_FILE = $argsFile
    $env:ADOBE_GEN_LIB_FILE = $libFile

    $argList = @()
    if ($NoUi) { $argList += '-noui' }
    $argList += @('-r', $wrapper)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $script:AfterFxExe
    $psi.Arguments = ConvertTo-WinArgLine -ArgumentList $argList
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $p = New-Object System.Diagnostics.Process
    $p.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    [void]$p.Start()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()
    $timeoutMs = [Math]::Max(1000, $TimeoutSec * 1000)
    $graceMs = [Math]::Max(1, $QuitGraceSec) * 1000
    $exited = $false
    $timedOut = $false
    $killed = $false
    $killedAfterResult = $false
    # Poll both the process and the runner result file. As soon as the result
    # exists the script is done: AE only gets a short grace window to exit on
    # its own, otherwise it is terminated (never wait the full timeout).
    while ($true) {
        if ($p.WaitForExit(250)) { $exited = $true; break }
        if (Test-Path -LiteralPath $resultFile) {
            $graceDeadline = [DateTime]::UtcNow.AddMilliseconds($graceMs)
            while ([DateTime]::UtcNow -lt $graceDeadline) {
                if ($p.WaitForExit(250)) { $exited = $true; break }
            }
            if (-not $exited) {
                $killedAfterResult = $true
                $killed = $true
                Stop-ProcessTree -ProcessId $p.Id
                try { [void]$p.WaitForExit(15000) } catch {}
            }
            break
        }
        if ($sw.ElapsedMilliseconds -ge $timeoutMs) {
            $timedOut = $true
            $killed = $true
            Stop-ProcessTree -ProcessId $p.Id
            try { [void]$p.WaitForExit(15000) } catch {}
            break
        }
    }
    $sw.Stop()
    $stdout = ''
    $stderr = ''
    try { if ($outTask.Wait(8000)) { $stdout = [string]$outTask.Result } } catch {}
    try { if ($errTask.Wait(8000)) { $stderr = [string]$errTask.Result } } catch {}
    try { Write-Utf8NoBom -Path $stdoutLog -Text $stdout } catch {}
    try { Write-Utf8NoBom -Path $stderrLog -Text $stderr } catch {}
    $exitCode = $null
    if ($p.HasExited) { try { $exitCode = [int]$p.ExitCode } catch {} }

    $runnerResult = $null
    $resultParseError = ''
    if (Test-Path -LiteralPath $resultFile) {
        $raw = ''
        for ($i = 0; $i -lt 5; $i++) {
            try { $raw = Read-Utf8Text -Path $resultFile; if ($raw) { break } } catch { Start-Sleep -Milliseconds 200 }
        }
        if ($raw) {
            try { $runnerResult = $raw | ConvertFrom-Json } catch { $resultParseError = $_.Exception.Message }
        }
    }
    $runnerLogTail = ''
    if (Test-Path -LiteralPath $logFile) {
        try { $runnerLogTail = Get-TailText -Text (Read-Utf8Text -Path $logFile) -MaxChars 3000 } catch {}
    }
    return [pscustomobject]@{
        runDir            = $runDir
        wrapper           = $wrapper
        argsFile          = $argsFile
        resultFile        = $resultFile
        logFile           = $logFile
        stdoutLog         = $stdoutLog
        stderrLog         = $stderrLog
        processId         = $p.Id
        exitCode          = $exitCode
        timedOut          = $timedOut
        killed            = $killed
        killedAfterResult = $killedAfterResult
        elapsedMs         = [int64]$sw.ElapsedMilliseconds
        stdoutTail        = Get-TailText -Text $stdout -MaxChars 3000
        stderrTail        = Get-TailText -Text $stderr -MaxChars 3000
        runnerLogTail     = $runnerLogTail
        runnerResult      = $runnerResult
        resultParseError  = $resultParseError
    }
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

function Invoke-Probe {
    $obj = [ordered]@{}
    $obj['ok'] = $true
    $obj['action'] = 'probe'
    $obj['app'] = 'aftereffects'
    $obj['adapter'] = 'ae.ps1'
    $obj['adapterVersion'] = $script:AdapterVersion
    $obj['path'] = $script:AfterFxExe
    $exists = Test-Path -LiteralPath $script:AfterFxExe
    $obj['exists'] = $exists
    $obj['version'] = $null
    $obj['fileVersion'] = $null
    $obj['description'] = $null
    if ($exists) {
        try {
            $vi = (Get-Item -LiteralPath $script:AfterFxExe).VersionInfo
            $obj['version'] = [string]$vi.ProductVersion
            $obj['fileVersion'] = [string]$vi.FileVersion
            $obj['description'] = [string]$vi.FileDescription
        } catch {}
    }
    $procs = @(Get-AeProcessInfo)
    $obj['running'] = (@($procs | Where-Object { $_.name -eq 'AfterFX' }).Count -gt 0)
    $obj['processes'] = $procs
    $obj['processIds'] = @($procs | Where-Object { $_.name -eq 'AfterFX' } | ForEach-Object { $_.id })

    $obj['aerenderPath'] = $script:AerenderExe
    $aeRenExists = Test-Path -LiteralPath $script:AerenderExe
    $obj['aerenderExists'] = $aeRenExists
    $obj['aerenderVersion'] = $null
    if ($aeRenExists) {
        try {
            $r = Invoke-CapturedProcess -FilePath $script:AerenderExe -Arguments @('-version') -TimeoutMs 30000
            $text = ($r.stdout + "`n" + $r.stderr).Trim()
            $m = [regex]::Match($text, 'aerender version\s+([^\s]+)')
            if ($m.Success) { $obj['aerenderVersion'] = $m.Groups[1].Value } else { $obj['aerenderVersion'] = $text }
        } catch {
            $obj['aerenderVersion'] = "error: $($_.Exception.Message)"
        }
    }
    $obj['aerenderRunning'] = (@($procs | Where-Object { $_.name -eq 'aerender' }).Count -gt 0)

    $obj['gpuLock'] = Get-GpuLockInfo
    $obj['gpuLockStatus'] = Get-GpuLockStatusText
    $obj['runnerLockedToFreshInstance'] = $true
    $obj['powershell'] = $PSVersionTable.PSVersion.ToString()
    $obj['timestamp'] = (Get-Date).ToString('o')
    Write-CliResult -Object $obj -ExitCode 0
}

function Get-ArgsRawText {
    if (-not [string]::IsNullOrWhiteSpace($script:JsonArgsFile)) {
        $p = Resolve-FullPath -Path $script:JsonArgsFile
        if (-not (Test-Path -LiteralPath $p)) { throw "JsonArgsFile not found: $p" }
        $t = Read-Utf8Text -Path $p
        return $t.TrimStart([char]0xFEFF)
    }
    if ([string]::IsNullOrWhiteSpace($script:JsonArgs)) { return '{}' }
    return $script:JsonArgs
}

function Get-SettingsText {
    if (-not [string]::IsNullOrWhiteSpace($script:SettingsFile)) {
        $p = Resolve-FullPath -Path $script:SettingsFile
        if (-not (Test-Path -LiteralPath $p)) { throw "SettingsFile not found: $p" }
        $t = Read-Utf8Text -Path $p
        return $t.TrimStart([char]0xFEFF)
    }
    return $script:Settings
}

function Invoke-RunScriptAction {
    if ([string]::IsNullOrWhiteSpace($Script)) { Fail-Cli -Message 'run_script requires -Script <path-to-jsx>' }
    $scriptFull = Resolve-FullPath -Path $Script
    if (-not (Test-Path -LiteralPath $scriptFull -PathType Leaf)) { Fail-Cli -Message "Script not found: $scriptFull" -Extra ([ordered]@{ script = $scriptFull }) }
    $argsRaw = Get-ArgsRawText
    try { [void](ConvertFrom-JsonObjectText -Text $argsRaw -What 'JsonArgs') } catch { Fail-Cli -Message $_.Exception.Message }
    $settings = @{}
    try { $settings = ConvertFrom-JsonObjectText -Text (Get-SettingsText) -What 'Settings' } catch { Fail-Cli -Message $_.Exception.Message }
    $timeout = 300
    if ($TimeoutSec -gt 0) { $timeout = $TimeoutSec } else { $timeout = [int](Get-SettingValue -Hash $settings -Name 'timeoutSec' -Default 300) }
    if ($timeout -lt 5) { $timeout = 5 }
    $quitGraceSec = [int](Get-SettingValue -Hash $settings -Name 'quitGraceSec' -Default 6)
    if ($quitGraceSec -lt 1) { $quitGraceSec = 1 }
    # NOTE: AfterFX.exe -noui was tested on AE 2026 (26.0.0.67): the process
    # starts and exits after ~11 s WITHOUT running the -r script. So run_script
    # defaults to GUI mode (a fresh AE window opens briefly and is quit by the
    # runner). Setting noUi=true is possible but not supported by this smoke.
    $noUi = [bool](Get-SettingValue -Hash $settings -Name 'noUi' -Default $false)
    $suppress = [bool](Get-SettingValue -Hash $settings -Name 'suppressDialogs' -Default $true)
    $staleMin = [int][Math]::Ceiling($timeout / 60.0) + 30
    if ($staleMin -lt 120) { $staleMin = 120 }

    $running = @(Get-AeProcessInfo)
    if ($running.Count -gt 0) {
        Fail-Cli -Message ('After Effects / aerender is already running (pids: ' + (($running | ForEach-Object { $_.name + ':' + $_.id }) -join ', ') + '). run_script starts and then quits its own AE instance, so it refuses to touch a running session. Close it first, or use aerender (render action) which launches a separate instance.') -Extra ([ordered]@{ running = $running })
    }

    $lock = $null
    try {
        if ($GpuLock -and -not $NoGpuLock) { $lock = Enter-GpuLock -WaitSec $LockWaitSec -StaleMin $staleMin }
        $r = Invoke-AeRunner -UserScriptPath $scriptFull -ArgsRaw $argsRaw -TimeoutSec $timeout -SuppressDialogs $suppress -NoUi $noUi -QuitGraceSec $quitGraceSec
        $obj = [ordered]@{}
        $obj['action'] = 'run_script'
        $obj['app'] = 'aftereffects'
        $obj['adapter'] = 'ae.ps1'
        $obj['script'] = $scriptFull
        $obj['ok'] = $false
        $obj['error'] = ''
        $obj['result'] = $null
        $obj['elapsedMs'] = $r.elapsedMs
        $obj['timeoutSec'] = $timeout
        $obj['timedOut'] = $r.timedOut
        $obj['killedAfterResult'] = $r.killedAfterResult
        $obj['exitCode'] = $r.exitCode
        $obj['processId'] = $r.processId
        $obj['resultFile'] = $r.resultFile
        $obj['logFile'] = $r.logFile
        $obj['argsFile'] = $r.argsFile
        $obj['runDir'] = $r.runDir
        $obj['runnerLog'] = $r.runnerLogTail
        $obj['stdoutTail'] = $r.stdoutTail
        $obj['stderrTail'] = $r.stderrTail
        $obj['aeVersion'] = $null
        if ($null -ne $r.runnerResult) {
            $rr = $r.runnerResult
            $obj['ok'] = [bool]$rr.ok
            $obj['result'] = $rr.result
            $obj['aeVersion'] = $rr.appVersion
            $obj['scriptElapsedMs'] = $rr.elapsedMs
            if (-not $rr.ok) {
                $obj['error'] = [string]$rr.error
                $obj['errorLine'] = [string]$rr.errorLine
                $obj['errorFile'] = [string]$rr.errorFile
            } elseif ($r.killedAfterResult) {
                $obj['warning'] = 'Script finished and produced its result, but AE did not exit within the grace window and was terminated.'
            } elseif ($r.timedOut) {
                $obj['warning'] = 'Runner result was written right at the timeout boundary.'
            }
        } else {
            if ($r.timedOut) {
                $obj['error'] = "After Effects run_script timed out after $timeout s and the process tree was terminated."
            } elseif ($r.resultParseError) {
                $obj['error'] = "Runner result file could not be parsed: $($r.resultParseError)"
            } else {
                $obj['error'] = 'Runner did not write a result file. The script may have called app.quit() itself (not allowed in run_script), crashed, or AE exited during startup. See logFile/stdoutTail.'
            }
        }
        $code = 0
        if (-not $obj['ok']) { $code = 1 }
        $okResult = $obj['ok']
        $obj['ok'] = $okResult
        $obj['gpuLockUsed'] = ($null -ne $lock)
        Write-CliResult -Object $obj -ExitCode $code
    } finally {
        Exit-GpuLock -Token $lock
    }
}

function Invoke-RenderAction {
    if ([string]::IsNullOrWhiteSpace($Project)) { Fail-Cli -Message 'render requires -Project <path-to-aep>' }
    $projectFull = Resolve-FullPath -Path $Project
    if (-not (Test-Path -LiteralPath $projectFull -PathType Leaf)) { Fail-Cli -Message "Project not found: $projectFull" -Extra ([ordered]@{ project = $projectFull }) }
    if (-not (Test-Path -LiteralPath $script:AerenderExe)) { Fail-Cli -Message "aerender.exe not found: $($script:AerenderExe)" }
    $settings = @{}
    try { $settings = ConvertFrom-JsonObjectText -Text (Get-SettingsText) -What 'Settings' } catch { Fail-Cli -Message $_.Exception.Message }

    $knownKeys = @('timeoutSec', 'omTemplate', 'rsTemplate', 'startFrame', 'endFrame', 'increment', 'verbose', 'mfr', 'maxCpuPercent', 'memUsage', 'renderSettings', 'outputSettings', 'extraArgs', 'reuse', 'continueOnMissingFootage', 'sound')
    $warnings = @()
    foreach ($k in @($settings.Keys)) {
        if ($knownKeys -notcontains $k) { $warnings += "Unknown Settings key ignored: $k" }
    }

    $timeout = 3600
    if ($TimeoutSec -gt 0) { $timeout = $TimeoutSec } else { $timeout = [int](Get-SettingValue -Hash $settings -Name 'timeoutSec' -Default 3600) }
    if ($timeout -lt 5) { $timeout = 5 }
    $staleMin = [int][Math]::Ceiling($timeout / 60.0) + 30
    if ($staleMin -lt 120) { $staleMin = 120 }

    $omTemplate = $OutputModule
    if ([string]::IsNullOrWhiteSpace($omTemplate)) { $omTemplate = [string](Get-SettingValue -Hash $settings -Name 'omTemplate' -Default '') }
    $rsTemplate = [string](Get-SettingValue -Hash $settings -Name 'rsTemplate' -Default '')
    $verbose = [string](Get-SettingValue -Hash $settings -Name 'verbose' -Default 'ERRORS_AND_PROGRESS')
    if ($verbose -notin @('ERRORS', 'ERRORS_AND_PROGRESS')) { $warnings += "verbose '$verbose' is not ERRORS/ERRORS_AND_PROGRESS; using ERRORS_AND_PROGRESS"; $verbose = 'ERRORS_AND_PROGRESS' }

    $outputFull = $null
    if (-not [string]::IsNullOrWhiteSpace($Output)) { $outputFull = Resolve-FullPath -Path $Output }
    if ([string]::IsNullOrWhiteSpace($Comp)) {
        if ($outputFull -or $omTemplate -or $rsTemplate) {
            $warnings += 'No -Comp given: aerender renders the whole render queue to the output paths stored in the .aep. -Output / -OutputModule / -RStemplate and frame range settings are ignored by aerender in this mode.'
        }
    }

    $runDir = New-RunDirectory -App 'ae'
    $aeLog = Join-Path $runDir 'aerender.log'
    $stdoutLog = Join-Path $runDir 'stdout.log'
    $stderrLog = Join-Path $runDir 'stderr.log'

    $outExistedBefore = $false
    $beforeLen = [int64]0
    $beforeMtime = [datetime]::MinValue
    if ($outputFull) {
        $parent = [System.IO.Path]::GetDirectoryName($outputFull)
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { [void][System.IO.Directory]::CreateDirectory($parent) }
        if (Test-Path -LiteralPath $outputFull) {
            $fi = Get-Item -LiteralPath $outputFull
            $outExistedBefore = $true
            $beforeLen = [int64]$fi.Length
            $beforeMtime = $fi.LastWriteTimeUtc
        }
    }

    $argsList = New-Object System.Collections.Generic.List[string]
    $argsList.Add('-project'); $argsList.Add($projectFull)
    if (-not [string]::IsNullOrWhiteSpace($Comp)) { $argsList.Add('-comp'); $argsList.Add($Comp) }
    if ($outputFull) { $argsList.Add('-output'); $argsList.Add($outputFull) }
    if (-not [string]::IsNullOrWhiteSpace($omTemplate)) { $argsList.Add('-OMtemplate'); $argsList.Add($omTemplate) }
    if (-not [string]::IsNullOrWhiteSpace($rsTemplate)) { $argsList.Add('-RStemplate'); $argsList.Add($rsTemplate) }
    $startFrame = Get-SettingValue -Hash $settings -Name 'startFrame' -Default $null
    $endFrame = Get-SettingValue -Hash $settings -Name 'endFrame' -Default $null
    $increment = Get-SettingValue -Hash $settings -Name 'increment' -Default $null
    if ($null -ne $startFrame) { $argsList.Add('-s'); $argsList.Add([string]$startFrame) }
    if ($null -ne $endFrame) { $argsList.Add('-e'); $argsList.Add([string]$endFrame) }
    if ($null -ne $increment) { $argsList.Add('-i'); $argsList.Add([string]$increment) }
    $renderSettings = [string](Get-SettingValue -Hash $settings -Name 'renderSettings' -Default '')
    if ($renderSettings) { $argsList.Add('-renderSettings'); $argsList.Add($renderSettings) }
    $outputSettings = [string](Get-SettingValue -Hash $settings -Name 'outputSettings' -Default '')
    if ($outputSettings) { $argsList.Add('-outputSettings'); $argsList.Add($outputSettings) }
    $mfr = Get-SettingValue -Hash $settings -Name 'mfr' -Default $null
    if ($null -ne $mfr) {
        $maxCpu = [int](Get-SettingValue -Hash $settings -Name 'maxCpuPercent' -Default 100)
        $argsList.Add('-mfr'); $argsList.Add($(if ([bool]$mfr) { 'ON' } else { 'OFF' })); $argsList.Add([string]$maxCpu)
    }
    $memUsage = Get-SettingValue -Hash $settings -Name 'memUsage' -Default $null
    if ($null -ne $memUsage) {
        $memParts = @($memUsage)
        if ($memParts.Count -ge 2) { $argsList.Add('-mem_usage'); $argsList.Add([string]$memParts[0]); $argsList.Add([string]$memParts[1]) }
        else { $warnings += 'Settings.memUsage must be [imageCachePercent, maxMemPercent]; ignored.' }
    }
    if ([bool](Get-SettingValue -Hash $settings -Name 'reuse' -Default $false)) { $argsList.Add('-reuse') }
    if ([bool](Get-SettingValue -Hash $settings -Name 'continueOnMissingFootage' -Default $false)) { $argsList.Add('-continueOnMissingFootage') }
    $sound = [string](Get-SettingValue -Hash $settings -Name 'sound' -Default '')
    if ($sound) { $argsList.Add('-sound'); $argsList.Add($sound) }
    $argsList.Add('-v'); $argsList.Add($verbose)
    $argsList.Add('-log'); $argsList.Add($aeLog)
    $argsList.Add('-close'); $argsList.Add('DO_NOT_SAVE_CHANGES')
    $extraArgs = Get-SettingValue -Hash $settings -Name 'extraArgs' -Default $null
    if ($null -ne $extraArgs) {
        foreach ($ea in @($extraArgs)) { if ($null -ne $ea) { $argsList.Add([string]$ea) } }
    }

    $lock = $null
    try {
        $lock = Enter-GpuLock -WaitSec $LockWaitSec -StaleMin $staleMin
        $timeoutMs = [Math]::Max(1000, $timeout * 1000)
        $r = Invoke-CapturedProcess -FilePath $script:AerenderExe -Arguments $argsList.ToArray() -TimeoutMs $timeoutMs
        try { Write-Utf8NoBom -Path $stdoutLog -Text $r.stdout } catch {}
        try { Write-Utf8NoBom -Path $stderrLog -Text $r.stderr } catch {}

        $afterExists = $false
        $afterLen = [int64]0
        $afterMtime = [datetime]::MinValue
        $updated = $false
        if ($outputFull -and (Test-Path -LiteralPath $outputFull)) {
            $fi2 = Get-Item -LiteralPath $outputFull
            $afterExists = $true
            $afterLen = [int64]$fi2.Length
            $afterMtime = $fi2.LastWriteTimeUtc
            if ($outExistedBefore) { $updated = (($afterLen -ne $beforeLen) -or ($afterMtime -ne $beforeMtime)) } else { $updated = $true }
        }

        $ok = $false
        $errorMsg = ''
        if ($r.timedOut) {
            $errorMsg = "aerender timed out after $timeout s; process tree was terminated."
        } elseif ($null -ne $r.exitCode -and $r.exitCode -ne 0) {
            $errorMsg = "aerender exited with code $($r.exitCode)."
        } elseif (-not [string]::IsNullOrWhiteSpace($Comp) -and $outputFull) {
            if (-not $afterExists) { $errorMsg = 'aerender exited 0 but the output file does not exist.' }
            elseif ($afterLen -le 0) { $errorMsg = 'aerender exited 0 but the output file is empty.' }
            elseif ($outExistedBefore -and -not $updated) { $errorMsg = 'aerender exited 0 but the pre-existing output file was not updated.' }
            else { $ok = $true }
        } else {
            if ($null -eq $r.exitCode) { $errorMsg = 'aerender exit code could not be determined.' } else { $ok = $true }
        }

        $obj = [ordered]@{}
        $obj['ok'] = $ok
        $obj['action'] = 'render'
        $obj['app'] = 'aftereffects'
        $obj['adapter'] = 'ae.ps1'
        $obj['project'] = $projectFull
        $obj['comp'] = $(if ([string]::IsNullOrWhiteSpace($Comp)) { $null } else { $Comp })
        $obj['output'] = $outputFull
        $obj['outputModule'] = $(if ([string]::IsNullOrWhiteSpace($omTemplate)) { $null } else { $omTemplate })
        $obj['outputExists'] = $afterExists
        $obj['outputSizeBytes'] = $(if ($afterExists) { $afterLen } else { $null })
        $obj['outputUpdated'] = $updated
        $obj['exitCode'] = $r.exitCode
        $obj['timedOut'] = $r.timedOut
        $obj['timeoutSec'] = $timeout
        $obj['elapsedMs'] = $r.elapsedMs
        $obj['error'] = $errorMsg
        $obj['warnings'] = @($warnings)
        $obj['logFile'] = $aeLog
        $obj['stdoutLog'] = $stdoutLog
        $obj['stderrLog'] = $stderrLog
        $obj['runDir'] = $runDir
        $obj['arguments'] = @($argsList.ToArray())
        $obj['stdoutTail'] = Get-TailText -Text $r.stdout -MaxChars 3000
        $obj['stderrTail'] = Get-TailText -Text $r.stderr -MaxChars 3000
        $aeLogTail = ''
        if (Test-Path -LiteralPath $aeLog) { try { $aeLogTail = Get-TailText -Text (Read-Utf8Text -Path $aeLog) -MaxChars 3000 } catch {} }
        $obj['aerenderLogTail'] = $aeLogTail
        $obj['timestamp'] = (Get-Date).ToString('o')
        $code = 0
        if (-not $ok) { $code = 1 }
        Write-CliResult -Object $obj -ExitCode $code
    } finally {
        Exit-GpuLock -Token $lock
    }
}

$script:TemplatesScript = @'
(function () {
    var args = $.global.AE_GEN_ARGS || {};
    var out = {
        project: args.project || "",
        comps: [],
        compUsed: null,
        existingQueue: [],
        outputModuleTemplates: [],
        renderSettingsTemplates: [],
        notes: []
    };
    var pf = new File(args.project);
    if (!pf.exists) { throw new Error("Project not found: " + args.project); }
    app.open(pf);
    var i;
    var target = null;
    for (i = 1; i <= app.project.numItems; i++) {
        var it = app.project.item(i);
        if (it instanceof CompItem) {
            out.comps.push(it.name);
            if (args.comp && it.name === args.comp && !target) { target = it; }
            if (!args.comp && !target) { target = it; }
        }
    }
    if (args.comp && !target) { throw new Error("Comp not found: " + args.comp); }
    var q;
    for (q = 1; q <= app.project.renderQueue.numItems; q++) {
        try {
            var rq = app.project.renderQueue.item(q);
            var qobj = { comp: rq.comp.name, status: String(rq.status), output: "" };
            try { qobj.output = rq.outputModule(1).file.fsName; } catch (e1) {}
            try { qobj.outputModuleTemplate = String(rq.outputModule(1).getSettings(GetSettingsFormat.STRING)["Output Module"] || ""); } catch (e2) {}
            out.existingQueue.push(qobj);
        } catch (e3) { out.notes.push("queue item " + q + ": " + e3.toString()); }
    }
    if (target) {
        out.compUsed = target.name;
        var item = app.project.renderQueue.items.add(target);
        try { out.renderSettingsTemplates = item.templates; } catch (e4) { out.notes.push("render settings templates: " + e4.toString()); }
        try { out.outputModuleTemplates = item.outputModule(1).templates; } catch (e5) { out.notes.push("output module templates: " + e5.toString()); }
        try { item.remove(); } catch (e6) { out.notes.push("temp queue item remove: " + e6.toString()); }
    } else {
        out.notes.push("No comp found in project.");
    }
    return out;
})();
'@

function Invoke-TemplatesAction {
    if ([string]::IsNullOrWhiteSpace($Project)) { Fail-Cli -Message 'templates requires -Project <path-to-aep>' }
    $projectFull = Resolve-FullPath -Path $Project
    if (-not (Test-Path -LiteralPath $projectFull -PathType Leaf)) { Fail-Cli -Message "Project not found: $projectFull" }
    $settings = @{}
    try { $settings = ConvertFrom-JsonObjectText -Text (Get-SettingsText) -What 'Settings' } catch { Fail-Cli -Message $_.Exception.Message }
    $timeout = 600
    if ($TimeoutSec -gt 0) { $timeout = $TimeoutSec } else { $timeout = [int](Get-SettingValue -Hash $settings -Name 'timeoutSec' -Default 600) }
    $staleMin = [int][Math]::Ceiling($timeout / 60.0) + 30
    if ($staleMin -lt 120) { $staleMin = 120 }

    $running = @(Get-AeProcessInfo)
    if ($running.Count -gt 0) {
        Fail-Cli -Message ('After Effects / aerender is already running (pids: ' + (($running | ForEach-Object { $_.name + ':' + $_.id }) -join ', ') + '). templates opens the project in a fresh AE instance and refuses to touch a running session.') -Extra ([ordered]@{ running = $running })
    }
    $probeDir = New-RunDirectory -App 'ae'
    $genScript = Join-Path $probeDir 'templates.jsx'
    $argsObj = [ordered]@{ project = $projectFull; comp = $Comp }
    $argsRaw = ConvertTo-AsciiJson ([ordered]@{ project = $projectFull; comp = $(if ([string]::IsNullOrWhiteSpace($Comp)) { '' } else { $Comp }) })
    Write-Utf8NoBom -Path $genScript -Text $script:TemplatesScript

    $lock = $null
    try {
        if ($GpuLock -and -not $NoGpuLock) { $lock = Enter-GpuLock -WaitSec $LockWaitSec -StaleMin $staleMin }
        $r = Invoke-AeRunner -UserScriptPath $genScript -ArgsRaw $argsRaw -TimeoutSec $timeout -SuppressDialogs $true -NoUi $false
        $obj = [ordered]@{}
        $obj['action'] = 'templates'
        $obj['app'] = 'aftereffects'
        $obj['adapter'] = 'ae.ps1'
        $obj['project'] = $projectFull
        $obj['ok'] = $false
        $obj['error'] = ''
        $obj['elapsedMs'] = $r.elapsedMs
        $obj['timedOut'] = $r.timedOut
        $obj['resultFile'] = $r.resultFile
        $obj['logFile'] = $r.logFile
        $obj['runDir'] = $r.runDir
        $obj['runnerLog'] = $r.runnerLogTail
        if ($null -ne $r.runnerResult) {
            $rr = $r.runnerResult
            $obj['ok'] = [bool]$rr.ok
            $obj['result'] = $rr.result
            if (-not $rr.ok) {
                $obj['error'] = [string]$rr.error
                $obj['errorLine'] = [string]$rr.errorLine
                $obj['errorFile'] = [string]$rr.errorFile
            } else {
                $res = $rr.result
                if ($res) {
                    $obj['comps'] = @($res.comps)
                    $obj['compUsed'] = $res.compUsed
                    $obj['outputModuleTemplates'] = @($res.outputModuleTemplates)
                    $obj['renderSettingsTemplates'] = @($res.renderSettingsTemplates)
                    $obj['existingQueue'] = @($res.existingQueue)
                    $obj['notes'] = @($res.notes)
                }
            }
        } else {
            if ($r.timedOut) { $obj['error'] = "templates probe timed out after $timeout s." }
            else { $obj['error'] = 'Runner did not write a result file (see runnerLog).' }
        }
        $code = 0
        if (-not $obj['ok']) { $code = 1 }
        Write-CliResult -Object $obj -ExitCode $code
    } finally {
        Exit-GpuLock -Token $lock
    }
}

# ---------------------------------------------------------------------------
# Entry
# ---------------------------------------------------------------------------

try {
    switch ($Action) {
        'probe' { Invoke-Probe }
        'run_script' { Invoke-RunScriptAction }
        'render' { Invoke-RenderAction }
        'templates' { Invoke-TemplatesAction }
        default { Fail-Cli -Message "Unknown action: $Action" }
    }
} catch {
    $msg = $_.Exception.Message
    $obj = [ordered]@{
        ok        = $false
        action    = $Action
        app       = 'aftereffects'
        adapter   = 'ae.ps1'
        error     = $msg
        errorType = $_.Exception.GetType().FullName
        timestamp = (Get-Date).ToString('o')
    }
    Write-CliResult -Object $obj -ExitCode 1
}
