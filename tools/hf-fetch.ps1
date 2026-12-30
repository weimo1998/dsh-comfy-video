<#
  hf-fetch.ps1 - multi-connection chunked downloader for Hugging Face files
  Use case: huggingface.co is blocked/unreachable (DNS poisoning + TLS reset)
            and single-connection throughput is throttled on the cross-border path.

  Features:
    * N parallel curl processes, each fetching one byte range (default 48)
    * Skips already-completed chunks, so re-running resumes where it stopped
    * Verifies every chunk by exact byte count, retries failures automatically
    * Verifies total size before publishing the final file
    * Needs nothing but the built-in curl.exe

  Example:
    powershell -NoProfile -ExecutionPolicy Bypass -File .\hf-fetch.ps1 `
      -OutDir "C:\ComfyUI\models\diffusion_models" `
      -FileName "krea2_turbo_fp8_scaled.safetensors"

  NOTE: this file is intentionally ASCII-only so it parses correctly under
        Windows PowerShell 5.1 no matter what encoding an editor saves it in.
#>
[CmdletBinding()]
param(
  [string]$Url        = "https://hf-mirror.com/Comfy-Org/Krea-2/resolve/main/diffusion_models/krea2_turbo_fp8_scaled.safetensors",
  [string]$OutDir     = "",
  [string]$FileName   = "krea2_turbo_fp8_scaled.safetensors",
  [int]$Connections   = 48,
  [int]$ChunkMB       = 8,
  [int64]$TotalBytes  = 0,
  [int64]$MaxBytes    = 0,
  [int]$Retries       = 4
)

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

$curlCmd = Get-Command curl.exe -ErrorAction SilentlyContinue
if (-not $curlCmd) { throw "curl.exe not found in PATH (built into Windows 10/11)" }
$curl = $curlCmd.Source

# ---- locate <somewhere>\ComfyUI\models\diffusion_models on any fixed drive ----
function Find-ComfyModelsDir {
  foreach ($d in (Get-PSDrive -PSProvider FileSystem | Where-Object { $null -ne $_.Free })) {
    $root = "$($d.Name):\"
    $cand = Join-Path $root 'ComfyUI\models\diffusion_models'
    if (Test-Path $cand) { return $cand }
    foreach ($sub in (Get-ChildItem -Path $root -Directory -ErrorAction SilentlyContinue)) {
      $cand = Join-Path $sub.FullName 'ComfyUI\models\diffusion_models'
      if (Test-Path $cand) { return $cand }
    }
  }
  return $null
}

if ([string]::IsNullOrWhiteSpace($OutDir)) {
  $OutDir = Find-ComfyModelsDir
  if (-not $OutDir) {
    throw "ComfyUI model dir not found. Pass it explicitly, e.g. -OutDir 'D:\ComfyUI\models\diffusion_models'"
  }
  Write-Host "Auto-detected model dir: $OutDir"
}

function Get-RemoteSize {
  param([string]$u)
  $h = & $curl -sS -L -I -m 40 $u 2>$null
  $m = $h | Select-String -Pattern '^content-length:\s*(\d+)\s*$' | Select-Object -Last 1
  if ($m) { return [int64]$m.Matches[0].Groups[1].Value }
  return 0
}

if ($TotalBytes -le 0) {
  Write-Host "Querying remote size ... " -NoNewline
  $TotalBytes = Get-RemoteSize $Url
  if ($TotalBytes -le 0) { throw "Cannot read remote size. Pass -TotalBytes manually." }
  Write-Host ("{0:N0} bytes ({1:N2} GiB)" -f $TotalBytes, ($TotalBytes / 1GB))
}

$total = $TotalBytes
if ($MaxBytes -gt 0 -and $MaxBytes -lt $total) { $total = $MaxBytes }

$chunkSize = [int64]$ChunkMB * 1MB
$count     = [int][math]::Ceiling($total / [double]$chunkSize)

if (-not (Test-Path $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }
$final    = Join-Path $OutDir $FileName
$partsDir = Join-Path $OutDir ('.hfparts_' + $FileName)

# ---- free space check: chunk files + assembled file ~ 2x ----
$driveName = (Get-Item $OutDir).PSDrive.Name
$free  = (Get-PSDrive $driveName -ErrorAction SilentlyContinue).Free
$need  = $total * 2 + 1GB
if ($null -ne $free -and $free -lt $need) {
  throw ("Not enough free space: need about {0:N1} GB, free {1:N1} GB" -f ($need / 1GB), ($free / 1GB))
}

# ---- nothing to do if the target already exists with the right size ----
if ((Test-Path $final) -and ((Get-Item $final).Length -eq $total)) {
  if ((Test-Path $partsDir) -and (-not (Get-ChildItem $partsDir -Force -ErrorAction SilentlyContinue))) {
    Remove-Item $partsDir -Force -ErrorAction SilentlyContinue
  }
  Write-Host "Already complete: $final"
  Write-Host ("Size: {0:N0} bytes" -f $total)
  exit 0
}
if (-not (Test-Path $partsDir)) { New-Item -ItemType Directory -Path $partsDir -Force | Out-Null }

# ---- build work queue (skip already completed chunks) ----
$partPath = @{}
$pending  = New-Object 'System.Collections.Generic.Queue[int]'
$skipped  = 0
for ($i = 0; $i -lt $count; $i++) {
  $s = [int64]$i * $chunkSize
  $e = [math]::Min($s + $chunkSize, $total) - 1
  $p = Join-Path $partsDir ($i.ToString('D5') + '.part')
  $partPath[$i] = $p
  $needLen = $e - $s + 1
  if ((Test-Path $p) -and ((Get-Item $p).Length -eq $needLen)) { $skipped++; continue }
  if (Test-Path $p) { Remove-Item $p -Force -ErrorAction SilentlyContinue }
  $pending.Enqueue($i)
}

Write-Host ""
Write-Host "Target   : $final"
Write-Host ("Size     : {0:N0} bytes ({1:N2} GiB)" -f $total, ($total / 1GB))
Write-Host ("Chunks   : {0} x {1} MiB, {2} parallel connections" -f $count, $ChunkMB, $Connections)
if ($skipped -gt 0) { Write-Host ("Resume   : {0} chunks already completed" -f $skipped) }
Write-Host ""

$running   = @{}
$attempts  = @{}
$failed    = New-Object 'System.Collections.Generic.List[int]'
$sw        = [Diagnostics.Stopwatch]::StartNew()
$lastBytes = [int64]0
$lastTime  = 0.0
$lastPrint = 0.0

while ($pending.Count -gt 0 -or $running.Count -gt 0) {

  # keep the pipe full
  while ($running.Count -lt $Connections -and $pending.Count -gt 0) {
    $i = $pending.Dequeue()
    $s = [int64]$i * $chunkSize
    $e = [math]::Min($s + $chunkSize, $total) - 1
    $p = $partPath[$i]
    $argStr = '-sS -L --retry 2 --retry-delay 1 -m 900 -r {0}-{1} -o "{2}" "{3}"' -f $s, $e, $p, $Url
    $proc = Start-Process -FilePath $curl -ArgumentList $argStr -NoNewWindow -PassThru
    $running[$proc.Id] = [pscustomobject]@{
      Proc  = $proc
      Index = $i
      Path  = $p
      Len   = ($e - $s + 1)
    }
  }

  Start-Sleep -Milliseconds 200

  # reap finished workers (PS 5.1 gives a null ExitCode here, so judge by byte count)
  foreach ($k in @($running.Keys)) {
    $job = $running[$k]
    if ($job.Proc.HasExited) {
      $len = -1
      if (Test-Path $job.Path) { $len = (Get-Item $job.Path).Length }
      $running.Remove($k)
      if ($len -ne $job.Len) {
        if (Test-Path $job.Path) { Remove-Item $job.Path -Force -ErrorAction SilentlyContinue }
        $a = 0
        if ($attempts.ContainsKey($job.Index)) { $a = $attempts[$job.Index] }
        $a++
        $attempts[$job.Index] = $a
        if ($a -le $Retries) { $pending.Enqueue($job.Index) }
        else { $failed.Add($job.Index) }
      }
    }
  }

  # progress line
  $now = $sw.Elapsed.TotalSeconds
  if ($now - $lastPrint -ge 1.0) {
    $lastPrint = $now
    $done = [int64]0
    foreach ($f in (Get-ChildItem $partsDir -File -ErrorAction SilentlyContinue)) { $done += $f.Length }
    $dt = $now - $lastTime
    if ($dt -le 0) { $dt = 1 }
    $speed = ($done - $lastBytes) / $dt
    $lastBytes = $done
    $lastTime  = $now
    $pct = 0
    if ($total -gt 0) { $pct = $done / [double]$total * 100 }
    $eta = "--:--"
    if ($done -ge $total) {
      $eta = "00:00"
    } elseif ($speed -gt 0) {
      $eta = [timespan]::FromSeconds(($total - $done) / $speed).ToString('mm\:ss')
    }
    $line = "[{0,6:N2}/{1,6:N2} GiB {2,5:N1}%] {3,7:N2} MB/s  ETA {4}  conn {5,3}  fail {6}   " -f `
      ($done / 1GB), ($total / 1GB), $pct, ($speed / 1MB), $eta, $running.Count, $failed.Count
    Write-Host ("`r" + $line) -NoNewline
  }
}

$sw.Stop()
Write-Host ""

if ($failed.Count -gt 0) {
  Write-Host ("{0} chunk(s) failed: {1}" -f $failed.Count, (($failed | Select-Object -First 12) -join ','))
  Write-Host "Completed chunks are kept. Just run the script again to retry the rest."
  exit 1
}

# ---- assemble ----
Write-Host "All chunks done. Assembling ..." -NoNewline
$tmp = $final + '.assembling'
$fs  = [System.IO.File]::Open($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
$buf = New-Object byte[] (4MB)
try {
  for ($i = 0; $i -lt $count; $i++) {
    $in = [System.IO.File]::OpenRead($partPath[$i])
    try {
      while (($n = $in.Read($buf, 0, $buf.Length)) -gt 0) { $fs.Write($buf, 0, $n) }
    } finally { $in.Close() }
  }
} finally { $fs.Close() }

$len = (Get-Item $tmp).Length
if ($len -ne $total) {
  Write-Host ""
  Write-Host ("Size mismatch after assembling: {0} != {1}. Chunks kept, run again." -f $len, $total)
  exit 1
}
if (Test-Path $final) { Remove-Item $final -Force }
Move-Item -Path $tmp -Destination $final -Force
Remove-Item $partsDir -Recurse -Force -ErrorAction SilentlyContinue

$avg = 0
if ($sw.Elapsed.TotalSeconds -gt 0) { $avg = $total / $sw.Elapsed.TotalSeconds }

Write-Host (" done, elapsed {0:mm\:ss}" -f $sw.Elapsed)
Write-Host ""
Write-Host "File     : $final"
Write-Host ("Size     : {0:N0} bytes ({1:N2} GiB)" -f $len, ($len / 1GB))
Write-Host ("Average  : {0:N2} MB/s" -f ($avg / 1MB))
