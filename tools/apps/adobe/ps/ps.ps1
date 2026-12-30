#requires -Version 5.1
<#
.SYNOPSIS
  DSH local AI video production line - Adobe Photoshop 2026 CLI adapter (ps.ps1).

.DESCRIPTION
  Unified JSON CLI for Photoshop 2026 (Windows, PowerShell 5.1+).

  Actions
    probe        Report install path, version, running processes, COM registration,
                 GPU-lock state (does NOT launch Photoshop).
    run_script   Run a JSX/ExtendScript in Photoshop through COM
                 (New-Object -ComObject Photoshop.Application -> DoJavaScriptFile).
                 JsonArgs is delivered as a parsed object ($.global.PS_GEN_ARGS),
                 the raw string ($.global.PS_GEN_ARGS_RAW), env vars (PS_GEN_ARGS,
                 ADOBE_GEN_ARGS) and a UTF-8 JSON file (PS_GEN_ARGS_FILE).
    render_psd   Open a .psd, flatten a COPY and export it to .png / .jpg
                 (the source .psd is never modified or saved).

  Output contract
    The LAST (and only) stdout line is one JSON object: { "ok": true, ... } or
    { "ok": false, "error": "..." }. Non-ASCII characters are emitted as \uXXXX
    so the line is pure ASCII regardless of the console code page.
    Exit code 0 = success, non-zero = failure.

  GPU mutex
    Only render_psd acquires the shared GPU lock automatically
    (gpu_lock.py acquire ae-ps --wait 1800; released in a finally block).
    run_script does NOT take the lock by default (it is usually a short authoring
    step; the lock is reserved for real exports so other jobs are not blocked).
    Pass -GpuLock when the JSX performs heavy rendering itself. -NoGpuLock
    disables automatic locking too.

  Session policy
    * By default the adapter requires that Photoshop is NOT running: it starts
      Photoshop through COM and quits it afterwards.
    * -Attach allows using an already running Photoshop instance. The CLI then
      does not quit it and does not kill its processes on timeout. DisplayDialogs
      is restored afterwards.
    * COM calls run in a child PowerShell worker (ps_worker.ps1) so the timeout
      can be enforced even if Photoshop blocks on a license / sign-in dialog.
    * render_psd never writes to the source .psd. The output image is saved by
      the script itself, so an existing target image is overwritten (same as
      the smoke tests re-creating their outputs).
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('probe', 'run_script', 'render_psd')]
    [string]$Action,

    [string]$Script = '',
    [string]$JsonArgs = '',
    [string]$JsonArgsFile = '',

    [string]$Psd = '',
    [string]$Output = '',
    [string]$Settings = '',
    [string]$SettingsFile = '',

    [string]$PhotoshopPath = '',

    [int]$TimeoutSec = 0,
    [int]$LockWaitSec = 1800,
    [switch]$NoGpuLock,
    [switch]$GpuLock,
    [switch]$Attach
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$script:AdapterVersion = '1.0.0'
$script:DefaultPsExe = 'C:\Program Files\Adobe\Adobe Photoshop 2026\Photoshop.exe'
if ([string]::IsNullOrWhiteSpace($PhotoshopPath)) {
    $script:PsExe = $script:DefaultPsExe
} else {
    $script:PsExe = [System.IO.Path]::GetFullPath($PhotoshopPath)
}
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
    $obj['app'] = 'photoshop'
    $obj['adapter'] = 'ps.ps1'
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
        [int]$TimeoutMs
    )
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = ConvertTo-WinArgLine -ArgumentList $Arguments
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

function Read-JsonFileSafe {
    param([string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $t = Read-Utf8Text -Path $Path
        if ([string]::IsNullOrWhiteSpace($t)) { return $null }
        return ($t | ConvertFrom-Json)
    } catch {
        return $null
    }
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
            if ($diff -gt 0.001) { return }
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
# Photoshop helpers
# ---------------------------------------------------------------------------

function Get-PhotoshopProcessInfo {
    $procs = @(Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.ProcessName -eq 'Photoshop' })
    $list = @()
    foreach ($p in $procs) { $list += [ordered]@{ name = $p.ProcessName; id = [int]$p.Id; title = [string]$p.MainWindowTitle } }
    return $list
}

function Get-PhotoshopPids {
    $info = @(Get-PhotoshopProcessInfo)
    return @($info | ForEach-Object { [int]$_.id })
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
        $.global.PS_GEN_SCRIPT = CFG.script;
        $.global.PS_GEN_ARGS_RAW = argsRaw;
        $.global.PS_GEN_ARGS_FILE = CFG.argsFile;
        $.global.PS_GEN_RESULT_FILE = CFG.resultFile;
        $.global.PS_GEN_LOG_FILE = CFG.logFile;
        $.global.PS_GEN_LIB = lib;
        $.global.PS_GEN_ARGS = args;
        if (argsError !== '') {
            writeText(CFG.resultFile, buildResult(false, 'null', 'JsonArgs parse failed: ' + argsError, '', '', (new Date()).getTime() - t0, ''));
            appendLog(CFG.logFile, 'ARGS ERROR ' + argsError + ' libError=' + libError);
            return 'ERROR';
        }
        var ok = false;
        var resultJson = 'null';
        var errMsg = '';
        var errLine = '';
        var errFile = '';
        try {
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
        var extra = '"libError":' + quote(libError) + ',"argsType":' + quote(typeof args);
        var written = writeText(CFG.resultFile, buildResult(ok, resultJson, errMsg, errLine, errFile, elapsed, extra));
        appendLog(CFG.logFile, 'RUNNER DONE ok=' + ok + ' elapsedMs=' + elapsed + ' resultWritten=' + written);
        return ok ? 'OK' : 'ERROR';
    } catch (fatal) {
        writeText(CFG.resultFile, '{"ok":false,"result":null,"error":' + quote('runner fatal: ' + fatal.toString()) + ',"elapsedMs":' + ((new Date()).getTime() - t0) + '}');
        return 'FATAL';
    }
})();
'@

function New-PsWrapper {
    param(
        [string]$RunDir,
        [string]$ScriptPath,
        [string]$ArgsRaw
    )
    $wrapper = Join-Path $RunDir 'runner.jsx'
    $argsFile = Join-Path $RunDir 'args.json'
    $resultFile = Join-Path $RunDir 'result.json'
    $logFile = Join-Path $RunDir 'runner.log'
    $config = [ordered]@{
        mode       = 'eval'
        script     = $ScriptPath
        argsRaw    = $ArgsRaw
        argsFile   = $argsFile
        resultFile = $resultFile
        logFile    = $logFile
        libFile    = $script:LibFile
    }
    Write-Utf8NoBom -Path $wrapper -Text ($script:RunnerTemplate.Replace('__CONFIG__', (ConvertTo-AsciiJson $config)))
    Write-Utf8NoBom -Path $argsFile -Text $ArgsRaw
    $env:PS_GEN_ARGS = $ArgsRaw
    $env:PS_GEN_ARGS_RAW = $ArgsRaw
    $env:PS_GEN_ARGS_FILE = $argsFile
    $env:PS_GEN_RESULT_FILE = $resultFile
    $env:PS_GEN_LOG_FILE = $logFile
    $env:PS_GEN_SCRIPT = $ScriptPath
    $env:PS_GEN_LIB_FILE = $script:LibFile
    $env:ADOBE_GEN_ARGS = $ArgsRaw
    $env:ADOBE_GEN_ARGS_FILE = $argsFile
    $env:ADOBE_GEN_LIB_FILE = $script:LibFile
    return [pscustomobject]@{ wrapper = $wrapper; argsFile = $argsFile; resultFile = $resultFile; logFile = $logFile }
}

function Invoke-PsWorkerSession {
    param(
        [string]$RunDir,
        [string]$WrapperPath,
        [int]$TimeoutSec,
        [bool]$NoQuit,
        [string]$ModeName,
        [int[]]$ExistingPids
    )
    $workerFile = Join-Path $RunDir 'worker.json'
    $stdoutLog = Join-Path $RunDir 'worker_stdout.log'
    $stderrLog = Join-Path $RunDir 'worker_stderr.log'
    $workerScript = Join-Path $PSScriptRoot 'ps_worker.ps1'
    if (-not (Test-Path -LiteralPath $workerScript)) { throw "ps_worker.ps1 not found: $workerScript" }
    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) { $psExe = (Get-Process -Id $PID).Path }
    $argList = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $workerScript, '-Mode', $ModeName, '-WrapperPath', $WrapperPath, '-WorkerFile', $workerFile)
    if ($NoQuit) { $argList += '-NoQuit' }
    $r = Invoke-CapturedProcess -FilePath $psExe -Arguments $argList -TimeoutMs ([Math]::Max(1000, $TimeoutSec * 1000))
    try { Write-Utf8NoBom -Path $stdoutLog -Text $r.stdout } catch {}
    try { Write-Utf8NoBom -Path $stderrLog -Text $r.stderr } catch {}

    $killedPsPids = @()
    if ($r.timedOut -and -not $NoQuit) {
        $now = @(Get-PhotoshopPids)
        foreach ($procId in $now) {
            if ($ExistingPids -notcontains $procId) {
                Stop-ProcessTree -ProcessId $procId
                $killedPsPids += $procId
            }
        }
    }
    if (-not $NoQuit) {
        # Wait for Photoshop (started by our worker) to exit, then clean up leftovers.
        $deadline = [DateTime]::UtcNow.AddSeconds(10)
        while ([DateTime]::UtcNow -lt $deadline) {
            $now = @(Get-PhotoshopPids)
            $newOnes = @($now | Where-Object { $ExistingPids -notcontains $_ })
            if ($newOnes.Count -eq 0) { break }
            Start-Sleep -Milliseconds 500
        }
        $now = @(Get-PhotoshopPids)
        $leftovers = @($now | Where-Object { $ExistingPids -notcontains $_ })
        foreach ($procId2 in $leftovers) {
            Stop-ProcessTree -ProcessId $procId2
            $killedPsPids += $procId2
        }
    }

    $worker = Read-JsonFileSafe -Path $workerFile
    return [pscustomobject]@{
        worker           = $worker
        workerFile       = $workerFile
        workerStdoutLog  = $stdoutLog
        workerStderrLog  = $stderrLog
        workerExitCode   = $r.exitCode
        timedOut         = [bool]$r.timedOut
        workerElapsedMs  = $r.elapsedMs
        killedPsPids     = @($killedPsPids)
        stdoutTail       = Get-TailText -Text $r.stdout -MaxChars 3000
        stderrTail       = Get-TailText -Text $r.stderr -MaxChars 3000
        psPidsAfter      = @(Get-PhotoshopPids)
    }
}

# ---------------------------------------------------------------------------
# Actions
# ---------------------------------------------------------------------------

function Invoke-Probe {
    $obj = [ordered]@{}
    $obj['ok'] = $true
    $obj['action'] = 'probe'
    $obj['app'] = 'photoshop'
    $obj['adapter'] = 'ps.ps1'
    $obj['adapterVersion'] = $script:AdapterVersion
    $obj['path'] = $script:PsExe
    $exists = Test-Path -LiteralPath $script:PsExe
    $obj['exists'] = $exists
    $obj['version'] = $null
    $obj['fileVersion'] = $null
    $obj['description'] = $null
    if ($exists) {
        try {
            $vi = (Get-Item -LiteralPath $script:PsExe).VersionInfo
            $obj['version'] = [string]$vi.ProductVersion
            $obj['fileVersion'] = [string]$vi.FileVersion
            $obj['description'] = [string]$vi.FileDescription
        } catch {}
    }
    $procs = @(Get-PhotoshopProcessInfo)
    $obj['running'] = ($procs.Count -gt 0)
    $obj['processes'] = $procs
    $obj['processIds'] = @($procs | ForEach-Object { [int]$_.id })
    $obj['comProgId'] = 'Photoshop.Application'
    $comRegistered = $false
    try { $comRegistered = Test-Path -LiteralPath 'Registry::HKEY_CLASSES_ROOT\Photoshop.Application' } catch {}
    $obj['comRegistered'] = $comRegistered
    $curVer = $null
    try {
        $k = Get-Item -LiteralPath 'Registry::HKEY_CLASSES_ROOT\Photoshop.Application\CurVer' -ErrorAction Stop
        $curVer = [string]$k.GetValue('')
    } catch {}
    $obj['comCurVer'] = $curVer
    $obj['gpuLock'] = Get-GpuLockInfo
    $obj['gpuLockStatus'] = Get-GpuLockStatusText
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
    $timeout = 600
    if ($TimeoutSec -gt 0) { $timeout = $TimeoutSec } else { $timeout = [int](Get-SettingValue -Hash $settings -Name 'timeoutSec' -Default 600) }
    if ($timeout -lt 5) { $timeout = 5 }
    $staleMin = [int][Math]::Ceiling($timeout / 60.0) + 30
    if ($staleMin -lt 120) { $staleMin = 120 }

    $existing = @(Get-PhotoshopProcessInfo)
    if ($existing.Count -gt 0 -and -not $Attach) {
        Fail-Cli -Message ('Photoshop is already running (pids: ' + (($existing | ForEach-Object { $_.id }) -join ', ') + '). ps.ps1 starts and quits its own Photoshop instance through COM, so it refuses to attach to a running session by default. Close Photoshop first, or pass -Attach to use the existing instance (it will then not be quit).') -Extra ([ordered]@{ processes = $existing })
    }
    $existingPids = @($existing | ForEach-Object { [int]$_.id })

    $lock = $null
    try {
        if ($GpuLock -and -not $NoGpuLock) { $lock = Enter-GpuLock -WaitSec $LockWaitSec -StaleMin $staleMin }
        $runDir = New-RunDirectory -App 'ps'
        $w = New-PsWrapper -RunDir $runDir -ScriptPath $scriptFull -ArgsRaw $argsRaw
        $session = Invoke-PsWorkerSession -RunDir $runDir -WrapperPath $w.wrapper -TimeoutSec $timeout -NoQuit ([bool]$Attach) -ModeName 'run_script' -ExistingPids $existingPids
        $wr = $session.worker
        $rr = Read-JsonFileSafe -Path $w.resultFile

        $obj = [ordered]@{}
        $obj['action'] = 'run_script'
        $obj['app'] = 'photoshop'
        $obj['adapter'] = 'ps.ps1'
        $obj['script'] = $scriptFull
        $obj['ok'] = $false
        $obj['error'] = ''
        $obj['result'] = $null
        $obj['attached'] = [bool]$Attach
        $obj['gpuLockUsed'] = ($null -ne $lock)
        $obj['timedOut'] = $session.timedOut
        $obj['timeoutSec'] = $timeout
        $obj['elapsedMs'] = $session.workerElapsedMs
        $obj['scriptElapsedMs'] = $null
        $obj['psVersion'] = $null
        $obj['comActivated'] = $false
        $obj['resultFile'] = $w.resultFile
        $obj['logFile'] = $w.logFile
        $obj['argsFile'] = $w.argsFile
        $obj['workerFile'] = $session.workerFile
        $obj['workerStdoutLog'] = $session.workerStdoutLog
        $obj['workerStderrLog'] = $session.workerStderrLog
        $obj['runDir'] = $runDir
        $obj['workerElapsedMs'] = $session.workerElapsedMs
        $obj['workerExitCode'] = $session.workerExitCode
        $obj['killedPsPids'] = @($session.killedPsPids)
        $obj['psPidsBefore'] = @($existingPids)
        $obj['psPidsAfter'] = @($session.psPidsAfter)
        $obj['worker'] = $wr
        $obj['stdoutTail'] = $session.stdoutTail
        $obj['stderrTail'] = $session.stderrTail
        $runnerLogTail = ''
        if (Test-Path -LiteralPath $w.logFile) { try { $runnerLogTail = Get-TailText -Text (Read-Utf8Text -Path $w.logFile) -MaxChars 3000 } catch {} }
        $obj['runnerLog'] = $runnerLogTail

        $warnings = @()
        if ($null -ne $wr) {
            $obj['comActivated'] = [bool]$wr.comActivated
            $obj['psVersion'] = $wr.psVersion
        }
        if ($null -ne $rr) {
            $obj['result'] = $rr.result
            $obj['scriptElapsedMs'] = $rr.elapsedMs
            $obj['psVersion'] = $rr.appVersion
        }
        if ($session.timedOut) {
            if ($null -ne $rr -and [bool]$rr.ok) {
                $obj['ok'] = $true
                $warnings += "Script finished and wrote its result, but Photoshop did not exit within $timeout s; the worker and any Photoshop processes started by this run were terminated."
            } else {
                $extra = ''
                if ($Attach) { $extra = ' The existing Photoshop instance was left running.' }
                elseif (@($session.killedPsPids).Count -gt 0) { $extra = ' Terminated Photoshop pids: ' + (@($session.killedPsPids) -join ', ') + '.' }
                $obj['error'] = "Photoshop did not complete within $timeout s and the worker was terminated.$extra If Photoshop is blocked by a license / sign-in / update dialog, resolve it manually (the adapter does not bypass licensing)."
            }
        } elseif ($null -eq $wr) {
            $obj['error'] = 'Photoshop COM worker did not write its status file. See workerStdoutLog / stderrTail (PowerShell or COM startup failure).'
        } elseif (-not [bool]$wr.ok) {
            $obj['error'] = 'Photoshop COM worker failed: ' + [string]$wr.error
            if ($null -ne $rr -and -not [bool]$rr.ok) { $obj['error'] += ' | JSX error: ' + [string]$rr.error }
        } elseif ($null -eq $rr) {
            $obj['error'] = 'JSX wrapper did not write a result file. See runnerLog / stdoutTail.'
        } elseif (-not [bool]$rr.ok) {
            $obj['error'] = [string]$rr.error
            $obj['errorLine'] = [string]$rr.errorLine
            $obj['errorFile'] = [string]$rr.errorFile
        } else {
            $obj['ok'] = $true
        }
        if (@($session.killedPsPids).Count -gt 0 -and $obj['ok']) {
            $warnings += ('Photoshop processes started by this run were still alive afterwards and were terminated: ' + (@($session.killedPsPids) -join ', '))
        }
        if ($warnings.Count -gt 0) { $obj['warnings'] = @($warnings) }
        $code = 0
        if (-not $obj['ok']) { $code = 1 }
        $obj['timestamp'] = (Get-Date).ToString('o')
        Write-CliResult -Object $obj -ExitCode $code
    } finally {
        Exit-GpuLock -Token $lock
    }
}

$script:RenderPsdScript = @'
(function () {
    var args = $.global.PS_GEN_ARGS || {};
    var src = new File(args.psd);
    if (!src.exists) { throw new Error("PSD not found: " + args.psd); }
    var out = new File(args.output);
    var lower = String(args.output).toLowerCase();
    var isJpg = /\.(jpe?g)$/.test(lower);
    var isPng = /\.png$/.test(lower);
    if (!isJpg && !isPng) { throw new Error("Output must end with .png, .jpg or .jpeg: " + args.output); }
    var sourceExistedBefore = out.exists;
    app.displayDialogs = DialogModes.NO;
    var doc = app.open(src);
    var info = {
        source: args.psd,
        output: args.output,
        sourceWidth: doc.width.as("px"),
        sourceHeight: doc.height.as("px"),
        sourceMode: String(doc.mode),
        sourceBits: String(doc.bitsPerChannel),
        format: isPng ? "png" : "jpeg",
        sourceExistedBefore: sourceExistedBefore
    };
    var dup = doc.duplicate("dsh_export_tmp", true);
    try {
        try { if (dup.mode != DocumentMode.RGB) { dup.changeMode(ChangeMode.RGB); } } catch (me) { info.modeWarning = me.toString(); }
        try { if (dup.bitsPerChannel != BitsPerChannelType.EIGHT) { dup.bitsPerChannel = BitsPerChannelType.EIGHT; } } catch (be) { info.bitsWarning = be.toString(); }
        try { dup.flatten(); } catch (fe) { info.flattenWarning = fe.toString(); }
        if (isPng) {
            var po = new PNGSaveOptions();
            po.compression = (typeof args.pngCompression === "number") ? args.pngCompression : 6;
            po.interlaced = false;
            dup.saveAs(out, po, true, Extension.LOWERCASE);
        } else {
            var jo = new JPEGSaveOptions();
            jo.quality = (typeof args.quality === "number") ? args.quality : 10;
            jo.embedColorProfile = true;
            jo.formatOptions = FormatOptions.STANDARDBASELINE;
            try { jo.matte = MatteType.NONE; } catch (me2) {}
            dup.saveAs(out, jo, true, Extension.LOWERCASE);
        }
        info.width = dup.width.as("px");
        info.height = dup.height.as("px");
    } finally {
        try { dup.close(SaveOptions.DONOTSAVECHANGES); } catch (ce) {}
        try { doc.close(SaveOptions.DONOTSAVECHANGES); } catch (ce2) {}
    }
    info.exists = out.exists;
    info.bytes = out.exists ? out.length : -1;
    return info;
})();
'@

function Invoke-RenderPsdAction {
    if ([string]::IsNullOrWhiteSpace($Psd)) { Fail-Cli -Message 'render_psd requires -Psd <path-to-psd>' }
    if ([string]::IsNullOrWhiteSpace($Output)) { Fail-Cli -Message 'render_psd requires -Output <path-to-png-or-jpg>' }
    $psdFull = Resolve-FullPath -Path $Psd
    if (-not (Test-Path -LiteralPath $psdFull -PathType Leaf)) { Fail-Cli -Message "PSD not found: $psdFull" -Extra ([ordered]@{ psd = $psdFull }) }
    $outputFull = Resolve-FullPath -Path $Output
    $ext = [System.IO.Path]::GetExtension($outputFull).ToLowerInvariant()
    if (@('.png', '.jpg', '.jpeg') -notcontains $ext) { Fail-Cli -Message "Output must be .png, .jpg or .jpeg (got '$ext'): $outputFull" }
    $settings = @{}
    try { $settings = ConvertFrom-JsonObjectText -Text (Get-SettingsText) -What 'Settings' } catch { Fail-Cli -Message $_.Exception.Message }
    $knownKeys = @('timeoutSec', 'quality', 'pngCompression')
    $warnings = @()
    foreach ($k in @($settings.Keys)) { if ($knownKeys -notcontains $k) { $warnings += "Unknown Settings key ignored: $k" } }
    $timeout = 600
    if ($TimeoutSec -gt 0) { $timeout = $TimeoutSec } else { $timeout = [int](Get-SettingValue -Hash $settings -Name 'timeoutSec' -Default 600) }
    if ($timeout -lt 5) { $timeout = 5 }
    $quality = [int](Get-SettingValue -Hash $settings -Name 'quality' -Default 10)
    if ($quality -lt 0) { $quality = 0 }
    if ($quality -gt 12) { $quality = 12 }
    $pngCompression = [int](Get-SettingValue -Hash $settings -Name 'pngCompression' -Default 6)
    if ($pngCompression -lt 0) { $pngCompression = 0 }
    if ($pngCompression -gt 9) { $pngCompression = 9 }
    $staleMin = [int][Math]::Ceiling($timeout / 60.0) + 30
    if ($staleMin -lt 120) { $staleMin = 120 }

    $existing = @(Get-PhotoshopProcessInfo)
    if ($existing.Count -gt 0 -and -not $Attach) {
        Fail-Cli -Message ('Photoshop is already running (pids: ' + (($existing | ForEach-Object { $_.id }) -join ', ') + '). ps.ps1 starts and quits its own Photoshop instance through COM, so it refuses to attach to a running session by default. Close Photoshop first, or pass -Attach to use the existing instance (it will then not be quit).') -Extra ([ordered]@{ processes = $existing })
    }
    $existingPids = @($existing | ForEach-Object { [int]$_.id })

    $parentDir = [System.IO.Path]::GetDirectoryName($outputFull)
    if ($parentDir -and -not (Test-Path -LiteralPath $parentDir)) { [void][System.IO.Directory]::CreateDirectory($parentDir) }
    $existedBefore = $false
    $beforeLen = [int64]0
    $beforeMtime = [datetime]::MinValue
    if (Test-Path -LiteralPath $outputFull) {
        $fi = Get-Item -LiteralPath $outputFull
        $existedBefore = $true
        $beforeLen = [int64]$fi.Length
        $beforeMtime = $fi.LastWriteTimeUtc
    }

    $lock = $null
    try {
        $lock = Enter-GpuLock -WaitSec $LockWaitSec -StaleMin $staleMin
        $runDir = New-RunDirectory -App 'ps'
        $genScript = Join-Path $runDir 'render_psd.jsx'
        Write-Utf8NoBom -Path $genScript -Text $script:RenderPsdScript
        $argsRaw = ConvertTo-AsciiJson ([ordered]@{
            psd            = $psdFull
            output         = $outputFull
            quality        = $quality
            pngCompression = $pngCompression
        })
        $w = New-PsWrapper -RunDir $runDir -ScriptPath $genScript -ArgsRaw $argsRaw
        $session = Invoke-PsWorkerSession -RunDir $runDir -WrapperPath $w.wrapper -TimeoutSec $timeout -NoQuit ([bool]$Attach) -ModeName 'render_psd' -ExistingPids $existingPids
        $wr = $session.worker
        $rr = Read-JsonFileSafe -Path $w.resultFile

        $afterExists = Test-Path -LiteralPath $outputFull
        $afterLen = [int64]0
        $afterMtime = [datetime]::MinValue
        $updated = $false
        if ($afterExists) {
            $fi2 = Get-Item -LiteralPath $outputFull
            $afterLen = [int64]$fi2.Length
            $afterMtime = $fi2.LastWriteTimeUtc
            if ($existedBefore) { $updated = (($afterLen -ne $beforeLen) -or ($afterMtime -ne $beforeMtime)) } else { $updated = $true }
        }

        $obj = [ordered]@{}
        $obj['action'] = 'render_psd'
        $obj['app'] = 'photoshop'
        $obj['adapter'] = 'ps.ps1'
        $obj['psd'] = $psdFull
        $obj['output'] = $outputFull
        $obj['format'] = $ext.TrimStart('.')
        $obj['ok'] = $false
        $obj['error'] = ''
        $obj['result'] = $null
        $obj['attached'] = [bool]$Attach
        $obj['timedOut'] = $session.timedOut
        $obj['timeoutSec'] = $timeout
        $obj['elapsedMs'] = $session.workerElapsedMs
        $obj['outputExists'] = $afterExists
        $obj['outputSizeBytes'] = $(if ($afterExists) { $afterLen } else { $null })
        $obj['outputUpdated'] = $updated
        $obj['width'] = $null
        $obj['height'] = $null
        $obj['resultFile'] = $w.resultFile
        $obj['logFile'] = $w.logFile
        $obj['argsFile'] = $w.argsFile
        $obj['workerFile'] = $session.workerFile
        $obj['workerStdoutLog'] = $session.workerStdoutLog
        $obj['workerStderrLog'] = $session.workerStderrLog
        $obj['runDir'] = $runDir
        $obj['workerExitCode'] = $session.workerExitCode
        $obj['killedPsPids'] = @($session.killedPsPids)
        $obj['worker'] = $wr
        $obj['stdoutTail'] = $session.stdoutTail
        $obj['stderrTail'] = $session.stderrTail
        $runnerLogTail = ''
        if (Test-Path -LiteralPath $w.logFile) { try { $runnerLogTail = Get-TailText -Text (Read-Utf8Text -Path $w.logFile) -MaxChars 3000 } catch {} }
        $obj['runnerLog'] = $runnerLogTail
        if ($null -ne $rr) {
            $obj['result'] = $rr.result
            if ($rr.result) {
                $obj['width'] = $rr.result.width
                $obj['height'] = $rr.result.height
            }
        }
        if ($session.timedOut) {
            if ($null -ne $rr -and [bool]$rr.ok) {
                $warnings += "Export script finished, but Photoshop did not exit within $timeout s; the worker and Photoshop processes started by this run were terminated."
            } else {
                $obj['error'] = "Photoshop render_psd did not complete within $timeout s and the worker was terminated. If Photoshop is blocked by a license / sign-in / update dialog, resolve it manually."
            }
        } elseif ($null -eq $wr) {
            $obj['error'] = 'Photoshop COM worker did not write its status file. See workerStdoutLog / stderrTail.'
        } elseif (-not [bool]$wr.ok) {
            $obj['error'] = 'Photoshop COM worker failed: ' + [string]$wr.error
            if ($null -ne $rr -and -not [bool]$rr.ok) { $obj['error'] += ' | JSX error: ' + [string]$rr.error }
        } elseif ($null -eq $rr) {
            $obj['error'] = 'Export JSX did not write a result file. See runnerLog / stdoutTail.'
        } elseif (-not [bool]$rr.ok) {
            $obj['error'] = [string]$rr.error
            $obj['errorLine'] = [string]$rr.errorLine
            $obj['errorFile'] = [string]$rr.errorFile
        } elseif (-not $afterExists) {
            $obj['error'] = 'Export script reported success but the output image does not exist.'
        } elseif ($afterLen -le 0) {
            $obj['error'] = 'Export script reported success but the output image is empty.'
        } elseif ($existedBefore -and -not $updated) {
            $obj['error'] = 'Export script reported success but the pre-existing output file was not updated.'
        } else {
            $obj['ok'] = $true
        }
        if (@($session.killedPsPids).Count -gt 0 -and $obj['ok']) {
            $warnings += ('Photoshop processes started by this run were still alive afterwards and were terminated: ' + (@($session.killedPsPids) -join ', '))
        }
        if ($warnings.Count -gt 0) { $obj['warnings'] = @($warnings) }
        $code = 0
        if (-not $obj['ok']) { $code = 1 }
        $obj['timestamp'] = (Get-Date).ToString('o')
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
        'render_psd' { Invoke-RenderPsdAction }
        default { Fail-Cli -Message "Unknown action: $Action" }
    }
} catch {
    $msg = $_.Exception.Message
    $obj = [ordered]@{
        ok        = $false
        action    = $Action
        app       = 'photoshop'
        adapter   = 'ps.ps1'
        error     = $msg
        errorType = $_.Exception.GetType().FullName
        timestamp = (Get-Date).ToString('o')
    }
    Write-CliResult -Object $obj -ExitCode 1
}
