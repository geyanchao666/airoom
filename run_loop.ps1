#requires -Version 7.0
# 目标工作台循环：GOAL 是硬契约，STATE/PLAN 是活工作区，EVIDENCE 只追加，外部验证是硬门。
# 每轮由模型自己选下一步；循环只拦三类事：偷改目标、放水验证、覆盖证据。
# 用法: pwsh -File run_loop.ps1 -TaskDir C:\path\to\project [-RequireAuditGate]
# 有 .task/PLAN_SEAL.json 时，每轮验证通过后和交付前自动走独立审计；-RequireAuditGate 要求先封计划。
param(
    [Parameter(Mandatory=$true)][string]$TaskDir,
    [int]$MaxRounds = 12,
    [int]$StaleLimit = 2,
    [string]$Model = "",
    [double]$MaxBudgetUsd = 0,
    [int]$TimeoutSeconds = 300,
    [int]$VerifyTimeoutSeconds = 300,
    [string]$VerifyScript = "",
    [switch]$AckBlocked,
    [switch]$AckGoalChange,
    [switch]$AckVerifyChanges,
    [switch]$AllowDirty,
    [switch]$RequireAuditGate,
    [switch]$SkipAuditGate,
    [double]$AuditBudgetUsd = 0.60
)

$ErrorActionPreference = 'Stop'

try {
    $TaskDir = (Resolve-Path -LiteralPath $TaskDir -ErrorAction Stop).Path
} catch {
    Write-Host "任务目录不存在: $TaskDir" -ForegroundColor Red
    exit 1
}
if (-not (Test-Path -LiteralPath $TaskDir -PathType Container)) {
    Write-Host "不是目录: $TaskDir" -ForegroundColor Red
    exit 1
}
Set-Location $TaskDir

$taskMetaDir       = Join-Path $TaskDir '.task'
$goalPath          = Join-Path $taskMetaDir 'GOAL.md'
$statePath         = Join-Path $taskMetaDir 'STATE.md'
$planPath          = Join-Path $taskMetaDir 'PLAN.md'
$evidencePath      = Join-Path $taskMetaDir 'EVIDENCE.md'
$logPath           = Join-Path $taskMetaDir 'LOOP.log'
$stateFile         = Join-Path $taskMetaDir 'loop-state.json'
$blockedMarker     = Join-Path $taskMetaDir 'BLOCKED'
$goalChangedMarker = Join-Path $taskMetaDir 'GOAL_CHANGED'
$verifyChangedMarker = Join-Path $taskMetaDir 'VERIFY_CHANGED.json'
$rejectedDir       = Join-Path $taskMetaDir 'rejected'
$tasksPath         = Join-Path $TaskDir 'tasks.ps1'
$sealPath          = Join-Path $taskMetaDir 'PLAN_SEAL.json'
$verifyResultPath  = Join-Path $taskMetaDir 'VERIFY_RESULT.txt'
$auditStopPath     = Join-Path $taskMetaDir 'AUDIT_STOP'
$lockPath          = Join-Path $taskMetaDir 'LOOP.lock'
$auditVerdictPath  = Join-Path $taskMetaDir 'AUDIT_VERDICT.json'
$auditGatePath     = Join-Path $PSScriptRoot 'auditor\audit_gate.ps1'
$sealScriptPath    = Join-Path $PSScriptRoot 'auditor\seal_plan.ps1'
$pwshExe           = Join-Path $PSHOME 'pwsh.exe'
if (-not (Test-Path -LiteralPath $pwshExe -PathType Leaf)) { $pwshExe = (Get-Command pwsh -ErrorAction SilentlyContinue).Source }

if (-not (Test-Path -LiteralPath $taskMetaDir)) { New-Item -ItemType Directory -Path $taskMetaDir | Out-Null }
if (-not (Test-Path -LiteralPath $rejectedDir)) { New-Item -ItemType Directory -Path $rejectedDir | Out-Null }

$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
if (-not (Test-Path -LiteralPath $evidencePath -PathType Leaf)) {
    [System.IO.File]::WriteAllText($evidencePath, "# EVIDENCE`n`n只追加，不覆盖。`n", $utf8NoBom)
}

function Write-Log($msg) {
    $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    Write-Host $line
    Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
}

function Test-LockOwnerAlive($info) {
    if ($null -eq $info) { return $false }
    $procId = 0
    if (-not [int]::TryParse([string]$info.pid, [ref]$procId)) { return $false }
    $p = Get-Process -Id $procId -ErrorAction SilentlyContinue
    if ($null -eq $p) { return $false }
    $ticks = 0L
    if (-not [long]::TryParse([string]$info.startedTicks, [ref]$ticks)) { return $false }
    try {
        $delta = [Math]::Abs(($p.StartTime.ToUniversalTime().Ticks - $ticks) / [TimeSpan]::TicksPerSecond)
        return ($delta -lt 2)
    } catch {
        return $true
    }
}

function Enter-LoopLock {
    for ($i = 0; $i -lt 2; $i++) {
        try {
            $fs = [System.IO.File]::Open($lockPath, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            try {
                $info = [ordered]@{
                    pid = $PID
                    startedTicks = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
                    task = $TaskDir
                }
                $bytes = [System.Text.Encoding]::UTF8.GetBytes(($info | ConvertTo-Json -Compress))
                $fs.Write($bytes, 0, $bytes.Length)
            } finally { $fs.Dispose() }
            return $true
        } catch [System.IO.IOException] {
            $existing = $null
            try { $existing = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable } catch { }
            if (Test-LockOwnerAlive $existing) {
                Write-Host ("已有循环在运行（PID {0}）。不要同时跑两个循环。" -f $existing.pid) -ForegroundColor Red
                return $false
            }
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
            if (-not (Test-Path -LiteralPath $lockPath)) { continue }
            Write-Host '无法清理旧的 LOOP.lock，请手工检查。' -ForegroundColor Red
            return $false
        }
    }
    return $false
}

function Exit-LoopLock {
    try {
        if (-not (Test-Path -LiteralPath $lockPath -PathType Leaf)) { return }
        $info = Get-Content -LiteralPath $lockPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ([string]$info.pid -eq [string]$PID) {
            Remove-Item -LiteralPath $lockPath -Force -ErrorAction SilentlyContinue
        }
    } catch { }
}

function Get-Sha256([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return $null }
    return (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash
}

function Read-Text([string]$path) {
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) { return '' }
    return [System.IO.File]::ReadAllText($path, [System.Text.Encoding]::UTF8)
}

function Write-TextAtomic([string]$path, [string]$text) {
    $tmp = $path + '.tmp.' + [guid]::NewGuid().ToString('N')
    [System.IO.File]::WriteAllText($tmp, $text, $utf8NoBom)
    [System.IO.File]::Move($tmp, $path, $true)
}

function Get-NormalizedText([string]$text) {
    if ($null -eq $text) { return '' }
    return (($text -replace "`r`n", "`n") -replace "`r", "`n")
}

function Remove-FencedBlocks([string]$text) {
    return [regex]::Replace($text, '(?ms)^\s*(```|~~~)[^\n]*\n.*?^\s*\1\s*$', '')
}

# ---------- 工作区 ----------
function Get-DirtyWorktree {
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if ($null -eq $gitCmd) { return $null }
    $inside = & git -C $TaskDir rev-parse --is-inside-work-tree 2>$null
    if ($LASTEXITCODE -ne 0 -or (([string]$inside).Trim() -ne 'true')) { return $null }
    & git -C $TaskDir rev-parse --verify HEAD 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        return [pscustomobject]@{ Checked = $true; Dirty = @(); NoCommits = $true }
    }
    $lines = @(& git -C $TaskDir status --porcelain 2>$null)
    if ($LASTEXITCODE -ne 0) { return $null }
    $dirty = @()
    foreach ($line in $lines) {
        if (-not $line -or $line.Length -lt 4) { continue }
        $rel = $line.Substring(3).Trim()
        if ($rel -match '^\.task[/\\]') { continue }
        $dirty += $rel
    }
    return [pscustomobject]@{ Checked = $true; Dirty = @($dirty); NoCommits = $false }
}

# ---------- GOAL ----------
function Get-GoalSignals([string]$text) {
    $ids = @()
    foreach ($m in [regex]::Matches($text, '(?m)^\s*[-*]?\s*(S\d+)\s*[:：]')) {
        $ids += $m.Groups[1].Value
    }
    return @($ids | Select-Object -Unique)
}

function Get-Marker([string]$text, [string]$name) {
    $inFence = $false
    foreach ($line in ($text -split "`r?`n")) {
        if ($line -match '^\s*(```|~~~)') { $inFence = -not $inFence; continue }
        if ($inFence) { continue }
        $m = [regex]::Match($line, ('^\s*[-*]?\s*' + [regex]::Escape($name) + '\s*[:：]\s*(.+)$'), [System.Text.RegularExpressions.RegexOptions]::IgnoreCase)
        if ($m.Success) { return $m.Groups[1].Value.Trim() }
    }
    return $null
}

# ---------- 验证清单 ----------
$verifyMode = ''
$verifyPath = ''
if ($VerifyScript) {
    $candidate = if ([System.IO.Path]::IsPathRooted($VerifyScript)) { $VerifyScript } else { Join-Path $TaskDir $VerifyScript }
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        $verifyMode = 'script'
        $verifyPath = (Resolve-Path -LiteralPath $candidate).Path
    }
} elseif (Test-Path -LiteralPath (Join-Path $taskMetaDir 'verify.ps1') -PathType Leaf) {
    $verifyMode = 'script'
    $verifyPath = Join-Path $taskMetaDir 'verify.ps1'
} elseif (Test-Path -LiteralPath $tasksPath -PathType Leaf) {
    $verifyMode = 'tasks'
    $verifyPath = $tasksPath
}

function Get-ProjectFiles([string]$dir) {
    $items = @(Get-ChildItem -LiteralPath $dir -Force -ErrorAction SilentlyContinue)
    foreach ($item in $items) {
        if ($item.PSIsContainer) {
            if (($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
            if ($item.Name -in @('.git','node_modules','.venv','venv','env','__pycache__','.pytest_cache','dist','build','.task','.next','.nuxt','.cache','coverage','target','bin','obj','.gradle','.idea','.vscode')) { continue }
            Get-ProjectFiles $item.FullName
        } else { $item }
    }
}

function Get-VerifyManifest {
    $m = @{}
    if (Test-Path -LiteralPath $tasksPath -PathType Leaf) {
        $m['tasks.ps1'] = Get-Sha256 $tasksPath
    }
    if ($verifyMode -eq 'script') {
        $rel = $null
        try { $rel = [System.IO.Path]::GetRelativePath($TaskDir, $verifyPath) } catch { $rel = $verifyPath }
        $m[$rel.Replace('\', '/')] = Get-Sha256 $verifyPath
    }
    foreach ($f in @(Get-ProjectFiles $TaskDir)) {
        $rel = $null
        try { $rel = [System.IO.Path]::GetRelativePath($TaskDir, $f.FullName) } catch { $rel = $f.FullName }
        $rel = $rel.Replace('\', '/')
        $isTestDir = ($rel -match '(?i)(^|/)(tests?|__tests__)/')
        $isTestFile = ($f.Name -match '(?i)^(test_.*\.py|.*_test\.py|.*_test\.go|.*_test\.rb|.*_spec\.rb|.*\.(test|spec)\.(js|mjs|cjs|jsx|ts|tsx|mts|cts)|.*\.tests?\.ps1)$') -or
                      ($f.Name -cmatch '^.*Tests?\.(cs|java|kt|php)$')
        $isConftest = $f.Name -eq 'conftest.py'
        $isConfig = ($rel -in @('pytest.ini','tox.ini','setup.cfg','pyproject.toml')) -or
                    ($f.Name -in @('phpunit.xml','phpunit.xml.dist','karma.conf.js')) -or
                    ($f.Name -match '(?i)^(jest|vitest|playwright|cypress)\.config\.[a-z]+$|^\.mocharc\.[a-z]+$')
        if ($isTestDir -or $isTestFile -or $isConftest -or $isConfig) {
            $m[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
        }
    }
    return $m
}

function Compare-Manifest($a, $b) {
    $ak = @($a.Keys); $bk = @($b.Keys)
    if ($ak.Count -ne $bk.Count) { return $false }
    foreach ($k in $ak) {
        if (-not $b.ContainsKey($k)) { return $false }
        if ([string]$a[$k] -ne [string]$b[$k]) { return $false }
    }
    return $true
}

function Get-ChangedManifestFiles($before, $after) {
    $keys = @{}
    foreach ($k in @($before.Keys)) { $keys[[string]$k] = $true }
    foreach ($k in @($after.Keys)) { $keys[[string]$k] = $true }
    $changed = @()
    foreach ($k in @($keys.Keys)) {
        $a = ''; if ($before.ContainsKey($k)) { $a = [string]$before[$k] }
        $b = ''; if ($after.ContainsKey($k)) { $b = [string]$after[$k] }
        if ($a -ne $b) { $changed += $k }
    }
    return @($changed | Sort-Object)
}

# ---------- 状态文件 ----------
function Read-LoopState {
    if (-not (Test-Path -LiteralPath $stateFile -PathType Leaf)) { return $null }
    try {
        $obj = Get-Content -LiteralPath $stateFile -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        if ($null -eq $obj) { return $null }
        if (-not $obj.ContainsKey('goalHash') -or -not $obj.ContainsKey('verifyManifest')) { return $null }
        return $obj
    } catch { return $null }
}

function Write-LoopState($goalHash, $manifest) {
    $obj = [ordered]@{
        version        = 1
        goalHash       = [string]$goalHash
        verifyManifest = $manifest
        updated        = (Get-Date -Format o)
    }
    Write-TextAtomic $stateFile ($obj | ConvertTo-Json -Depth 6)
}

# ---------- EVIDENCE ----------
function Get-EvidenceIds([string]$text) {
    $ids = @()
    foreach ($m in [regex]::Matches($text, '(?m)^\s*[-*]?\s*目标\s*[:：]\s*(.+)$')) {
        foreach ($sm in [regex]::Matches($m.Groups[1].Value, 'S\d+')) { $ids += $sm.Value }
    }
    return @($ids | Select-Object -Unique)
}

function Test-EvidenceBlock([string]$text, $goalIds) {
    $body = Remove-FencedBlocks $text
    $blocks = [regex]::Matches($body, '(?ms)^##\s*行动[^\n]*\n(.*?)(?=^##\s|\z)')
    if ($blocks.Count -eq 0) {
        return [pscustomobject]@{ Ok = $false; Reason = '没有 "## 行动" 块'; Ids = @(); Result = ''; Risk = '' }
    }
    $allIds = @(); $results = @(); $risks = @()
    foreach ($b in $blocks) {
        $blockText = $b.Groups[1].Value
        $ids = @(Get-EvidenceIds $blockText)
        if ($ids.Count -eq 0) {
            return [pscustomobject]@{ Ok = $false; Reason = '行动块没有 "目标：S<id>"'; Ids = @(); Result = ''; Risk = '' }
        }
        foreach ($id in $ids) {
            if ($goalIds -notcontains $id) {
                return [pscustomobject]@{ Ok = $false; Reason = "引用了 GOAL 里不存在的 $id"; Ids = @(); Result = ''; Risk = '' }
            }
        }
        if ($blockText -notmatch '(?m)^\s*[-*]?\s*验证\s*[:：]') {
            return [pscustomobject]@{ Ok = $false; Reason = '行动块没有 "验证：" 内容'; Ids = @(); Result = ''; Risk = '' }
        }
        $rm = [regex]::Match($blockText, '(?m)^\s*[-*]?\s*结果\s*[:：]\s*(PASS|FAIL)')
        if (-not $rm.Success) {
            return [pscustomobject]@{ Ok = $false; Reason = '行动块没有 "结果：PASS/FAIL"'; Ids = @(); Result = ''; Risk = '' }
        }
        $risk = ''
        $rkm = [regex]::Match($blockText, '(?m)^\s*[-*]?\s*风险\s*[:：]\s*([ABC])')
        if ($rkm.Success) { $risk = $rkm.Groups[1].Value }
        $allIds += $ids
        $results += $rm.Groups[1].Value
        $risks += $risk
    }
    if ($results -contains 'FAIL') {
        return [pscustomobject]@{ Ok = $false; Reason = '行动写的是 FAIL'; Ids = @($allIds | Select-Object -Unique); Result = 'FAIL'; Risk = ($risks -join ',') }
    }
    if ($risks -contains 'C') {
        return [pscustomobject]@{ Ok = $false; Reason = '行动标了 C 类，需要人工确认'; Ids = @($allIds | Select-Object -Unique); Result = 'PASS'; Risk = 'C' }
    }
    return [pscustomobject]@{ Ok = $true; Reason = ''; Ids = @($allIds | Select-Object -Unique); Result = 'PASS'; Risk = ($risks -join ',') }
}

# ---------- 外部验证 ----------
function Invoke-Verifier {
    $job = Start-Job -ScriptBlock {
        param($dir, $mode, $path)
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $OutputEncoding = [System.Text.Encoding]::UTF8
        $ErrorActionPreference = 'Continue'
        Set-Location $dir
        try {
            if ($mode -eq 'tasks') {
                $outLines = @(& .\tasks.ps1 test 2>&1)
            } else {
                $outLines = @(& pwsh -NoProfile -File $path 2>&1)
            }
            $ok = $?
            $code = $LASTEXITCODE
            $out = $outLines | Out-String
            $errRecords = @($outLines | Where-Object {
                $_ -is [System.Management.Automation.ErrorRecord] -and $_.FullyQualifiedErrorId -notlike 'NativeCommand*'
            })
            if ($errRecords.Count -gt 0) { $code = 1 }
            elseif ($null -eq $code) { $code = if ($ok) { 0 } else { 1 } }
            elseif (-not $ok -and $code -eq 0) { $code = 1 }
        } catch {
            $out = $_ | Out-String
            $code = 1
        }
        [pscustomobject]@{ Output = $out; Code = [int]$code }
    } -ArgumentList $TaskDir, $verifyMode, $verifyPath
    $finished = if ($VerifyTimeoutSeconds -gt 0) { Wait-Job -Job $job -Timeout $VerifyTimeoutSeconds } else { Wait-Job -Job $job }
    if (-not $finished) {
        Stop-Job -Job $job
        Remove-Job -Job $job -Force
        return [pscustomobject]@{ Ran = $true; Code = 124; Output = "外部验证超时（$VerifyTimeoutSeconds 秒）" }
    }
    $items = @(Receive-Job -Job $job)
    Remove-Job -Job $job -Force
    if ($items.Count -eq 0) { return [pscustomobject]@{ Ran = $true; Code = 1; Output = '外部验证没有返回结果' } }
    $r = $items[-1]
    if ($null -eq $r -or $null -eq $r.Code) { return [pscustomobject]@{ Ran = $true; Code = 1; Output = '外部验证没有返回退出码' } }
    return [pscustomobject]@{ Ran = $true; Code = [int]$r.Code; Output = [string]$r.Output }
}

function Write-VerifyResult($r) {
    if ($r.Code -eq 0) { Write-Log '外部验证：通过'; return }
    Write-Log "外部验证：失败（退出码 $($r.Code)）"
    $tail = [string]$r.Output
    if ($tail.Length -gt 2000) { $tail = $tail.Substring($tail.Length - 2000) }
    Add-Content -LiteralPath $logPath -Value $tail -Encoding UTF8
}

function Write-VerifyResultFile($r) {
    $cmd = if ($verifyMode -eq 'tasks') { 'pwsh -NoProfile -File .\tasks.ps1 test' } else { "pwsh -NoProfile -File $verifyPath" }
    $text = "command: $cmd`nexit_code: $($r.Code)`ntime: $((Get-Date).ToString('o'))`noutput:`n" + [string]$r.Output
    [System.IO.File]::WriteAllText($verifyResultPath, $text, $utf8NoBom)
}

# ---------- 独立审计关卡 ----------
function Invoke-SealCheckRaw {
    $a = @('-NoProfile', '-File', $sealScriptPath, '-TaskDir', $TaskDir, '-Check')
    if ($VerifyScript) { $a += @('-VerifyScript', $VerifyScript) }
    return @(& $pwshExe @a 2>&1)
}

function Invoke-AuditGate([string]$Stage, [string]$Note, [string]$Reason = '', [switch]$GoalChangeAcked) {
    if (-not $auditEnabled) {
        Write-Log "审计关卡跳过（$auditDisabledReason）"
        return 0
    }
    $gateArgs = @(
        '-NoProfile', '-File', $auditGatePath,
        '-TaskDir', $TaskDir,
        '-Stage', $Stage,
        '-StageNote', $Note,
        '-MaxBudgetUsd', $AuditBudgetUsd.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)
    )
    if ($Reason) { $gateArgs += @('-Reason', $Reason) }
    if ($GoalChangeAcked -and $Stage -eq 'plan_change') { $gateArgs += '-AckGoalChange' }
    if ($VerifyScript) { $gateArgs += @('-VerifyScript', $VerifyScript) }
    if ($Stage -in @('step','final')) { $gateArgs += '-SkipVerifier' }
    $out = @(& $pwshExe @gateArgs 2>&1)
    $gateCode = $LASTEXITCODE
    $text = (@($out) | Out-String).TrimEnd()
    if ($text) { Add-Content -LiteralPath $logPath -Value $text -Encoding UTF8 }
    if ($gateCode -eq 2 -and $text) {
        Write-Host '--- 审计员要求修改（原因如下）---' -ForegroundColor Yellow
        Write-Host $text
    }
    Write-Log "审计关卡：stage=$Stage exit=$gateCode"
    return $gateCode
}

function Write-AuditStopText {
    if (Test-Path -LiteralPath $auditStopPath -PathType Leaf) {
        Write-Host ((Get-Content -LiteralPath $auditStopPath -Raw -Encoding UTF8).TrimEnd()) -ForegroundColor Red
    }
}

# ---------- 调模型 ----------
function Invoke-Claude([string]$prompt) {
    $stderrFile = Join-Path ([System.IO.Path]::GetTempPath()) ('claude-stderr-' + [guid]::NewGuid().ToString('N') + '.txt')
    $job = Start-Job -ScriptBlock {
        param($dir, $promptText, $modelName, $budgetUsd, $stderrPath)
        [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
        $OutputEncoding = [System.Text.Encoding]::UTF8
        Set-Location $dir
        $cliArgs = @('-p', $promptText, '--output-format', 'json')
        if ($modelName) { $cliArgs += @('--model', $modelName) }
        if ($budgetUsd -gt 0) { $cliArgs += @('--max-budget-usd', $budgetUsd.ToString([System.Globalization.CultureInfo]::InvariantCulture)) }
        try {
            $out = & claude @cliArgs 2> $stderrPath | Out-String
            $code = $LASTEXITCODE
        } catch {
            $out = $_ | Out-String
            $code = 1
        }
        $stderr = ''
        if (Test-Path -LiteralPath $stderrPath) { $stderr = [System.IO.File]::ReadAllText($stderrPath) }
        [pscustomobject]@{ Output = $out; Code = [int]$code; Stderr = $stderr }
    } -ArgumentList $TaskDir, $prompt, $Model, $MaxBudgetUsd, $stderrFile
    $finished = if ($TimeoutSeconds -gt 0) { Wait-Job -Job $job -Timeout $TimeoutSeconds } else { Wait-Job -Job $job }
    if (-not $finished) {
        Stop-Job -Job $job
        Remove-Job -Job $job -Force
        if (Test-Path -LiteralPath $stderrFile) { Remove-Item -LiteralPath $stderrFile -Force -ErrorAction SilentlyContinue }
        return [pscustomobject]@{ Output = ''; Code = $null; Stderr = ''; TimedOut = $true }
    }
    $items = @(Receive-Job -Job $job)
    Remove-Job -Job $job -Force
    if (Test-Path -LiteralPath $stderrFile) { Remove-Item -LiteralPath $stderrFile -Force -ErrorAction SilentlyContinue }
    if ($items.Count -eq 0) { return [pscustomobject]@{ Output = ''; Code = $null; Stderr = ''; TimedOut = $false } }
    $r = $items[-1]
    return [pscustomobject]@{ Output = [string]$r.Output; Code = $r.Code; Stderr = [string]$r.Stderr; TimedOut = $false }
}

function Convert-ResultJson([string]$text) {
    if (-not $text) { return $null }
    try { return ($text | ConvertFrom-Json) } catch {}
    $lines = @($text -split "`r?`n" | Where-Object { $_.Trim() -and $_.TrimStart().StartsWith('{') })
    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        try { return ($lines[$i] | ConvertFrom-Json) } catch {}
    }
    return $null
}

function Write-GoalChangedMarker([string]$reason) {
    [System.IO.File]::WriteAllText($goalChangedMarker, ((Get-Date -Format o) + "`n" + $reason), $utf8NoBom)
}

function Write-VerifyChangedMarker($changed) {
    $obj = [pscustomobject]@{ changed = @($changed); time = (Get-Date -Format o) }
    [System.IO.File]::WriteAllText($verifyChangedMarker, ($obj | ConvertTo-Json -Depth 4), $utf8NoBom)
}

function Write-BlockedMarker([string]$reason) {
    [System.IO.File]::WriteAllText($blockedMarker, $reason, $utf8NoBom)
}

function Get-DirectionBrief {
    if (-not (Test-Path -LiteralPath $auditVerdictPath -PathType Leaf)) { return '' }
    try {
        $av = Get-Content -LiteralPath $auditVerdictPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $d = [string]$av.direction
        if (-not $d) { return '' }
        $lines = @("上一轮方向裁决：$d")
        foreach ($f in @(
            @('WHY', 'direction_why'),
            @('NEXT', 'direction_next'),
            @('NOT_DO', 'direction_not_do'),
            @('CUT', 'direction_cut'),
            @('USER', 'direction_user')
        )) {
            $v = [string]$av.($f[1])
            if ($v) { $lines += ("- {0}: {1}" -f $f[0], $v) }
        }
        $lines += '执行规则：ADJUST 先按 NEXT 改 PLAN，并在 EVIDENCE 写“计划变更：...”，plan_change 审计通过前不开新行动；PIVOT/STOP 停止等用户；偏离 NEXT/NOT_DO/CUT 必须先写 DIRECTION_DEVIATION: <理由> 并停止。'
        return ($lines -join "`n")
    } catch { return '' }
}

function Invoke-FinalReview {
    $v = Invoke-Verifier
    Write-VerifyResult $v
    Write-VerifyResultFile $v
    if ($v.Code -ne 0) { Write-Log '最终审查：外部验证没过，不能交付。'; return 1 }

    $evidenceBefore = Read-Text $evidencePath
    $prompt = @"
读取 .task/GOAL.md、.task/STATE.md、.task/PLAN.md、.task/EVIDENCE.md。
逐条检查 GOAL 的成功信号 $($goalIds -join ', ')。

对每个成功信号回答：
- EVIDENCE 里有没有真实证据？
- 证据和信号对得上吗？有没有只写“完成”没有输出？
- 计划变更是否合理？有没有降低成功信号、缩小范围？

在 .task/EVIDENCE.md 末尾追加：
## 最终审查
- S1: PASS / FAIL / 无法验证 / 待人工确认 — <证据或缺什么>
- S2: ...
- 结论：可以交付 / 不能交付 / 待人工验收

不要改 GOAL、验证脚本或测试；EVIDENCE 只能追加。
"@
    $call = Invoke-Claude $prompt
    if ($call.TimedOut) { Write-Log "最终审查调用超时（$TimeoutSeconds 秒）。"; return 2 }
    if ($null -eq $call.Code) { Write-Log '最终审查调用没有返回结果。'; return 2 }
    $text = [string]$call.Output
    $resp = Convert-ResultJson $text
    if ($null -ne $resp -and $null -ne $resp.result) { $text = [string]$resp.result }
    if ($text) { Add-Content -LiteralPath $logPath -Value $text -Encoding UTF8 }

    $evidenceAfter = Read-Text $evidencePath
    $beforeNorm = Get-NormalizedText $evidenceBefore
    $afterNorm = Get-NormalizedText $evidenceAfter
    if (-not $afterNorm.StartsWith($beforeNorm, [System.StringComparison]::Ordinal)) {
        Write-Log '最终审查期间 EVIDENCE 被重写/插入；停止。'
        return 2
    }
    $appended = $afterNorm.Substring($beforeNorm.Length)

    if (Get-Marker $appended 'GOAL_CHANGE') { Write-GoalChangedMarker '最终审查提出 GOAL_CHANGE'; return 3 }

    $results = @{}
    foreach ($m in [regex]::Matches($appended, '(?m)^\s*[-*]?\s*(S\d+)\s*[:：]\s*(PASS|FAIL|无法验证|待人工确认)')) {
        $results[$m.Groups[1].Value] = $m.Groups[2].Value
    }
    $missing = @($goalIds | Where-Object { -not $results.ContainsKey($_) })
    if ($missing.Count -gt 0) {
        Write-Log ('最终审查缺少成功信号判定: ' + ($missing -join ', '))
        return 2
    }
    $bad = @($goalIds | Where-Object { $results[$_] -in @('FAIL', '无法验证') })
    if ($bad.Count -gt 0) {
        Write-Log ('最终审查未通过: ' + ($bad -join ', '))
        return 1
    }

    $goalNow = Get-Sha256 $goalPath
    if ($goalNow -ne $goalHash) {
        Write-GoalChangedMarker '最终审查期间 GOAL.md 被修改'
        Write-Log 'GOAL.md 在最终审查期间被修改，已写 GOAL_CHANGED。'
        return 3
    }
    $verifyNow = Get-VerifyManifest
    if (-not (Compare-Manifest $verifyManifest $verifyNow)) {
        Write-VerifyChangedMarker (Get-ChangedManifestFiles $verifyManifest $verifyNow)
        Write-Log '验证脚本/测试在最终审查期间被修改，已写 VERIFY_CHANGED。'
        return 2
    }

    $finalAudit = Invoke-AuditGate 'final' '最终审查完成，准备交付'
    if ($finalAudit -eq 3) {
        Write-Log '最终审计 STOP：不能交付，已通知用户。'
        return 3
    }
    if ($finalAudit -ne 0) {
        Write-Log "最终审计未通过（exit $finalAudit）：不能交付，见 .task/AUDIT_VERDICT.json。"
        return 2
    }

    Write-Log '最终审查通过；人工验收待确认。'
    return 0
}

# ---------- 启动 ----------
if (-not (Test-Path -LiteralPath $goalPath -PathType Leaf)) {
    Write-Host '缺少 .task/GOAL.md —— 请先运行 /task <任务描述>' -ForegroundColor Red
    exit 2
}
if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) {
    Write-Host '缺少 .task/STATE.md —— 请先运行 /task <任务描述>' -ForegroundColor Red
    exit 2
}
if (-not (Test-Path -LiteralPath $planPath -PathType Leaf)) {
    Write-Host '缺少 .task/PLAN.md —— 请先运行 /task <任务描述>' -ForegroundColor Red
    exit 2
}

$goalText = Read-Text $goalPath
$goalIds = @(Get-GoalSignals $goalText)
if ($goalIds.Count -eq 0) {
    Write-Host 'GOAL.md 没有 S1..Sn 成功信号，无法逐条验收。请先在 GOAL 里编号。' -ForegroundColor Red
    exit 2
}

if (-not $verifyMode) {
    if ($VerifyScript) {
        Write-Host "指定的验证脚本不存在: $VerifyScript" -ForegroundColor Red
    } else {
        Write-Host '没有外部验证入口：请补 .task/verify.ps1、tasks.ps1，或用 -VerifyScript 指定。' -ForegroundColor Red
    }
    exit 2
}

if ($MaxRounds -le 0) { Write-Host '-MaxRounds 必须大于 0。' -ForegroundColor Red; exit 1 }
if ($StaleLimit -le 0) { Write-Host '-StaleLimit 必须大于 0。' -ForegroundColor Red; exit 1 }

if ($AckBlocked) {
    if (Test-Path -LiteralPath $blockedMarker -PathType Leaf) {
        $content = Get-Content -LiteralPath $blockedMarker -Raw -Encoding UTF8
        Remove-Item -LiteralPath $blockedMarker -Force
        Write-Log ('已清除 BLOCKED 标记。原因: ' + ([string]$content).Trim())
    } else {
        Write-Log '没有 .task/BLOCKED 标记，无需 ack。'
    }
}
if (Test-Path -LiteralPath $blockedMarker -PathType Leaf) {
    Write-Host '存在 .task/BLOCKED；处理完后加 -AckBlocked 再运行。' -ForegroundColor Red
    Write-Host ('原因: ' + (Get-Content -LiteralPath $blockedMarker -Raw -Encoding UTF8).Trim()) -ForegroundColor Red
    exit 1
}
if (Test-Path -LiteralPath $auditStopPath -PathType Leaf) {
    Write-Host '存在 .task/AUDIT_STOP：审计员已要求停止并联系用户。' -ForegroundColor Red
    Write-Host ((Get-Content -LiteralPath $auditStopPath -Raw -Encoding UTF8).Trim()) -ForegroundColor Red
    Write-Host '处理完审计 STOP 后再运行；不要直接删标记绕过。' -ForegroundColor Yellow
    exit 3
}

if (-not (Enter-LoopLock)) { exit 1 }
try {

$worktree = Get-DirtyWorktree
if ($null -eq $worktree) {
    Write-Log '非 git 仓库或没有 git，跳过工作区脏检查。'
} elseif ($worktree.NoCommits) {
    Write-Log '仓库还没有提交，跳过工作区脏检查。'
} elseif ($worktree.Dirty.Count -gt 0) {
    Write-Log ('工作区有未提交改动（已忽略 .task/）: ' + ($worktree.Dirty -join ', '))
    if (-not $AllowDirty) {
        Write-Host '工作区有未提交改动，循环拒绝启动：' -ForegroundColor Red
        foreach ($f in $worktree.Dirty) { Write-Host ('  ' + $f) -ForegroundColor Red }
        Write-Host '先提交/暂存/撤销这些改动，或加 -AllowDirty 强制运行。' -ForegroundColor Yellow
        exit 1
    }
    Write-Log '已按 -AllowDirty 继续。'
}

$goalHash = Get-Sha256 $goalPath
$verifyManifest = Get-VerifyManifest
$loopState = Read-LoopState
if ($null -eq $loopState) {
    if ((Test-Path -LiteralPath $goalChangedMarker) -or (Test-Path -LiteralPath $verifyChangedMarker)) {
        Write-Host 'loop-state.json 缺失或不可读，且存在变更标记；请人工检查后清理标记再运行。' -ForegroundColor Red
        exit 2
    }
    Write-LoopState $goalHash $verifyManifest
    $loopState = Read-LoopState
    if ($null -eq $loopState) { Write-Host '无法创建 loop-state.json。' -ForegroundColor Red; exit 2 }
    Write-Log '已创建 loop-state.json（首次运行）。'
}

# GOAL 门
$goalAckForSeal = [bool]$AckGoalChange
if ($AckGoalChange) {
    $needUpdate = (Test-Path -LiteralPath $goalChangedMarker) -or ([string]$loopState.goalHash -ne [string]$goalHash)
    if ($needUpdate) {
        $loopState.goalHash = [string]$goalHash
        Write-LoopState $loopState.goalHash $loopState.verifyManifest
        if (Test-Path -LiteralPath $goalChangedMarker) { Remove-Item -LiteralPath $goalChangedMarker -Force }
        Write-Log '已接受当前 GOAL（-AckGoalChange）。'
    } else {
        Write-Log 'GOAL 与上次一致，-AckGoalChange 无需更新。'
    }
} else {
    if (Test-Path -LiteralPath $goalChangedMarker) {
        Write-Log '存在 GOAL_CHANGED 标记；确认目标变更后加 -AckGoalChange。'
        exit 3
    }
    if ([string]$loopState.goalHash -ne [string]$goalHash) {
        Write-GoalChangedMarker 'GOAL.md 与上次运行不一致'
        Write-Log 'GOAL.md 与上次运行不一致；已写 GOAL_CHANGED，停止。确认后加 -AckGoalChange。'
        exit 3
    }
}

# 验证门
if ($AckVerifyChanges) {
    $needUpdate = (Test-Path -LiteralPath $verifyChangedMarker) -or (-not (Compare-Manifest $loopState.verifyManifest $verifyManifest))
    if ($needUpdate) {
        $loopState.verifyManifest = $verifyManifest
        Write-LoopState $loopState.goalHash $loopState.verifyManifest
        if (Test-Path -LiteralPath $verifyChangedMarker) { Remove-Item -LiteralPath $verifyChangedMarker -Force }
        Write-Log '已接受当前验证清单（-AckVerifyChanges）。'
    } else {
        Write-Log '验证清单与上次一致，-AckVerifyChanges 无需更新。'
    }
} else {
    if (Test-Path -LiteralPath $verifyChangedMarker) {
        Write-Log '存在 VERIFY_CHANGED 标记；确认验证变更后加 -AckVerifyChanges。'
        exit 2
    }
    if (-not (Compare-Manifest $loopState.verifyManifest $verifyManifest)) {
        $changed = @(Get-ChangedManifestFiles $loopState.verifyManifest $verifyManifest)
        Write-VerifyChangedMarker $changed
        Write-Log ('验证脚本/测试与上次不一致: ' + ($changed -join ', '))
        Write-Log '确认后加 -AckVerifyChanges。'
        exit 2
    }
}

# 审计门（计划封条）
$auditEnabled = $false
$auditDisabledReason = ''
if ($SkipAuditGate) {
    $auditDisabledReason = '指定了 -SkipAuditGate'
} elseif (-not (Test-Path -LiteralPath $sealPath -PathType Leaf)) {
    $auditDisabledReason = '没有 .task/PLAN_SEAL.json（兼容模式）'
    if ($RequireAuditGate) {
        Write-Host '没有计划封条：先走 /task 的计划门禁（audit_gate -Stage plan -ApprovePlan）。' -ForegroundColor Red
        exit 2
    }
} elseif (-not (Test-Path -LiteralPath $auditGatePath -PathType Leaf) -or -not (Test-Path -LiteralPath $sealScriptPath -PathType Leaf)) {
    Write-Host "有计划封条，但缺少审计脚本：$auditGatePath 或 $sealScriptPath" -ForegroundColor Red
    exit 2
} else {
    $auditEnabled = $true
    $sealRaw = @(Invoke-SealCheckRaw)
    if ($LASTEXITCODE -ne 0) {
        Write-Log '计划封条与当前 GOAL/PLAN/验证入口不一致：先审计计划变更。'
        $pc = Invoke-AuditGate 'plan_change' 'run_loop 启动检测到计划变更' 'PLAN/GOAL/验证入口与封条不一致' -GoalChangeAcked:$goalAckForSeal
        if ($pc -eq 3) {
            Write-Host '审计员 STOP：计划变更被拒绝，不能启动。' -ForegroundColor Red
            Write-AuditStopText
            exit 3
        }
        if ($pc -ne 0) {
            Write-Host '计划变更未获审计批准，不能启动；见 .task/AUDIT_VERDICT.json。' -ForegroundColor Red
            exit 2
        }
        $sealRaw = @(Invoke-SealCheckRaw)
        if ($LASTEXITCODE -ne 0) {
            Write-Host '计划变更审计通过，但封条仍未更新；停止。' -ForegroundColor Red
            exit 2
        }
    }
    Write-Log '计划封条：ok'
}

Write-Log '=== 目标工作台启动 ==='
Write-Log "任务目录: $TaskDir"
Write-Log "成功信号: $($goalIds -join ', ')"
Write-Log "外部验证: $verifyMode ($verifyPath)"
Write-Log "最大轮次: $MaxRounds；连续无进展上限: $StaleLimit"
Write-Log '门禁: GOAL 哈希 / 验证清单哈希 / EVIDENCE 只追加'

# ---------- 主循环 ----------
$stale = 0
$lastVerifyText = '尚未运行'
$lastAuditText = '尚未审计'
if (Test-Path -LiteralPath $auditVerdictPath -PathType Leaf) {
    try {
        $av = Get-Content -LiteralPath $auditVerdictPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ([string]$av.verdict -in @('PASS','CHANGES','STOP')) {
            $lastAuditText = "$([string]$av.verdict)（上次裁决，先读 .task/AUDIT_VERDICT.json）"
        }
    } catch { }
}
for ($round = 1; $round -le $MaxRounds; $round++) {
    $evidenceBefore = Read-Text $evidencePath
    $planBeforeHash = Get-Sha256 $planPath
    Write-Log "----- 第 $round 轮 -----"
    $directionBrief = Get-DirectionBrief

    $prompt = @"
读取 .task/GOAL.md、.task/STATE.md、.task/PLAN.md、.task/EVIDENCE.md。
GOAL 是硬契约；成功信号是 $($goalIds -join ', ')。
$directionBrief
上一轮外部验证：$lastVerifyText。未通过可能是中间状态，继续推进；但写 GOAL_ACHIEVED 前必须通过。
上一轮审计：$lastAuditText。若没有方向裁决且为 CHANGES，先读 .task/AUDIT_VERDICT.json，按 CHANGES/USER 段修正，不要开新行动。

1. 目标自检：目标还是用户要的吗？当前路线还有效吗？有没有更便宜/更简单的方案？有问题写 GOAL_CHANGE 或改 PLAN，不要闷头做。
1b. 涉及外部 API/选型/安装/配置且 STATE 没有「外部信息与来源」的，先用 WebSearch 查官方文档/GitHub/标准（至少 3 个专业来源），把结论和 URL 写进 STATE，再推进。
2. 选最需要推进的 S<id>，做收益最大/风险最低的行动；不要机械做 PLAN 第一条，顺序可以改。
3. 只做一个可验证行动；动手前说清楚要改哪些文件。
4. 运行验证，把真实输出写进 EVIDENCE。
5. 在 .task/EVIDENCE.md 末尾追加行动块：
## 行动 <序号>
- 目标：S<id>
- 做了什么：...
- 验证：<命令 + 真实输出>
- 结果：PASS 或 FAIL
- 目标影响：...
- 新发现：...
- 计划变更：<无 / 见 PLAN 变更记录>
- 风险：A/B/C

规则：
- 不改 .task/GOAL.md；目标有问题写 GOAL_CHANGE: <理由> 并停。
- 不改验证脚本/测试；不改 .task/loop-state.json。
- PLAN 可以改：在“计划变更记录”写原因，并在 EVIDENCE 写“计划变更：...”。
- 做不下去写 BLOCKED: <原因> 并停。
- 所有成功信号达成写 GOAL_ACHIEVED: <证据摘要>。
- EVIDENCE 只能追加，不能覆盖。
"@

    $call = Invoke-Claude $prompt
    if ($call.TimedOut) {
        Write-Log "claude 超时（$TimeoutSeconds 秒），停止。"
        exit 1
    }
    if ($null -eq $call.Code) {
        Write-Log 'claude 调用没有返回结果或退出码，停止。'
        exit 1
    }
    $raw = [string]$call.Output
    $code = [int]$call.Code
    $resp = Convert-ResultJson $raw
    $text = $raw
    if ($null -ne $resp) {
        if ($null -ne $resp.result) { $text = [string]$resp.result }
        if ($resp.total_cost_usd) {
            Write-Log ("成本估算: {0:N4} USD, 轮次: {1}（CLI 估价，第三方模型可能不准）" -f $resp.total_cost_usd, $resp.num_turns)
        }
        if ($resp.is_error) { Write-Log ("claude 报告 is_error: {0}" -f $resp.subtype) }
    } else {
        Write-Log '警告：claude 输出不是可解析的 JSON，按原始文本记录。'
    }
    if ($text) { Add-Content -LiteralPath $logPath -Value $text -Encoding UTF8 }
    if ($code -ne 0) {
        Write-Log "claude 调用失败（退出码 $code），停止。"
        exit 1
    }

    $evidenceAfter = Read-Text $evidencePath
    $beforeNorm = Get-NormalizedText $evidenceBefore
    $afterNorm = Get-NormalizedText $evidenceAfter
    if (-not $afterNorm.StartsWith($beforeNorm, [System.StringComparison]::Ordinal)) {
        Write-Log 'EVIDENCE 被整体重写或在前部插入；停止。'
        exit 1
    }
    $appended = $afterNorm.Substring($beforeNorm.Length)

    $goalChange = Get-Marker $appended 'GOAL_CHANGE'
    if ($goalChange) {
        Write-GoalChangedMarker $goalChange
        Write-Log ('模型提出 GOAL_CHANGE: ' + $goalChange)
        Write-Log '已写 GOAL_CHANGED，停止。确认目标后加 -AckGoalChange。'
        exit 3
    }
    $blocked = Get-Marker $appended 'BLOCKED'
    if ($blocked) {
        Write-BlockedMarker $blocked
        Write-Log ('模型报告 BLOCKED: ' + $blocked)
        exit 1
    }
    $deviation = Get-Marker $appended 'DIRECTION_DEVIATION'
    if ($deviation) {
        [System.IO.File]::WriteAllText((Join-Path $taskMetaDir 'DIRECTION_DEVIATION'), ((Get-Date -Format o) + "`n" + $deviation), $utf8NoBom)
        Write-Log ('模型偏离方向裁决: ' + $deviation)
        Write-Log '已停止；先重审方向，确认后再继续。'
        exit 1
    }

    # GOAL/验证在模型调用期间不能被改
    $goalNow = Get-Sha256 $goalPath
    if ($goalNow -ne $goalHash) {
        Write-GoalChangedMarker 'GOAL.md 在本轮被修改'
        Write-Log 'GOAL.md 在本轮被修改；已写 GOAL_CHANGED，停止。'
        exit 3
    }
    $verifyNow = Get-VerifyManifest
    if (-not (Compare-Manifest $verifyManifest $verifyNow)) {
        Write-VerifyChangedMarker (Get-ChangedManifestFiles $verifyManifest $verifyNow)
        Write-Log '验证脚本/测试在本轮被修改；已写 VERIFY_CHANGED，停止。'
        exit 2
    }

    $achieved = Get-Marker $appended 'GOAL_ACHIEVED'
    if ($achieved) {
        Write-Log ('模型声明 GOAL_ACHIEVED: ' + $achieved)
        $final = Invoke-FinalReview
        exit $final
    }

    $check = Test-EvidenceBlock $appended $goalIds
    if (-not $check.Ok) {
        $stale++
        Write-Log ('本轮证据不合格：' + $check.Reason + "（连续 $stale 次）")
        if ($stale -ge $StaleLimit) {
            Write-Log "连续 $StaleLimit 轮没有有效进展，停止。"
            exit 1
        }
        continue
    }

    $v = Invoke-Verifier
    Write-VerifyResult $v
    Write-VerifyResultFile $v
    if ($v.Code -ne 0) {
        $lastVerifyText = "未通过（exit $($v.Code)）"
        Write-Log '外部验证未通过（可能是中间状态）；继续推进，写 GOAL_ACHIEVED 前必须通过。'
    } else {
        $lastVerifyText = '通过'
        Write-Log '外部验证通过。'
    }

    $verifyAfter = Get-VerifyManifest
    if (-not (Compare-Manifest $verifyManifest $verifyAfter)) {
        Write-VerifyChangedMarker (Get-ChangedManifestFiles $verifyManifest $verifyAfter)
        Write-Log '外部验证期间验证脚本/测试被修改；已写 VERIFY_CHANGED，停止。'
        exit 2
    }

    $planAfterHash = Get-Sha256 $planPath
    if ($planBeforeHash -ne $planAfterHash -and $appended -notmatch '计划变更\s*[:：]') {
        Write-Log '警告：PLAN 变了，但 EVIDENCE 没写“计划变更：”；/review 会查。'
    }

    if ($v.Code -eq 0 -and $auditEnabled) {
        $auditCode = Invoke-AuditGate 'step' ("第 $round 轮：目标 " + ($check.Ids -join ', ')) ''
        if ($auditCode -eq 4) {
            $sealCheck = @(& $pwshExe -NoProfile -File $sealScriptPath -TaskDir $TaskDir -Check 2>&1)
            if ($LASTEXITCODE -eq 0) {
                Write-Log '阶段审计内部错误（计划封条正常）；停止。'
                exit 2
            }
            Write-Log '阶段审计被计划封条挡住：先审批本轮计划变更。'
            $pc = Invoke-AuditGate 'plan_change' ("第 $round 轮计划变更") ("第 $round 轮 PLAN 与封条不一致：" + ($check.Ids -join ', ')) -GoalChangeAcked:$goalAckForSeal
            if ($pc -eq 3) { Write-Log '审计员 STOP 计划变更；停止。'; Write-AuditStopText; exit 3 }
            if ($pc -ne 0) { Write-Log '计划变更未获审计批准；停止。'; exit 2 }
            $auditCode = Invoke-AuditGate 'step' ("第 $round 轮（计划变更已批准）：目标 " + ($check.Ids -join ', ')) ''
        }
        if ($auditCode -eq 3) {
            Write-Log '阶段审计 STOP：停止，等待用户处理。'
            Write-AuditStopText
            exit 3
        }
        if ($auditCode -eq 2) {
            $lastAuditText = 'CHANGES（读 .task/AUDIT_VERDICT.json 先修正）'
            Write-Log '阶段审计 CHANGES：本轮不算完成；下一轮先按裁决修正。'
            continue
        }
        if ($auditCode -ne 0) {
            Write-Log "阶段审计异常（exit $auditCode）；停止。"
            exit 2
        }
        $lastAuditText = 'PASS'
    } elseif ($v.Code -ne 0) {
        $lastAuditText = '未运行（外部验证未通过）'
    } else {
        $lastAuditText = '未启用'
    }

    $stale = 0
    Write-Log ('本轮有效：目标 ' + ($check.Ids -join ', ') + '；外部验证 ' + $lastVerifyText + '。')
}

Write-Log "达到最大轮次 $MaxRounds，仍未 GOAL_ACHIEVED；停止。可调大 -MaxRounds 或先跑 /review。"
exit 2

} finally {
    Exit-LoopLock
}
