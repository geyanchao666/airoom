#requires -Version 7.0
# 只读静态检查：GOAL/PLAN 结构、S 覆盖、行动验证、外部来源域名。
# 用法: pwsh -NoProfile -File lint_task.ps1 -TaskDir <项目根或 .task> -Stage plan|step|final|plan_change
param(
    [Parameter(Mandatory=$true)][string]$TaskDir,
    [ValidateSet('plan','step','final','plan_change')][string]$Stage = 'step'
)

$ErrorActionPreference = 'Stop'
. (Join-Path $PSScriptRoot 'common.ps1')

function Get-Section([string]$text, [string]$name) {
    $pattern = '(?ms)^#{2,3}\s*' + [regex]::Escape($name) + '\s*\r?\n(.*?)(?=^#{2,3}\s|\z)'
    $m = [regex]::Match($text, $pattern)
    if ($m.Success) { return $m.Groups[1].Value.Trim() }
    return ''
}

function Test-DomainList([string]$hostName, [string[]]$domains) {
    foreach ($d in $domains) {
        if ($hostName -eq $d -or $hostName.EndsWith('.' + $d)) { return $true }
    }
    return $false
}

function Hide-Secrets([string]$url) {
    $u = [regex]::Replace($url, '(?i)(token|key|secret|password|passwd)=([^&]+)', '$1=***')
    if ($u.Length -gt 120) { $u = $u.Substring(0, 120) + '…' }
    return $u
}

$meta = (Resolve-TaskLayout $TaskDir).Meta

$goal = Read-Text (Join-Path $meta 'GOAL.md')
$state = Read-Text (Join-Path $meta 'STATE.md')
$plan = Read-Text (Join-Path $meta 'PLAN.md')
$evidence = Read-Text (Join-Path $meta 'EVIDENCE.md')

$errors = [System.Collections.Generic.List[string]]::new()
$warnings = [System.Collections.Generic.List[string]]::new()

if (-not $goal) {
    Write-Output '## Lint 结果（宿主静态检查）'
    Write-Output ''
    Write-Output '- 错误：缺少 GOAL.md，无法检查。'
    Write-Output ''
    Write-Output 'LINT_ERRORS: 1'
    Write-Output 'LINT_WARNINGS: 0'
    Write-Output 'TASK_TYPE: '
    exit 2
}

# ---------- GOAL 结构 ----------
foreach ($s in @('用户原话','任务类型','成功信号','非目标','约束','未决问题','目标变更记录')) {
    if ($goal -notmatch ('(?m)^#{2,3}\s*' + [regex]::Escape($s) + '\s*$')) {
        $warnings.Add("GOAL 缺少章节：$s")
    }
}
if ($goal -notmatch '(?m)^#{2,3}\s*用户原话\s*$') {
    $errors.Add('GOAL 缺少「用户原话」，无法核对是否缩水')
}

$typeSection = Get-Section $goal '任务类型'
$taskType = ($typeSection -replace '^\s*[-*]\s*', '').Trim()
if (-not $taskType) { $warnings.Add('GOAL 没有明确任务类型（code/research/mixed/...）') }

$signalSection = Get-Section $goal '成功信号'
$signals = @(
    [regex]::Matches($signalSection, '(?m)^\s*[-*]\s*(S\d+)\s*[:：]') |
        ForEach-Object { $_.Groups[1].Value.ToUpperInvariant() } |
        Select-Object -Unique
)
if ($signals.Count -eq 0) {
    $errors.Add('GOAL 的「成功信号」里没有 S1..Sn，无法验收')
}

$goalChange = Get-Section $goal '目标变更记录'
if ($goalChange -and $goalChange -notmatch '^\s*[-*]?\s*无\s*$') {
    $warnings.Add('GOAL 有变更记录，审计时需核对是否经用户确认')
}

# ---------- PLAN 结构 ----------
if (-not $plan) {
    $errors.Add('缺少 .task/PLAN.md')
} else {
    if ($plan -notmatch '(?m)^#{2,3}\s*当前路线\s*$') { $warnings.Add('PLAN 缺少「当前路线」') }
    if ($plan -notmatch '(?m)^#{2,3}\s*计划变更记录\s*$') { $warnings.Add('PLAN 缺少「计划变更记录」') }

    $route = Get-Section $plan '当前路线'
    if (-not $route) { $route = $plan }
    $actionMatches = [regex]::Matches($route, '(?m)^\s*[-*]\s*\[([ xX])\]\s*(A\d+)\s*[:：]\s*(.+)$')
    if ($actionMatches.Count -eq 0) {
        $errors.Add('PLAN 没有可识别的行动（形如 - [ ] A1: ...）')
    }

    $covered = @{}
    for ($i = 0; $i -lt $actionMatches.Count; $i++) {
        $m = $actionMatches[$i]
        $checked = $m.Groups[1].Value -ne ' '
        $aid = $m.Groups[2].Value
        $title = $m.Groups[3].Value.Trim()
        $start = $m.Index
        $end = if ($i + 1 -lt $actionMatches.Count) { $actionMatches[$i + 1].Index } else { $route.Length }
        $block = $route.Substring($start, $end - $start)

        if (-not $title) { $warnings.Add("$aid 标题为空") }
        if ($Stage -eq 'final' -and -not $checked) {
            $warnings.Add("$aid 未勾选完成，但阶段是 final")
        }

        $targetMatch = [regex]::Match($block, '(?m)^\s*目标\s*[:：]\s*(.+)$')
        if (-not $targetMatch.Success) {
            $errors.Add("$aid 缺少「目标：Sx」")
        } else {
            $targetText = $targetMatch.Groups[1].Value
            $sids = @(
                [regex]::Matches($targetText, 'S\d+') |
                    ForEach-Object { $_.Value.ToUpperInvariant() } |
                    Select-Object -Unique
            )
            if ($sids.Count -eq 0) {
                $errors.Add("$aid 的「目标」没有指向任何 S 编号")
            }
            foreach ($sid in $sids) {
                if ($signals -notcontains $sid) {
                    $errors.Add("$aid 指向 $sid，但 GOAL 没有这个成功信号")
                }
                $covered[$sid] = $true
            }
        }

        $verifyMatch = [regex]::Match($block, '(?m)^\s*验证\s*[:：]\s*(.+)$')
        if (-not $verifyMatch.Success) {
            $warnings.Add("$aid 缺少「验证」")
        } else {
            $verifyText = $verifyMatch.Groups[1].Value.Trim()
            if (-not $verifyText) {
                $warnings.Add("$aid 的「验证」为空")
            } elseif ($verifyText -notmatch '(?i)(`|pwsh|powershell|python|pytest|npm|pnpm|yarn|node|deno|bun|dotnet|cargo|go\s+test|make|git\s|curl|Invoke-|Test-Path|tsc|eslint|ruff|mypy|vitest|jest)') {
                $warnings.Add("$aid 的验证不像可执行命令：$verifyText")
            }
        }
    }

    foreach ($sid in $signals) {
        if (-not $covered.ContainsKey($sid)) {
            $warnings.Add("$sid 没有对应行动")
        }
    }

    $planChange = Get-Section $plan '计划变更记录'
    if ($planChange -and $planChange -notmatch '^\s*[-*]?\s*无\s*$') {
        $warnings.Add('PLAN 有变更记录，审计时需核对是否经审计员/用户批准')
    }
}

# ---------- 来源域名 ----------
$professional = @(
    'github.com','githubusercontent.com','gitlab.com','bitbucket.org',
    'arxiv.org','doi.org','acm.org','ieee.org','usenix.org','springer.com','sciencedirect.com','nature.com',
    'w3.org','rfc-editor.org','ietf.org','unicode.org','ecma-international.org','iso.org',
    'python.org','pypi.org','nodejs.org','npmjs.com','rust-lang.org','crates.io','go.dev','golang.org',
    'kubernetes.io','docker.com','postgresql.org','sqlite.org','redis.io','nginx.org','apache.org',
    'mozilla.org','kernel.org','openssl.org','learn.microsoft.com','docs.microsoft.com',
    'developer.apple.com','developer.android.com','anthropic.com','openai.com','deepseek.com',
    'cloud.google.com','aws.amazon.com','azure.com','google.com'
)
$media = @(
    'zhihu.com','csdn.net','juejin.cn','cnblogs.com','weixin.qq.com','mp.weixin.qq.com',
    'toutiao.com','baijiahao.baidu.com','36kr.com','sspai.com','bilibili.com','youtube.com','youtu.be',
    'x.com','twitter.com','medium.com','substack.com','dev.to','jianshu.com','sohu.com',
    'sina.com.cn','163.com','qq.com'
)
$community = @(
    'stackoverflow.com','stackexchange.com','reddit.com','news.ycombinator.com','quora.com',
    'v2ex.com','segmentfault.com'
)

$allText = @($goal, $state, $plan, $evidence) -join "`n"
$rawUrls = @(
    [regex]::Matches($allText, 'https?://[^\s<>"'')]+') |
        ForEach-Object { $_.Value.TrimEnd([char[]]@('.',',',';',':','!','?','，','。','；','：','！','？','）',')')) } |
        Select-Object -Unique
)

$proHosts = @{}
$mediaHosts = @{}
$communityHosts = @{}
$unknownHosts = @{}
$urlCount = 0
foreach ($u in $rawUrls) {
    $hostName = ''
    try { $hostName = ([Uri]$u).Host.ToLowerInvariant() } catch { continue }
    if (-not $hostName) { continue }
    $urlCount++
    if (Test-DomainList $hostName $media) {
        if (-not $mediaHosts.ContainsKey($hostName)) { $mediaHosts[$hostName] = @() }
        $mediaHosts[$hostName] += $u
    } elseif (Test-DomainList $hostName $professional) {
        if (-not $proHosts.ContainsKey($hostName)) { $proHosts[$hostName] = @() }
        $proHosts[$hostName] += $u
    } elseif (Test-DomainList $hostName $community) {
        if (-not $communityHosts.ContainsKey($hostName)) { $communityHosts[$hostName] = @() }
        $communityHosts[$hostName] += $u
    } elseif ($hostName -match '(?i)(^|\.)(gov|edu|ac\.[a-z]{2}|gov\.[a-z]{2}|edu\.[a-z]{2})$' -or $hostName -match '^docs\.') {
        if (-not $proHosts.ContainsKey($hostName)) { $proHosts[$hostName] = @() }
        $proHosts[$hostName] += $u
    } else {
        if (-not $unknownHosts.ContainsKey($hostName)) { $unknownHosts[$hostName] = @() }
        $unknownHosts[$hostName] += $u
    }
}

$sourceLines = [System.Collections.Generic.List[string]]::new()
if ($urlCount -eq 0) {
    $sourceLines.Add('- 未发现外部 URL。')
    if ($taskType -match '(?i)research|mixed|调研|研究|混合') {
        $warnings.Add('研究/混合任务没有外部来源')
    }
} else {
    foreach ($cat in @(
        @{ Name = '专业来源（一手/官方/标准/论文）'; Hosts = $proHosts },
        @{ Name = '媒体/自媒体（按规则不能作为专业依据）'; Hosts = $mediaHosts },
        @{ Name = '社区问答（非一手，只能当线索）'; Hosts = $communityHosts },
        @{ Name = '未分类（需审计员核对）'; Hosts = $unknownHosts }
    )) {
        if ($cat.Hosts.Count -eq 0) { continue }
        $sourceLines.Add("### $($cat.Name)")
        foreach ($h in @($cat.Hosts.Keys | Sort-Object)) {
            $examples = @($cat.Hosts[$h] | Select-Object -First 2 | ForEach-Object { Hide-Secrets $_ })
            $sourceLines.Add("- $h（$($cat.Hosts[$h].Count) 条）例：$($examples -join ' ； ')")
        }
    }
    if ($mediaHosts.Count -gt 0) { $warnings.Add("存在媒体/自媒体来源：$(@($mediaHosts.Keys | Sort-Object) -join ', ')") }
    if ($communityHosts.Count -gt 0) { $warnings.Add("存在社区来源，非一手证据：$(@($communityHosts.Keys | Sort-Object) -join ', ')") }
    if ($unknownHosts.Count -gt 0) { $warnings.Add("存在未分类来源，需核对：$(@($unknownHosts.Keys | Sort-Object) -join ', ')") }
    if ($taskType -match '(?i)research|mixed|调研|研究|混合' -and $proHosts.Count -eq 0) {
        $warnings.Add('研究/混合任务没有专业来源')
    }
}

# ---------- 输出 ----------
$lines = [System.Collections.Generic.List[string]]::new()
$lines.Add('## Lint 结果（宿主静态检查）')
$lines.Add('')
$lines.Add('### 计划与目标')
if ($errors.Count -eq 0 -and $warnings.Count -eq 0) {
    $lines.Add('- 未发现问题。')
} else {
    foreach ($e in $errors) { $lines.Add("- 错误：$e") }
    foreach ($w in $warnings) { $lines.Add("- 警告：$w") }
}
$lines.Add('')
$lines.Add('### 来源')
foreach ($l in $sourceLines) { $lines.Add($l) }
$lines.Add('')
$lines.Add("LINT_ERRORS: $($errors.Count)")
$lines.Add("LINT_WARNINGS: $($warnings.Count)")
$lines.Add("TASK_TYPE: $taskType")
Write-Output ($lines -join "`n")