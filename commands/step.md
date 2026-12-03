---
description: 执行目标工作台的下一步：自己选行动，写清目标链接，验证并追加证据
---

执行目标工作台的下一步。

## 0. 前置：计划封条

- 先跑 `pwsh -NoProfile -File $env:USERPROFILE\.claude\workflow\auditor\seal_plan.ps1 -TaskDir <项目根> -Check`
- 任务用自定义验证入口的，本节 `-Check`、`plan_change` 和 7.5 的 `audit_gate` 都要加 `-VerifyScript <路径>`。
- `status=ok`：计划未变，继续。
- `status=changed`：PLAN/GOAL/验证入口变了。不要直接执行；先跑
  `audit_gate.ps1 -TaskDir <项目根> -Stage plan_change -Reason "<改了什么、为什么>"`，
  审计 PASS 后会自动重新封存，再继续。
- GOAL 也变了：不要自己改；先向用户确认，确认后才在 plan_change 上加 `-AckGoalChange`。
  `status=goal_changed_requires_user` / `gate_status=blocked_goal_change` 都是停止信号。
- `status=missing`：计划从未封存，先走 `/task` 的计划门禁，不要执行。

## 流程

1. **读** `.task/GOAL.md`、`.task/STATE.md`、`.task/PLAN.md`、`.task/EVIDENCE.md`
   - 缺 GOAL/PLAN/EVIDENCE：告诉用户先运行 `/task <任务描述>`，然后停止
   - GOAL 是硬契约；STATE/PLAN 是当前工作假设，可以改
   - 有 `.task/AUDIT_VERDICT.json` 的，读 `direction` 段：按 `NEXT/NOT_DO/CUT` 选下一步；要偏离先写 `DIRECTION_DEVIATION: <理由>` 并停下重审

2. **选下一步（不要机械做第一条）**
   - 先做目标自检：目标还是用户要的吗？当前路线还有效吗？有没有更便宜/更简单的方案？有问题就写 `GOAL_CHANGE` 或改 PLAN，不要闷头做。
   - 涉及外部 API/选型/安装/配置，而 STATE 没有「外部信息与来源」的：先用 `WebSearch` 补专业来源调研（≥3 个），写进 STATE 再动手。
   - 再回答：现在哪个成功信号 `S<id>` 最需要推进？哪个行动收益最大/风险最低？
   - 检查 PLAN 的顺序还成立吗？如果不成立，改 PLAN，在"计划变更记录"写原因，并准备在 EVIDENCE 写 `计划变更：...`
   - 选一个行动；如果 PLAN 里没有合适的，新增一个
   - 不能把行动对应到任何 `S<id>`：不要做，回去改目标/计划

3. **对齐与风险检查**
   - 用一句话说明：这个行动对应哪个 `S<id>`？为什么现在做？
   - **C 类**（不可逆/系统级：装软件、改自启、改系统代理、删数据）：先说明影响和回滚，等用户确认再动手；非交互运行在 EVIDENCE 写 `BLOCKED: C 类操作需要人工确认` 并停止
   - 目标本身有问题：在 EVIDENCE 写 `GOAL_CHANGE: <理由>` 并停止；不要改 GOAL
   - 计划有问题：改 PLAN + 变更记录；不要写 REPLAN 文件

4. **只做一个行动**。先告诉用户要改哪些文件/系统，再动手。
   - git 仓库：先跑 `git status --porcelain`，记下已有的未提交文件。本步要改的文件已在未提交列表里：先问用户；非交互运行在 EVIDENCE 写 `BLOCKED: 工作区有本步文件的未提交改动` 并停止
   - `.task/BASE` 不存在：动手前写当前 HEAD（有提交）或 `EMPTY`（没有提交）
   - 默认一个可验证行为；用户明确说"连续做"才连续，且每个行动都要独立证据

5. **验证**
   - 先跑行动自己的验证命令
   - 再跑任务类型的默认验证：
     - code：`.\tasks.ps1 test` 或项目现有测试
     - ops：`pwsh -File .task/verify.ps1`
     - research：核对来源/证据清单
   - 贴**真实输出**；失败最多修 2 次，还不行就 `BLOCKED` 或停下来报告，不要跳过

6. **追加 EVIDENCE（只追加，不覆盖）**
   - 按模板写：目标 `S<id>`、做了什么、验证输出、结果、目标影响、新发现、计划变更、风险
   - 没有真实输出，不许写 PASS
   - 认为目标已达成：追加 `GOAL_ACHIEVED: <证据摘要>`，然后做第 8 步

7. **更新 STATE / PLAN**
   - STATE：新事实、被推翻的假设、决策、风险、下一步候选
   - PLAN：勾掉/调整行动；计划变了写变更记录
   - git 仓库：只 add 本步产出的文件 + `.task` 下本轮改的文件：
     `git add <本步产出的文件...> .task/STATE.md .task/PLAN.md .task/EVIDENCE.md .task/BASE`
     `git commit -m "step: <行动>"`
     禁止 `git add -A` / `git add .`；本步之外的未提交改动保持原样；不是 git 仓库就跳过并注明

7.5 **阶段审计（必须）**
   - 追加 EVIDENCE、更新 STATE/PLAN 后，运行：
     ```powershell
     pwsh -NoProfile -File $env:USERPROFILE\.claude\workflow\auditor\audit_gate.ps1 -TaskDir <项目根> -Stage step -StageNote "A1 完成：<一句话>" -VerifierCommand "<本行动验证命令>"
     ```
   - 用了自定义验证入口的，追加 `-VerifyScript <路径>`；否则审计包会按默认入口找。
   - `gate_status=pass`：继续第 8 步。
   - `gate_status=changes`：先看输出里的 `audit_reason` 段，用一句人话把原因告诉用户；再读 `.task/AUDIT_VERDICT.json`。有 `direction` 字段就按 `DIRECTION/WHY/NEXT/NOT_DO/CUT` 执行：`ADJUST` 先改 PLAN 并在 EVIDENCE 写“计划变更：...”，过 `plan_change` 审计前不开新行动；不要把方向问题当成证据格式来修。同一阶段最多 2 次 CHANGES，第 3 次会 STOP。
   - `gate_status=stop`：停止，把输出里的 `audit_reason` / `AUDIT_VERDICT.json` 的 `USER:` 段用大白话转告用户，不要继续。`DIRECTION=PIVOT/STOP` 同样停止。
   - 要偏离方向裁决的 `NEXT/NOT_DO/CUT`：先在 EVIDENCE 写 `DIRECTION_DEVIATION: <理由>`，然后停下重审，不要直接继续。
   - `gate_status=blocked_plan_seal`：计划未封存或已变更，先按第 0 节处理，不要继续执行。
   - `gate_status=error` / `seal_failed`：按输出修，不要绕过门禁。
   - 本步写了 `GOAL_ACHIEVED`：把 `-Stage step` 改为 `-Stage final`，在交给用户前跑最终审计；审计 PASS 也不等于用户验收。

8. **停下报告**
   - 一页摘要：做了什么、对应哪个 `S<id>`、验证输出、目标影响、下一步候选；详细日志放 EVIDENCE，不整段贴终端
   - 默认停；用户说"连续做 N 步"才继续；失败/BLOCKED/GOAL_CHANGE/C 类立即停
   - 如果写了 `GOAL_ACHIEVED`：提醒用户跑 `/review`（或循环的最终审查），不要自己宣布完成

## 硬规则

- 不许改 GOAL 的"用户原话 / 成功信号 / 非目标"；目标变了只能写 `GOAL_CHANGE`
- `-AckGoalChange` / `-AckVerifyChanges` / `-AckBlocked` 只能在用户明确同意后使用；不要自己决定
- 不许改验证脚本/测试来让结果通过；要改先停下来问用户
- 不许覆盖 EVIDENCE；只能追加
- 不许没有验证输出就写 PASS/完成
- C 类操作没有用户确认，不许执行；非交互就写 BLOCKED
- 不许把行动做成和目标无关的"顺手改"；每一步都要能对应 `S<id>`
- 关键外部 claim 没有专业来源，不许当作事实写进 STATE/PLAN
- 不许一次勾多个行动；用户要连续做，也要逐个记录证据
- 报错原样贴，不要总结成"有点问题"
- 计划封条不是 `status=ok`，不许执行
- 每步追加 EVIDENCE 后必须过 `audit_gate.ps1 -Stage step`；没有 PASS 不许报告完成
- 审计 STOP、`DIRECTION=PIVOT/STOP` 或连续 CHANGES 未处理，不许继续下一步；偏离 `NEXT/NOT_DO/CUT` 必须先写 `DIRECTION_DEVIATION: <理由>` 并停下重审
