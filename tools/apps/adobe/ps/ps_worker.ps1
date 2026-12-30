#requires -Version 5.1
<#
.SYNOPSIS
  Internal COM worker for ps.ps1. Do not call directly.

.DESCRIPTION
  Runs in a child PowerShell process so that ps.ps1 can enforce a timeout on the
  blocking Photoshop COM calls (COM activation, DoJavaScriptFile, Quit). The
  worker writes its own status to -WorkerFile as JSON. It stays ASCII-only; all
  arguments arrive through the command line.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('run_script', 'render_psd')]
    [string]$Mode,

    [Parameter(Mandatory = $true)]
    [string]$WrapperPath,

    [Parameter(Mandatory = $true)]
    [string]$WorkerFile,

    [switch]$NoQuit
)

$ErrorActionPreference = 'Stop'
$result = [ordered]@{
    ok                    = $false
    mode                  = $Mode
    comActivated          = $false
    error                 = ''
    psVersion             = $null
    displayDialogsBefore  = $null
    displayDialogsAfter   = $null
    quitAttempted         = $false
    noQuitRequested       = [bool]$NoQuit
    elapsedMs             = 0
    powershell            = $PSVersionTable.PSVersion.ToString()
    timestamp             = (Get-Date).ToString('o')
}
$sw = [System.Diagnostics.Stopwatch]::StartNew()
$psApp = $null
try {
    try {
        $psApp = New-Object -ComObject Photoshop.Application
        $result['comActivated'] = $true
    } catch {
        $result['error'] = 'COM activation failed: ' + $_.Exception.Message
        throw
    }
    try { $result['psVersion'] = [string]$psApp.Version } catch {}
    $prev = $null
    try {
        $prev = $psApp.DisplayDialogs
        $result['displayDialogsBefore'] = [string]$prev
        $psApp.DisplayDialogs = 3   # DialogModes.NO
    } catch {
        $result['dialogWarning'] = $_.Exception.Message
    }
    try {
        $ret = $psApp.DoJavaScriptFile($WrapperPath)
        try { $result['jsxReturn'] = [string]$ret } catch {}
        $result['ok'] = $true
    } catch {
        $result['error'] = 'DoJavaScriptFile failed: ' + $_.Exception.Message
    }
    try {
        if ($null -ne $prev) {
            $psApp.DisplayDialogs = $prev
            try { $result['displayDialogsAfter'] = [string]$psApp.DisplayDialogs } catch {}
        }
    } catch {
        $result['dialogRestoreWarning'] = $_.Exception.Message
    }
} catch {
    if ([string]::IsNullOrEmpty($result['error'])) {
        $result['error'] = $_.Exception.Message
    }
} finally {
    $sw.Stop()
    $result['elapsedMs'] = [int64]$sw.ElapsedMilliseconds
    if (-not $NoQuit -and $null -ne $psApp) {
        try {
            $psApp.Quit()
            $result['quitAttempted'] = $true
        } catch {
            $result['quitWarning'] = $_.Exception.Message
        }
    }
    if ($null -ne $psApp) {
        try { [void][System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($psApp) } catch {}
    }
    try {
        $json = ($result | ConvertTo-Json -Depth 8 -Compress)
        [System.IO.File]::WriteAllText($WorkerFile, $json, [System.Text.UTF8Encoding]::new($false))
    } catch {}
}

if ($result['ok']) { exit 0 } else { exit 1 }
