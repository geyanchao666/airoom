#requires -Version 7.0
# 计划封条：计划门禁通过后，把 GOAL/PLAN/验证入口的哈希封存。
# 用法:
#   pwsh -NoProfile -File seal_plan.ps1 -TaskDir <项目根> -Check
#   pwsh -NoProfile -File seal_plan.ps1 -TaskDir <项目根> -Approve -ApprovedBy user
#   pwsh -NoProfile -File seal_plan.ps1 -TaskDir <项目根> -Approve -ApprovedBy auditor -Reason "执行中发现 X，调整 A3"
param(
    [Parameter(Mandatory=$true)][string]$TaskDir,
    [switch]$Check,
    [switch]$Approve,
    [string]$ApprovedBy = 'user',
    [string]$Reason = '',
    [string]$VerifyScript = '',
    [switch]$AckGoalChange
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

$layout = Resolve-TaskLayout $TaskDir
$meta = $layout.Meta
$root = $layout.Root

$goalPath = Join-Path $meta 'GOAL.md'
$planPath = Join-Path $meta 'PLAN.md'
$sealPath = Join-Path $meta 'PLAN_SEAL.json'
$changePath = Join-Path $meta 'PLAN_CHANGE.json'
$lintPath = Join-Path $PSScriptRoot 'lint_task.ps1'

if (-not (Test-Path -LiteralPath $goalPath -PathType Leaf)) { throw "缺少 GOAL.md：$goalPath" }
if (-not (Test-Path -LiteralPath $planPath -PathType Leaf)) { throw "缺少 PLAN.md：$planPath" }

# 验证入口：显式参数 > .task/verify.ps1 > tasks.ps1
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
if (-not $verifyPath) {
    Write-Output 'status=no_verifier'
    Write-Output '缺少外部验证入口：请补 .task/verify.ps1 或 tasks.ps1，或用 -VerifyScript 指定。'
    exit 2
}

$goalHash = Get-Sha $goalPath
$planHash = Get-PlanHash $planPath
$verifyHash = Get-Sha $verifyPath
$verifyRel = [System.IO.Path]::GetRelativePath($root, $verifyPath).Replace('\', '/')

$current = [ordered]@{
    goalSha256 = $goalHash
    planSha256 = $planHash
    verifySha256 = $verifyHash
    verifyPath = $verifyRel
}

# 先跑静态检查；有硬错误就不封
$lintOut = ''
$lintErrors = 0
$lintWarnings = 0
$lintExit = 0
if (Test-Path -LiteralPath $lintPath -PathType Leaf) {
    $pwshExe = (Get-Command pwsh -ErrorAction SilentlyContinue).Source
    if (-not $pwshExe) { $pwshExe = (Get-Command powershell -ErrorAction Stop).Source }
    $lintRaw = & $pwshExe -NoProfile -File $lintPath -TaskDir $root -Stage plan 2>&1
    $lintExit = $LASTEXITCODE
    $lintOut = (@($lintRaw) | Out-String).TrimEnd()
    $em = [regex]::Matches($lintOut, '(?m)^LINT_ERRORS:\s*(\d+)')
    if ($em.Count -gt 0) { $lintErrors = [int]$em[$em.Count - 1].Groups[1].Value }
    $wm = [regex]::Matches($lintOut, '(?m)^LINT_WARNINGS:\s*(\d+)')
    if ($wm.Count -gt 0) { $lintWarnings = [int]$wm[$wm.Count - 1].Groups[1].Value }
} else {
    Write-Output 'status=no_lint'
    Write-Output '找不到 lint_task.ps1，拒绝封计划。'
    exit 2
}

if ($lintExit -ne 0) {
    Write-Output 'status=lint_failed'
    Write-Output "lint_exit=$lintExit"
    Write-Output 'lint 脚本异常退出，拒绝封存。lint 输出：'
    Write-Output $lintOut
    exit 2
}

if ($lintErrors -gt 0) {
    Write-Output 'status=lint_failed'
    Write-Output "lint_errors=$lintErrors"
    Write-Output "lint_warnings=$lintWarnings"
    Write-Output '计划有硬错误，拒绝封存。lint 输出：'
    Write-Output $lintOut
    exit 2
}

$old = $null
if (Test-Path -LiteralPath $sealPath -PathType Leaf) {
    try { $old = Get-Content -LiteralPath $sealPath -Raw -Encoding UTF8 | ConvertFrom-Json -AsHashtable }
    catch { $old = $null }
}

$same = $false
if ($old) {
    $same = (
        ([string](Get-Value $old 'goalSha256') -eq $goalHash) -and
        ([string](Get-Value $old 'planSha256') -eq $planHash) -and
        ([string](Get-Value $old 'verifySha256') -eq $verifyHash)
    )
}

if ($Check) {
    if (-not $old) {
        Write-Output 'status=missing'
        Write-Output 'PLAN_SEAL.json 不存在：计划尚未经计划门禁封存。'
        exit 2
    }
    if ($same) {
        Write-Output 'status=ok'
        Write-Output "goal=$(Short-Hash $goalHash) plan=$(Short-Hash $planHash) verify=$(Short-Hash $verifyHash)"
        exit 0
    }
    Write-Output 'status=changed'
    Write-Output "old_goal=$(Short-Hash ([string](Get-Value $old 'goalSha256'))) new_goal=$(Short-Hash $goalHash)"
    Write-Output "old_plan=$(Short-Hash ([string](Get-Value $old 'planSha256'))) new_plan=$(Short-Hash $planHash)"
    Write-Output "old_verify=$(Short-Hash ([string](Get-Value $old 'verifySha256'))) new_verify=$(Short-Hash $verifyHash)"
    exit 2
}

$goalChanged = $false
if ($old) { $goalChanged = ([string](Get-Value $old 'goalSha256') -ne $goalHash) }
if ($goalChanged -and $Approve -and -not $AckGoalChange) {
    Write-Output 'status=goal_changed_requires_user'
    Write-Output 'GOAL 已变化：审计通过不能直接重封；用户确认后加 -AckGoalChange。'
    exit 2
}

if ($old -and -not $same -and -not $Approve) {
    $change = [ordered]@{
        detectedAt = (Get-Date -Format o)
        approvedBy = ''
        reason = ''
        old = [ordered]@{
            goalSha256 = [string](Get-Value $old 'goalSha256')
            planSha256 = [string](Get-Value $old 'planSha256')
            verifySha256 = [string](Get-Value $old 'verifySha256')
            verifyPath = [string](Get-Value $old 'verifyPath')
        }
        new = $current
    }
    [System.IO.File]::WriteAllText($changePath, ($change | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
    Write-Output 'status=changed'
    Write-Output '计划自上次封存后发生变化，已写 .task/PLAN_CHANGE.json；需要重新批准（-Approve）后才能继续。'
    Write-Output "old_goal=$(Short-Hash ([string](Get-Value $old 'goalSha256'))) new_goal=$(Short-Hash $goalHash)"
    Write-Output "old_plan=$(Short-Hash ([string](Get-Value $old 'planSha256'))) new_plan=$(Short-Hash $planHash)"
    Write-Output "old_verify=$(Short-Hash ([string](Get-Value $old 'verifySha256'))) new_verify=$(Short-Hash $verifyHash)"
    exit 2
}

if ($old -and $same) {
    Write-Output 'status=unchanged'
    Write-Output "seal=$sealPath"
    Write-Output "goal=$(Short-Hash $goalHash) plan=$(Short-Hash $planHash) verify=$(Short-Hash $verifyHash)"
    exit 0
}

if ($old -and -not $same -and $Approve) {
    $change = [ordered]@{
        detectedAt = (Get-Date -Format o)
        approvedBy = $ApprovedBy
        reason = $Reason
        old = [ordered]@{
            goalSha256 = [string](Get-Value $old 'goalSha256')
            planSha256 = [string](Get-Value $old 'planSha256')
            verifySha256 = [string](Get-Value $old 'verifySha256')
            verifyPath = [string](Get-Value $old 'verifyPath')
        }
        new = $current
    }
    [System.IO.File]::WriteAllText($changePath, ($change | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))
}

$seal = [ordered]@{
    version = 1
    goalSha256 = $goalHash
    planSha256 = $planHash
    verifySha256 = $verifyHash
    verifyPath = $verifyRel
    approvedBy = $ApprovedBy
    sealedAt = (Get-Date -Format o)
    reason = $Reason
    lintErrors = $lintErrors
    lintWarnings = $lintWarnings
}
[System.IO.File]::WriteAllText($sealPath, ($seal | ConvertTo-Json -Depth 6), [System.Text.UTF8Encoding]::new($false))

Write-Output 'status=sealed'
Write-Output "seal=$sealPath"
Write-Output "goal=$(Short-Hash $goalHash) plan=$(Short-Hash $planHash) verify=$(Short-Hash $verifyHash)"
Write-Output "approvedBy=$ApprovedBy"
Write-Output "lint_errors=$lintErrors"
Write-Output "lint_warnings=$lintWarnings"
if ($Reason) { Write-Output "reason=$Reason" }
exit 0
