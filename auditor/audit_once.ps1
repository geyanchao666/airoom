#requires -Version 7.0
# 单次审计：只读 Claude 审计会话，输出 PASS/CHANGES/STOP。
# 会话生命周期：首轮 --session-id 建会话；之后 --resume 复用；20 阶段滚动；失败退回新会话。
# 用法: pwsh -File audit_once.ps1 -TaskDir <项目> -Stage plan|step|final|plan_change -PackPath <审计包>
param(
    [Parameter(Mandatory=$true)][string]$TaskDir,
    [Parameter(Mandatory=$true)][string]$Stage,
    [Parameter(Mandatory=$true)][string]$PackPath,
    [string]$CharterPath = (Join-Path $PSScriptRoot 'AUDITOR_CHARTER.md'),
    [int]$MaxTurns = 6,
    [double]$MaxBudgetUsd = 0.60,
    [int]$SessionMaxStages = 20,
    [switch]$NoMemory,
    [switch]$FreshSession
)

$ErrorActionPreference = 'Stop'

$TaskDir = (Resolve-Path -LiteralPath $TaskDir -ErrorAction Stop).Path
$PackPath = (Resolve-Path -LiteralPath $PackPath -ErrorAction Stop).Path
$CharterPath = (Resolve-Path -LiteralPath $CharterPath -ErrorAction Stop).Path

$taskMeta = Join-Path $TaskDir '.task'
if (-not (Test-Path -LiteralPath $taskMeta -PathType Container)) {
    New-Item -ItemType Directory -Path $taskMeta | Out-Null
}

# ---------- 审计包与记忆 ----------
$pack = [System.IO.File]::ReadAllText($PackPath, [System.Text.Encoding]::UTF8)
$memoryPath = Join-Path $taskMeta 'AUDIT_MEMORY.md'
$memory = ''
if (-not $NoMemory -and (Test-Path -LiteralPath $memoryPath -PathType Leaf)) {
    $memory = [System.IO.File]::ReadAllText($memoryPath, [System.Text.Encoding]::UTF8)
    if ($memory.Length -gt 6000) { $memory = $memory.Substring($memory.Length - 6000) }
}

# ---------- 会话状态 ----------
$sessionPath = Join-Path $taskMeta 'AUDIT_SESSION.json'
$sessionState = $null
if (Test-Path -LiteralPath $sessionPath -PathType Leaf) {
    try { $sessionState = Get-Content -LiteralPath $sessionPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable }
    catch { $sessionState = $null }
}
$resume = $false
$sessionId = ''
$stageCount = 0
if (-not $FreshSession -and $sessionState) {
    $sid = [string]$sessionState['sessionId']
    if ($sessionState.ContainsKey('stages')) { $stageCount = [int]$sessionState['stages'] }
    if ($sid -and $stageCount -lt $SessionMaxStages) {
        $sessionId = $sid
        $resume = $true
    }
}
if (-not $sessionId) { $sessionId = [guid]::NewGuid().ToString() }

# ---------- 提示与 CLI 参数 ----------
$instruction = '请按章程裁决。只输出裁决，不要执行任何命令，不要修改文件。审计包已经包含所需信息；除非发现具体矛盾，否则不要读文件；最多 3 次工具调用。'

function New-Prompt([bool]$isResume) {
    $head = "审计阶段: $Stage`n任务目录: $TaskDir`n"
    if ($isResume) {
        return $head + "`n## 本次审计包（增量）`n" + $pack + "`n`n" + $instruction
    }
    return $head + "`n## 上次审计记忆（如有）`n" + $memory + "`n`n## 本次审计包`n" + $pack + "`n`n" + $instruction
}

function New-CliArgs([string]$promptText, [bool]$isResume, [string]$sid) {
    $cliArgs = @(
        '-p', $promptText,
        '--tools', 'Read,Glob,Grep,WebSearch',
        '--disallowedTools', 'mcp__*',
        '--append-system-prompt-file', $CharterPath,
        '--output-format', 'json',
        '--max-turns', "$MaxTurns",
        '--permission-mode', 'bypassPermissions'
    )
    if ($isResume -and $sid) { $cliArgs += @('--resume', $sid) }
    elseif (-not $isResume -and $sid) { $cliArgs += @('--session-id', $sid) }
    if ($MaxBudgetUsd -gt 0) {
        $cliArgs += @('--max-budget-usd', $MaxBudgetUsd.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture))
    }
    return $cliArgs
}

# ---------- 调用 ----------
$rawFile = Join-Path $taskMeta 'AUDIT_RAW.json'
$errFile = Join-Path $taskMeta 'AUDIT_STDERR.txt'
$logPath = Join-Path $taskMeta 'AUDIT.log'

function Invoke-ClaudeRaw([string]$promptText, [bool]$isResume, [string]$sid) {
    $cliArgs = New-CliArgs $promptText $isResume $sid
    $out = & claude @cliArgs 2>$errFile | Out-String
    return [pscustomobject]@{ Raw = $out; Exit = $LASTEXITCODE }
}

$start = Get-Date
$raw = ''
$exitCode = 4
$didResume = $resume
Push-Location $TaskDir
$oldThinking = $env:MAX_THINKING_TOKENS
try {
    if (-not $oldThinking) { $env:MAX_THINKING_TOKENS = '0' }

    $run = Invoke-ClaudeRaw (New-Prompt $resume) $resume $sessionId
    $raw = $run.Raw
    $exitCode = $run.Exit

    if ($resume -and ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($raw))) {
        $sessionId = [guid]::NewGuid().ToString()
        $didResume = $false
        Add-Content -LiteralPath $logPath -Value "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] session_resume_failed; new_session=$sessionId" -Encoding UTF8
        $run = Invoke-ClaudeRaw (New-Prompt $false) $false $sessionId
        $raw = $run.Raw
        $exitCode = $run.Exit
    }

    if (-not $didResume -and ($exitCode -ne 0 -or [string]::IsNullOrWhiteSpace($raw))) {
        # 当前 CLI 可能不接受 --session-id：让 CLI 自生成会话，下一轮用返回的 id resume。
        Add-Content -LiteralPath $logPath -Value "[$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))] session_id_flag_failed; retry_without" -Encoding UTF8
        $run = Invoke-ClaudeRaw (New-Prompt $false) $false ''
        $raw = $run.Raw
        $exitCode = $run.Exit
    }
} catch {
    $raw = [string]$_.Exception.Message
    $exitCode = 4
} finally {
    if ($null -eq $oldThinking) {
        Remove-Item Env:\MAX_THINKING_TOKENS -ErrorAction SilentlyContinue
    } else {
        $env:MAX_THINKING_TOKENS = $oldThinking
    }
    Pop-Location
}
$durationMs = [int]((Get-Date) - $start).TotalMilliseconds
[System.IO.File]::WriteAllText($rawFile, [string]$raw, [System.Text.UTF8Encoding]::new($false))

# ---------- 解析结果 ----------
$json = $null
$text = ''
$usage = $null
$modelUsage = $null
$cost = $null
$cliSessionId = ''
try {
    $json = $raw | ConvertFrom-Json
    $text = [string]$json.result
    $usage = $json.usage
    $modelUsage = $json.modelUsage
    $cost = $json.total_cost_usd
    $cliSessionId = [string]$json.session_id
} catch {
    $text = [string]$raw
}
$cliError = ''
if ($json -and $json.is_error) {
    $errDetail = [string]$json.subtype
    if ($json.errors) { $errDetail += ' ' + (@($json.errors) -join '; ') }
    $cliError = "审计未完成：$errDetail"
    $text = $cliError
} elseif (-not $text) {
    $text = [string]$raw
}

$verdict = 'CHANGES'
$parseError = ''
if ($cliError) {
    $parseError = $cliError
} else {
    $pattern = '(?m)^\s*(?:```[a-zA-Z]*\s*)?\*{0,2}VERDICT:\s*\*{0,2}(PASS|CHANGES|STOP)\b'
    $head = (($text -split "`n") | Select-Object -First 12) -join "`n"
    if ($head -match $pattern) {
        $verdict = $Matches[1].ToUpperInvariant()
    } elseif ($text -match $pattern) {
        $verdict = $Matches[1].ToUpperInvariant()
    } else {
        $parseError = '未找到 VERDICT 行；按 CHANGES 处理'
    }
    if ($exitCode -ne 0 -and $verdict -eq 'PASS') {
        $verdict = 'CHANGES'
        $parseError = "CLI 退出码 $exitCode；不采信 PASS"
    }
}

# ---------- 方向裁决 ----------
function Get-DirField([string]$source, [string]$name) {
    $pattern = '(?m)^\s*(?:```[a-zA-Z]*\s*)?\*{0,2}' + [regex]::Escape($name) + '\s*[:：]\s*\*{0,2}(.+)$'
    $m = [regex]::Match($source, $pattern)
    if ($m.Success) { return (($m.Groups[1].Value -replace '\*+$', '').Trim()) }
    return ''
}
$direction = ''
$dirWhy = ''
$dirNext = ''
$dirNotDo = ''
$dirCut = ''
$dirUser = ''
if (-not $cliError) {
    $dm = [regex]::Match($text, '(?m)^\s*(?:```[a-zA-Z]*\s*)?\*{0,2}DIRECTION:\s*\*{0,2}(ON_TRACK|ADJUST|PIVOT|STOP)\b')
    if ($dm.Success) { $direction = $dm.Groups[1].Value.ToUpperInvariant() }
    $dirWhy = Get-DirField $text 'WHY'
    $dirNext = Get-DirField $text 'NEXT'
    $dirNotDo = Get-DirField $text 'NOT_DO'
    $dirCut = Get-DirField $text 'CUT'
    $dirUser = Get-DirField $text 'USER'
}

# 方向与裁决冲突时，按更严的处理；不允许“方向 STOP、裁决 PASS”。
if ($direction -in @('PIVOT','STOP') -and $verdict -ne 'STOP') {
    $verdict = 'STOP'
    if (-not $parseError) { $parseError = "DIRECTION=$direction；裁决按 STOP 处理" }
} elseif ($direction -eq 'ADJUST' -and $verdict -eq 'PASS') {
    $verdict = 'CHANGES'
    if (-not $parseError) { $parseError = 'DIRECTION=ADJUST；裁决按 CHANGES 处理' }
}

# ---------- 会话落盘 ----------
$usedSession = if ($cliSessionId) { $cliSessionId } else { $sessionId }
$newCount = if ($didResume) { $stageCount + 1 } else { 1 }
$now = (Get-Date).ToString('o')
$created = if ($didResume -and $sessionState -and $sessionState['created']) { [string]$sessionState['created'] } else { $now }
$sessionOut = [ordered]@{
    sessionId = $usedSession
    stages = $newCount
    maxStages = $SessionMaxStages
    created = $created
    lastUsed = $now
    lastStage = $Stage
    lastResumed = $didResume
}
[System.IO.File]::WriteAllText($sessionPath, ($sessionOut | ConvertTo-Json -Depth 4), [System.Text.UTF8Encoding]::new($false))

# ---------- 用量 ----------
function Get-UsageStats($usage, $modelUsage) {
    $s = [ordered]@{ input = 0; output = 0; thinking = 0; cacheRead = 0; cacheCreation = 0 }
    $used = $false
    if ($null -ne $modelUsage) {
        $mu = @($modelUsage.PSObject.Properties)
        if ($mu.Count -gt 0) {
            $used = $true
            foreach ($p in $mu) {
                $m = $p.Value
                $s.input += [int]$m.inputTokens
                $s.output += [int]$m.outputTokens
                $s.thinking += [int]$m.thinkingTokens
                $s.cacheRead += [int]$m.cacheReadInputTokens
                $s.cacheCreation += [int]$m.cacheCreationInputTokens
            }
        }
    }
    if (-not $used -and $null -ne $usage) {
        $s.input = [int]$usage.input_tokens
        $s.output = [int]$usage.output_tokens
        $s.cacheRead = [int]$usage.cache_read_input_tokens
        $s.cacheCreation = [int]$usage.cache_creation_input_tokens
    }
    return $s
}
$u = Get-UsageStats $usage $modelUsage

# ---------- 记录与裁决 ----------
$stamp = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
$record = [ordered]@{
    time = $stamp
    stage = $Stage
    verdict = $verdict
    direction = $direction
    direction_why = $dirWhy
    direction_next = $dirNext
    direction_not_do = $dirNotDo
    direction_cut = $dirCut
    direction_user = $dirUser
    exit_code = $exitCode
    duration_ms = $durationMs
    session_id = $usedSession
    session_resumed = $didResume
    session_stage = $newCount
    cost_usd = $cost
    input_tokens = $u.input
    output_tokens = $u.output
    thinking_tokens = $u.thinking
    cache_read = $u.cacheRead
    cache_creation = $u.cacheCreation
    usage = $usage
    model_usage = $modelUsage
    parse_error = $parseError
    text = $text
}
$recordPath = Join-Path $taskMeta 'AUDIT_VERDICT.json'
[System.IO.File]::WriteAllText($recordPath, ($record | ConvertTo-Json -Depth 8), [System.Text.UTF8Encoding]::new($false))

$line = "[$stamp] stage=$Stage verdict=$verdict direction=$direction exit=$exitCode duration=${durationMs}ms session=$usedSession resumed=$didResume session_stage=$newCount cost=$cost input=$($u.input) output=$($u.output) thinking=$($u.thinking) cache_read=$($u.cacheRead) cache_creation=$($u.cacheCreation)"
Add-Content -LiteralPath $logPath -Value $line -Encoding UTF8
Add-Content -LiteralPath $logPath -Value $text -Encoding UTF8
Add-Content -LiteralPath $logPath -Value '' -Encoding UTF8

if (-not $NoMemory) {
    Add-Content -LiteralPath $memoryPath -Value "## $stamp · $Stage · $verdict`n$text`n`n" -Encoding UTF8
    try {
        # 只保留最近 12000 字符；注入侧取最近 6000，避免文件无限增长。
        $memText = [System.IO.File]::ReadAllText($memoryPath, [System.Text.Encoding]::UTF8)
        if ($memText.Length -gt 12000) {
            [System.IO.File]::WriteAllText($memoryPath, $memText.Substring($memText.Length - 12000), [System.Text.UTF8Encoding]::new($false))
        }
    } catch { }
}

Write-Host $line
Write-Host $text
if ($verdict -eq 'PASS') { exit 0 }
if ($verdict -eq 'STOP') { exit 3 }
exit 2
