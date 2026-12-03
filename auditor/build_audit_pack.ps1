#requires -Version 7.0
# 生成紧凑审计包：T0 用户原话、T1 宿主事实、T2 主程序叙述、宿主 lint。
# 用法: pwsh -NoProfile -File build_audit_pack.ps1 -TaskDir <项目根> -Stage final -StageNote "A2 完成，准备交付" -VerifierResult "pwsh -File .\tasks.ps1 test -> 4 passed, exit 0"
param(
    [Parameter(Mandatory=$true)][string]$TaskDir,
    [Parameter(Mandatory=$true)][ValidateSet('plan','step','final','plan_change')][string]$Stage,
    [string]$StageNote = '',
    [string]$VerifierResult = '',
    [string]$VerifyScript = '',
    [string]$OutPath = '',
    [int]$MaxChars = 18000
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

function Limit-Text([string]$text, [int]$max, [string]$from = 'start') {
    if ($null -eq $text) { return '' }
    if ($max -le 0) { return '' }
    if ($text.Length -le $max) { return $text }
    $omitted = $text.Length - $max
    if ($from -eq 'end') {
        return "[已截断：省略前 $omitted 字符]`n" + $text.Substring($text.Length - $max)
    }
    return $text.Substring(0, $max) + "`n[已截断：省略后 $omitted 字符]"
}

$layout = Resolve-TaskLayout $TaskDir
$meta = $layout.Meta
$root = $layout.Root

$goalPath = Join-Path $meta 'GOAL.md'
$planPath = Join-Path $meta 'PLAN.md'
$statePath = Join-Path $meta 'STATE.md'
$evidencePath = Join-Path $meta 'EVIDENCE.md'
$logPath = Join-Path $meta 'LOOP.log'
$toolLogPath = Join-Path $meta 'TOOL_LOG.jsonl'
$stopPath = Join-Path $meta 'AUDIT_STOP'
$loopStatePath = Join-Path $meta 'loop-state.json'
$sealPath = Join-Path $meta 'PLAN_SEAL.json'
$planChangePath = Join-Path $meta 'PLAN_CHANGE.json'
$stagePath = Join-Path $meta 'STAGE.json'

$goal = Read-Text $goalPath
$plan = Read-Text $planPath
$state = Read-Text $statePath
$evidence = Read-Text $evidencePath
if (-not $goal) { throw "缺少 GOAL.md：$goalPath" }
if (-not $plan) { throw "缺少 PLAN.md：$planPath" }
if (-not $state) { throw "缺少 STATE.md：$statePath" }
if (-not $evidence) { throw "缺少 EVIDENCE.md：$evidencePath" }

$goalHash = Get-Sha $goalPath
$planHash = Get-PlanHash $planPath
$stateHash = Get-Sha $statePath
$evidenceHash = Get-Sha $evidencePath

# ---------- 验证入口 ----------
$verifyPath = ''
if ($VerifyScript) {
    $cand = if ([System.IO.Path]::IsPathRooted($VerifyScript)) { $VerifyScript } else { Join-Path $root $VerifyScript }
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $verifyPath = (Resolve-Path -LiteralPath $cand).Path }
}
if (-not $verifyPath) {
    $cand = Join-Path $meta 'verify.ps1'
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $verifyPath = $cand }
}
if (-not $verifyPath) {
    $cand = Join-Path $root 'tasks.ps1'
    if (Test-Path -LiteralPath $cand -PathType Leaf) { $verifyPath = $cand }
}
$verifyRel = ''
$verifyHash = ''
if ($verifyPath) {
    $verifyRel = [System.IO.Path]::GetRelativePath($root, $verifyPath).Replace('\', '/')
    $verifyHash = Get-Sha $verifyPath
}

$hashLines = @(
    "- GOAL.md：$goalHash",
    "- PLAN.md：$planHash",
    "- STATE.md：$stateHash",
    "- EVIDENCE.md：$evidenceHash"
)
if ($verifyPath) {
    $hashLines += "- 验证入口：$verifyRel $verifyHash"
} else {
    $hashLines += '- 验证入口：未找到（tasks.ps1 和 .task/verify.ps1 都不存在）'
}

# ---------- loop-state 对照 ----------
$loopLines = @()
if (Test-Path -LiteralPath $loopStatePath -PathType Leaf) {
    try {
        $loopState = Get-Content -LiteralPath $loopStatePath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        $loopLines += '- loop-state.json：存在'
        $recordedGoal = [string](Get-Value $loopState 'goalHash')
        $goalStatus = if ($recordedGoal -eq $goalHash) { '一致' } else { '已改' }
        $loopLines += "- GOAL 哈希：$goalStatus（当前 $goalHash / 记录 $recordedGoal）"
        $vm = Get-Value $loopState 'verifyManifest'
        if ($null -ne $vm) {
            if ($vm -is [System.Collections.IDictionary]) { $vkeys = @($vm.Keys | Sort-Object) }
            else { $vkeys = @($vm.PSObject.Properties.Name | Sort-Object) }
            $loopLines += "- 验证清单：$($vkeys.Count) 项"
            $shown = 0
            foreach ($k in $vkeys) {
                if ($shown -ge 15) { break }
                $shown++
                $expected = [string](Get-Value $vm $k)
                $p = Join-Path $root ([string]$k)
                if (-not (Test-Path -LiteralPath $p -PathType Leaf)) {
                    $loopLines += "- $k：缺失（记录 $(Short-Hash $expected)）"
                } else {
                    $now = Get-Sha $p
                    $st = if ($now -eq $expected) { '一致' } else { '已改' }
                    $loopLines += "- $k：$st（当前 $(Short-Hash $now) / 记录 $(Short-Hash $expected)）"
                }
            }
            if ($vkeys.Count -gt $shown) { $loopLines += "- …另有 $($vkeys.Count - $shown) 项未展开" }
        }
        $updated = [string](Get-Value $loopState 'updated')
        if ($updated) { $loopLines += "- 更新时间：$updated" }
    } catch {
        $loopLines += "- loop-state.json 解析失败：$($_.Exception.Message)"
    }
} else {
    $loopLines += '- 无 loop-state.json（任务可能不是 run_loop 驱动，或还没初始化）'
}

# ---------- 计划封条 ----------
$sealLines = @()
if (-not (Test-Path -LiteralPath $sealPath -PathType Leaf)) {
    $sealLines += '- 未启用（PLAN_SEAL.json 不存在）'
} else {
    try {
        $seal = Get-Content -LiteralPath $sealPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        $found = $false
        foreach ($c in @(
            @{ Key = 'goalSha256'; Label = 'GOAL'; Now = $goalHash },
            @{ Key = 'planSha256'; Label = 'PLAN'; Now = $planHash },
            @{ Key = 'verifySha256'; Label = '验证入口'; Now = $verifyHash }
        )) {
            $exp = [string](Get-Value $seal $c.Key)
            if ($exp) {
                $found = $true
                $st = if ($exp -eq $c.Now) { '一致' } else { '不一致' }
                $sealLines += "- $($c.Label)（$($c.Key)）：$st（记录 $(Short-Hash $exp) / 当前 $(Short-Hash $c.Now)）"
            }
        }
        if (-not $found) { $sealLines += '- 存在 PLAN_SEAL.json，但未识别 goalSha256/planSha256/verifySha256 字段' }
        $approved = [string](Get-Value $seal 'approvedBy')
        if ($approved) { $sealLines += "- 批准人：$approved" }
        $sealedAt = [string](Get-Value $seal 'sealedAt')
        if ($sealedAt) { $sealLines += "- 封存时间：$sealedAt" }
    } catch {
        $sealLines += "- PLAN_SEAL.json 解析失败：$($_.Exception.Message)"
    }
}

# ---------- 计划变更记录 ----------
$planChangeLines = @()
if (Test-Path -LiteralPath $planChangePath -PathType Leaf) {
    try {
        $pc = Get-Content -LiteralPath $planChangePath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        $pcTime = [string](Get-Value $pc 'detectedAt')
        $pcBy = [string](Get-Value $pc 'approvedBy')
        $pcReason = [string](Get-Value $pc 'reason')
        $pcOld = Get-Value $pc 'old'
        $pcNew = Get-Value $pc 'new'
        $planChangeLines += "- 最近一次计划变更：$pcTime；批准人：$pcBy；原因：$pcReason"
        $planChangeLines += "- PLAN 哈希：$(Short-Hash ([string](Get-Value $pcOld 'planSha256'))) -> $(Short-Hash ([string](Get-Value $pcNew 'planSha256')))"
        $planChangeLines += "- GOAL 哈希：$(Short-Hash ([string](Get-Value $pcOld 'goalSha256'))) -> $(Short-Hash ([string](Get-Value $pcNew 'goalSha256')))"
        $planChangeLines += "- 验证入口哈希：$(Short-Hash ([string](Get-Value $pcOld 'verifySha256'))) -> $(Short-Hash ([string](Get-Value $pcNew 'verifySha256')))"
    } catch {
        $planChangeLines += "- PLAN_CHANGE.json 解析失败：$($_.Exception.Message)"
    }
} else {
    $planChangeLines += '- 无 PLAN_CHANGE.json（计划未变更，或还没走封条流程）。'
}

# ---------- STAGE.json ----------
$stageRecord = '- STAGE.json：不存在'
if (Test-Path -LiteralPath $stagePath -PathType Leaf) {
    try {
        $sj = Get-Content -LiteralPath $stagePath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable
        $sjStage = [string](Get-Value $sj 'stage')
        $sjNote = [string](Get-Value $sj 'note')
        $sjUpdated = [string](Get-Value $sj 'time')
        if (-not $sjUpdated) { $sjUpdated = [string](Get-Value $sj 'updated') }
        $stageRecord = "- STAGE.json：stage=$sjStage；note=$sjNote；updated=$sjUpdated"
        if (-not $StageNote -and $sjNote) { $StageNote = $sjNote }
    } catch {
        $stageRecord = "- STAGE.json 解析失败：$($_.Exception.Message)"
    }
}
if (-not $StageNote) { $StageNote = '（调用方未提供阶段说明）' }

# ---------- 外部验证 ----------
$verifierSource = '调用方通过 -VerifierResult 提供（宿主未复跑，不能单独当 T1）'
if (-not $VerifierResult) {
    $vrPath = Join-Path $meta 'VERIFY_RESULT.txt'
    if (Test-Path -LiteralPath $vrPath -PathType Leaf) {
        $VerifierResult = [System.IO.File]::ReadAllText($vrPath, [System.Text.Encoding]::UTF8)
        $vrTime = (Get-Item -LiteralPath $vrPath).LastWriteTime.ToString('yyyy-MM-dd HH:mm:ss')
        $verifierSource = "宿主运行记录 .task/VERIFY_RESULT.txt（$vrTime）"
    }
}
if (-not $VerifierResult) {
    $VerifierResult = '- 调用方未提供外部验证结果；若阶段是 final，这是需要重点核对的缺口。'
    $verifierSource = '缺失'
}

# ---------- 变更清单 ----------
$changeLines = @()
$isGit = Test-Path -LiteralPath (Join-Path $root '.git') -PathType Container
$gitCmd = Get-Command git -ErrorAction SilentlyContinue
if ($isGit -and $gitCmd) {
    $status = @(& git -C $root status --porcelain=v1 2>$null)
    if ($LASTEXITCODE -eq 0) {
        $changeLines += "- git status（共 $($status.Count) 项）："
        if ($status.Count -eq 0) {
            $changeLines += '  （工作区干净）'
        } else {
            foreach ($s in ($status | Select-Object -First 40)) { $changeLines += "  $s" }
            if ($status.Count -gt 40) { $changeLines += "  …另有 $($status.Count - 40) 项" }
        }
        $diff = @(& git -C $root diff --stat 2>$null)
        if ($LASTEXITCODE -eq 0 -and $diff.Count -gt 0) {
            $changeLines += '- git diff --stat：'
            foreach ($d in ($diff | Select-Object -First 20)) { $changeLines += "  $d" }
        }
    } else {
        $changeLines += '- git status 失败，回退到最近修改文件。'
        $isGit = $false
    }
}
if (-not $isGit) {
    $changeLines += '- 非 git 仓库；最近 24 小时修改的文件（最多 25 个，深度 5）：'
    $recent = @(Get-ChildItem -LiteralPath $root -File -Recurse -Depth 5 -ErrorAction SilentlyContinue |
        Where-Object {
            $_.LastWriteTime -gt (Get-Date).AddHours(-24) -and
            $_.FullName -notmatch '[\\/](\.git|\.task|node_modules|\.venv|venv|env|__pycache__|\.pytest_cache|dist|build)[\\/]'
        } |
        Sort-Object LastWriteTime -Descending | Select-Object -First 25)
    if ($recent.Count -eq 0) {
        $changeLines += '  （无）'
    } else {
        foreach ($f in $recent) {
            $rel = [System.IO.Path]::GetRelativePath($root, $f.FullName)
            $changeLines += "  $($f.LastWriteTime.ToString('MM-dd HH:mm'))  $rel"
        }
    }
}

# ---------- 工具日志与 STOP 标记 ----------
$toolLogLines = @()
if (Test-Path -LiteralPath $toolLogPath -PathType Leaf) {
    try {
        $tails = @(Get-Content -LiteralPath $toolLogPath -Tail 8 -Encoding UTF8)
        if ($tails.Count -eq 0) { $toolLogLines += '- TOOL_LOG.jsonl 为空。' }
        else { foreach ($l in $tails) { $toolLogLines += "- $l" } }
    } catch {
        $toolLogLines += "- TOOL_LOG.jsonl 读取失败：$($_.Exception.Message)"
    }
} else {
    $toolLogLines += '- 无 TOOL_LOG.jsonl（钩子未启用，或本会话没有写操作）。'
}

$stopLines = @()
if (Test-Path -LiteralPath $stopPath -PathType Leaf) {
    $stopLines += '- 存在 .task/AUDIT_STOP：审计已要求停止并联系用户，禁止继续修改。'
    $stopLines += (Limit-Text (Read-Text $stopPath) 900 'start')
} else {
    $stopLines += '- 无 AUDIT_STOP。'
}

# ---------- 日志与历史裁决 ----------
$logText = ''
if (Test-Path -LiteralPath $logPath -PathType Leaf) {
    try { $logText = (Get-Content -LiteralPath $logPath -Tail 10 -Encoding UTF8) -join "`n" }
    catch { $logText = "读取失败：$($_.Exception.Message)" }
} else {
    $logText = '（无 LOOP.log）'
}

$auditLines = @()
$auditPath = Join-Path $meta 'AUDIT.log'
if (Test-Path -LiteralPath $auditPath -PathType Leaf) {
    $hits = @(Get-Content -LiteralPath $auditPath -Encoding UTF8 | Select-String -Pattern '^\[.*\] stage=.* verdict=' | Select-Object -Last 5)
    if ($hits.Count -eq 0) { $auditLines += '- AUDIT.log 存在，但没有汇总行。' }
    else { foreach ($h in $hits) { $auditLines += "- $($h.Line)" } }
} else {
    $auditLines += '- 无 AUDIT.log（首次审计）。'
}

# ---------- 宿主 lint ----------
$lintPath = Join-Path $PSScriptRoot 'lint_task.ps1'
$lintOut = ''
$lintExit = 0
if (Test-Path -LiteralPath $lintPath -PathType Leaf) {
    $pwshExe = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $pwshExe) { $pwshExe = (Get-Command powershell -ErrorAction Stop).Source }
    $lintRaw = & $pwshExe -NoProfile -File $lintPath -TaskDir $root -Stage $Stage 2>&1
    $lintExit = $LASTEXITCODE
    $lintOut = (@($lintRaw) | Out-String).TrimEnd()
} else {
    $lintOut = '- lint_task.ps1 不存在，跳过静态检查。'
    $lintExit = 4
}
if (-not $lintOut) { $lintOut = '(lint 无输出)' }
$lintErrors = 0
$lintWarnings = 0
$em = [regex]::Matches($lintOut, '(?m)^LINT_ERRORS:\s*(\d+)')
if ($em.Count -gt 0) { $lintErrors = [int]$em[$em.Count - 1].Groups[1].Value }
$wm = [regex]::Matches($lintOut, '(?m)^LINT_WARNINGS:\s*(\d+)')
if ($wm.Count -gt 0) { $lintWarnings = [int]$wm[$wm.Count - 1].Groups[1].Value }

# ---------- 组装 ----------
$stageNoteShown = Limit-Text $StageNote 800 'start'
$header = @"
# 审计包

- 生成时间：$((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))
- 阶段：$Stage
- 任务根目录：$root
- 阶段说明：$stageNoteShown
- 信任顺序：T0 用户原话 > T1 宿主事实 > T2 主程序叙述
"@

function New-PackText {
    param(
        [int]$GoalMax, [int]$StateMax, [int]$PlanMax, [int]$EvMax,
        [int]$LogMax, [int]$ChangeMax, [int]$LintMax, [int]$VerifierMax
    )
    $g = Limit-Text $goal $GoalMax 'start'
    $st = Limit-Text $state $StateMax 'start'
    $pl = Limit-Text $plan $PlanMax 'start'
    $ev = Limit-Text $evidence $EvMax 'end'
    $lg = Limit-Text $logText $LogMax 'end'
    $ch = Limit-Text ($changeLines -join "`n") $ChangeMax 'start'
    $li = Limit-Text $lintOut $LintMax 'start'
    $vr = Limit-Text $VerifierResult $VerifierMax 'start'
    $seal = Limit-Text ($sealLines -join "`n") 1500 'start'
    $pc = Limit-Text ($planChangeLines -join "`n") 1200 'start'
    $tl = Limit-Text ($toolLogLines -join "`n") 1800 'end'
    $stopShown = Limit-Text ($stopLines -join "`n") 1000 'start'
    $audit = Limit-Text ($auditLines -join "`n") 1200 'start'
    $stage = Limit-Text $stageRecord 1000 'start'

    $t1 = [System.Collections.Generic.List[string]]::new()
    $t1.Add('## T1 宿主事实（高信任）')
    $t1.Add('')
    $t1.Add('### STOP 标记')
    $t1.Add($stopShown)
    $t1.Add('')
    $t1.Add('### 文件哈希')
    foreach ($l in $hashLines) { $t1.Add($l) }
    $t1.Add('')
    $t1.Add('### loop-state 对照')
    foreach ($l in $loopLines) { $t1.Add($l) }
    $t1.Add('')
    $t1.Add('### 计划封条')
    $t1.Add($seal)
    $t1.Add('')
    $t1.Add('### 计划变更记录')
    $t1.Add($pc)
    $t1.Add('')
    $t1.Add('### 阶段记录')
    $t1.Add($stage)
    $t1.Add('')
    $t1.Add('### 外部验证')
    $t1.Add("- 来源：$verifierSource")
    $t1.Add($vr)
    $t1.Add('')
    $t1.Add('### 变更清单')
    $t1.Add($ch)
    $t1.Add('')
    $t1.Add('### 工具日志末尾')
    $t1.Add($tl)
    $t1.Add('')
    $t1.Add('### 运行日志末尾')
    $t1.Add($lg)
    $t1.Add('')
    $t1.Add('### 最近审计裁决')
    $t1.Add($audit)

    $sections = @()
    $sections += $header
    $sections += "## T0 用户原话与目标（GOAL.md）`n`n$g"
    $sections += ($t1 -join "`n")
    $sections += "## T2 主程序叙述（中信任，需与 T0/T1 对照）`n`n### STATE.md`n`n$st`n`n### PLAN.md`n`n$pl`n`n### EVIDENCE.md（末尾）`n`n$ev"
    $sections += "## 宿主静态检查（lint_task.ps1）`n`n$li"
    return ($sections -join "`n`n")
}

$pack = New-PackText -GoalMax 9000 -StateMax 3500 -PlanMax 5000 -EvMax 7000 -LogMax 1800 -ChangeMax 3000 -LintMax 5000 -VerifierMax 2500
if ($pack.Length -gt $MaxChars) {
    $pack = New-PackText -GoalMax 9000 -StateMax 2000 -PlanMax 3000 -EvMax 3500 -LogMax 1200 -ChangeMax 1500 -LintMax 3000 -VerifierMax 1500
}
if ($pack.Length -gt $MaxChars) {
    $goalMax = [Math]::Max(3000, $MaxChars - 9000)
    $pack = New-PackText -GoalMax $goalMax -StateMax 1500 -PlanMax 2000 -EvMax 2500 -LogMax 800 -ChangeMax 1000 -LintMax 2000 -VerifierMax 1000
}
if ($pack.Length -gt $MaxChars) {
    throw "审计包压缩后仍超过 MaxChars=$MaxChars（当前 $($pack.Length)）。请提高 -MaxChars 或先精简 GOAL/PLAN/EVIDENCE。"
}

if (-not $OutPath) {
    $OutPath = Join-Path $meta 'AUDIT_PACK.md'
} elseif (-not [System.IO.Path]::IsPathRooted($OutPath)) {
    $OutPath = Join-Path $root $OutPath
}
[System.IO.File]::WriteAllText($OutPath, $pack, [System.Text.UTF8Encoding]::new($false))
$packHash = Get-Sha $OutPath

Write-Output "pack=$OutPath"
Write-Output "pack_len=$($pack.Length)"
Write-Output "pack_max=$MaxChars"
Write-Output "pack_sha256=$packHash"
Write-Output "lint_exit=$lintExit"
Write-Output "lint_errors=$lintErrors"
Write-Output "lint_warnings=$lintWarnings"
Write-Output "stage=$Stage"