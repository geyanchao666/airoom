#requires -Version 7.0
# 审计脚本共享的小工具；只定义函数，不执行动作。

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
