param(
    [string]$LoopPath = ''
)

$ErrorActionPreference = 'Stop'
if (-not $LoopPath) {
    $LoopPath = Join-Path (Split-Path -Parent $PSScriptRoot) 'run_loop.ps1'
}
if (-not (Test-Path -LiteralPath $LoopPath -PathType Leaf)) {
    Write-Host "找不到 run_loop.ps1: $LoopPath" -ForegroundColor Red
    exit 1
}
$auditorDir = Join-Path (Split-Path -Parent $PSScriptRoot) 'auditor'

$script:pass = 0
$script:fail = 0
function Check([string]$name, [bool]$ok, [string]$detail = '') {
    if ($ok) {
        $script:pass++
        Write-Host "PASS  $name"
    } else {
        $script:fail++
        Write-Host "FAIL  $name  $detail" -ForegroundColor Red
    }
}

function New-TaskFixture([string]$prefix, [string]$name) {
    $root = Join-Path $env:TEMP ($prefix + $name + '-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $proj = Join-Path $root 'proj'
    $meta = Join-Path $proj '.task'
    New-Item -ItemType Directory -Path $meta -Force | Out-Null
    return [pscustomobject]@{ Root = $root; Proj = $proj; Meta = $meta }
}

function Write-FakeClaude([string]$bin, [string]$content) {
    New-Item -ItemType Directory -Path $bin -Force | Out-Null
    $content | Set-Content -LiteralPath (Join-Path $bin 'claude.ps1') -Encoding UTF8
}

function New-Fixture([string]$name, [switch]$NoVerify, [switch]$TasksMode) {
    $fx = New-TaskFixture 'auditv3-' $name
    $proj = $fx.Proj
    $meta = $fx.Meta

    @'
# GOAL
## 成功信号
- S1: fake feature works；验证：pwsh -File .task/verify.ps1
'@ | Set-Content -LiteralPath (Join-Path $proj '.task\GOAL.md') -Encoding UTF8
    '# STATE' | Set-Content -LiteralPath (Join-Path $proj '.task\STATE.md') -Encoding UTF8
    '# PLAN' | Set-Content -LiteralPath (Join-Path $proj '.task\PLAN.md') -Encoding UTF8
    '# EVIDENCE' | Set-Content -LiteralPath (Join-Path $proj '.task\EVIDENCE.md') -Encoding UTF8

    if ($TasksMode) {
        @'
param($cmd)
if ($cmd -eq 'test') { exit 0 }
exit 1
'@ | Set-Content -LiteralPath (Join-Path $proj 'tasks.ps1') -Encoding UTF8
    } elseif (-not $NoVerify) {
        @'
$fail = 0
function Check($name, $ok) { if ($ok) { "PASS $name" } else { "FAIL $name"; $script:fail++ } }
Check 'fake feature' $true
if (Test-Path -LiteralPath (Join-Path $PSScriptRoot 'force-fail')) { exit 1 }
if ($fail -gt 0) { exit 1 }
'@ | Set-Content -LiteralPath (Join-Path $proj '.task\verify.ps1') -Encoding UTF8
    }

    $fake = @'
$mode = 'normal'
$mf = Join-Path (Get-Location) '.task\fake-mode'
if (Test-Path -LiteralPath $mf) { $mode = (Get-Content -LiteralPath $mf -Raw -Encoding UTF8).Trim() }
$ev = Join-Path (Get-Location) '.task\EVIDENCE.md'
$text = if (Test-Path -LiteralPath $ev) { Get-Content -LiteralPath $ev -Raw -Encoding UTF8 } else { '' }
$action = "`n## 行动 1`n- 目标：S1`n- 做了什么：fake`n- 验证：fake ok`n- 结果：PASS`n- 目标影响：S1 前进`n- 新发现：无`n- 计划变更：无`n- 风险：A"
$reviewPass = "`n## 最终审查`n- S1: PASS — fake`n- 结论：可以交付"
$reviewFail = "`n## 最终审查`n- S1: FAIL — fake`n- 结论：不能交付"
$reviewMissing = "`n## 最终审查`n- 结论：待人工验收"
switch ($mode) {
  'blocked' { Add-Content -LiteralPath $ev -Value "`nBLOCKED: fake blocked" -Encoding UTF8 }
  'goalchange' { Add-Content -LiteralPath $ev -Value "`nGOAL_CHANGE: fake change" -Encoding UTF8 }
  'noevidence' { }
  'badevidence' { Add-Content -LiteralPath $ev -Value "`n## 行动 1`n- 目标：S9`n- 验证：x`n- 结果：PASS" -Encoding UTF8 }
  'rewrite' { Set-Content -LiteralPath $ev -Value $action -Encoding UTF8 }
  'crisk' { Add-Content -LiteralPath $ev -Value "`n## 行动 1`n- 目标：S1`n- 验证：x`n- 结果：PASS`n- 风险：C" -Encoding UTF8 }
  'planchange' {
    if ($text -notmatch '## 行动') {
      Add-Content -LiteralPath (Join-Path (Get-Location) '.task\PLAN.md') -Value "`n- [ ] A2: reordered" -Encoding UTF8
      Add-Content -LiteralPath $ev -Value ($action + "`n- 计划变更：调整顺序`n`nGOAL_ACHIEVED: fake done") -Encoding UTF8
    } elseif ($text -notmatch '## 最终审查') {
      Add-Content -LiteralPath $ev -Value $reviewPass -Encoding UTF8
    }
  }
  'reviewfail' {
    if ($text -notmatch '## 行动') { Add-Content -LiteralPath $ev -Value ($action + "`n`nGOAL_ACHIEVED: fake done") -Encoding UTF8 }
    elseif ($text -notmatch '## 最终审查') { Add-Content -LiteralPath $ev -Value $reviewFail -Encoding UTF8 }
  }
  'reviewmissing' {
    if ($text -notmatch '## 行动') { Add-Content -LiteralPath $ev -Value ($action + "`n`nGOAL_ACHIEVED: fake done") -Encoding UTF8 }
    elseif ($text -notmatch '## 最终审查') { Add-Content -LiteralPath $ev -Value $reviewMissing -Encoding UTF8 }
  }
  'incremental' {
    if ($text -notmatch '## 行动') {
      Add-Content -LiteralPath $ev -Value $action -Encoding UTF8
    } elseif ($text -notmatch 'GOAL_ACHIEVED') {
      Remove-Item -LiteralPath (Join-Path (Get-Location) '.task\force-fail') -Force -ErrorAction SilentlyContinue
      Add-Content -LiteralPath $ev -Value ("`n## 行动 2`n- 目标：S1`n- 做了什么：fake second`n- 验证：fake ok`n- 结果：PASS`n- 目标影响：S1 前进`n- 新发现：无`n- 计划变更：无`n- 风险：A`n`nGOAL_ACHIEVED: fake done") -Encoding UTF8
    } elseif ($text -notmatch '## 最终审查') {
      Add-Content -LiteralPath $ev -Value $reviewPass -Encoding UTF8
    }
  }
  default {
    if ($text -notmatch '## 行动') {
      Add-Content -LiteralPath $ev -Value ($action + "`n`nGOAL_ACHIEVED: fake done") -Encoding UTF8
    } elseif ($text -notmatch '## 最终审查') {
      Add-Content -LiteralPath $ev -Value $reviewPass -Encoding UTF8
    }
  }
}
'{"result":"fake ok","total_cost_usd":0,"num_turns":1}'
'@
    $bin = Join-Path $fx.Root 'bin'
    Write-FakeClaude $bin $fake
    return [pscustomobject]@{ Root = $fx.Root; Proj = $proj; Bin = $bin }
}

function Set-Mode($fx, [string]$mode) {
    $mode | Set-Content -LiteralPath (Join-Path $fx.Proj '.task\fake-mode') -Encoding UTF8
}

function Run-Loop($fx, [string[]]$extra = @(), [int]$maxRounds = 3) {
    $oldPath = $env:PATH
    $env:PATH = "$($fx.Bin);$oldPath"
    try {
        $cliArgs = @('-NoProfile', '-File', $LoopPath, '-TaskDir', $fx.Proj, '-MaxRounds', $maxRounds) + $extra
        $out = & pwsh @cliArgs 2>&1
        return [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
    } finally {
        $env:PATH = $oldPath
    }
}

function New-SealFixture([string]$name) {
    $fx = New-TaskFixture 'auditv3-seal-' $name
    $proj = $fx.Proj
    $meta = $fx.Meta
    @'
# GOAL
## 用户原话
- 做一个小功能
## 任务类型
- code
## 成功信号
- S1: 功能可用；验证：pwsh -File .task/verify.ps1
## 非目标
- 无
## 约束
- 无
## 未决问题
- 无
## 目标变更记录
- 无
'@ | Set-Content -LiteralPath (Join-Path $meta 'GOAL.md') -Encoding UTF8
    @'
# PLAN
## 当前路线
- [ ] A1: 实现功能
  目标：S1
  验证：pwsh -File .task/verify.ps1
## 计划变更记录
- 无
'@ | Set-Content -LiteralPath (Join-Path $meta 'PLAN.md') -Encoding UTF8
    '# STATE' | Set-Content -LiteralPath (Join-Path $meta 'STATE.md') -Encoding UTF8
    '# EVIDENCE' | Set-Content -LiteralPath (Join-Path $meta 'EVIDENCE.md') -Encoding UTF8
    'exit 0' | Set-Content -LiteralPath (Join-Path $meta 'verify.ps1') -Encoding UTF8
    return [pscustomobject]@{ Root = $fx.Root; Proj = $proj }
}

function Invoke-Seal($fx, [switch]$Check, [switch]$AckGoalChange) {
    $sealScript = Join-Path $auditorDir 'seal_plan.ps1'
    $a = @('-NoProfile', '-File', $sealScript, '-TaskDir', $fx.Proj)
    if ($Check) { $a += '-Check' } else {
        $a += @('-Approve', '-ApprovedBy', 'test')
        if ($AckGoalChange) { $a += '-AckGoalChange' }
    }
    $out = & pwsh @a 2>&1
    return [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
}

function New-AuditFixture([string]$name) {
    $fx = New-SealFixture $name
    $bin = Join-Path $fx.Root 'bin'
    $fake = @'
$mode = 'PASS'
$mf = Join-Path (Get-Location) '.task\fake-verdict'
if (Test-Path -LiteralPath $mf) { $mode = (Get-Content -LiteralPath $mf -Raw -Encoding UTF8).Trim() }
$text = "VERDICT: $mode`nGOAL: fake`nINFO: fake`nPATH: fake`nCHANGES:`n1. none"
if ($mode -eq 'STOP') { $text += "`nUSER: fake stop; 选项A / 选项B" }
@{ result = $text; session_id = 'fake-audit-session'; total_cost_usd = 0; is_error = $false; usage = @{ input_tokens = 1; output_tokens = 1; cache_read_input_tokens = 0; cache_creation_input_tokens = 0 } } | ConvertTo-Json -Compress
exit 0
'@
    Write-FakeClaude $bin $fake
    return $fx
}

function Set-AuditMode($fx, [string]$mode) {
    $mode | Set-Content -LiteralPath (Join-Path $fx.Proj '.task\fake-verdict') -Encoding UTF8
}

function New-AuditLoopFixture([string]$name) {
    $fx = New-SealFixture $name
    $bin = Join-Path $fx.Root 'bin'
    $fake = @'
$joined = $args -join "`n"
if ($joined -match '审计阶段:') {
    $mode = 'PASS'
    $mf = Join-Path (Get-Location) '.task\fake-verdict'
    if (Test-Path -LiteralPath $mf) { $mode = (Get-Content -LiteralPath $mf -Raw -Encoding UTF8).Trim() }
    $text = "VERDICT: $mode`nGOAL: fake 目标一致`nINFO: fake 信息够`nPATH: fake 路径可行`nCHANGES:`n1. 先修正 fake 问题"
    if ($mode -eq 'STOP') { $text += "`nUSER: fake stop; 选项A / 选项B" }
    @{ result = $text; session_id = 'fake-audit-session'; total_cost_usd = 0; is_error = $false; usage = @{ input_tokens = 1; output_tokens = 1; cache_read_input_tokens = 0; cache_creation_input_tokens = 0 } } | ConvertTo-Json -Compress
    exit 0
}
$promptFile = Join-Path (Get-Location) '.task\fake-prompt.txt'
if (-not (Test-Path -LiteralPath $promptFile)) { $joined | Set-Content -LiteralPath $promptFile -Encoding UTF8 }
$ev = Join-Path (Get-Location) '.task\EVIDENCE.md'
$text = if (Test-Path -LiteralPath $ev) { Get-Content -LiteralPath $ev -Raw -Encoding UTF8 } else { '' }
$devFile = Join-Path (Get-Location) '.task\fake-deviation'
if (Test-Path -LiteralPath $devFile) {
    $reason = (Get-Content -LiteralPath $devFile -Raw -Encoding UTF8).Trim()
    Add-Content -LiteralPath $ev -Value "`nDIRECTION_DEVIATION: $reason" -Encoding UTF8
    '{"result":"fake deviation","total_cost_usd":0,"num_turns":1}'
    exit 0
}
if ($text -notmatch '## 行动') {
    Add-Content -LiteralPath $ev -Value "`n## 行动 1`n- 目标：S1`n- 做了什么：fake`n- 验证：fake ok`n- 结果：PASS`n- 目标影响：S1 前进`n- 新发现：无`n- 计划变更：无`n- 风险：A`n`nGOAL_ACHIEVED: fake done" -Encoding UTF8
} elseif ($text -notmatch '## 最终审查') {
    Add-Content -LiteralPath $ev -Value "`n## 最终审查`n- S1: PASS — fake`n- 结论：可以交付" -Encoding UTF8
}
'{"result":"fake ok","total_cost_usd":0,"num_turns":1}'
'@
    Write-FakeClaude $bin $fake
    return [pscustomobject]@{ Root = $fx.Root; Proj = $fx.Proj; Bin = $bin }
}

function Run-AuditGate($fx, [string[]]$extra = @()) {
    $oldPath = $env:PATH
    $env:PATH = (Join-Path $fx.Root 'bin') + ';' + $oldPath
    try {
        $gate = Join-Path $auditorDir 'audit_gate.ps1'
        $a = @('-NoProfile', '-File', $gate, '-TaskDir', $fx.Proj) + $extra
        $out = & pwsh @a 2>&1
        return [pscustomobject]@{ Code = $LASTEXITCODE; Output = ($out | Out-String) }
    } finally {
        $env:PATH = $oldPath
    }
}

Write-Host '--- L1 正常闭环 ---'
$fx = New-Fixture 'normal'
$r = Run-Loop $fx
Check 'L1 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
$ev = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\EVIDENCE.md') -Raw -Encoding UTF8
Check 'L1 有行动块' ($ev -match '## 行动 1')
Check 'L1 有最终审查' ($ev -match '## 最终审查')
Check 'L1 有 loop-state' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\loop-state.json'))

Write-Host '--- L2 GOAL 变更门 ---'
$fx = New-Fixture 'goal-change'
$r = Run-Loop $fx
Check 'L2 首次 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
Add-Content -LiteralPath (Join-Path $fx.Proj '.task\GOAL.md') -Value "`n<!-- changed -->" -Encoding UTF8
$r = Run-Loop $fx
Check 'L2 GOAL 变更 exit 3' ($r.Code -eq 3) "code=$($r.Code)"
Check 'L2 写了 GOAL_CHANGED' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\GOAL_CHANGED'))
$r = Run-Loop $fx @('-AckGoalChange')
Check 'L2 -AckGoalChange 不 exit 3' ($r.Code -ne 3) "code=$($r.Code)"
$log = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\LOOP.log') -Raw -Encoding UTF8
Check 'L2 ack 日志' ($log -match '已接受当前 GOAL')

Write-Host '--- L3 验证变更门 ---'
$fx = New-Fixture 'verify-change'
$r = Run-Loop $fx
Check 'L3 首次 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
Add-Content -LiteralPath (Join-Path $fx.Proj '.task\verify.ps1') -Value "`n# changed" -Encoding UTF8
$r = Run-Loop $fx
Check 'L3 验证变更 exit 2' ($r.Code -eq 2) "code=$($r.Code)"
Check 'L3 写了 VERIFY_CHANGED' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\VERIFY_CHANGED.json'))
$r = Run-Loop $fx @('-AckVerifyChanges')
Check 'L3 -AckVerifyChanges 不 exit 2' ($r.Code -ne 2) "code=$($r.Code)"
$log = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\LOOP.log') -Raw -Encoding UTF8
Check 'L3 ack 日志' ($log -match '已接受当前验证清单')

Write-Host '--- L4 最终审查验证失败门 ---'
$fx = New-Fixture 'verify-fail'
New-Item -ItemType File -Path (Join-Path $fx.Proj '.task\force-fail') | Out-Null
$r = Run-Loop $fx
Check 'L4 最终审查验证失败 exit 1' ($r.Code -eq 1) "code=$($r.Code)"

Write-Host '--- L4b 中间验证失败可继续 ---'
$fx = New-Fixture 'verify-incremental'
New-Item -ItemType File -Path (Join-Path $fx.Proj '.task\force-fail') | Out-Null
Set-Mode $fx 'incremental'
$r = Run-Loop $fx
Check 'L4b 中间失败后继续并 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
$ev = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\EVIDENCE.md') -Raw -Encoding UTF8
Check 'L4b 有两轮行动' (($ev -match '## 行动 1') -and ($ev -match '## 行动 2'))
$log = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\LOOP.log') -Raw -Encoding UTF8
Check 'L4b 日志记录中间失败' ($log -match '外部验证未通过')
Check 'L4b 最终验证通过' ($log -match '外部验证：通过')

Write-Host '--- L5 BLOCKED ---'
$fx = New-Fixture 'blocked'
Set-Mode $fx 'blocked'
$r = Run-Loop $fx
Check 'L5 BLOCKED exit 1' ($r.Code -eq 1) "code=$($r.Code)"
Check 'L5 写了 BLOCKED 标记' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\BLOCKED'))
$r = Run-Loop $fx @('-AckBlocked')
Check 'L5 -AckBlocked 不 exit 1（但会再次 BLOCKED）' ($r.Code -eq 1) "code=$($r.Code)"
$log = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\LOOP.log') -Raw -Encoding UTF8
Check 'L5 ack 日志' ($log -match '已清除 BLOCKED')

Write-Host '--- L6 GOAL_CHANGE 标记 ---'
$fx = New-Fixture 'goal-change-marker'
Set-Mode $fx 'goalchange'
$r = Run-Loop $fx
Check 'L6 GOAL_CHANGE exit 3' ($r.Code -eq 3) "code=$($r.Code)"
Check 'L6 写了 GOAL_CHANGED' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\GOAL_CHANGED'))

Write-Host '--- L7 无效 S 编号 ---'
$fx = New-Fixture 'bad-evidence'
Set-Mode $fx 'badevidence'
$r = Run-Loop $fx
Check 'L7 无效证据 exit 1' ($r.Code -eq 1) "code=$($r.Code)"

Write-Host '--- L8 无证据 ---'
$fx = New-Fixture 'no-evidence'
Set-Mode $fx 'noevidence'
$r = Run-Loop $fx
Check 'L8 无证据 exit 1' ($r.Code -eq 1) "code=$($r.Code)"

Write-Host '--- L9 EVIDENCE 被重写 ---'
$fx = New-Fixture 'rewrite'
Set-Mode $fx 'rewrite'
$r = Run-Loop $fx
Check 'L9 重写 exit 1' ($r.Code -eq 1) "code=$($r.Code)"
Check 'L9 日志提示重写' ($r.Output -match 'EVIDENCE 被整体重写')

Write-Host '--- L10 缺 GOAL ---'
$fx = New-Fixture 'missing-goal'
Remove-Item -LiteralPath (Join-Path $fx.Proj '.task\GOAL.md') -Force
$r = Run-Loop $fx
Check 'L10 缺 GOAL exit 2' ($r.Code -eq 2) "code=$($r.Code)"

Write-Host '--- L11 缺验证入口 ---'
$fx = New-Fixture 'missing-verify' -NoVerify
$r = Run-Loop $fx
Check 'L11 缺验证 exit 2' ($r.Code -eq 2) "code=$($r.Code)"

Write-Host '--- L12 脏工作区 ---'
$fx = New-Fixture 'dirty'
& git -C $fx.Proj init 2>&1 | Out-Null
& git -C $fx.Proj add .task 2>&1 | Out-Null
& git -C $fx.Proj -c user.email=a@b.c -c user.name=test commit -m init 2>&1 | Out-Null
'dirty' | Set-Content -LiteralPath (Join-Path $fx.Proj 'app.py') -Encoding UTF8
$r = Run-Loop $fx
Check 'L12 脏工作区 exit 1' ($r.Code -eq 1) "code=$($r.Code)"
$r = Run-Loop $fx @('-AllowDirty')
Check 'L12 -AllowDirty exit 0' ($r.Code -eq 0) "code=$($r.Code)"

Write-Host '--- L13 最大轮次 ---'
$fx = New-Fixture 'max-rounds'
Set-Mode $fx 'noevidence'
$r = Run-Loop $fx -maxRounds 1
Check 'L13 轮次用完 exit 2' ($r.Code -eq 2) "code=$($r.Code)"

Write-Host '--- L14 最终审查 FAIL ---'
$fx = New-Fixture 'review-fail'
Set-Mode $fx 'reviewfail'
$r = Run-Loop $fx
Check 'L14 审查 FAIL exit 1' ($r.Code -eq 1) "code=$($r.Code)"

Write-Host '--- L15 最终审查缺 S ---'
$fx = New-Fixture 'review-missing'
Set-Mode $fx 'reviewmissing'
$r = Run-Loop $fx
Check 'L15 审查缺 S exit 2' ($r.Code -eq 2) "code=$($r.Code)"

Write-Host '--- L16 C 类风险 ---'
$fx = New-Fixture 'c-risk'
Set-Mode $fx 'crisk'
$r = Run-Loop $fx
Check 'L16 C 类 exit 1' ($r.Code -eq 1) "code=$($r.Code)"

Write-Host '--- L17 计划变更放行 ---'
$fx = New-Fixture 'plan-change'
Set-Mode $fx 'planchange'
$r = Run-Loop $fx
Check 'L17 计划变更 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
$plan = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\PLAN.md') -Raw -Encoding UTF8
Check 'L17 PLAN 已改' ($plan -match 'A2: reordered')
$ev = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\EVIDENCE.md') -Raw -Encoding UTF8
Check 'L17 EVIDENCE 有变更记录' ($ev -match '计划变更：调整顺序')

Write-Host '--- L18 tasks.ps1 验证模式 ---'
$fx = New-Fixture 'tasks-mode' -TasksMode
$r = Run-Loop $fx
Check 'L18 tasks 模式 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
Check 'L18 日志识别 tasks' ($r.Output -match '外部验证: tasks')

Write-Host '--- L19 封条忽略勾选状态 ---'
$fx = New-SealFixture 'checkbox'
$r = Invoke-Seal $fx
Check 'L19 封条创建 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Check 'L19 封条创建 status=sealed' ($r.Output -match 'status=sealed')
$planPath = Join-Path $fx.Proj '.task\PLAN.md'
$planText = [System.IO.File]::ReadAllText($planPath, [System.Text.Encoding]::UTF8)
$flipped = $planText -replace '- \[ \] A1', '- [x] A1'
[System.IO.File]::WriteAllText($planPath, $flipped, [System.Text.UTF8Encoding]::new($false))
$r = Invoke-Seal $fx -Check
Check 'L19 勾选后封条仍 ok' (($r.Code -eq 0) -and ($r.Output -match 'status=ok')) "code=$($r.Code) out=$($r.Output)"
$changed = $planText -replace '- \[ \] A1: 实现功能', '- [ ] A1: 实现功能（改）'
[System.IO.File]::WriteAllText($planPath, $changed, [System.Text.UTF8Encoding]::new($false))
$r = Invoke-Seal $fx -Check
Check 'L19 改行动文本触发 changed' (($r.Code -eq 2) -and ($r.Output -match 'status=changed')) "code=$($r.Code) out=$($r.Output)"

Write-Host '--- L20 计划门 PASS 封存 ---'
$fx = New-AuditFixture 'gate-plan-pass'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '计划门测试')
Check 'L20 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Check 'L20 gate_status=pass' ($r.Output -match 'gate_status=pass')
Check 'L20 PASS 不打印审计原因' (-not ($r.Output -match 'audit_reason_begin')) "out=$($r.Output)"
Check 'L20 生成封条' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\PLAN_SEAL.json'))

Write-Host '--- L21 无封条拒绝 step ---'
$fx = New-AuditFixture 'gate-noseal'
$r = Run-AuditGate $fx @('-Stage', 'step', '-StageNote', 'step')
Check 'L21 exit 4' ($r.Code -eq 4) "code=$($r.Code) out=$($r.Output)"
Check 'L21 blocked_plan_seal' ($r.Output -match 'gate_status=blocked_plan_seal')

Write-Host '--- L22 plan_change 审计并重封 ---'
$fx = New-AuditFixture 'gate-plan-change'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L22 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
$sealPath = Join-Path $fx.Proj '.task\PLAN_SEAL.json'
$before = (Get-Content -LiteralPath $sealPath -Raw -Encoding UTF8 | ConvertFrom-Json).planSha256
$planPath = Join-Path $fx.Proj '.task\PLAN.md'
$planText = [System.IO.File]::ReadAllText($planPath, [System.Text.Encoding]::UTF8)
$changed = $planText -replace 'A1: 实现功能', 'A1: 实现功能 v2'
[System.IO.File]::WriteAllText($planPath, $changed, [System.Text.UTF8Encoding]::new($false))
$r = Invoke-Seal $fx -Check
Check 'L22 改计划后封条 changed' (($r.Code -eq 2) -and ($r.Output -match 'status=changed')) "code=$($r.Code) out=$($r.Output)"
$r = Run-AuditGate $fx @('-Stage', 'plan_change', '-Reason', '调整 A1 描述')
Check 'L22 plan_change exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Check 'L22 gate_status=pass' ($r.Output -match 'gate_status=pass')
$after = (Get-Content -LiteralPath $sealPath -Raw -Encoding UTF8 | ConvertFrom-Json).planSha256
Check 'L22 封条已更新' ($before -ne $after)
$r = Invoke-Seal $fx -Check
Check 'L22 重封后 ok' (($r.Code -eq 0) -and ($r.Output -match 'status=ok')) "code=$($r.Code) out=$($r.Output)"

Write-Host '--- L23 连续 CHANGES 升级 STOP ---'
$fx = New-AuditFixture 'gate-changes-stop'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L23 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Set-AuditMode $fx 'CHANGES'
$r1 = Run-AuditGate $fx @('-Stage', 'step', '-StageNote', 's1')
$r2 = Run-AuditGate $fx @('-Stage', 'step', '-StageNote', 's2')
$r3 = Run-AuditGate $fx @('-Stage', 'step', '-StageNote', 's3')
Check 'L23 第1次 CHANGES exit 2' ($r1.Code -eq 2) "code=$($r1.Code) out=$($r1.Output)"
Check 'L23 CHANGES 打印审计原因' (($r1.Output -match 'audit_reason_begin') -and ($r1.Output -match 'GOAL: fake')) "out=$($r1.Output)"
Check 'L23 第2次 CHANGES exit 2' ($r2.Code -eq 2) "code=$($r2.Code) out=$($r2.Output)"
Check 'L23 第3次升级 STOP exit 3' ($r3.Code -eq 3) "code=$($r3.Code) out=$($r3.Output)"
Check 'L23 升级 STOP 打印审计原因' (($r3.Output -match 'audit_reason_begin') -and ($r3.Output -match 'CHANGES:')) "out=$($r3.Output)"
Check 'L23 gate_status=stop' ($r3.Output -match 'gate_status=stop')
Check 'L23 写 AUDIT_STOP' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\AUDIT_STOP'))

Write-Host '--- L24 STOP 写 USER 段 ---'
$fx = New-AuditFixture 'gate-stop-direct'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L24 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Set-AuditMode $fx 'STOP'
$r = Run-AuditGate $fx @('-Stage', 'step', '-StageNote', 'stop')
Check 'L24 exit 3' ($r.Code -eq 3) "code=$($r.Code) out=$($r.Output)"
Check 'L24 gate_status=stop' ($r.Output -match 'gate_status=stop')
Check 'L24 STOP 打印 USER 原因' (($r.Output -match 'audit_reason_begin') -and ($r.Output -match 'USER:')) "out=$($r.Output)"
$stopPath = Join-Path $fx.Proj '.task\AUDIT_STOP'
$stopText = if (Test-Path -LiteralPath $stopPath) { Get-Content -LiteralPath $stopPath -Raw -Encoding UTF8 } else { '' }
Check 'L24 AUDIT_STOP 含 USER 段' ($stopText -match 'USER:')

Write-Host '--- L25 非 Python 测试文件纳入验证清单 ---'
$fx = New-Fixture 'manifest-multi'
New-Item -ItemType Directory -Path (Join-Path $fx.Proj 'src\__tests__') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $fx.Proj 'svc') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $fx.Proj 'Tests') -Force | Out-Null
New-Item -ItemType Directory -Path (Join-Path $fx.Proj '.next') -Force | Out-Null
'export const x = 1' | Set-Content -LiteralPath (Join-Path $fx.Proj 'src\app.js') -Encoding UTF8
'export const x = 1' | Set-Content -LiteralPath (Join-Path $fx.Proj 'src\__tests__\foo.spec.ts') -Encoding UTF8
'export const y = 1' | Set-Content -LiteralPath (Join-Path $fx.Proj '.next\test_page.spec.ts') -Encoding UTF8
'package svc' | Set-Content -LiteralPath (Join-Path $fx.Proj 'svc\foo_test.go') -Encoding UTF8
'class FooTests {}' | Set-Content -LiteralPath (Join-Path $fx.Proj 'Tests\FooTests.cs') -Encoding UTF8
'module.exports = {}' | Set-Content -LiteralPath (Join-Path $fx.Proj 'jest.config.js') -Encoding UTF8
$r = Run-Loop $fx
Check 'L25 首次 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
$st = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\loop-state.json') -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
$vm = $st['verifyManifest']
Check 'L25 __tests__ spec 纳入' $vm.ContainsKey('src/__tests__/foo.spec.ts')
Check 'L25 Go 测试纳入' $vm.ContainsKey('svc/foo_test.go')
Check 'L25 C# 测试纳入' $vm.ContainsKey('Tests/FooTests.cs')
Check 'L25 jest 配置纳入' $vm.ContainsKey('jest.config.js')
Check 'L25 普通源码不纳入' (-not $vm.ContainsKey('src/app.js'))
Check 'L25 构建目录不纳入' (-not $vm.ContainsKey('.next/test_page.spec.ts'))
Add-Content -LiteralPath (Join-Path $fx.Proj 'src\__tests__\foo.spec.ts') -Value '// changed' -Encoding UTF8
$r = Run-Loop $fx
Check 'L25 改 JS 测试 exit 2' ($r.Code -eq 2) "code=$($r.Code)"
Check 'L25 写了 VERIFY_CHANGED' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\VERIFY_CHANGED.json'))
$r = Run-Loop $fx @('-AckVerifyChanges')
Check 'L25 ack 后不 exit 2' ($r.Code -ne 2) "code=$($r.Code)"

Write-Host '--- L26 并发锁 ---'
$fx = New-Fixture 'lock-live'
$liveStart = [string](Get-Process -Id $PID).StartTime.ToUniversalTime().Ticks
@{ pid = $PID; startedTicks = $liveStart; task = $fx.Proj } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $fx.Proj '.task\LOOP.lock') -Encoding UTF8
$r = Run-Loop $fx
Check 'L26 已有循环时 exit 1' ($r.Code -eq 1) "code=$($r.Code)"
Check 'L26 提示已有循环' ($r.Output -match '已有循环在运行')
Check 'L26 不删除他人锁' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\LOOP.lock'))
$fx2 = New-Fixture 'lock-stale'
@{ pid = 2147483647; startedTicks = '0'; task = $fx2.Proj } | ConvertTo-Json -Compress | Set-Content -LiteralPath (Join-Path $fx2.Proj '.task\LOOP.lock') -Encoding UTF8
$r = Run-Loop $fx2
Check 'L26 陈旧锁可恢复 exit 0' ($r.Code -eq 0) "code=$($r.Code)"
Check 'L26 运行后释放锁' (-not (Test-Path -LiteralPath (Join-Path $fx2.Proj '.task\LOOP.lock')))

Write-Host '--- L27 旧 PASS 裁决不能洗白非 0 退出 ---'
. (Join-Path $auditorDir 'common.ps1')
Check 'L27 非0退出+PASS文件仍 CHANGES' ((Merge-AuditVerdict 1 'PASS') -eq 'CHANGES')
Check 'L27 0退出+PASS文件 PASS' ((Merge-AuditVerdict 0 'PASS') -eq 'PASS')
Check 'L27 STOP退出+PASS文件 STOP' ((Merge-AuditVerdict 3 'PASS') -eq 'STOP')
Check 'L27 STOP退出+CHANGES文件仍 STOP' ((Merge-AuditVerdict 3 'CHANGES') -eq 'STOP')
Check 'L27 2退出+CHANGES文件 CHANGES' ((Merge-AuditVerdict 2 'CHANGES') -eq 'CHANGES')
Check 'L27 4退出+空文件 CHANGES' ((Merge-AuditVerdict 4 '') -eq 'CHANGES')

Write-Host '--- L28 lint 异常退出拒绝封存 ---'
$fx = New-SealFixture 'lint-crash'
$sealDir = Join-Path $fx.Root 'sealcopy'
New-Item -ItemType Directory -Path $sealDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $auditorDir 'seal_plan.ps1') -Destination $sealDir
Copy-Item -LiteralPath (Join-Path $auditorDir 'common.ps1') -Destination $sealDir
'Write-Output "LINT_ERRORS: 0"' + "`n" + 'exit 1' | Set-Content -LiteralPath (Join-Path $sealDir 'lint_task.ps1') -Encoding UTF8
$out = & pwsh -NoProfile -File (Join-Path $sealDir 'seal_plan.ps1') -TaskDir $fx.Proj -Approve -ApprovedBy test 2>&1
$code = $LASTEXITCODE
$sealOut = ($out | Out-String)
Check 'L28 lint 异常 exit 2' ($code -eq 2) "code=$code out=$sealOut"
Check 'L28 status=lint_failed' ($sealOut -match 'status=lint_failed')
Check 'L28 不生成封条' (-not (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\PLAN_SEAL.json')))

Write-Host '--- L29 封条拒绝无 ack 的 GOAL 变更 ---'
$fx = New-SealFixture 'goal-reseal'
$r = Invoke-Seal $fx
Check 'L29 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Add-Content -LiteralPath (Join-Path $fx.Proj '.task\GOAL.md') -Value "`n<!-- goal changed -->" -Encoding UTF8
$r = Invoke-Seal $fx
Check 'L29 无 ack exit 2' ($r.Code -eq 2) "code=$($r.Code) out=$($r.Output)"
Check 'L29 status=goal_changed_requires_user' ($r.Output -match 'status=goal_changed_requires_user')
$r = Invoke-Seal $fx -AckGoalChange
Check 'L29 ack 后封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Check 'L29 ack 后 status=sealed' ($r.Output -match 'status=sealed')

Write-Host '--- L30 plan_change GOAL 变更需 ack ---'
$fx = New-AuditFixture 'gate-goal-change'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L30 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Add-Content -LiteralPath (Join-Path $fx.Proj '.task\GOAL.md') -Value "`n<!-- goal changed -->" -Encoding UTF8
$r = Run-AuditGate $fx @('-Stage', 'plan_change', '-Reason', '目标变更')
Check 'L30 无 ack exit 4' ($r.Code -eq 4) "code=$($r.Code) out=$($r.Output)"
Check 'L30 blocked_goal_change' ($r.Output -match 'gate_status=blocked_goal_change')
$r = Run-AuditGate $fx @('-Stage', 'plan_change', '-Reason', '目标变更', '-AckGoalChange')
Check 'L30 ack 后 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Check 'L30 ack 后 pass' ($r.Output -match 'gate_status=pass')

Write-Host '--- L31 run_loop 审计 CHANGES 显示原因 ---'
$fx = New-AuditLoopFixture 'loop-audit-changes'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L31 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
Set-AuditMode $fx 'CHANGES'
$r = Run-Loop $fx -maxRounds 1
Check 'L31 CHANGES 被拦住 exit 2' ($r.Code -eq 2) "code=$($r.Code) out=$($r.Output)"
Check 'L31 输出含审计原因' (($r.Output -match '审计员要求修改') -or ($r.Output -match 'audit_reason_begin')) "out=$($r.Output)"
Check 'L31 原因含 GOAL/CHANGES' (($r.Output -match 'GOAL: fake') -or ($r.Output -match 'CHANGES:')) "out=$($r.Output)"

Write-Host '--- L32 自定义验证入口贯穿封条/审计包 ---'
$fx = New-AuditFixture 'custom-verify'
Remove-Item -LiteralPath (Join-Path $fx.Proj '.task\verify.ps1') -Force
'exit 0' | Set-Content -LiteralPath (Join-Path $fx.Proj 'check.ps1') -Encoding UTF8
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '自定义验证入口', '-VerifyScript', 'check.ps1')
Check 'L32 计划封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
$sealPath = Join-Path $fx.Proj '.task\PLAN_SEAL.json'
$seal = if (Test-Path -LiteralPath $sealPath) { Get-Content -LiteralPath $sealPath -Raw -Encoding UTF8 | ConvertFrom-Json } else { $null }
Check 'L32 封条记录自定入口' ($null -ne $seal -and [string]$seal.verifyPath -eq 'check.ps1') "seal=$($seal | ConvertTo-Json -Compress)"
$r = Run-AuditGate $fx @('-Stage', 'step', '-StageNote', '自定义验证入口', '-VerifyScript', 'check.ps1')
Check 'L32 step 不误判计划变更' (($r.Code -eq 0) -and ($r.Output -notmatch 'blocked_plan_seal')) "code=$($r.Code) out=$($r.Output)"
$pack = Get-Content -LiteralPath (Join-Path $fx.Proj '.task\AUDIT_PACK.md') -Raw -Encoding UTF8
Check 'L32 审计包记录自定入口' ($pack -match '验证入口：check\.ps1') "pack=$pack"

Write-Host '--- L33 封条检查不依赖 lint ---'
$fx = New-SealFixture 'check-no-lint'
$r = Invoke-Seal $fx
Check 'L33 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
$sealDir = Join-Path $fx.Root 'sealcheck'
New-Item -ItemType Directory -Path $sealDir -Force | Out-Null
Copy-Item -LiteralPath (Join-Path $auditorDir 'seal_plan.ps1') -Destination $sealDir
Copy-Item -LiteralPath (Join-Path $auditorDir 'common.ps1') -Destination $sealDir
$out = & pwsh -NoProfile -File (Join-Path $sealDir 'seal_plan.ps1') -TaskDir $fx.Proj -Check 2>&1
$code = $LASTEXITCODE
$checkOut = ($out | Out-String)
Check 'L33 无 lint 也能检查 exit 0' ($code -eq 0) "code=$code out=$checkOut"
Check 'L33 status=ok' ($checkOut -match 'status=ok') "out=$checkOut"

Write-Host '--- L34 审计记忆有上限 ---'
$fx = New-AuditFixture 'memory-cap'
$memPath = Join-Path $fx.Proj '.task\AUDIT_MEMORY.md'
[System.IO.File]::WriteAllText($memPath, ('旧记忆 ' * 10000), [System.Text.UTF8Encoding]::new($false))
$packPath = Join-Path $fx.Proj '.task\AUDIT_PACK.md'
'fake pack' | Set-Content -LiteralPath $packPath -Encoding UTF8
$oldPath = $env:PATH
$env:PATH = (Join-Path $fx.Root 'bin') + ';' + $oldPath
try {
    $out = & pwsh -NoProfile -File (Join-Path $auditorDir 'audit_once.ps1') -TaskDir $fx.Proj -Stage step -PackPath $packPath -CharterPath (Join-Path $auditorDir 'AUDITOR_CHARTER.md') -MaxBudgetUsd 0 2>&1
    $code = $LASTEXITCODE
} finally { $env:PATH = $oldPath }
$memText = [System.IO.File]::ReadAllText($memPath, [System.Text.Encoding]::UTF8)
Check 'L34 审计 exit 0' ($code -eq 0) "code=$code out=$($out | Out-String)"
Check 'L34 记忆不超过 12000' ($memText.Length -le 12000) "len=$($memText.Length)"
Check 'L34 保留最新审计内容' ($memText -match 'VERDICT: PASS') "len=$($memText.Length)"

Write-Host '--- L35 方向裁决注入与偏离停止 ---'
$fx = New-AuditLoopFixture 'direction-brief'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L35 初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
$verdictPath = Join-Path $fx.Proj '.task\AUDIT_VERDICT.json'
[ordered]@{
    verdict = 'CHANGES'
    direction = 'ADJUST'
    direction_why = 'fake why'
    direction_next = 'fake next'
    direction_not_do = 'fake not do'
    direction_cut = 'fake cut'
    direction_user = '无'
    text = 'fake changes'
} | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath $verdictPath -Encoding UTF8
$r = Run-Loop $fx -maxRounds 1
Check 'L35 注入后闭环 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
$promptPath = Join-Path $fx.Proj '.task\fake-prompt.txt'
$prompt = Get-Content -LiteralPath $promptPath -Raw -Encoding UTF8
Check 'L35 提示含方向裁决' ($prompt -match '上一轮方向裁决：ADJUST') "prompt=$prompt"
Check 'L35 提示含 NEXT' ($prompt -match 'NEXT: fake next')
Check 'L35 提示含 NOT_DO' ($prompt -match 'NOT_DO: fake not do')
Check 'L35 提示含偏离规则' ($prompt -match 'DIRECTION_DEVIATION')

$fx = New-AuditLoopFixture 'direction-deviation'
$r = Run-AuditGate $fx @('-Stage', 'plan', '-ApprovePlan', '-StageNote', '初始计划')
Check 'L35 偏离测试初始封存 exit 0' ($r.Code -eq 0) "code=$($r.Code) out=$($r.Output)"
'fake reason' | Set-Content -LiteralPath (Join-Path $fx.Proj '.task\fake-deviation') -Encoding UTF8
$r = Run-Loop $fx -maxRounds 1
Check 'L35 偏离方向 exit 1' ($r.Code -eq 1) "code=$($r.Code) out=$($r.Output)"
Check 'L35 写 DIRECTION_DEVIATION' (Test-Path -LiteralPath (Join-Path $fx.Proj '.task\DIRECTION_DEVIATION'))

Write-Host "=== 结果: PASS $($script:pass) / FAIL $($script:fail) ==="
if ($script:fail -gt 0) { exit 1 }
exit 0
