#requires -Version 7.0
# 统一审计关卡：宿主先跑验证 -> 生成审计包 -> 独立只读审计 -> 处理裁决。
# 用法:
#   pwsh -NoProfile -File audit_gate.ps1 -TaskDir <项目根> -Stage plan -ApprovePlan
#   pwsh -NoProfile -File audit_gate.ps1 -TaskDir <项目根> -Stage step -StageNote "A1 完成" -VerifierCommand "python -m pytest -q tests/test_x.py -k a1"
#   pwsh -NoProfile -File audit_gate.ps1 -TaskDir <项目根> -Stage final -StageNote "准备交付"
#   pwsh -NoProfile -File audit_gate.ps1 -TaskDir <项目根> -Stage plan_change -Reason "执行中发现 X，调整 A3" [-AckGoalChange]
param(
    [Parameter(Mandatory=$true)][string]$TaskDir,
    [Parameter(Mandatory=$true)][ValidateSet('plan','step','final','plan_change')][string]$Stage,
    [string]$StageNote = '',
    [string]$VerifierCommand = '',
    [switch]$SkipVerifier,
    [string]$VerifyScript = '',
    [string]$Reason = '',
    [switch]$ApprovePlan,
    [switch]$AckGoalChange,
    [switch]$NoMemory,
    [switch]$FreshSession,
    [int]$MaxTurns = 6,
    [double]$MaxBudgetUsd = 0.60
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$layout = Resolve-TaskLayout $TaskDir
$meta = $layout.Meta
$root = $layout.Root

$goalPath = Join-Path $meta 'GOAL.md'
$planPath = Join-Path $meta 'PLAN.md'
$statePath = Join-Path $meta 'STATE.md'
$evidencePath = Join-Path $meta 'EVIDENCE.md'
$packPath = Join-Path $meta 'AUDIT_PACK.md'
$sealPath = Join-Path $meta 'PLAN_SEAL.json'
$stagePath = Join-Path $meta 'STAGE.json'
$cyclesPath = Join-Path $meta 'AUDIT_CYCLES.json'
$stopPath = Join-Path $meta 'AUDIT_STOP'
$verifyResultPath = Join-Path $meta 'VERIFY_RESULT.txt'
$verdictPath = Join-Path $meta 'AUDIT_VERDICT.json'
$gateLogPath = Join-Path $meta 'GATE.log'

foreach ($p in @($goalPath, $planPath, $statePath, $evidencePath)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        Write-Output 'gate_status=error'
        Write-Output "缺少必需文件：$p"
        exit 4
    }
}

$buildScript = Join-Path $PSScriptRoot 'build_audit_pack.ps1'
$auditScript = Join-Path $PSScriptRoot 'audit_once.ps1'
$sealScript = Join-Path $PSScriptRoot 'seal_plan.ps1'
foreach ($p in @($buildScript, $auditScript, $sealScript)) {
    if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
        Write-Output 'gate_status=error'
        Write-Output "缺少脚本：$p"
        exit 4
    }
}

$pwshExe = Get-PwshExe

function Write-GateLog([string]$line) {
    Add-Content -LiteralPath $gateLogPath -Value ("[" + (Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + "] " + $line) -Encoding UTF8
}

function Write-AuditReason([string]$text) {
    # 只在拦住任务（CHANGES/STOP）时打印，PASS 保持安静。
    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Output 'audit_reason=(审计未返回原因；看 .task/AUDIT_VERDICT.json)'
        return
    }
    Write-Output 'audit_reason_begin'
    Write-Output $text.Trim()
    Write-Output 'audit_reason_end'
}

function Invoke-SealCheck {
    $a = @('-NoProfile', '-File', $sealScript, '-TaskDir', $root, '-Check')
    if ($VerifyScript) { $a += @('-VerifyScript', $VerifyScript) }
    $raw = & $pwshExe @a 2>&1
    return [pscustomobject]@{
        Exit = $LASTEXITCODE
        Out  = ((@($raw) | Out-String).TrimEnd())
    }
}

function Invoke-SealApprove([string]$approvedBy, [string]$reason) {
    $a = @('-NoProfile', '-File', $sealScript, '-TaskDir', $root, '-Approve', '-ApprovedBy', $approvedBy, '-VerifyScript', $VerifyScript)
    if ($reason) { $a += @('-Reason', $reason) }
    if ($AckGoalChange) { $a += '-AckGoalChange' }
    $raw = & $pwshExe @a 2>&1
    return [pscustomobject]@{
        Exit = $LASTEXITCODE
        Out  = ((@($raw) | Out-String).TrimEnd())
    }
}

# ---------- 计划封条前置检查 ----------
$sealed = $false
if ($Stage -in @('step','final')) {
    $chk = Invoke-SealCheck
    $sealExit = $chk.Exit
    $sealOut = $chk.Out
    if ($sealExit -ne 0) {
        Write-Output 'gate_status=blocked_plan_seal'
        Write-Output $sealOut
        Write-Output '计划未封存或已变更：先走 -Stage plan（用户批准）或 -Stage plan_change（审计员批准）。'
        Write-GateLog "stage=$Stage blocked_plan_seal"
        exit 4
    }
    $sealed = $true
}
if ($Stage -eq 'plan_change') {
    $chk = Invoke-SealCheck
    $sealExit = $chk.Exit
    $sealOut = $chk.Out
    if ($sealExit -eq 0) {
        Write-Output 'gate_status=no_plan_change'
        Write-Output 'PLAN_SEAL.json 与当前 GOAL/PLAN/验证入口一致，没有计划变更需要审计。'
        exit 0
    }
    if ($sealOut -match 'status=missing') {
        Write-Output 'gate_status=blocked_plan_seal'
        Write-Output $sealOut
        Write-Output '计划从未封存：先走 -Stage plan。'
        Write-GateLog "stage=$Stage blocked_plan_seal_missing"
        exit 4
    }
}

if ($Stage -in @('plan','plan_change') -and -not $AckGoalChange) {
    $sealObj = Read-SealFile $sealPath
    $sealedGoal = [string](Get-Value $sealObj 'goalSha256')
    if ($sealedGoal -and $sealedGoal -ne (Get-Sha $goalPath)) {
        Write-Output 'gate_status=blocked_goal_change'
        Write-Output 'GOAL 已变化：需要用户确认后加 -AckGoalChange，才允许审计与重封。'
        Write-GateLog "stage=$Stage blocked_goal_change"
        exit 4
    }
}

# ---------- 宿主先跑验证（step/final），或复用 run_loop 已写好的结果 ----------
$verifierRan = $false
$verifierExit = $null
$verifierCmd = ''
if ($Stage -in @('step','final')) {
    $verifierCmd = $VerifierCommand
    if ($SkipVerifier) {
        if (-not (Test-Path -LiteralPath $verifyResultPath -PathType Leaf)) {
            Write-Output 'gate_status=error'
            Write-Output "指定了 -SkipVerifier，但缺少 .task/VERIFY_RESULT.txt：不能把「没有验证」当成通过。"
            Write-GateLog "stage=$Stage error_skip_verifier_no_result"
            exit 4
        }
        $vrText = Read-Text $verifyResultPath
        $m = [regex]::Match($vrText, '(?m)^exit_code:\s*(-?\d+)')
        if ($m.Success) { $verifierExit = [int]$m.Groups[1].Value }
        $verifierRan = $false
        Write-Output "verifier_skipped=1 verifier_exit_from_file=$verifierExit source=.task/VERIFY_RESULT.txt"
    } else {
        if (-not $verifierCmd) {
            if ($VerifyScript) {
                $cand = if ([System.IO.Path]::IsPathRooted($VerifyScript)) { $VerifyScript } else { Join-Path $root $VerifyScript }
                if (Test-Path -LiteralPath $cand -PathType Leaf) {
                    $verifierCmd = 'pwsh -NoProfile -File "' + $cand + '"'
                } else {
                    Write-Output 'gate_status=error'
                    Write-Output "指定的验证脚本不存在：$cand"
                    Write-GateLog "stage=$Stage error_no_verifier"
                    exit 4
                }
            } elseif (Test-Path -LiteralPath (Join-Path $meta 'verify.ps1') -PathType Leaf) {
                $verifierCmd = 'pwsh -NoProfile -File .task/verify.ps1'
            } elseif (Test-Path -LiteralPath (Join-Path $root 'tasks.ps1') -PathType Leaf) {
                $verifierCmd = 'pwsh -NoProfile -File .\tasks.ps1 test'
            } else {
                Write-Output 'gate_status=error'
                Write-Output '找不到外部验证入口：补 .task/verify.ps1 或 tasks.ps1，或用 -VerifierCommand / -VerifyScript 指定。'
                Write-GateLog "stage=$Stage error_no_verifier"
                exit 4
            }
        }
        $verifierRan = $true
        $verifierExit = 0
        $vout = @()
        Push-Location $root
        try {
            $vout = @(& $pwshExe -NoProfile -Command $verifierCmd 2>&1)
            if ($null -ne $LASTEXITCODE) { $verifierExit = $LASTEXITCODE }
        } catch {
            $vout = @([string]$_.Exception.Message)
            $verifierExit = 1
        } finally {
            Pop-Location
        }
        $vtext = "command: $verifierCmd`nexit_code: $verifierExit`ntime: $((Get-Date).ToString('o'))`noutput:`n" + (($vout | Out-String).TrimEnd())
        [System.IO.File]::WriteAllText($verifyResultPath, $vtext, [System.Text.UTF8Encoding]::new($false))
        Write-Output "verifier_exit=$verifierExit"
    }
}

# ---------- 生成审计包 ----------
$buildArgs = @('-NoProfile', '-File', $buildScript, '-TaskDir', $root, '-Stage', $Stage, '-StageNote', $StageNote)
if ($VerifyScript) { $buildArgs += @('-VerifyScript', $VerifyScript) }
$buildRaw = & $pwshExe @buildArgs 2>&1
$buildExit = $LASTEXITCODE
$buildOut = (@($buildRaw) | Out-String).TrimEnd()
Write-Output $buildOut
if ($buildExit -ne 0) {
    Write-Output 'gate_status=error_build_pack'
    Write-GateLog "stage=$Stage error_build_pack"
    exit 4
}
$packHash = Get-Sha $packPath

# ---------- 独立审计 ----------
$auditArgs = @(
    '-NoProfile', '-File', $auditScript,
    '-TaskDir', $root,
    '-Stage', $Stage,
    '-PackPath', $packPath,
    '-MaxTurns', "$MaxTurns",
    '-MaxBudgetUsd', $MaxBudgetUsd.ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture)
)
if ($NoMemory) { $auditArgs += '-NoMemory' }
if ($FreshSession) { $auditArgs += '-FreshSession' }

Remove-Item -LiteralPath $verdictPath -Force -ErrorAction SilentlyContinue

$auditExit = 0
try {
    & $pwshExe @auditArgs
    $auditExit = $LASTEXITCODE
} catch {
    $auditExit = 4
    Write-Output "审计进程异常：$($_.Exception.Message)"
}

$auditText = ''
$fileVerdict = ''
if (Test-Path -LiteralPath $verdictPath -PathType Leaf) {
    try {
        $av = Get-Content -LiteralPath $verdictPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        $fileVerdict = [string](Get-Value $av 'verdict')
        $auditText = [string](Get-Value $av 'text')
    } catch { }
}
$verdict = Merge-AuditVerdict $auditExit $fileVerdict

# ---------- CHANGES 次数限制 ----------
$cycles = @{}
if (Test-Path -LiteralPath $cyclesPath -PathType Leaf) {
    try { $cycles = Get-Content -LiteralPath $cyclesPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable }
    catch { $cycles = @{} }
}
$prevChanges = 0
if ($cycles.ContainsKey($Stage)) {
    $prevChanges = [int](Get-Value $cycles[$Stage] 'changes')
}
if ($verdict -eq 'CHANGES') {
    $prevChanges++
    if ($prevChanges -gt 2 -and $verdict -ne 'STOP') {
        $verdict = 'STOP'
        $auditText = "同一阶段连续 CHANGES 超过 2 次，升级为 STOP。`n" + $auditText
    }
} elseif ($verdict -eq 'PASS') {
    $prevChanges = 0
}
$cycles[$Stage] = [ordered]@{
    changes = $prevChanges
    lastVerdict = $verdict
    updated = (Get-Date).ToString('o')
}
[System.IO.File]::WriteAllText($cyclesPath, ($cycles | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))

# ---------- PASS 后封存计划 ----------
$sealAfter = ''
if ($verdict -eq 'PASS' -and $Stage -eq 'plan' -and $ApprovePlan) {
    $sr = Invoke-SealApprove 'user' ''
    $sealAfter = $sr.Out
    Write-Output $sealAfter
    if ($sr.Exit -ne 0) {
        Write-Output 'gate_status=seal_failed'
        Write-GateLog "stage=$Stage seal_failed"
        exit 4
    }
    $sealed = $true
}
if ($verdict -eq 'PASS' -and $Stage -eq 'plan_change') {
    $sr = Invoke-SealApprove 'auditor' $Reason
    $sealAfter = $sr.Out
    Write-Output $sealAfter
    if ($sr.Exit -ne 0) {
        Write-Output 'gate_status=seal_failed'
        Write-GateLog "stage=$Stage seal_failed"
        exit 4
    }
    $sealed = $true
}

# ---------- 记录阶段状态 ----------
$stageRecord = [ordered]@{
    stage = $Stage
    note = $StageNote
    verdict = $verdict
    time = (Get-Date).ToString('o')
    verifier_ran = $verifierRan
    verifier_command = $verifierCmd
    verifier_exit = $verifierExit
    pack_sha256 = $packHash
    sealed = $sealed
    changes = $prevChanges
}
[System.IO.File]::WriteAllText($stagePath, ($stageRecord | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))

# ---------- STOP / CHANGES / PASS ----------
if ($verdict -eq 'STOP') {
    $stopText = "time=$((Get-Date).ToString('o'))`nstage=$Stage`n$auditText`n"
    [System.IO.File]::WriteAllText($stopPath, $stopText, [System.Text.UTF8Encoding]::new($false))
    Write-Output 'gate_status=stop'
    Write-AuditReason $auditText
    Write-GateLog "stage=$Stage verdict=STOP audit_exit=$auditExit"
    try { [System.Media.SystemSounds]::Exclamation.Play() } catch { }
    try { & msg.exe * "Claude 审计 STOP：$Stage。详见 .task\AUDIT_VERDICT.json" 2>$null | Out-Null } catch { }
    exit 3
}

if ($verdict -eq 'CHANGES') {
    Write-Output 'gate_status=changes'
    Write-AuditReason $auditText
    Write-GateLog "stage=$Stage verdict=CHANGES audit_exit=$auditExit changes=$prevChanges"
    exit 2
}

Remove-Item -LiteralPath $stopPath -Force -ErrorAction SilentlyContinue
Write-Output 'gate_status=pass'
Write-GateLog "stage=$Stage verdict=PASS audit_exit=$auditExit verifier_exit=$verifierExit sealed=$sealed"
exit 0
