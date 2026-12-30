<#
.SYNOPSIS
  Cinema 4D 2025 adapter for the local DSH video production line (c4dpy based).

.DESCRIPTION
  Actions:
    probe         Run c4d_probe.py inside c4dpy (reports version, API,
                  licensing prompt state, both installed Cinema 4D copies).
    run_script    Run a user Python script inside c4dpy through c4d_runner.py
                  with JSON args (DSH_APP_ARGS_JSON / DSH_APP_ARGS_FILE).
    render_scene  Render an existing .c4d read-only to PNG still / PNG frames /
                  mp4 (c4dpy renders frames, ffmpeg encodes, ffprobe verifies).
    help          Machine-readable usage.

  Contract: the LAST line of stdout is exactly one JSON object. Non-zero exit
  code means failure. Every call writes a log file; its path is in "log".

  Install selection: -C4DHome / -C4DpyExe, or environment DSH_C4D_HOME
  (default search: C:\Program Files\Maxon Cinema 4D 2026 / 2025 / 2024).
  c4dpy's process exit code is not reliable, so success comes from JSON result
  files written by the adapter scripts.

  GPU lock: render_scene acquires the shared "apps-3d" lock around the c4dpy
  render (unless -NoLock / DSH_GPU_LOCK_HELD=1). run_script only takes the
  lock when -GpuLock is passed. probe never takes it.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action = '',
    [string]$Script,
    [string]$ArgsJson,
    [string]$ArgsFile,
    [string]$Scene,
    [string]$Output,
    [int]$Frame = -1,
    [int]$StartFrame = -1,
    [int]$EndFrame = -1,
    [int]$Fps = 0,
    [string]$Resolution = '',
    [switch]$KeepFrames,
    [switch]$NoLock,
    [switch]$GpuLock,
    [switch]$NoConsoleWorkaround,
    [string]$LicenseModel,
    [string]$LogDir,
    [string]$LogPath,
    [int]$TimeoutSec = 0,
    [string]$C4DHome,
    [string]$C4DpyExe,
    [string]$GpuLockScript,
    [int]$LockWaitSec = 3600
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }
$script:App = 'c4d'
$script:Action = if ($Action) { $Action.Trim().ToLowerInvariant() } else { '' }
$script:LogFile = $null
$script:StartedAt = Get-Date
$script:Utf8 = New-Object System.Text.UTF8Encoding($false)

function Write-Log {
    param([string]$Message)
    if (-not $script:LogFile) { return }
    try {
        $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss.fff'), $Message
        [System.IO.File]::AppendAllText($script:LogFile, $line + "`r`n", $script:Utf8)
    } catch { }
}

function Write-LogBlock {
    param([string]$Title, [string]$Text)
    if (-not $script:LogFile) { return }
    try {
        [System.IO.File]::AppendAllText($script:LogFile, "`r`n===== $Title =====`r`n" + $Text + "`r`n", $script:Utf8)
    } catch { }
}

function Initialize-Log {
    param([string]$Dir, [string]$File)
    if ($File) {
        $full = [System.IO.Path]::GetFullPath($File)
        $parent = [System.IO.Path]::GetDirectoryName($full)
        if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
        $script:LogFile = $full
    } else {
        if (-not $Dir) { $Dir = Join-Path $PSScriptRoot 'logs' }
        $Dir = [System.IO.Path]::GetFullPath($Dir)
        if (-not (Test-Path -LiteralPath $Dir)) { New-Item -ItemType Directory -Force -Path $Dir | Out-Null }
        $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
        $suffix = [Guid]::NewGuid().ToString('N').Substring(0, 6)
        $name = '{0}_{1}_{2}_{3}_{4}.log' -f $script:App, ($(if ($script:Action) { $script:Action } else { 'cli' })), $stamp, $PID, $suffix
        $script:LogFile = Join-Path $Dir $name
    }
    try { [System.IO.File]::AppendAllText($script:LogFile, '', $script:Utf8) } catch { }
}

function ConvertTo-QuotedArg {
    param([string]$Value)
    if ($null -eq $Value) { $Value = '' }
    if ($Value.Length -eq 0) { return '""' }
    if ($Value -notmatch '[\s"]') { return $Value }
    $escaped = [Regex]::Replace($Value, '(\\*)"', '$1$1\"')
    $escaped = [Regex]::Replace($escaped, '(\\+)$', '$1$1')
    return '"' + $escaped + '"'
}

function Format-CommandLine {
    param([string]$Exe, [string[]]$ArgList)
    $parts = @((ConvertTo-QuotedArg $Exe))
    foreach ($a in $ArgList) { $parts += (ConvertTo-QuotedArg ([string]$a)) }
    return ($parts -join ' ')
}

function Invoke-NativeProcess {
    param(
        [string]$Exe,
        [string[]]$ArgList,
        [hashtable]$EnvVars,
        [int]$TimeoutSec
    )
    $result = [ordered]@{
        exit_code    = $null
        timed_out    = $false
        start_error  = $null
        stdout       = ''
        stderr       = ''
        duration_ms  = 0
        command_line = ''
    }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $Exe
    $psi.Arguments = (@($ArgList) | ForEach-Object { ConvertTo-QuotedArg ([string]$_) }) -join ' '
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    try {
        $psi.StandardOutputEncoding = $script:Utf8
        $psi.StandardErrorEncoding = $script:Utf8
    } catch { }
    if ($EnvVars) {
        foreach ($key in $EnvVars.Keys) {
            $psi.EnvironmentVariables[[string]$key] = [string]$EnvVars[$key]
        }
    }
    $result.command_line = Format-CommandLine $Exe (@($ArgList) + @())
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        [void]$proc.Start()
    } catch {
        $sw.Stop()
        $result.start_error = $_.Exception.Message
        $result.duration_ms = [int]$sw.ElapsedMilliseconds
        return $result
    }
    try { $proc.StandardInput.Close() } catch { }
    $outTask = $proc.StandardOutput.ReadToEndAsync()
    $errTask = $proc.StandardError.ReadToEndAsync()
    try {
        if ($TimeoutSec -le 0) { $exited = $proc.WaitForExit() } else { $exited = $proc.WaitForExit($TimeoutSec * 1000) }
    } catch { $exited = $false }
    if (-not $exited) {
        $result.timed_out = $true
        try { & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null } catch { }
        try { [void]$proc.WaitForExit(20000) } catch { }
    }
    try { if ($outTask.Wait(30000)) { $result.stdout = [string]$outTask.Result } } catch { }
    try { if ($errTask.Wait(30000)) { $result.stderr = [string]$errTask.Result } } catch { }
    try { $result.exit_code = $proc.ExitCode } catch { $result.exit_code = $null }
    try { $proc.Dispose() } catch { }
    $sw.Stop()
    $result.duration_ms = [int]$sw.ElapsedMilliseconds
    return $result
}

function Read-JsonFile {
    param([string]$Path)
    if (-not $Path) { return $null }
    if (-not (Test-Path -LiteralPath $Path)) { return $null }
    try {
        $text = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if (-not $text -or -not $text.Trim()) { return $null }
        return ($text | ConvertFrom-Json)
    } catch { return $null }
}

function Get-Prop {
    param($Object, [string]$Name, $Default = $null)
    if ($null -eq $Object) { return $Default }
    $p = $Object.PSObject.Properties[$Name]
    if ($null -eq $p) { return $Default }
    return $p.Value
}

function Get-TailText {
    param([string]$Text, [int]$Max = 1800)
    if (-not $Text) { return '' }
    $t = $Text.Trim()
    if ($t.Length -le $Max) { return $t }
    return $t.Substring($t.Length - $Max)
}

function Resolve-FullPath {
    param([string]$Path)
    if (-not $Path) { return $null }
    if ([System.IO.Path]::IsPathRooted($Path)) { return [System.IO.Path]::GetFullPath($Path) }
    return [System.IO.Path]::GetFullPath((Join-Path (Get-Location).ProviderPath $Path))
}

function Get-PythonForLock {
    foreach ($cand in @($env:DSH_PYTHON, $env:DSH_GPU_LOCK_PYTHON)) {
        if (-not $cand) { continue }
        if (Test-Path -LiteralPath $cand) { return $cand }
        $cmd = Get-Command $cand -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
    }
    return 'python'
}

function Get-GpuLockScriptPath {
    if ($GpuLockScript) { return (Resolve-FullPath $GpuLockScript) }
    if ($env:DSH_GPU_LOCK_SCRIPT) { return (Resolve-FullPath $env:DSH_GPU_LOCK_SCRIPT) }
    return [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..\..\gpu_lock.py'))
}

function Invoke-GpuLock {
    param([string]$Mode)
    $py = Get-PythonForLock
    $lock = Get-GpuLockScriptPath
    if (-not (Test-Path -LiteralPath $lock)) {
        return [ordered]@{ ok = $false; error = "gpu_lock.py not found: $lock"; output = '' }
    }
    $lockArgs = @($lock, $Mode)
    if ($Mode -eq 'acquire') { $lockArgs += @('apps-3d', '--wait', [string]$LockWaitSec) }
    $waitTimeout = if ($Mode -eq 'acquire') { [Math]::Max(60, $LockWaitSec + 120) } else { 60 }
    $r = Invoke-NativeProcess -Exe $py -ArgList $lockArgs -EnvVars $null -TimeoutSec $waitTimeout
    $text = (($r.stdout) + "`n" + ($r.stderr)).Trim()
    Write-Log ("gpu_lock {0}: exit={1} {2}" -f $Mode, $r.exit_code, $text)
    return [ordered]@{ ok = ($r.exit_code -eq 0); error = $null; output = $text; exit_code = $r.exit_code }
}

function New-TempDir {
    param([string]$Name)
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('dsh_apps\' + $script:App + '\' + $Name + '_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
}

function Copy-StagedScript {
    param([string]$Source, [string]$TempDir)
    # c4dpy 2025.3.x mangles non-ASCII characters in its <script> argv
    # (e.g. non-ASCII folder names become "??" and the script cannot
    # be opened). Launch only ASCII-only copies of the adapter scripts.
    $name = [System.IO.Path]::GetFileName($Source)
    $dir = $TempDir
    if ([System.IO.Path]::GetFullPath($dir) -notmatch '^[\x20-\x7E]+$') {
        $dir = 'C:\Users\Public\dsh_c4d_stage\' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
        New-Item -ItemType Directory -Force -Path $dir | Out-Null
    }
    $target = Join-Path $dir $name
    Copy-Item -LiteralPath $Source -Destination $target -Force
    return $target
}

function Write-Result {
    param($Result, [int]$Code)
    $now = Get-Date
    $Result['action'] = $(if ($script:Action) { $script:Action } else { $null })
    $Result['app'] = $script:App
    $Result['log'] = $script:LogFile
    $Result['duration_ms'] = [int]($now - $script:StartedAt).TotalMilliseconds
    $Result['finished_at'] = $now.ToString('yyyy-MM-dd HH:mm:ss')
    if (-not $Result.Contains('ok')) { $Result['ok'] = ($Code -eq 0) }
    try { Write-Log ("RESULT: " + ($Result | ConvertTo-Json -Depth 20 -Compress)) } catch { }
    $json = $Result | ConvertTo-Json -Depth 20 -Compress
    Write-Output $json
    exit $Code
}

function New-Failure {
    param([string]$CodeName, [string]$Message, $Extra = $null)
    $r = [ordered]@{ ok = $false; error = [ordered]@{ code = $CodeName; message = $Message } }
    if ($Extra) { foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] } }
    return $r
}

function Get-C4DInstall {
    $homeDir = $C4DHome
    if (-not $homeDir) { $homeDir = $env:DSH_C4D_HOME }
    if (-not $homeDir) {
        foreach ($cand in @(
            'C:\Program Files\Maxon Cinema 4D 2026',
            'C:\Program Files\Maxon Cinema 4D 2025',
            'C:\Program Files\Maxon Cinema 4D 2024'
        )) {
            if (Test-Path -LiteralPath (Join-Path $cand 'c4dpy.exe')) { $homeDir = $cand; break }
        }
        if (-not $homeDir) { $homeDir = 'C:\Program Files\Maxon Cinema 4D 2025' }
    }
    $homeFull = Resolve-FullPath $homeDir
    $c4dpy = $C4DpyExe
    if (-not $c4dpy) { $c4dpy = $env:DSH_C4DPY_EXE }
    if (-not $c4dpy) { $c4dpy = Join-Path $homeFull 'c4dpy.exe' } else { $c4dpy = Resolve-FullPath $c4dpy }
    $version = $null
    if (Test-Path -LiteralPath $c4dpy) {
        try { $version = (Get-Item -LiteralPath $c4dpy).VersionInfo.ProductVersion } catch { }
    }
    $gui = Join-Path $homeFull 'Cinema 4D.exe'
    $cmd = Join-Path $homeFull 'Commandline.exe'
    return [ordered]@{
        home             = $homeFull
        c4dpy            = $c4dpy
        c4dpy_exists     = (Test-Path -LiteralPath $c4dpy)
        version          = $version
        gui_exe          = $gui
        gui_exists       = (Test-Path -LiteralPath $gui)
        commandline_exe  = $cmd
        commandline_exists = (Test-Path -LiteralPath $cmd)
    }
}

function Get-C4DInstalls {
    $list = @()
    foreach ($homeDir in @(
        'C:\Program Files\Maxon Cinema 4D 2026',
        'C:\Program Files\Maxon Cinema 4D 2025',
        'C:\Program Files\Maxon Cinema 4D 2024'
    )) {
        $c4dpy = Join-Path $homeDir 'c4dpy.exe'
        $ver = $null
        if (Test-Path -LiteralPath $c4dpy) { try { $ver = (Get-Item -LiteralPath $c4dpy).VersionInfo.ProductVersion } catch { } }
        $list += [ordered]@{
            home            = $homeDir
            exists          = (Test-Path -LiteralPath $homeDir)
            version         = $ver
            c4dpy           = $c4dpy
            c4dpy_exists    = (Test-Path -LiteralPath $c4dpy)
            gui_exists      = (Test-Path -LiteralPath (Join-Path $homeDir 'Cinema 4D.exe'))
            commandline_exists = (Test-Path -LiteralPath (Join-Path $homeDir 'Commandline.exe'))
        }
    }
    return $list
}

function Get-C4DArgPrefix {
    param($Install)
    $prefix = @()
    # Maxon docs: c4dpy 2025.3.0 halts indefinitely on its first run unless
    # g_disableConsoleOutput=false is passed. Later hotfix builds do not need it.
    if (-not $NoConsoleWorkaround -and $Install.version -and ([string]$Install.version).StartsWith('2025.3.0')) {
        $prefix += 'g_disableConsoleOutput=false'
    }
    # Documented Maxon CLI switch: g_licenseModel=LICENSEMODEL::<METHOD>.
    # Local learning setup (2026-12-29): default to MAXONAPP on the F: 2025.3.0
    # install (verified probe/run_script/render). Pass NONE or PROMPT to skip it
    # and fall back to c4dpy's saved license preference / interactive prompt.
    $model = $LicenseModel
    if (-not $model) { $model = $env:DSH_C4D_LICENSE_MODEL }
    if (-not $model) { $model = 'MAXONAPP' }
    if ($model) {
        $model = ([string]$model).Trim().ToUpperInvariant()
        if ($model.StartsWith('LICENSEMODEL::')) { $model = $model.Substring('LICENSEMODEL::'.Length) }
        if (@('NONE', 'PROMPT') -contains $model) {
            return $prefix
        }
        if (@('MAXONAPP', 'MAXONACCOUNT', 'LICENSESERVER', 'RLM') -notcontains $model) {
            throw "Invalid -LicenseModel '$LicenseModel' (use MAXONAPP, MAXONACCOUNT, LICENSESERVER, RLM or NONE)"
        }
        $prefix += ('g_licenseModel=LICENSEMODEL::' + $model)
    }
    return $prefix
}

function Get-HelpResult {
    return [ordered]@{
        ok        = $true
        usage     = @(
            '.\c4d.ps1 probe [-C4DHome <dir> | -C4DpyExe <exe>] [-TimeoutSec 300]',
            '.\c4d.ps1 run_script -Script <path> [-ArgsJson ''{"key":"value"}'' | -ArgsFile args.json] [-GpuLock] [-TimeoutSec 1800]',
            '.\c4d.ps1 render_scene -Scene <file.c4d> -Output <file.mp4|file.png|frames_dir> [-Frame 0] [-StartFrame 0 -EndFrame 23] [-Fps 24] [-Resolution 1280x720] [-KeepFrames] [-TimeoutSec 3600] [-NoLock]',
            '.\c4d.ps1 help'
        )
        contracts = [ordered]@{
            stdout_last_line = 'single JSON object'
            args_env = 'DSH_APP_ARGS_JSON (raw JSON), DSH_APP_ARGS_FILE (path), DSH_APP_RESULT_FILE (write JSON here to return data), DSH_APP_NAME=c4d'
            runner_env = 'DSH_C4D_USER_SCRIPT (script to run), DSH_C4D_WRAPPER_RESULT_FILE (wrapper ok/error JSON)'
            c4dpy_call = 'c4dpy.exe [g_disableConsoleOutput=false] [g_licenseModel=LICENSEMODEL::<METHOD>] <ASCII-staged adapter script>'
            output_modes = [ordered]@{
                '*.mp4|*.mov|*.mkv|*.webm|*.avi' = 'c4dpy renders PNG frames (scene loop range, -StartFrame/-EndFrame, or -Frame for one frame), then ffmpeg encodes H.264/yuv420p and ffprobe verifies'
                '*.png|*.jpg|*.jpeg|*.bmp|*.tif|*.tiff' = 'render one still frame (-Frame, default 0)'
                'other / directory' = 'render PNG frames into that directory'
            }
            gpu_lock = 'render_scene acquires apps-3d unless -NoLock or DSH_GPU_LOCK_HELD=1; run_script only with -GpuLock'
    baseline_install = 'C:\Program Files\Maxon Cinema 4D 2025. Override with -C4DHome, -C4DpyExe, or DSH_C4D_HOME.'
            status_note = '2026-12-29: adapter bugs fixed (ASCII script staging + IMAGERESULT_OK check). A license method is still required; pass -LicenseModel MAXONAPP|MAXONACCOUNT|LICENSESERVER|RLM to feed the documented g_licenseModel switch. See README.'
        }
    }
}

function Invoke-Probe {
    $install = Get-C4DInstall
    $out = [ordered]@{
        ok          = $false
        executable  = $install.c4dpy
        install     = $install
        installs    = Get-C4DInstalls
        native_ms   = 0
        timed_out   = $false
        command_line = ''
    }
    if (-not $install.c4dpy_exists) {
        $out['error'] = [ordered]@{ code = 'executable_not_found'; message = "c4dpy.exe not found: $($install.c4dpy)" }
        Write-Result $out 1
    }
    $temp = New-TempDir 'probe'
    $resultFile = Join-Path $temp 'result.json'
    $envVars = @{ DSH_APP_RESULT_FILE = $resultFile; DSH_APP_NAME = 'c4d' }
    $probeScript = Copy-StagedScript (Join-Path $PSScriptRoot 'c4d_probe.py') $temp
    $argList = @((Get-C4DArgPrefix $install)) + @($probeScript)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 300 }
    Write-Log ("probe: exe=$($install.c4dpy) version=$($install.version) timeout=$timeout")
    Write-Log ("probe: " + (Format-CommandLine $install.c4dpy $argList))
    $r = Invoke-NativeProcess -Exe $install.c4dpy -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
    Write-LogBlock 'stdout' $r.stdout
    Write-LogBlock 'stderr' $r.stderr
    Write-Log ("probe: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
    $probe = Read-JsonFile $resultFile
    try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    $combined = ($r.stdout + "`n" + $r.stderr)
    $licensePrompt = ($combined -match 'Enter the license method')
    $out['native_ms'] = $r.duration_ms
    $out['exit_code'] = $r.exit_code
    $out['timed_out'] = $r.timed_out
    $out['command_line'] = $r.command_line
    $out['license_prompt_detected'] = $licensePrompt
    if ($probe) {
        $out['probe'] = $probe
        $out['version'] = $(if (Get-Prop $probe 'c4d_version_string') { Get-Prop $probe 'c4d_version_string' } else { $install.version })
        $ok = ((Get-Prop $probe 'ok' $false) -eq $true) -and (-not $r.timed_out)
        $out['ok'] = $ok
        if (-not $ok) {
            $out['error'] = [ordered]@{ code = 'probe_failed'; message = [string](Get-Prop $probe 'error' 'probe did not report ok'); tail = Get-TailText $combined }
        }
    } else {
        $codeName = if ($licensePrompt) { 'c4dpy_not_ready' } elseif ($r.timed_out) { 'timeout' } else { 'probe_failed' }
        $msg = if ($licensePrompt) { 'c4dpy is waiting at its one-time license method prompt ("Enter the license method"); it must be licensed interactively once (Maxon App / Maxon Account / license server). See README.' } elseif ($r.timed_out) { "c4dpy probe timed out after $timeout s without producing a result (likely the license prompt or first-run initialization)" } else { [string]$r.start_error }
        if (-not $msg) { $msg = 'c4dpy produced no result JSON' }
        $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText $combined }
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

function Invoke-RunScript {
    if (-not $Script) { Write-Result (New-Failure 'invalid_args' '-Script <path> is required') 2 }
    $scriptPath = Resolve-FullPath $Script
    if (-not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {
        Write-Result (New-Failure 'script_not_found' "Script not found: $scriptPath") 2
    }
    $rawArgs = '{}'
    if ($ArgsFile) {
        $argsFilePath = Resolve-FullPath $ArgsFile
        if (-not (Test-Path -LiteralPath $argsFilePath -PathType Leaf)) {
            Write-Result (New-Failure 'args_file_not_found' "-ArgsFile not found: $argsFilePath") 2
        }
        $rawArgs = [System.IO.File]::ReadAllText($argsFilePath, [System.Text.Encoding]::UTF8)
    } elseif ($ArgsJson) {
        $rawArgs = $ArgsJson
    }
    try { $null = $rawArgs | ConvertFrom-Json } catch {
        Write-Result (New-Failure 'invalid_args_json' ("-ArgsJson is not valid JSON: " + $_.Exception.Message)) 2
    }
    $install = Get-C4DInstall
    if (-not $install.c4dpy_exists) {
        Write-Result (New-Failure 'executable_not_found' "c4dpy.exe not found: $($install.c4dpy)") 1
    }
    $temp = New-TempDir 'run'
    $argsFile = Join-Path $temp 'args.json'
    $resultFile = Join-Path $temp 'result.json'
    $wrapperFile = Join-Path $temp 'wrapper.json'
    [System.IO.File]::WriteAllText($argsFile, $rawArgs, $script:Utf8)
    $envVars = @{
        DSH_APP_ARGS_JSON          = $rawArgs
        DSH_APP_ARGS_FILE          = $argsFile
        DSH_APP_RESULT_FILE        = $resultFile
        DSH_APP_NAME               = 'c4d'
        DSH_APP_ADAPTER_DIR        = $PSScriptRoot
        DSH_C4D_USER_SCRIPT        = $scriptPath
        DSH_C4D_WRAPPER_RESULT_FILE = $wrapperFile
    }
    $runner = Copy-StagedScript (Join-Path $PSScriptRoot 'c4d_runner.py') $temp
    $argList = @((Get-C4DArgPrefix $install)) + @($runner)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 1800 }
    $out = [ordered]@{
        ok           = $false
        install      = $install
        script       = $scriptPath
        exit_code    = $null
        timed_out    = $false
        native_ms    = 0
        args_json    = $rawArgs
        command_line = ''
        gpu_lock     = $null
    }
    $lockHeld = $false
    $needLock = $GpuLock -and (-not $NoLock) -and ($env:DSH_GPU_LOCK_HELD -ne '1')
    try {
        if ($needLock) {
            $lr = Invoke-GpuLock 'acquire'
            $out['gpu_lock'] = $lr
            if (-not $lr.ok) {
                $out['error'] = [ordered]@{ code = 'gpu_lock_failed'; message = $lr.output }
                Write-Result $out 3
            }
            $lockHeld = $true
        }
        Write-Log ("run_script: exe=$($install.c4dpy) version=$($install.version) timeout=$timeout")
        Write-Log ("run_script: " + (Format-CommandLine $install.c4dpy $argList))
        $r = Invoke-NativeProcess -Exe $install.c4dpy -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("run_script: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
        $combined = ($r.stdout + "`n" + $r.stderr)
        $out['license_prompt_detected'] = ($combined -match 'Enter the license method')
        $wrapper = Read-JsonFile $wrapperFile
        $userResult = Read-JsonFile $resultFile
        if ($wrapper) { $out['wrapper'] = $wrapper }
        if ($userResult) { $out['result'] = $userResult }
        $wrapperOk = ($wrapper -and ((Get-Prop $wrapper 'ok' $false) -eq $true))
        $userOk = $true
        if ($userResult -and ((Get-Prop $userResult 'ok' $true) -eq $false)) { $userOk = $false }
        $ok = $wrapperOk -and $userOk -and (-not $r.timed_out) -and (-not $r.start_error)
        $out['ok'] = $ok
        if (-not $ok) {
            $codeName = if ($out['license_prompt_detected'] -and -not $wrapper) { 'c4dpy_not_ready' } elseif ($r.timed_out) { 'timeout' } elseif ($r.start_error) { 'start_failed' } elseif ($wrapper -and -not $wrapperOk) { 'script_failed' } elseif (-not $wrapper) { 'c4dpy_did_not_run_script' } elseif (-not $userOk) { 'script_reported_failure' } else { 'script_failed' }
            $msg = if ($r.start_error) { $r.start_error } elseif ($out['license_prompt_detected'] -and -not $wrapper) { 'c4dpy stopped at its one-time license method prompt; license it interactively once and retry' } elseif ($r.timed_out) { "c4dpy timed out after $timeout s" } elseif ($wrapper -and (Get-Prop $wrapper 'error')) { [string](Get-Prop $wrapper 'error') } elseif ($userResult -and (Get-Prop $userResult 'error')) { [string](Get-Prop $userResult 'error') } else { 'c4dpy exited without running the script' }
            $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText $combined }
            if ($wrapper -and (Get-Prop $wrapper 'traceback')) { $out['error']['traceback'] = [string](Get-Prop $wrapper 'traceback') }
        }
    } catch {
        $out['ok'] = $false
        $out['error'] = [ordered]@{ code = 'adapter_exception'; message = $_.Exception.Message }
    } finally {
        if ($lockHeld) {
            $rr = Invoke-GpuLock 'release'
            if ($out['gpu_lock'] -is [System.Collections.Specialized.OrderedDictionary]) { $out['gpu_lock']['released'] = $rr.ok }
        }
        try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

function Invoke-RenderScene {
    if (-not $Scene) { Write-Result (New-Failure 'invalid_args' '-Scene <file.c4d> is required') 2 }
    if (-not $Output) { Write-Result (New-Failure 'invalid_args' '-Output <mp4|png|frames_dir> is required') 2 }
    $scenePath = Resolve-FullPath $Scene
    if (-not (Test-Path -LiteralPath $scenePath -PathType Leaf)) {
        Write-Result (New-Failure 'scene_not_found' "Scene file not found: $scenePath") 2
    }
    $outPath = Resolve-FullPath $Output
    $ext = [System.IO.Path]::GetExtension($outPath).ToLowerInvariant()
    $videoExts = @('.mp4', '.mov', '.mkv', '.webm', '.avi')
    $imageExts = @('.png', '.jpg', '.jpeg', '.bmp', '.tif', '.tiff')
    $mode = ''
    if ($videoExts -contains $ext) { $mode = 'animation' }
    elseif ($imageExts -contains $ext) { $mode = 'still' }
    else { $mode = 'frames' }

    if ($StartFrame -lt -1 -or $EndFrame -lt -1 -or $Frame -lt -1) {
        Write-Result (New-Failure 'invalid_args' 'Frame numbers must be >= 0 (or omitted)') 2
    }
    if (($StartFrame -ge 0) -and ($EndFrame -ge 0) -and ($EndFrame -lt $StartFrame)) {
        Write-Result (New-Failure 'invalid_args' "-EndFrame ($EndFrame) must be >= -StartFrame ($StartFrame)") 2
    }
    if ($Fps -lt 0 -or $Fps -gt 1000) { Write-Result (New-Failure 'invalid_args' '-Fps must be between 1 and 1000') 2 }
    $resPair = $null
    if ($Resolution) {
        if ($Resolution -notmatch '^\s*(\d+)\s*[xX\u00d7]\s*(\d+)\s*$') {
            Write-Result (New-Failure 'invalid_args' "-Resolution must look like 1920x1080, got '$Resolution'") 2
        }
        $rw = [int]$Matches[1]; $rh = [int]$Matches[2]
        if ($rw -lt 16 -or $rh -lt 16 -or $rw -gt 16384 -or $rh -gt 16384) {
            Write-Result (New-Failure 'invalid_args' "-Resolution out of range: $rw x $rh") 2
        }
        $resPair = @($rw, $rh)
    }

    $tempRoot = New-TempDir 'render'
    $framesDir = $null
    $stillPath = $null
    # NOTE: PowerShell variable names are case-insensitive. Do NOT reuse the
    # parameter names $StartFrame / $EndFrame here: assigning to them wipes the
    # bound arguments (previously lost the requested render range).
    $rangeStart = $null
    $rangeEnd = $null
    $renderFrame = $null
    if ($mode -eq 'still') {
        if (($StartFrame -ge 0) -or ($EndFrame -ge 0)) {
            try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            Write-Result (New-Failure 'invalid_args' '-StartFrame/-EndFrame are not valid with a still-image -Output; use -Frame') 2
        }
        $stillPath = $outPath
        if ($Frame -ge 0) { $renderFrame = $Frame }
    } elseif ($mode -eq 'animation') {
        $framesDir = Join-Path $tempRoot 'frames'
        New-Item -ItemType Directory -Force -Path $framesDir | Out-Null
        if ($StartFrame -ge 0) { $rangeStart = $StartFrame }
        if ($EndFrame -ge 0) { $rangeEnd = $EndFrame }
        if (($StartFrame -lt 0) -and ($EndFrame -lt 0) -and ($Frame -ge 0)) { $rangeStart = $Frame; $rangeEnd = $Frame }
    } else {
        if ($Frame -ge 0 -and (($StartFrame -ge 0) -or ($EndFrame -ge 0))) {
            try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            Write-Result (New-Failure 'invalid_args' 'Use either -Frame or -StartFrame/-EndFrame, not both') 2
        }
        $framesDir = $outPath
        if (Test-Path -LiteralPath $framesDir -PathType Leaf) {
            try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            Write-Result (New-Failure 'invalid_args' "-Output '$framesDir' exists as a file; give a directory or a file.mp4") 2
        }
        if ($Frame -ge 0) { $rangeStart = $Frame; $rangeEnd = $Frame }
        else {
            if ($StartFrame -ge 0) { $rangeStart = $StartFrame }
            if ($EndFrame -ge 0) { $rangeEnd = $EndFrame }
        }
    }

    $install = Get-C4DInstall
    if (-not $install.c4dpy_exists) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        Write-Result (New-Failure 'executable_not_found' "c4dpy.exe not found: $($install.c4dpy)") 1
    }
    $payload = [ordered]@{
        scene       = $scenePath
        mode        = $mode
        still_path  = $stillPath
        frames_dir  = $framesDir
        start_frame = $rangeStart
        end_frame   = $rangeEnd
        frame       = $renderFrame
        fps         = $(if ($Fps -gt 0) { $Fps } else { $null })
        resolution  = $resPair
    }
    $argsJsonInternal = $payload | ConvertTo-Json -Depth 8 -Compress
    $argsFile = Join-Path $tempRoot 'render_args.json'
    $resultFile = Join-Path $tempRoot 'render_result.json'
    [System.IO.File]::WriteAllText($argsFile, $argsJsonInternal, $script:Utf8)
    $envVars = @{
        DSH_APP_ARGS_JSON   = $argsJsonInternal
        DSH_APP_ARGS_FILE   = $argsFile
        DSH_APP_RESULT_FILE = $resultFile
        DSH_APP_NAME        = 'c4d'
    }
    $renderScript = Copy-StagedScript (Join-Path $PSScriptRoot 'c4d_render.py') $tempRoot
    $argList = @((Get-C4DArgPrefix $install)) + @($renderScript)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 3600 }

    $out = [ordered]@{
        ok           = $false
        mode         = $mode
        install      = $install
        scene        = $scenePath
        output       = $outPath
        resolution   = $(if ($resPair) { "$($resPair[0])x$($resPair[1])" } else { 'scene-default' })
        fps          = $(if ($Fps -gt 0) { $Fps } else { 'scene-default' })
        keep_frames  = [bool]$KeepFrames
        frames_dir   = $framesDir
        native_ms    = 0
        render       = $null
        command_line = ''
        gpu_lock     = $null
    }
    if ($mode -eq 'still') { $out['frame'] = $renderFrame; $out['still_path'] = $stillPath }

    $lockHeld = $false
    $needLock = (-not $NoLock) -and ($env:DSH_GPU_LOCK_HELD -ne '1')
    $combined = ''
    try {
        if ($needLock) {
            $lr = Invoke-GpuLock 'acquire'
            $out['gpu_lock'] = $lr
            if (-not $lr.ok) {
                $out['error'] = [ordered]@{ code = 'gpu_lock_failed'; message = $lr.output }
                Write-Result $out 3
            }
            $lockHeld = $true
        }
        Write-Log ("render_scene: exe=$($install.c4dpy) version=$($install.version) mode=$mode timeout=$timeout")
        Write-Log ("render_scene: " + (Format-CommandLine $install.c4dpy $argList))
        Write-Log ("render_scene payload: " + $argsJsonInternal)
        $r = Invoke-NativeProcess -Exe $install.c4dpy -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("render_scene: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $combined = ($r.stdout + "`n" + $r.stderr)
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $out['license_prompt_detected'] = ($combined -match 'Enter the license method')
        $renderResult = Read-JsonFile $resultFile
        $out['render'] = $renderResult
        $renderOk = ($renderResult -and ((Get-Prop $renderResult 'ok' $false) -eq $true)) -and (-not $r.timed_out) -and (-not $r.start_error)
        if (-not $renderOk) {
            $codeName = if ($out['license_prompt_detected'] -and -not $renderResult) { 'c4dpy_not_ready' } elseif ($r.timed_out) { 'timeout' } elseif ($r.start_error) { 'start_failed' } elseif ($renderResult) { 'render_failed' } else { 'c4dpy_did_not_run_script' }
            $msg = if ($r.start_error) { $r.start_error } elseif ($out['license_prompt_detected'] -and -not $renderResult) { 'c4dpy stopped at its one-time license method prompt; license it interactively once and retry' } elseif ($r.timed_out) { "c4dpy timed out after $timeout s" } elseif ($renderResult -and (Get-Prop $renderResult 'error')) { [string](Get-Prop $renderResult 'error') } else { "c4dpy exited without a render result (exit code $($r.exit_code))" }
            $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText $combined }
            if ($renderResult) { $out['error']['traceback'] = Get-Prop $renderResult 'traceback' }
        } else {
            $out['ok'] = $true
            foreach ($k in @('frame_count', 'render_seconds', 'frame_seconds', 'frames', 'start_frame', 'end_frame', 'fps', 'resolution', 'c4d_version')) {
                $v = Get-Prop $renderResult $k $null
                if ($null -ne $v) { $out[$k] = $v }
            }
        }
    } catch {
        $out['ok'] = $false
        $out['error'] = [ordered]@{ code = 'adapter_exception'; message = $_.Exception.Message }
    } finally {
        if ($lockHeld) {
            $rr = Invoke-GpuLock 'release'
            if ($out['gpu_lock'] -is [System.Collections.Specialized.OrderedDictionary]) { $out['gpu_lock']['released'] = $rr.ok }
        }
    }

    if ($out['ok'] -and $mode -eq 'animation') {
        $effFps = if ($Fps -gt 0) { $Fps } else { [double](Get-Prop $out['render'] 'fps' 24) }
        $first = [int](Get-Prop $out['render'] 'start_frame' 0)
        $count = [int](Get-Prop $out['render'] 'frame_count' 0)
        $outDir = [System.IO.Path]::GetDirectoryName($outPath)
        if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
        $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
        if (-not $ffmpeg) {
            $out['ok'] = $false
            $out['error'] = [ordered]@{ code = 'ffmpeg_not_found'; message = 'ffmpeg was not found on PATH' }
        } else {
            $ffArgs = @('-y', '-hide_banner', '-loglevel', 'error', '-framerate', [string][Math]::Round([double]$effFps, 6), '-start_number', [string]$first, '-i', (Join-Path $framesDir 'frame_%04d.png'), '-frames:v', [string]$count, '-c:v', 'libx264', '-preset', 'medium', '-crf', '18', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', '-an', $outPath)
            Write-Log ("ffmpeg: " + (Format-CommandLine $ffmpeg.Source $ffArgs))
            $fr = Invoke-NativeProcess -Exe $ffmpeg.Source -ArgList $ffArgs -EnvVars $null -TimeoutSec 1800
            Write-LogBlock 'ffmpeg stdout' $fr.stdout
            Write-LogBlock 'ffmpeg stderr' $fr.stderr
            Write-Log ("ffmpeg: exit={0} duration_ms={1}" -f $fr.exit_code, $fr.duration_ms)
            $out['ffmpeg'] = [ordered]@{ exit_code = $fr.exit_code; duration_ms = $fr.duration_ms; command_line = $fr.command_line }
            if ($fr.exit_code -ne 0 -or -not (Test-Path -LiteralPath $outPath) -or ((Get-Item -LiteralPath $outPath).Length -le 0)) {
                $out['ok'] = $false
                $out['error'] = [ordered]@{ code = 'ffmpeg_failed'; message = 'ffmpeg failed to encode the video'; tail = Get-TailText $fr.stderr }
            } else {
                $out['output_bytes'] = (Get-Item -LiteralPath $outPath).Length
                $ffprobe = Get-Command ffprobe -ErrorAction SilentlyContinue
                if ($ffprobe) {
                    $pArgs = @('-v', 'error', '-select_streams', 'v:0', '-count_frames', '-show_entries', 'stream=codec_name,width,height,pix_fmt,r_frame_rate,avg_frame_rate,nb_frames,nb_read_frames,duration:format=duration,size,format_name', '-of', 'json', $outPath)
                    $pr = Invoke-NativeProcess -Exe $ffprobe.Source -ArgList $pArgs -EnvVars $null -TimeoutSec 300
                    Write-Log ("ffprobe: exit={0}" -f $pr.exit_code)
                    if ($pr.exit_code -eq 0) {
                        try {
                            $probeObj = ($pr.stdout | ConvertFrom-Json)
                            $out['ffprobe'] = $probeObj
                            $stream = @(Get-Prop $probeObj 'streams' @())[0]
                            if ($stream) {
                                $out['video'] = [ordered]@{
                                    codec        = Get-Prop $stream 'codec_name'
                                    width        = Get-Prop $stream 'width'
                                    height       = Get-Prop $stream 'height'
                                    pix_fmt      = Get-Prop $stream 'pix_fmt'
                                    r_frame_rate = Get-Prop $stream 'r_frame_rate'
                                    frames       = Get-Prop $stream 'nb_read_frames'
                                    duration     = Get-Prop $stream 'duration'
                                }
                                $vfOk = ([int](Get-Prop $stream 'width' 0) -gt 0) -and ([int](Get-Prop $stream 'height' 0) -gt 0) -and ([int](Get-Prop $stream 'nb_read_frames' 0) -eq $count)
                                $out['verified'] = [bool]$vfOk
                                if (-not $vfOk) {
                                    $out['ok'] = $false
                                    $out['error'] = [ordered]@{ code = 'verification_failed'; message = "ffprobe frame count/size mismatch (expected $count frames)" }
                                }
                            }
                        } catch { $out['ffprobe_error'] = $_.Exception.Message }
                    }
                } else { $out['ffprobe_skipped'] = 'ffprobe not found on PATH' }
            }
        }
    }
    if ($mode -eq 'frames' -and $out['ok']) {
        $out['output_bytes'] = 0
        $out['frame_count'] = [int](Get-Prop $out['render'] 'frame_count' 0)
    }
    if ($mode -eq 'still' -and $out['ok']) {
        if (Test-Path -LiteralPath $outPath) { $out['output_bytes'] = (Get-Item -LiteralPath $outPath).Length }
    }

    if (-not $KeepFrames -and $mode -eq 'animation') {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    } elseif ($mode -ne 'frames') {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

# ============================== main =========================================
Initialize-Log -Dir $LogDir -File $LogPath
Write-Log ("c4d.ps1 start action='$($script:Action)' pid=$PID")
Write-Log ("args: " + ($MyInvocation.Line))
try {
    switch ($script:Action) {
        'help'         { Write-Result (Get-HelpResult) 0 }
        'probe'        { Invoke-Probe }
        'run_script'   { Invoke-RunScript }
        'render_scene' { Invoke-RenderScene }
        default {
            $msg = if ($script:Action) { "Unknown action '$($script:Action)'. Expected probe | run_script | render_scene | help." } else { "No action given. Expected probe | run_script | render_scene | help." }
            Write-Result (New-Failure 'unknown_action' $msg) 2
        }
    }
} catch {
    $r = New-Failure 'adapter_exception' $_.Exception.Message
    $r['traceback'] = $_.ScriptStackTrace
    Write-Result $r 1
}
