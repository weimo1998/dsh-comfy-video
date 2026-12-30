<#
.SYNOPSIS
  Blender 5.x adapter for the local DSH video production line.

.DESCRIPTION
  Actions:
    probe         Headless capability probe (version, engines, addons).
    run_script    blender -b --python <script> -- ... with JSON args.
    render_scene  Render an existing .blend to PNG still / PNG frame sequence /
                  mp4 (PNG frames rendered by Blender, encoded by ffmpeg).
    help          Machine-readable usage.

  Contract: the LAST line of stdout is exactly one JSON object. Non-zero exit
  code means failure. Every call writes a log file; its path is in "log".

  GPU lock: run_script and render_scene acquire the shared "apps-3d" GPU lock
  (gpu_lock.py) before starting Blender and release it afterwards, unless
  -NoLock is passed or DSH_GPU_LOCK_HELD=1 is already set by a caller that
  holds the lock.
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [string]$Action = '',
    [string]$Script,
    [string]$ArgsJson,
    [string]$ArgsFile,
    [string]$Blend,
    [string]$Output,
    [int]$Frame = -1,
    [int]$StartFrame = -1,
    [int]$EndFrame = -1,
    [int]$Fps = 0,
    [string]$Resolution = '',
    [string]$Engine = '',
    [int]$Samples = -1,
    [switch]$KeepFrames,
    [switch]$NoLock,
    [string]$LogDir,
    [string]$LogPath,
    [int]$TimeoutSec = 0,
    [string]$BlenderExe,
    [string]$GpuLockScript,
    [int]$LockWaitSec = 3600
)

Set-StrictMode -Off
$ErrorActionPreference = 'Stop'
try {
    [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)
} catch { }
$script:App = 'blender'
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
        exit_code  = $null
        timed_out  = $false
        start_error = $null
        stdout     = ''
        stderr     = ''
        duration_ms = 0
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
        try { [void]$proc.WaitForExit(20000) } catch { }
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
    param([string]$Text, [int]$Max = 1500)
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
    # Write-Output keeps the JSON on the normal success stream so the adapter can
    # be captured both in-process (& .\x.ps1 ...) and as a child process.
    Write-Output $json
    exit $Code
}

function New-Failure {
    param([string]$CodeName, [string]$Message, $Extra = $null)
    $r = [ordered]@{ ok = $false; error = [ordered]@{ code = $CodeName; message = $Message } }
    if ($Extra) { foreach ($k in $Extra.Keys) { $r[$k] = $Extra[$k] } }
    return $r
}

function Get-BlenderExePath {
    $exe = $BlenderExe
    if (-not $exe) { $exe = $env:DSH_BLENDER_EXE }
    if (-not $exe) {
        $cmd = Get-Command blender -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($cmd) { return $cmd.Source }
    }
    if (-not $exe) {
        foreach ($cand in @(
            'C:\Program Files\Blender Foundation\Blender 5.0\blender.exe',
            'C:\Program Files\Blender Foundation\Blender 5.1\blender.exe'
        )) {
            if (Test-Path -LiteralPath $cand) { $exe = $cand; break }
        }
    }
    if (-not $exe) {
        throw 'Blender executable not found. Set -BlenderExe or DSH_BLENDER_EXE, or add blender.exe to PATH.'
    }
    return (Resolve-FullPath $exe)
}

function Get-HelpResult {
    return [ordered]@{
        ok        = $true
        usage     = @(
            '.\blender.ps1 probe',
            '.\blender.ps1 run_script -Script <path> [-ArgsJson ''{"key":"value"}'' | -ArgsFile args.json] [-TimeoutSec 1800] [-NoLock]',
            '.\blender.ps1 render_scene -Blend <file.blend> -Output <file.mp4|file.png|frames_dir> [-Frame 1] [-StartFrame 1 -EndFrame 24] [-Fps 24] [-Resolution 1280x720] [-Engine CYCLES|BLENDER_EEVEE_NEXT|BLENDER_WORKBENCH] [-Samples 16] [-KeepFrames] [-TimeoutSec 3600] [-NoLock]',
            '.\blender.ps1 help'
        )
        contracts = [ordered]@{
            stdout_last_line = 'single JSON object'
            args_env = 'DSH_APP_ARGS_JSON (raw JSON), DSH_APP_ARGS_FILE (path), DSH_APP_RESULT_FILE (write JSON here to return data), DSH_APP_NAME=blender'
            blender_cli = 'blender.exe -b --python-exit-code 1 --python <script> -- --args-file <temp.json>'
            output_modes = [ordered]@{
                '*.mp4|*.mov|*.mkv|*.webm|*.avi' = 'render PNG frames (scene range or -StartFrame/-EndFrame, or -Frame for a single frame) then encode H.264/yuv420p with ffmpeg'
                '*.png|*.jpg|*.jpeg|*.bmp|*.tif|*.tiff|*.exr|*.webp' = 'render one still frame (-Frame, default scene current frame)'
                'other / directory' = 'render PNG frames into that directory'
            }
            gpu_lock = 'run_script and render_scene acquire apps-3d unless -NoLock or DSH_GPU_LOCK_HELD=1'
        }
    }
}

function Invoke-Probe {
    $exe = Get-BlenderExePath
    if (-not (Test-Path -LiteralPath $exe)) {
        Write-Result (New-Failure 'executable_not_found' "Blender executable not found: $exe") 1
    }
    $temp = New-TempDir 'probe'
    $resultFile = Join-Path $temp 'result.json'
    $envVars = @{ DSH_APP_RESULT_FILE = $resultFile; DSH_APP_NAME = 'blender' }
    $probeScript = Join-Path $PSScriptRoot 'blender_probe.py'
    $argList = @('-b', '--factory-startup', '--python-exit-code', '1', '--python', $probeScript)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 180 }
    Write-Log ("probe: exe=$exe timeout=$timeout")
    Write-Log ("probe: " + (Format-CommandLine $exe $argList))
    $r = Invoke-NativeProcess -Exe $exe -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
    Write-LogBlock 'stdout' $r.stdout
    Write-LogBlock 'stderr' $r.stderr
    Write-Log ("probe: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
    $probe = Read-JsonFile $resultFile
    try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    $out = [ordered]@{
        ok           = $false
        executable   = $exe
        exit_code    = $r.exit_code
        timed_out    = $r.timed_out
        native_ms    = $r.duration_ms
        command_line = $r.command_line
    }
    if ($probe) {
        $out['probe'] = $probe
        $out['version'] = Get-Prop $probe 'blender_version'
        $ok = ((Get-Prop $probe 'ok' $false) -eq $true) -and ($r.exit_code -eq 0)
        $out['ok'] = $ok
        if (-not $ok) {
            $out['error'] = [ordered]@{ code = 'probe_failed'; message = (Get-Prop $probe 'error' (Get-TailText ($r.stderr + "`n" + $r.stdout) 800)) }
        }
    } else {
        $out['error'] = [ordered]@{
            code    = $(if ($r.timed_out) { 'timeout' } else { 'probe_failed' })
            message = $(if ($r.start_error) { $r.start_error } else { 'probe script produced no result JSON' })
            tail    = Get-TailText ($r.stderr + "`n" + $r.stdout)
        }
        $out['ok'] = $false
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

function Invoke-RunScript {
    if (-not $Script) {
        Write-Result (New-Failure 'invalid_args' '-Script <path> is required') 2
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
    $exe = Get-BlenderExePath
    if (-not (Test-Path -LiteralPath $exe)) {
        Write-Result (New-Failure 'executable_not_found' "Blender executable not found: $exe") 1
    }
    $temp = New-TempDir 'run'
    $argsFile = Join-Path $temp 'args.json'
    $resultFile = Join-Path $temp 'result.json'
    [System.IO.File]::WriteAllText($argsFile, $rawArgs, $script:Utf8)
    $envVars = @{
        DSH_APP_ARGS_JSON     = $rawArgs
        DSH_APP_ARGS_FILE     = $argsFile
        DSH_APP_RESULT_FILE   = $resultFile
        DSH_APP_NAME          = 'blender'
        DSH_APP_ADAPTER_DIR   = $PSScriptRoot
    }
    $argList = @('-b', '--python-exit-code', '1', '--python', $scriptPath, '--', '--args-file', $argsFile)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 1800 }
    $out = [ordered]@{
        ok           = $false
        script       = $scriptPath
        exit_code    = $null
        timed_out    = $false
        native_ms    = 0
        args_json    = $rawArgs
        command_line = ''
        gpu_lock     = $null
    }
    $lockHeld = $false
    $needLock = (-not $NoLock) -and ($env:DSH_GPU_LOCK_HELD -ne '1')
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
        Write-Log ("run_script: exe=$exe timeout=$timeout")
        Write-Log ("run_script: " + (Format-CommandLine $exe $argList))
        $r = Invoke-NativeProcess -Exe $exe -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("run_script: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
        $userResult = Read-JsonFile $resultFile
        if ($userResult) { $out['result'] = $userResult }
        $userOk = $true
        if ($userResult -and ((Get-Prop $userResult 'ok' $true) -eq $false)) { $userOk = $false }
        $ok = ($r.exit_code -eq 0) -and (-not $r.timed_out) -and $userOk -and (-not $r.start_error)
        $out['ok'] = $ok
        if (-not $ok) {
            $codeName = if ($r.timed_out) { 'timeout' } elseif ($r.start_error) { 'start_failed' } elseif (-not $userOk) { 'script_reported_failure' } else { 'script_failed' }
            $msg = if ($r.start_error) { $r.start_error } elseif ($userResult -and (Get-Prop $userResult 'error')) { [string](Get-Prop $userResult 'error') } else { "Blender exited with code $($r.exit_code)" }
            $out['error'] = [ordered]@{ code = $codeName; message = $msg; tail = Get-TailText ($r.stderr + "`n" + $r.stdout) }
        }
        if ($r.timed_out) { $tail = "timeout after $timeout s"; $out['error']['tail'] = $tail }
    } catch {
        $out['ok'] = $false
        $out['error'] = [ordered]@{ code = 'adapter_exception'; message = $_.Exception.Message; tail = Get-TailText ($r.stderr + "`n" + $r.stdout) }
    } finally {
        if ($lockHeld) { $rr = Invoke-GpuLock 'release'; if ($out['gpu_lock'] -is [System.Collections.Specialized.OrderedDictionary]) { $out['gpu_lock']['released'] = $rr.ok } }
        try { Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue } catch { }
    }
    if ($out['ok']) { Write-Result $out 0 } else { Write-Result $out 1 }
}

function Invoke-RenderScene {
    if (-not $Blend) { Write-Result (New-Failure 'invalid_args' '-Blend <file.blend> is required') 2 }
    if (-not $Output) { Write-Result (New-Failure 'invalid_args' '-Output <mp4|png|frames_dir> is required') 2 }
    $blendPath = Resolve-FullPath $Blend
    if (-not (Test-Path -LiteralPath $blendPath -PathType Leaf)) {
        Write-Result (New-Failure 'blend_not_found' "Blend file not found: $blendPath") 2
    }
    $outPath = Resolve-FullPath $Output
    $ext = [System.IO.Path]::GetExtension($outPath).ToLowerInvariant()
    $videoExts = @('.mp4', '.mov', '.mkv', '.webm', '.avi')
    $imageExts = @('.png', '.jpg', '.jpeg', '.bmp', '.tif', '.tiff', '.exr', '.webp')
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
    if (($StartFrame -ge 0) -or ($EndFrame -ge 0)) {
        if (-not (($StartFrame -ge 0) -and ($EndFrame -ge 0))) {
            Write-Result (New-Failure 'invalid_args' '-StartFrame and -EndFrame must be given together') 2
        }
    }
    if ($Fps -lt 0 -or $Fps -gt 1000) { Write-Result (New-Failure 'invalid_args' '-Fps must be between 1 and 1000') 2 }
    if ($Samples -eq 0 -or $Samples -lt -1) { Write-Result (New-Failure 'invalid_args' '-Samples must be >= 1') 2 }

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

    if ($ext -eq '.avi' -or $ext -eq '.mov' -or $ext -eq '.mkv' -or $ext -eq '.webm') {
        # Container is always H.264/yuv420p in an MP4-style pipeline; document clearly.
        Write-Log ("note: output extension $ext is rendered as H.264 yuv420p; use .mp4 for best compatibility")
    }

    $tempRoot = New-TempDir 'render'
    $framesDir = $null
    $stillPath = $null
    $startFrame = $null
    $endFrame = $null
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
        if ($StartFrame -ge 0) {
            $startFrame = $StartFrame; $endFrame = $EndFrame
        } elseif ($Frame -ge 0) {
            $startFrame = $Frame; $endFrame = $Frame
        } else {
            $startFrame = $null; $endFrame = $null
        }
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
        if ($Frame -ge 0) { $startFrame = $Frame; $endFrame = $Frame }
        elseif ($StartFrame -ge 0) { $startFrame = $StartFrame; $endFrame = $EndFrame }
    }

    $exe = Get-BlenderExePath
    if (-not (Test-Path -LiteralPath $exe)) {
        try { Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue } catch { }
        Write-Result (New-Failure 'executable_not_found' "Blender executable not found: $exe") 1
    }

    $payload = [ordered]@{
        blend            = $blendPath
        mode             = $mode
        still_path       = $stillPath
        frames_dir       = $framesDir
        start_frame      = $startFrame
        end_frame        = $endFrame
        frame            = $renderFrame
        fps              = $(if ($Fps -gt 0) { $Fps } else { $null })
        resolution       = $resPair
        engine           = $(if ($Engine) { $Engine } else { $null })
        samples          = $(if ($Samples -gt 0) { $Samples } else { $null })
    }
    $argsJsonInternal = $payload | ConvertTo-Json -Depth 8 -Compress
    $argsFile = Join-Path $tempRoot 'render_args.json'
    $resultFile = Join-Path $tempRoot 'render_result.json'
    [System.IO.File]::WriteAllText($argsFile, $argsJsonInternal, $script:Utf8)
    $envVars = @{
        DSH_APP_ARGS_JSON   = $argsJsonInternal
        DSH_APP_ARGS_FILE   = $argsFile
        DSH_APP_RESULT_FILE = $resultFile
        DSH_APP_NAME        = 'blender'
    }
    $renderScript = Join-Path $PSScriptRoot 'blender_render.py'
    $argList = @('-b', '--factory-startup', '--python-exit-code', '1', '--python', $renderScript)
    $timeout = if ($TimeoutSec -gt 0) { $TimeoutSec } else { 3600 }

    $out = [ordered]@{
        ok           = $false
        mode         = $mode
        blend        = $blendPath
        output       = $outPath
        engine       = $(if ($Engine) { $Engine } else { 'scene-default' })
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
        Write-Log ("render_scene: exe=$exe mode=$mode timeout=$timeout")
        Write-Log ("render_scene: " + (Format-CommandLine $exe $argList))
        Write-Log ("render_scene payload: " + $argsJsonInternal)
        $r = Invoke-NativeProcess -Exe $exe -ArgList $argList -EnvVars $envVars -TimeoutSec $timeout
        Write-LogBlock 'stdout' $r.stdout
        Write-LogBlock 'stderr' $r.stderr
        Write-Log ("render_scene: exit={0} timed_out={1} duration_ms={2}" -f $r.exit_code, $r.timed_out, $r.duration_ms)
        $out['native_ms'] = $r.duration_ms
        $out['command_line'] = $r.command_line
        $out['exit_code'] = $r.exit_code
        $out['timed_out'] = $r.timed_out
        $renderResult = Read-JsonFile $resultFile
        $out['render'] = $renderResult
        $renderOk = ($renderResult -and ((Get-Prop $renderResult 'ok' $false) -eq $true) -and ($r.exit_code -eq 0) -and (-not $r.timed_out))
        if (-not $renderOk) {
            $codeName = if ($r.timed_out) { 'timeout' } elseif ($renderResult) { 'render_failed' } elseif ($r.start_error) { 'start_failed' } else { 'render_failed' }
            $msg = if ($r.start_error) { $r.start_error } elseif ($renderResult -and (Get-Prop $renderResult 'error')) { [string](Get-Prop $renderResult 'error') } elseif ($r.timed_out) { "Blender timed out after $timeout s" } else { "Blender exited with code $($r.exit_code) without a render result" }
            $out['error'] = [ordered]@{ code = $codeName; message = $msg }
            if ($renderResult) { $out['error']['traceback'] = Get-Prop $renderResult 'traceback' }
            $out['error']['tail'] = Get-TailText ($r.stderr + "`n" + $r.stdout)
        } else {
            foreach ($k in @('frame_count', 'render_seconds', 'frame_seconds', 'frames', 'start_frame', 'end_frame', 'fps', 'resolution', 'engine', 'samples')) {
                if ($renderResult.PSObject.Properties[$k]) { $out[$k] = $renderResult.$k }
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

    if (-not $out['ok'] -and -not $out.Contains('error')) {
        if ($out['render'] -and ((Get-Prop $out['render'] 'ok' $false) -eq $true) -and $out['timed_out'] -ne $true) { $out['ok'] = $true }
    } elseif ($out.Contains('error')) {
        $out['ok'] = $false
    }

    # --- encode / verify / cleanup ------------------------------------------------
    if ($out['ok'] -and $mode -eq 'animation') {
        $effFps = if ($Fps -gt 0) { $Fps } else { [double](Get-Prop $out['render'] 'fps' 24) }
        $fpsNum = [string][Math]::Round([double]$effFps, 6)
        $first = [int](Get-Prop $out['render'] 'start_frame' 0)
        $count = [int](Get-Prop $out['render'] 'frame_count' 0)
        $outDir = [System.IO.Path]::GetDirectoryName($outPath)
        if ($outDir -and -not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Force -Path $outDir | Out-Null }
        $ffmpeg = Get-Command ffmpeg -ErrorAction SilentlyContinue
        if (-not $ffmpeg) {
            $out['ok'] = $false
            $out['error'] = [ordered]@{ code = 'ffmpeg_not_found'; message = 'ffmpeg was not found on PATH' }
        } else {
            $fmtInput = 'frame_%04d.png'
            $ffArgs = @('-y', '-hide_banner', '-loglevel', 'error', '-framerate', $fpsNum, '-start_number', [string]$first, '-i', (Join-Path $framesDir $fmtInput), '-frames:v', [string]$count, '-c:v', 'libx264', '-preset', 'medium', '-crf', '18', '-pix_fmt', 'yuv420p', '-movflags', '+faststart', '-an', $outPath)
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
                                    codec      = Get-Prop $stream 'codec_name'
                                    width      = Get-Prop $stream 'width'
                                    height     = Get-Prop $stream 'height'
                                    pix_fmt    = Get-Prop $stream 'pix_fmt'
                                    r_frame_rate = Get-Prop $stream 'r_frame_rate'
                                    frames     = Get-Prop $stream 'nb_read_frames'
                                    duration   = Get-Prop $stream 'duration'
                                }
                                $vfOk = ([int](Get-Prop $stream 'width' 0) -gt 0) -and ([int](Get-Prop $stream 'height' 0) -gt 0) -and ([int](Get-Prop $stream 'nb_read_frames' 0) -eq $count)
                                $out['verified'] = [bool]$vfOk
                                if (-not $vfOk) {
                                    $out['ok'] = $false
                                    $out['error'] = [ordered]@{ code = 'verification_failed'; message = "ffprobe frame count/size mismatch (expected $count frames)" }
                                }
                            }
                        } catch {
                            $out['ffprobe_error'] = $_.Exception.Message
                        }
                    }
                } else {
                    $out['ffprobe_skipped'] = 'ffprobe not found on PATH'
                }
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
Write-Log ("blender.ps1 start action='$($script:Action)' pid=$PID")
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
