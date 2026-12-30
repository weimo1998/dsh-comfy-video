#requires -Version 5.1
# 剪映适配器 PowerShell 包装：原样转发全部参数给 jy.py。
# 用法示例：
#   .\jy.ps1 probe --probe-mcp
#   .\jy.ps1 drafts --query "12月28日"
#   .\jy.ps1 export --project-id <id> --title smoke --output-dir <dir> --confirm --open
# 说明：stdout 最后一行是单个 ASCII 转义 JSON，退出码原样透传。
$ErrorActionPreference = 'Stop'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$py = $env:JY_PYTHON
if (-not $py) {
    $cmd = Get-Command python -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $py = $cmd.Source } else { $py = $null }
}
if (-not $py) {
    Write-Output '{"ok":false,"command":"wrapper","error":{"code":"python_not_found","message":"未找到 Python；请设置 JY_PYTHON 或安装 Python 3.10+。"}}'
    exit 1
}
$env:PYTHONUTF8 = '1'
& $py (Join-Path $scriptDir 'jy.py') @args
exit $LASTEXITCODE
