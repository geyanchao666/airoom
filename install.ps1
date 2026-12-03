#requires -Version 7.0
# 一键安装：复制 commands/*.md 到 ~/.claude/commands，并检查运行环境。
# 用法:
#   pwsh -File install.ps1
#   pwsh -File install.ps1 -Check
param(
    [string]$SourceDir = $PSScriptRoot,
    [string]$TargetDir = (Join-Path $env:USERPROFILE '.claude\commands'),
    [switch]$Check
)

$ErrorActionPreference = 'Stop'
$SourceDir = (Resolve-Path -LiteralPath $SourceDir -ErrorAction Stop).Path
$commandNames = @('task.md', 'step.md', 'review.md')
$sourceFiles = foreach ($name in $commandNames) { Join-Path $SourceDir (Join-Path 'commands' $name) }
$missing = @($sourceFiles | Where-Object { -not (Test-Path -LiteralPath $_ -PathType Leaf) })
if ($missing.Count -gt 0) { throw ('缺少命令文件：' + ($missing -join ', ')) }

$checks = [ordered]@{
    source = $SourceDir
    target = $TargetDir
    run_loop = Test-Path -LiteralPath (Join-Path $SourceDir 'run_loop.ps1') -PathType Leaf
    audit_gate = Test-Path -LiteralPath (Join-Path $SourceDir 'auditor\audit_gate.ps1') -PathType Leaf
    pwsh = [bool](Get-Command pwsh -ErrorAction SilentlyContinue)
    claude = [bool](Get-Command claude -ErrorAction SilentlyContinue)
    msg = [bool](Get-Command msg.exe -ErrorAction SilentlyContinue)
}
foreach ($key in $checks.Keys) { "$key=$($checks[$key])" }
if (-not $checks.msg) { 'warn=msg.exe 不存在；审计 STOP 仍会响铃并写 AUDIT_STOP，但不会弹本机消息。' }

if ($Check) {
    'install=check_only'
    exit 0
}

if (-not (Test-Path -LiteralPath $TargetDir -PathType Container)) {
    New-Item -ItemType Directory -Path $TargetDir -Force | Out-Null
}
foreach ($name in $commandNames) {
    $src = Join-Path $SourceDir (Join-Path 'commands' $name)
    $dst = Join-Path $TargetDir $name
    Copy-Item -LiteralPath $src -Destination $dst -Force
    $srcHash = (Get-FileHash -LiteralPath $src -Algorithm SHA256).Hash
    $dstHash = (Get-FileHash -LiteralPath $dst -Algorithm SHA256).Hash
    if ($srcHash -ne $dstHash) { throw "复制校验失败：$dst" }
    "installed=$dst"
}
'install=ok'
exit 0
