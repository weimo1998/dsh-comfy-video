<#
.SYNOPSIS
  Unreal Engine 5.9 adapter for the local DSH video production line.

.DESCRIPTION
  Actions:
    probe         Static probe (host Python, no editor launch), or - with
                  -Project - an in-editor Python commandlet probe.
    run_script    Run a Python script inside Unreal. Default: python commandlet
                  (-run=pythonscript). With -EditorMode: full editor offscreen
                  via -ExecutePythonScript (needed for level/sequencer APIs).
    render_mrq    Render a LevelSequence through Movie Render Queue in a
                  full-editor Python process, then encode PNG frames to mp4
                  with ffmpeg and verify with ffprobe.
    help          Machine-readable usage.

  Contract: the LAST line of stdout is exactly one JSON object. Non-zero exit
  code means failure. Every call writes a log file; its path is in "log".

  GPU lock policy (lead guidance): editor startup / first launch is NOT done
  under the shared GPU lock. render_mrq acquires the "apps-3d" lock from
  inside the editor Python script immediately before submitting the MRQ queue
  and releases it when the executor finishes. run_script only takes the lock
  when -GpuLock is passed. Use -NoLock to disable the in-render lock.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action = '',
    [string]$Script,
    [string]$ArgsJson,
    [string]$ArgsFile,
    [string]$Project,
    [string]$Map,
    [string]$Sequence,
    [string]$Output,
    [int]$StartFrame = -1,
    [int]$EndFrame = -1,
    [int]$Fps = 0,
    [string]$Resolution = '',
    [int]$Width = 0,
    [int]$Height = 0,
    [string]$FramesDir,
    [switch]$KeepFrames,
    [switch]$EditorMode,
    [switch]$NullRhi,
    [switch]$GpuLock,
    [switch]$NoLock,
    [string]$LogDir,
    [string]$LogPath,
    [int]$TimeoutSec = 0,
    [string]$UnrealRoot,
    [string]$UnrealEditorCmd,
    [string]$GpuLockScript,
    [int]$LockWaitSec = 3600
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }
$script:App = 'ue'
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
        if ($TimeoutSec -le 0) {
            $exited = $proc.WaitForExit()
        } else {
            $exited = $proc.WaitForExit($TimeoutSec * 1000)
        }
    } catch {
        $exited = $false
    }
    if (-not $exited) {
        $result.timed_out = $true
        try { & taskkill.exe /PID $proc.Id /T /F 2>&1 | Out-Null } catch { }
        try { [void]$proc.WaitForExit(30000) } catch { }
    }
    try {
        if ($outTask.Wait(30000)) { $result.stdout = [string]$outTask.Result }
    } catch { }
    try {
        if ($errTask.Wait(30000)) { $result.stderr = [string]$errTask.Result }
    } catch { }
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
    } catch {
        return $null
    }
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

function Get-GpuLockDir {
    if ($env:VIDEO_GPU_LOCK) { return $env:VIDEO_GPU_LOCK }
    return (Join-Path (Split-Path (Get-GpuLockScriptPath) -Parent) '.gpu.lock')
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

function Invoke-SafeGpuLockRelease {
    # Only release if the lock is owned by our own "apps-3d" label on this host.
    try {
        $ownerFile = Join-Path (Get-GpuLockDir) 'owner.json'
        if (-not (Test-Path -LiteralPath $ownerFile)) { return $false }
        $owner = Get-Content -Raw -LiteralPath $ownerFile -Encoding UTF8 | ConvertFrom-Json
        $label = [string](Get-Prop $owner 'label' '')
        $hostName = [string](Get-Prop $owner 'host' '')
        if ($label -eq 'apps-3d' -and $hostName -eq $env:COMPUTERNAME) {
            $rr = Invoke-GpuLock 'release'
            return [bool]$rr.ok
        }
    } catch { }
    return $false
}

function New-TempDir {
    param([string]$Name)
    $root = Join-Path ([System.IO.Path]::GetTempPath()) ('dsh_apps\' + $script:App + '\' + $Name + '_' + [Guid]::NewGuid().ToString('N').Substring(0, 8))
    New-Item -ItemType Directory -Force -Path $root | Out-Null
    return $root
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

function Get-UnrealRootPath {
    $root = $UnrealRoot
    if (-not $root) { $root = $env:DSH_UE_ROOT }
    if (-not $root) {
        foreach ($cand in @(
            'C:\Program Files\Epic Games\UE_5.9',
            'C:\Program Files\Epic Games\UE_5.8'
        )) {
            if (Test-Path -LiteralPath (Join-Path $cand 'Engine\Binaries\Win64\UnrealEditor-Cmd.exe')) {
                $root = $cand
                break
            }
        }
    }
    if (-not $root) {
        throw 'Unreal Engine root not found. Set -UnrealRoot or DSH_UE_ROOT, or install UE 5.9 in the default Epic Games folder.'
    }
    return (Resolve-FullPath $root)
}

function Get-UnrealEditorCmdPath {
    $exe = $UnrealEditorCmd
    if (-not $exe) { $exe = $env:DSH_UE_EDITOR_CMD }
    if (-not $exe) { $exe = Join-Path (Get-UnrealRootPath) 'Engine\Binaries\Win64\UnrealEditor-Cmd.exe' }
    return (Resolve-FullPath $exe)
}

function Resolve-ProjectPath {
    if (-not $Project) { return $null }
    return (Resolve-FullPath $Project)
}

function Get-HelpResult {
    return [ordered]@{
        ok        = $true
        usage     = @(
            '.\ue.ps1 probe',
            '.\ue.ps1 probe -Project <file.uproject>            # launches UnrealEditor-Cmd python commandlet (no GPU lock)',
            '.\ue.ps1 run_script -Project <file.uproject> -Script <path> [-ArgsJson ''{"k":"v"}'' | -ArgsFile args.json] [-EditorMode] [-NullRhi] [-GpuLock] [-TimeoutSec 1800]',
            '.\ue.ps1 render_mrq -Project <file.uproject> -Map /Game/Maps/X -Sequence /Game/Sequences/Y -Output <file.mp4|frames_dir> [-Resolution 1280x720] [-Fps 24] [-StartFrame 0 -EndFrame 23] [-FramesDir <dir>] [-KeepFrames] [-TimeoutSec 3600] [-NoLock]',
            '.\ue.ps1 help'
        )
        contracts = [ordered]@{
            stdout_last_line = 'single JSON object'
            args_env = 'DSH_APP_ARGS_JSON (raw JSON), DSH_APP_ARGS_FILE (path), DSH_APP_RESULT_FILE (write JSON here to return data), DSH_APP_NAME=ue'
            runner_env = 'DSH_UE_USER_SCRIPT (script to run), DSH_UE_WRAPPER_RESULT_FILE (wrapper ok/error JSON)'
            commandlet = 'UnrealEditor-Cmd.exe <uproject> -run=pythonscript -script=<runner.py> -unattended -nopause -nosplash -stdout -FullStdOutLogOutput'
            editor_mode = 'UnrealEditor-Cmd.exe <uproject> -ExecutePythonScript=<ue_editor_runner.py> -unattended -nopause -nosplash -stdout -FullStdOutLogOutput [-nullrhi]'
            render_mrq = 'UnrealEditor-Cmd.exe <uproject> -ExecutePythonScript=<ue_mrq_render.py> -unattended -nopause -nosplash -RenderOffscreen -stdout -FullStdOutLogOutput'
            gpu_lock = 'render_mrq: acquired inside the editor script right before MRQ submit, released on executor finish; run_script: only with -GpuLock'
            output_modes = [ordered]@{
                '*.mp4|*.mov|*.mkv|*.webm|*.avi' = 'MRQ writes PNG frames to -FramesDir or a temp dir, then ffmpeg encodes H.264/yuv420p and ffprobe verifies'
                'other / directory' = 'MRQ writes PNG frames directly into that directory (no encode)'
            }
            defaults = [ordered]@{ resolution = '1280x720'; fps = 'null -> sequence display rate'; frame_range = 'null -> sequence playback range (inclusive end)' }
            status_note = 'probe and run_script verified on UE 5.9 (commandlet + -EditorMode -NullRhi). render_mrq is implemented but NOT verified on this machine: full-RHI editor -ExecutePythonScript stalled before the MRQ script ran; no video/frames were produced.'
        }
    }
}

function Invoke-Probe {
    $root = Get-UnrealRootPath
    $editorCmd = Get-UnrealEditorCmdPath
    $out = [ordered]@{
        ok           = $false
        mode         = 'static'
        root         = $root
        executable   = $editorCmd
        native_ms    = 0
        command_line = ''
    }
    if (-not (Test-Path -LiteralPath $editorCmd)) {
        $out['error'] = [ordered]@{ code = 'executable_not_found'; message = "UnrealEditor-Cmd.exe not found: $editorCmd" }
        Write-Result $out 1
    }
    if ($Project) {
        $projectPath = Resolve-ProjectPath
        if (-not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
            $out['error'] = [ordered]@{ code = 'project_not_found'; message = "Project not found: $projectPath" }
            Write-Result $out 2
        }
        $temp = New-TempDir 'probe'
        $resultFile = Join-Path $temp 'probe_result.json'
        $envVars = @{ DSH_APP_RESULT_FILE = $resultFile; DSH_APP_NAME = 'ue' }
        $probeScript = Join-Path $PSScriptRoot 'ue_probe.py'
        $argList = @($projectPath, ('-script=' + $probeScript), '-run=pythonscript', '-unattended', '-nopause', '-nosplash', '-stdout', '-FullStdOutLogOutput')
        $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 600 }
        Write-Log ("probe: editor=$editorCmd project=$projectPath timeout=$timeout")
        Write-Log ("probe: " + (Format-CommandLine $editorCmd $argList))
        $r = Invoke-NativeProcess -Exe $editorCmd -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("probe: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $probe = Read-JsonFile $resultFile
        try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        $out['mode'] = 'editor_python'
        $out['project'] = $projectPath
        $out['native_ms'] = $r.duration_ms
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $out['command_line'] = $r.command_line
        if ($probe) {
            $out['probe'] = $probe
            $out['version'] = Get-Prop $probe 'engine_version'
            $pluginsReady = (Get-Prop $probe 'plugins_ready' $false) -eq $true
            $ok = ((Get-Prop $probe 'ok' $false) -eq $true) -and $pluginsReady -and (-not $r.timed_out)
            $out['ok'] = $ok
            $out['plugins_ready'] = $pluginsReady
            if (-not $ok) {
                $codeName = if ($r.timed_out) { 'timeout' } elseif (-not ((Get-Prop $probe 'ok' $false) -eq $true)) { 'probe_failed' } else { 'missing_plugin_classes' }
                $msg = if ($r.timed_out) { "UnrealEditor-Cmd probe timed out after $timeout s" } elseif (Get-Prop $probe 'error') { [string](Get-Prop $probe 'error') } else { 'Required plugin classes missing: ' + ((Get-Prop $probe 'missing_capabilities' @()) -join ', ') }
                $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText ($r.stderr + "`n" + $r.stdout) }
            }
        } else {
            $out['error'] = [ordered]@{
                code    = $(if ($r.timed_out) { 'timeout' } else { 'probe_failed' })
                message = $(if ($r.start_error) { $r.start_error } else { 'probe script produced no result JSON (editor log tail below)' })
                tail    = Get-TailText ($r.stderr + "`n" + $r.stdout)
            }
        }
    } else {
        $py = Get-PythonForLock
        $staticScript = Join-Path $PSScriptRoot 'ue_probe_static.py'
        $argList = @($staticScript, '--root', $root)
        Write-Log ("probe(static): " + (Format-CommandLine $py $argList))
        $r = Invoke-NativeProcess -Exe $py -ArgList $argList -EnvVars $null -TimeoutSec 120
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
        $static = $null
        try {
            $line = @($r.stdout -split "`r?`n" | Where-Object { $_.Trim().StartsWith('{') }) | Select-Object -Last 1
            if ($line) { $static = $line | ConvertFrom-Json }
        } catch { }
        if ($static) {
            $out['probe'] = $static
            $out['version'] = Get-Prop $static 'version'
            $out['ok'] = ((Get-Prop $static 'ok' $false) -eq $true)
            if (-not $out['ok']) { $out['error'] = [ordered]@{ code = 'static_probe_failed'; message = 'Engine root/binaries/plugins incomplete'; tail = Get-TailText $r.stdout } }
        } else {
            $out['error'] = [ordered]@{ code = 'probe_failed'; message = 'static probe produced no JSON'; tail = Get-TailText ($r.stderr + "`n" + $r.stdout) }
        }
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

function Invoke-RunScript {
    if (-not $Script) { Write-Result (New-Failure 'invalid_args' '-Script <path> is required') 2 }
    if (-not $Project) { Write-Result (New-Failure 'invalid_args' '-Project <file.uproject> is required') 2 }
    $projectPath = Resolve-ProjectPath
    if (-not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
        Write-Result (New-Failure 'project_not_found' "Project not found: $projectPath") 2
    }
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
    $editorCmd = Get-UnrealEditorCmdPath
    if (-not (Test-Path -LiteralPath $editorCmd)) {
        Write-Result (New-Failure 'executable_not_found' "UnrealEditor-Cmd.exe not found: $editorCmd") 1
    }
    $temp = New-TempDir 'run'
    $argsFile = Join-Path $temp 'args.json'
    $resultFile = Join-Path $temp 'result.json'
    $wrapperFile = Join-Path $temp 'wrapper.json'
    [System.IO.File]::WriteAllText($argsFile, $rawArgs, $script:Utf8)
    $envVars = @{
        DSH_APP_ARGS_JSON           = $rawArgs
        DSH_APP_ARGS_FILE           = $argsFile
        DSH_APP_RESULT_FILE         = $resultFile
        DSH_APP_NAME                = 'ue'
        DSH_APP_ADAPTER_DIR         = $PSScriptRoot
        DSH_UE_USER_SCRIPT          = $scriptPath
        DSH_UE_WRAPPER_RESULT_FILE  = $wrapperFile
    }
    $mode = if ($EditorMode) { 'editor' } else { 'commandlet' }
    if ($EditorMode) {
        $bootstrap = Join-Path $PSScriptRoot 'ue_editor_runner.py'
        $argList = @($projectPath, ('-ExecutePythonScript=' + $bootstrap), '-unattended', '-nopause', '-nosplash', '-stdout', '-FullStdOutLogOutput')
        if ($NullRhi) { $argList += '-nullrhi' }
    } else {
        $bootstrap = Join-Path $PSScriptRoot 'ue_commandlet_runner.py'
        $argList = @($projectPath, ('-script=' + $bootstrap), '-run=pythonscript', '-unattended', '-nopause', '-nosplash', '-stdout', '-FullStdOutLogOutput')
    }
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 1800 }
    $out = [ordered]@{
        ok           = $false
        mode         = $mode
        project      = $projectPath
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
        Write-Log ("run_script: mode=$mode editor=$editorCmd timeout=$timeout")
        Write-Log ("run_script: " + (Format-CommandLine $editorCmd $argList))
        $r = Invoke-NativeProcess -Exe $editorCmd -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("run_script: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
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
            $codeName = if ($r.timed_out) { 'timeout' } elseif ($r.start_error) { 'start_failed' } elseif ($wrapper -and -not $wrapperOk) { 'script_failed' } elseif (-not $wrapper) { 'script_failed' } elseif (-not $userOk) { 'script_reported_failure' } else { 'script_failed' }
            $msg = if ($r.start_error) { $r.start_error } elseif ($r.timed_out) { "UnrealEditor-Cmd timed out after $timeout s" } elseif ($wrapper -and (Get-Prop $wrapper 'error')) { [string](Get-Prop $wrapper 'error') } elseif ($userResult -and (Get-Prop $userResult 'error')) { [string](Get-Prop $userResult 'error') } else { "Editor script did not report success (exit code $($r.exit_code))" }
            $tailSource = $r.stderr + "`n" + $r.stdout
            $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText $tailSource }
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

function Get-FrameList {
    param($Render)
    $files = @()
    if ($Render) {
        $frameFiles = Get-Prop $Render 'frame_files' $null
        if ($frameFiles) { $files = @($frameFiles | ForEach-Object { [string]$_ }) }
    }
    return $files
}

function Invoke-RenderMrq {
    if (-not $Project) { Write-Result (New-Failure 'invalid_args' '-Project <file.uproject> is required') 2 }
    if (-not $Map) { Write-Result (New-Failure 'invalid_args' '-Map </Game/...> is required') 2 }
    if (-not $Sequence) { Write-Result (New-Failure 'invalid_args' '-Sequence </Game/...> is required') 2 }
    if (-not $Output) { Write-Result (New-Failure 'invalid_args' '-Output <file.mp4|frames_dir> is required') 2 }
    $projectPath = Resolve-ProjectPath
    if (-not (Test-Path -LiteralPath $projectPath -PathType Leaf)) {
        Write-Result (New-Failure 'project_not_found' "Project not found: $projectPath") 2
    }
    if ($StartFrame -lt -1 -or $EndFrame -lt -1) { Write-Result (New-Failure 'invalid_args' 'Frame numbers must be >= 0 (or omitted)') 2 }
    if (($StartFrame -ge 0) -and ($EndFrame -lt 0) -or ($EndFrame -ge 0) -and ($StartFrame -lt 0)) {
        Write-Result (New-Failure 'invalid_args' '-StartFrame and -EndFrame must be given together') 2
    }
    if (($StartFrame -ge 0) -and ($EndFrame -lt $StartFrame)) { Write-Result (New-Failure 'invalid_args' '-EndFrame must be >= -StartFrame') 2 }
    if ($Fps -lt 0 -or $Fps -gt 1000) { Write-Result (New-Failure 'invalid_args' '-Fps must be between 1 and 1000') 2 }

    $w = 1280; $h = 720
    if ($Resolution) {
        if ($Resolution -notmatch '^\s*(\d+)\s*[xX\u00d7]\s*(\d+)\s*$') {
            Write-Result (New-Failure 'invalid_args' "-Resolution must look like 1280x720, got '$Resolution'") 2
        }
        $w = [int]$Matches[1]; $h = [int]$Matches[2]
    } elseif ($Width -gt 0 -or $Height -gt 0) {
        if ($Width -le 0 -or $Height -le 0) { Write-Result (New-Failure 'invalid_args' 'Give both -Width and -Height') 2 }
        $w = $Width; $h = $Height
    }
    if ($w -lt 16 -or $h -lt 16 -or $w -gt 16384 -or $h -gt 16384) {
        Write-Result (New-Failure 'invalid_args' "Resolution out of range: ${w}x${h}") 2
    }

    $outPath = Resolve-FullPath $Output
    $ext = [System.IO.Path]::GetExtension($outPath).ToLowerInvariant()
    $videoExts = @('.mp4', '.mov', '.mkv', '.webm', '.avi')
    $isVideo = $videoExts -contains $ext
    $tempRoot = New-TempDir 'mrq'
    $userFramesDir = $false
    $keepFrames = [bool]$KeepFrames
    if ($isVideo) {
        if ($FramesDir) {
            $framesPath = Resolve-FullPath $FramesDir
            $userFramesDir = $true
            $keepFrames = $true
            if (-not (Test-Path -LiteralPath $framesPath)) { New-Item -ItemType Directory -Force -Path $framesPath | Out-Null }
        } else {
            $framesPath = Join-Path $tempRoot 'frames'
            New-Item -ItemType Directory -Force -Path $framesPath | Out-Null
        }
    } else {
        $framesPath = $outPath
        if (Test-Path -LiteralPath $framesPath -PathType Leaf) {
            try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
            Write-Result (New-Failure 'invalid_args' "-Output '$framesPath' exists as a file; give a directory or a file.mp4") 2
        }
        if (-not (Test-Path -LiteralPath $framesPath)) { New-Item -ItemType Directory -Force -Path $framesPath | Out-Null }
    }

    $editorCmd = Get-UnrealEditorCmdPath
    if (-not (Test-Path -LiteralPath $editorCmd)) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        Write-Result (New-Failure 'executable_not_found' "UnrealEditor-Cmd.exe not found: $editorCmd") 1
    }
    $mrqScript = Join-Path $PSScriptRoot 'ue_mrq_render.py'
    $resultFile = Join-Path $tempRoot 'mrq_result.json'
    $argsFile = Join-Path $tempRoot 'mrq_args.json'
    $payload = [ordered]@{
        map         = $Map
        sequence    = $Sequence
        frames_dir  = $framesPath
        width       = $w
        height      = $h
        fps         = $(if ($Fps -gt 0) { $Fps } else { $null })
        start_frame = $(if ($StartFrame -ge 0) { $StartFrame } else { $null })
        end_frame   = $(if ($EndFrame -ge 0) { $EndFrame } else { $null })
        gpu_lock    = [ordered]@{
            enabled = (-not $NoLock) -and ($env:DSH_GPU_LOCK_HELD -ne '1')
            python  = (Get-PythonForLock)
            script  = (Get-GpuLockScriptPath)
            label   = 'apps-3d'
            wait    = $LockWaitSec
        }
    }
    $payloadJson = $payload | ConvertTo-Json -Depth 10 -Compress
    [System.IO.File]::WriteAllText($argsFile, $payloadJson, $script:Utf8)
    $envVars = @{
        DSH_APP_ARGS_JSON   = $payloadJson
        DSH_APP_ARGS_FILE   = $argsFile
        DSH_APP_RESULT_FILE = $resultFile
        DSH_APP_NAME        = 'ue'
        DSH_APP_ADAPTER_DIR = $PSScriptRoot
    }
    $argList = @($projectPath, ('-ExecutePythonScript=' + $mrqScript), '-unattended', '-nopause', '-nosplash', '-RenderOffscreen', '-stdout', '-FullStdOutLogOutput')
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 3600 }

    $out = [ordered]@{
        ok           = $false
        mode         = $(if ($isVideo) { 'mrq_video' } else { 'mrq_frames' })
        project      = $projectPath
        map          = $Map
        sequence     = $Sequence
        output       = $outPath
        frames_dir   = $framesPath
        resolution   = "${w}x${h}"
        fps          = $(if ($Fps -gt 0) { $Fps } else { $null })
        start_frame  = $(if ($StartFrame -ge 0) { $StartFrame } else { $null })
        end_frame    = $(if ($EndFrame -ge 0) { $EndFrame } else { $null })
        keep_frames  = $keepFrames
        exit_code    = $null
        timed_out    = $false
        native_ms    = 0
        command_line = ''
        render       = $null
    }
    try {
        Write-Log ("render_mrq: editor=$editorCmd timeout=$timeout")
        Write-Log ("render_mrq: " + (Format-CommandLine $editorCmd $argList))
        Write-Log ("render_mrq payload: " + $payloadJson)
        $r = Invoke-NativeProcess -Exe $editorCmd -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("render_mrq: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
        $renderResult = Read-JsonFile $resultFile
        $out['render'] = $renderResult
        $out['gpu_lock'] = Get-Prop $renderResult 'gpu_lock' $null
        $renderOk = ($renderResult -and ((Get-Prop $renderResult 'ok' $false) -eq $true)) -and (-not $r.timed_out) -and (-not $r.start_error)
        if (-not $renderOk) {
            $codeName = if ($r.timed_out) { 'timeout' } elseif ($r.start_error) { 'start_failed' } elseif (-not $renderResult) { 'no_result' } else { 'mrq_failed' }
            $msg = if ($r.start_error) { $r.start_error } elseif ($r.timed_out) { "UnrealEditor-Cmd timed out after $timeout s" } elseif ($renderResult -and (Get-Prop $renderResult 'error')) { [string](Get-Prop $renderResult 'error') } else { "MRQ script produced no success result (exit code $($r.exit_code))" }
            $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText ($r.stderr + "`n" + $r.stdout) }
            if ($renderResult -and (Get-Prop $renderResult 'traceback')) { $out['error']['traceback'] = [string](Get-Prop $renderResult 'traceback') }
        } else {
            $out['ok'] = $true
            foreach ($k in @('start_frame', 'end_frame', 'frame_count', 'fps', 'frames', 'frame_files', 'render_seconds', 'frame_seconds', 'renderer', 'warnings')) {
                $v = Get-Prop $renderResult $k $null
                if ($null -ne $v) { $out[$k] = $v }
            }
        }
    } catch {
        $out['ok'] = $false
        $out['error'] = [ordered]@{ code = 'adapter_exception'; message = $_.Exception.Message }
    }
    if (-not $out['ok']) {
        # If the editor died/timed out while holding the lock, free it only when we own it.
        $released = Invoke-SafeGpuLockRelease
        if ($released) { Write-Log 'render_mrq: released orphaned apps-3d GPU lock after failure' }
        if ($isVideo -and -not $userFramesDir) { try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { } }
        Write-Result $out 1
    }

    $renderResult = $out['render']
    $frameFiles = @(Get-FrameList $renderResult)
    $frameCount = $frameFiles.Count
    if ($frameCount -le 0) {
        $out['ok'] = $false
        $out['error'] = [ordered]@{ code = 'no_frames'; message = 'MRQ reported success but produced no PNG frames' }
        $released = Invoke-SafeGpuLockRelease
        Write-Result $out 1
    }
    $out['frame_count'] = $frameCount
    $effFps = if ($Fps -gt 0) { $Fps } else { [double](Get-Prop $renderResult 'fps' 24) }
    if ($effFps -le 0) { $effFps = 24 }

    if ($isVideo) {
        $outDir = [System.IO.Path]::GetDirectoryName($outPath)
        if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
        $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
        if (-not $ffmpeg) {
            $out['ok'] = $false
            $out['error'] = [ordered]@{ code = 'ffmpeg_not_found'; message = 'ffmpeg was not found on PATH' }
            Write-Result $out 1
        }
        # Build the ffmpeg image input: prefer a printf-style pattern, else concat list.
        $inputArgs = $null
        $inputMode = 'concat'
        $dir = [System.IO.Path]::GetDirectoryName($frameFiles[0])
        $allSameDir = $true
        foreach ($f in $frameFiles) { if ([System.IO.Path]::GetDirectoryName($f) -ne $dir) { $allSameDir = $false } }
        if ($allSameDir) {
            $matches = @()
            foreach ($f in $frameFiles) {
                $bn = [System.IO.Path]::GetFileName($f)
                if ($bn -match '^(.*?)(\d+)\.png$') {
                    $matches += [pscustomobject]@{ stem = $Matches[1]; digits = $Matches[2].Length; number = [int]$Matches[2] }
                } else { $matches += $null }
            }
            $okPattern = ($matches -notcontains $null)
            if ($okPattern) {
                $stem = $matches[0].stem; $digits = $matches[0].digits; $first = $matches[0].number
                for ($i = 0; $i -lt $matches.Count; $i++) {
                    if ($matches[$i].stem -ne $stem -or $matches[$i].digits -ne $digits -or $matches[$i].number -ne ($first + $i)) { $okPattern = $false; break }
                }
            }
            if ($okPattern) {
                $pattern = Join-Path $dir ($stem + '%0' + $digits + 'd.png')
                $inputArgs = @('-framerate', [string][Math]::Round([double]$effFps, 6), '-start_number', [string]$first, '-i', $pattern)
                $inputMode = 'pattern'
                $out['input_pattern'] = $pattern
                $out['start_number'] = $first
            }
        }
        if (-not $inputArgs) {
            $listFile = Join-Path $tempRoot 'frames.txt'
            $sb = New-Object System.Text.StringBuilder
            $dur = [string]([double]1.0 / [double]$effFps)
            foreach ($f in $frameFiles) {
                $ff = $f -replace '\\', '/'
                [void]$sb.AppendLine("file '" + ($ff -replace "'", "'\\''") + "'")
                [void]$sb.AppendLine('duration ' + [string][Math]::Round([double](1.0 / [double]$effFps), 8))
            }
            $last = $frameFiles[$frameFiles.Count - 1] -replace '\\', '/'
            [void]$sb.AppendLine("file '" + ($last -replace "'", "'\\''") + "'")
            [System.IO.File]::WriteAllText($listFile, $sb.ToString(), $script:Utf8)
            $inputArgs = @('-f', 'concat', '-safe', '0', '-i', $listFile, '-vf', ('fps=' + [string][Math]::Round([double]$effFps, 6)))
            $out['input_list'] = $listFile
        }
        $out['input_mode'] = $inputMode
        $ffArgs = @('-y', '-hide_banner', '-loglevel', 'error') + $inputArgs + @('-frames:v', [string]$frameCount, '-c:v', 'libx264', '-preset', 'medium', '-crf', '18', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', '-an', $outPath)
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
                            $vfOk = ([int](Get-Prop $stream 'width' 0) -eq $w) -and ([int](Get-Prop $stream 'height' 0) -eq $h) -and ([int](Get-Prop $stream 'nb_read_frames' 0) -eq $frameCount)
                            $out['verified'] = [bool]$vfOk
                            if (-not $vfOk) {
                                $out['ok'] = $false
                                $out['error'] = [ordered]@{ code = 'verification_failed'; message = "ffprobe mismatch: expected ${w}x${h}, $frameCount frames; got $((Get-Prop $stream 'width'))x$((Get-Prop $stream 'height')), $((Get-Prop $stream 'nb_read_frames')) frames" }
                            }
                        }
                    } catch { $out['ffprobe_error'] = $_.Exception.Message }
                }
            } else { $out['ffprobe_skipped'] = 'ffprobe not found on PATH' }
        }
    } else {
        $out['output_bytes'] = 0
        $out['verified'] = $true
    }

    if ($isVideo -and -not $keepFrames) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    } elseif (-not $isVideo) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

# ============================== main =========================================
Initialize-Log -Dir $LogDir -File $LogPath
Write-Log ("ue.ps1 start action='$($script:Action)' pid=$PID")
Write-Log ("args: " + ($MyInvocation.Line))
try {
    switch ($script:Action) {
        'help'         { Write-Result (Get-HelpResult) 0 }
        'probe'        { Invoke-Probe }
        'run_script'   { Invoke-RunScript }
        'render_mrq'   { Invoke-RenderMrq }
        default {
            $msg = if ($script:Action) { "Unknown action '$($script:Action)'. Expected probe | run_script | render_mrq | help." } else { "No action given. Expected probe | run_script | render_mrq | help." }
            Write-Result (New-Failure 'unknown_action' $msg) 2
        }
    }
} catch {
    $r = New-Failure 'adapter_exception' $_.Exception.Message
    $r['traceback'] = $_.ScriptStackTrace
    Write-Result $r 1
}
