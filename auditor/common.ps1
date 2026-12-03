#requires -Version 7.0
# 审计脚本共享的小工具；只定义函数，不执行动作。

function Get-PwshExe {
    $candidate = Join-Path $PSHOME 'pwsh.exe'
    if (Test-Path -LiteralPath $candidate -PathType Leaf) { return $candidate }
    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    throw '找不到 pwsh（需要 PowerShell 7）。'
}

function Read-Text([string]$path) {
    if (Test-Path -LiteralPath $path -PathType Leaf) {
        return [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
    }
    return ''
}

function Get-Sha([string]$path) {
    try {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
        }
    } catch { }
    return ''
}

function Get-PlanHash([string]$path) {
    try {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            $text = [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
            # 只把行动复选框的状态归一化（[x]/[X] -> [ ]）；行动文本、目标、验证等改动仍会改变哈希。
            $norm = [regex]::Replace($text, '(?m)^(\s*[-*]\s*\[)[ xX](\]\s*A\d+\s*[:：])', '$1 $2')
            $bytes = [System.Text.Encoding]::UTF8.GetBytes($norm)
            $sha = [System.Security.Cryptography.SHA256]::Create()
            try {
                return ([System.BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '')
            } finally {
                $sha.Dispose()
            }
        }
    } catch { }
    return ''
}

function Merge-AuditVerdict([int]$exitCode, [string]$fileVerdict) {
    # 退出码是硬信号：非 0 退出永远不能靠裁决文件升级成 PASS；STOP 也不被降级。
    if ($exitCode -eq 3) { return 'STOP' }
    $fv = ''
    if ($fileVerdict) { $fv = $fileVerdict.Trim().ToUpperInvariant() }
    if ($fv -eq 'STOP') { return 'STOP' }
    if ($fv -eq 'CHANGES') { return 'CHANGES' }
    if ($exitCode -eq 0) { return 'PASS' }
    return 'CHANGES'
}

function Read-SealFile([string]$path) {
    try {
        if (Test-Path -LiteralPath $path -PathType Leaf) {
            return Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        }
    } catch { }
    return $null
}

function Short-Hash([string]$h) {
    if (-not $h) { return '(空)' }
    if ($h.Length -gt 8) { return $h.Substring(0, 8) + '…' }
    return $h
}

function Get-Value($obj, [string]$key) {
    if ($null -eq $obj) { return $null }
    if ($obj -is [System.Collections.IDictionary]) {
        if ($obj.Contains($key)) { return $obj[$key] }
        return $null
    }
    $p = $obj.PSObject.Properties[$key]
    if ($p) { return $p.Value }
    return $null
}

function Resolve-TaskLayout([string]$TaskDir) {
    $resolved = (Resolve-Path -LiteralPath $TaskDir -ErrorAction Stop).Path
    if (Test-Path -LiteralPath (Join-Path $resolved 'GOAL.md') -PathType Leaf) {
        return [pscustomobject]@{ Meta = $resolved; Root = (Split-Path -Parent $resolved) }
    }
    return [pscustomobject]@{ Meta = (Join-Path $resolved '.task'); Root = $resolved }
}
