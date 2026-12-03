# 目标工作台：把中大型任务交给 AI

任务一大，目标、状态、计划、证据就散在对话里；模型会忘记为什么做、做到哪、什么算完成。这套工作台把四件事固定下来：

- `GOAL.md`：目标契约，成功信号编号 `S1..Sn`
- `STATE.md`：当前事实、假设、决策、风险
- `PLAN.md`：活路线图，模型自己排顺序
- `EVIDENCE.md`：只追加的行动和验证输出
- 外部验证（`tasks.ps1 test` / `verify.ps1`）是硬门

## 5 分钟上手

需要：Windows 10/11 + PowerShell 7（`pwsh`）+ Claude Code CLI（`claude` 在 PATH）。

```powershell
git clone https://github.com/geyanchao666/airoom.git $env:USERPROFILE\.claude\workflow
pwsh -File $env:USERPROFILE\.claude\workflow\install.ps1
```

`install.ps1` 会复制三个命令到 `~/.claude/commands`，并检查 `pwsh`、`claude`、`run_loop.ps1`、`audit_gate.ps1` 是否就位；只检查不复制用 `-Check`。如果 PowerShell 拦截脚本，改用 `pwsh -ExecutionPolicy Bypass -File ...`。装完重启 Claude Code（或新开会话）即可使用 `/task`。

运行环境：脚本按当前 Claude Code CLI 的 `-p`、`--output-format json`、`--session-id`/`--resume` 参数编写，升级 CLI 后先跑 `tests/audit-v3.ps1` 和一次真实审计。命令文件默认引用 `$env:USERPROFILE\.claude\workflow`；装到其他目录时需要同步改命令里的路径。

## 个人适配假设

这套工作台按一个人的 Windows 环境调优，不追求通用：

- Windows 10/11 + PowerShell 7 + Claude Code CLI。
- 主程序使用 ds-flash；审计同模型，不换模型。
- 中文工作台；STOP 通知用本机提示音 + `msg.exe`，没有远程推送。
- 单人或两人小项目优先；多人协作、CI、跨平台不覆盖。

## 仓库结构

```text
run_loop.ps1          无人值守循环
install.ps1           部署 /task /step /review 并自检
commands/             三个命令的源文件
auditor/              审计门、计划封条、审计包、审计员章程
tests/audit-v3.ps1    128 项回归检查
```

中任务：

```text
/task 给项目加一个导出诊断日志的功能
/step
/review
```

`/task` 先做目标审计和只读发现，确认后生成 `.task/`；`/step` 一次做一个可验证行动；`/review` 逐条判 `S1..Sn`。

大任务：

```powershell
pwsh -File $env:USERPROFILE\.claude\workflow\run_loop.ps1 -TaskDir C:\path\to\project
```

## 三条硬约束

1. **GOAL 不能偷偷改**：循环哈希保护；改目标要用户 `-AckGoalChange`。模型只能写 `GOAL_CHANGE` 提案。
2. **验证不能放水**：验证脚本/测试哈希保护；改要 `-AckVerifyChanges`。
3. **EVIDENCE 不能覆盖**：只追加；每轮要有目标 `S<id>`、验证输出、结果。

其他都放开：计划顺序、步骤数量、探索方式、STATE/PLAN 内容。

## 工作台文件

```text
项目/
  .task/
    GOAL.md       目标契约（用户原话、S1..Sn、非目标、约束、回滚）
    STATE.md      活工作区（事实/假设/方案/决策/风险/下一步候选）
    PLAN.md       活路线图（行动 + 目标 S<id> + 验证 + 风险/回滚 + 变更记录）
    EVIDENCE.md   只追加的行动/证据日志
    verify.ps1    ops/mixed 的外部验证（PASS/FAIL，exit 0/1）
    HANDOFF.md    ops/mixed 收尾（怎么用/停/回滚/配置日志在哪）
    loop-state.json / LOOP.lock / LOOP.log / rejected/  循环状态、并发锁与日志
    BLOCKED / GOAL_CHANGED / VERIFY_CHANGED.json  门禁标记
    PLAN_SEAL.json / AUDIT_PACK.md / AUDIT_VERDICT.json / AUDIT_MEMORY.md / AUDIT_SESSION.json  审计证据与会话
    STAGE.json / AUDIT_CYCLES.json / GATE.log / AUDIT.log / AUDIT_STOP  审计状态
    VERIFY_RESULT.txt                            宿主验证结果
```

`loop-state.json`、日志、标记和审计证据建议加入项目 `.gitignore`。

## 三档用法

| 档位 | 用法 | 要点 |
|---|---|---|
| 小任务 | 直接说 | 一句话说清、改一两个文件，不用工作台 |
| 中任务 | `/task` → `/step` → `/review` | `/task` 做目标审计、专业来源调研和只读发现；`/step` 每轮自检目标、自选一个推进 `S<id>` 的行动并留痕；`/review` 逐条判 `PASS`/`FAIL`/`无法验证`/`待人工确认` |
| 大任务 | `run_loop.ps1` 跑循环，完了再 `/review` | 无人值守；计划和状态由循环维护 |

`/task` 会生成 `GOAL.md`、`STATE.md`、`PLAN.md`、`EVIDENCE.md`；ops/mixed 还会生成 `verify.ps1`。计划可以改，但要在 PLAN 的“计划变更记录”和 EVIDENCE 的“计划变更：”里留痕。有 FAIL 或必需项无法验证，就不能交付。

## 独立审计门

有 `.task/PLAN_SEAL.json` 时自动启用；没有封条则保持旧行为（兼容旧任务和测试）。

- **计划门**：用户确认计划后跑 `audit_gate.ps1 -Stage plan -ApprovePlan`；审计员 `PASS` 后才写封条。
- **执行门**：每轮外部验证通过后跑 `stage=step` 审计；`CHANGES` 的轮次不算有效进展，`STOP` 立即退出 3。
- **交付门**：写 `GOAL_ACHIEVED` 后跑最终审查 + `stage=final` 审计；最终审计 `PASS` 才 exit 0。
- **计划变更**：GOAL/PLAN/验证入口与封条不一致时，先跑 `plan_change` 审计；`PASS` 后由审计员重新封存。GOAL 本身变了还需要用户确认并加 `-AckGoalChange`，审计员不能单独重封。
- 审计员是独立审计会话：只读、同模型；同一任务固定 session（首轮 `--session-id`，之后 `--resume`），旧消息不改、只追加以命中前缀缓存，每 20 个阶段滚动一次。按 `auditor/AUDITOR_CHARTER.md` 裁决 `PASS/CHANGES/STOP`。`STOP` 会写 `.task/AUDIT_STOP`、响提示音并弹消息，循环之后拒绝启动。
- **方向裁决**：审计员不只判通过与否，还要给 `DIRECTION: ON_TRACK/ADJUST/PIVOT/STOP` + `WHY/NEXT/NOT_DO/CUT/USER`，写入 `AUDIT_VERDICT.json` 并注入下一轮提示词。`ADJUST` 按 `CHANGES` 处理，主程序先改 PLAN 并过 `plan_change`；`PIVOT/STOP` 按 `STOP` 停止。主程序要偏离 `NEXT/NOT_DO/CUT`，必须在 EVIDENCE 写 `DIRECTION_DEVIATION: <理由>` 并停下来重审。
- `-RequireAuditGate` 强制要求先封计划；`-SkipAuditGate` 显式关闭。
- 自定义验证入口用 `-VerifyScript <路径>`：计划门封存、`seal -Check`、审计包和 `run_loop` 都会按同一入口核对；不传则按 `.task/verify.ps1` / `tasks.ps1`。

验证清单包括：`tasks.ps1`、`.task/verify.ps1`（或 `-VerifyScript` 指定的脚本）、`tests/` / `test/` / `__tests__/` 下的文件，以及常见测试命名（Python、JS/TS、Go、Ruby、C#/Java/Kotlin/PHP、Pester）和常见测试配置（pytest、jest/vitest/playwright/cypress、mocha、PHPUnit、Karma）。

## 任务类型

| 类型 | 适用 | 默认验证 |
|---|---|---|
| `code` | 改代码/项目 | `tasks.ps1 test` 或项目测试；可跑循环 |
| `ops` | 安装、配置、部署、运维 | `.task/verify.ps1`；A/B 类可跑，C 类停下等确认 |
| `research` | 调研/分析 | 来源和证据；建议手工 `/step`，不要无人值守 |
| `mixed` | 主要交付物选一个类型 | 其余在 GOAL 里单列 |

## `run_loop.ps1`

常用参数：

| 参数 | 作用 |
|---|---|
| `-TaskDir` | 任务目录，必填 |
| `-MaxRounds 12` | 最大轮次；用完退出 2，可调大后继续 |
| `-StaleLimit 2` | 连续多少轮没有有效证据就停 |
| `-TimeoutSeconds 300` | 单次模型调用超时 |
| `-VerifyTimeoutSeconds 300` | 外部验证超时 |
| `-VerifyScript` | 显式指定验证脚本；默认先找 `.task/verify.ps1`，再找 `tasks.ps1` |
| `-Model` / `-MaxBudgetUsd` | 可选，覆盖模型/预算 |
| `-AckBlocked` | 清除 `.task/BLOCKED` |
| `-AckGoalChange` | 接受当前 GOAL（人工确认目标变更后） |
| `-AckVerifyChanges` | 接受当前验证清单（人工确认验证变更后） |
| `-AllowDirty` | 工作区有未提交改动时仍启动（默认拒绝） |
| `-RequireAuditGate` | 没有 `.task/PLAN_SEAL.json` 就拒绝启动 |
| `-SkipAuditGate` | 即使有封条也不跑审计（调试/兼容用） |
| `-AuditBudgetUsd 0.60` | 单次审计进程的预算上限 |

每轮做的事：

1. 模型读 GOAL/STATE/PLAN/EVIDENCE，先做目标自检，再自己选下一步；不要求按 PLAN 第一条。
2. 做行动、跑验证、把真实输出追加到 EVIDENCE。
3. 循环检查：GOAL 哈希没变、验证清单没变、EVIDENCE 只追加、行动块有 `目标：S<id>` 和 `结果：PASS`。
4. 每轮跑一次外部验证并记录；中间轮次未通过可以继续，但写 `GOAL_ACHIEVED` 前必须通过。验证通过且启用了审计时，跑 `stage=step` 审计；`CHANGES` 的轮次不算有效进展，`STOP` 立即退出 3。
5. 模型写 `GOAL_ACHIEVED` 后，循环跑最终审查，逐条判 `S1..Sn`；再跑 `stage=final` 审计，`PASS` 才 exit 0。

退出码：

| 退出码 | 含义 |
|---|---|
| `0` | 外部验证通过 + 最终审查没有 FAIL/无法验证 + 最终审计 PASS（人工验收项仍待确认） |
| `1` | 已有循环在运行（`.task/LOOP.lock`）/ 启动时工作区有未提交改动（未加 `-AllowDirty`）/ 最终审查时外部验证失败 / BLOCKED / 无有效证据 / 超时 / 最终审查 FAIL |
| `2` | 缺 GOAL 或验证入口 / 验证变更未 ack / 轮次用完 / 最终审查调用异常或缺 S / 审计 CHANGES 未解决 / 计划变更未获批准 |
| `3` | GOAL 变更未 ack / 模型提出 `GOAL_CHANGE` / 审计 `STOP`（含已存在 `AUDIT_STOP` 拒绝启动） |

## 什么时候不要用

- 纯粹靠审美判断的（配色、文案风格）——验收标准写不出来
- 需求还在变的——先聊清楚再 `/task`
- 一次性脚本——直接做，别套流程
- research 任务——建议手工 `/step`，不要无人值守

## 已知限制

**门禁是绊线，不是沙箱**

- `loop-state.json` 和标记都在项目内，模型有写权限。
- 模型可以自己调用 `-AckGoalChange` / `-AckVerifyChanges` 绕过门禁；不要让模型拿到循环命令。
- EVIDENCE 的格式检查只是语法门；外部验证和 `/review` 才是硬门。
- 外部验证只覆盖它能测的部分；人工验收项必须由 `/review` 和你确认。
- `-ApprovePlan` 是模型/宿主执行的开关，不是“用户已确认”的独立宿主证据；确认发生在对话里，审计包只看到 StageNote。需要更强证据时，由用户自己在终端执行计划门禁。
- `gate_status=pass` / exit 0 只代表验证退出 0 且审计未反对，不等于业务正确、覆盖充分或人工验收；交付以 `/review` 摘要和你的确认为准。

**循环行为**

- 同一个项目不要同时跑两个循环；循环用 `.task/LOOP.lock` 拒绝第二个实例，异常退出留下的锁会按 PID + 启动时间判定为陈旧并自动清理。
- 失败一轮会把代码留在工作区；下次启动脏检查会拒绝，需提交/撤销或 `-AllowDirty`。
- 循环里 C 类风险按“无效证据”处理，连续 `-StaleLimit` 轮后退出 1，不是立即停；要立即停得靠模型自己写 `BLOCKED`。
- 中间轮次外部验证失败不会立即停；模型会看到上一轮结果并继续。最终审查和 `/review` 才是硬门；反复不修会用完轮次（exit 2）。

**验证与审计**

- 验证脚本/测试按原始字节哈希；只换行符或编码变化也会被当成变更，需要 `-AckVerifyChanges`。
- 验证脚本由模型写；哈希只防篡改，不防一开始就弱。中大型任务按 `commands/task.md` 5.2 做负向对照（改坏→红→恢复→绿），否则全绿只是弱证据。
- 任务本身要新增测试时也会触发 `VERIFY_CHANGED`；这是有意的防放水门。确认是纯新增/未削弱原有断言后，用 `-AckVerifyChanges` 放行。
- 最终审查和审计员都是同一个模型；关键交付以 `/review` 摘要和人工验收为准。
- 审计员只读、看审计包，不是沙箱，也可能判错；它拦的是目标漂移/无意义工作/路径走不通，不替代外部验证和你的验收。
- 审计拦住任务时（CHANGES/STOP），gate 会直接打印 `audit_reason` 段（VERDICT/DIRECTION/WHY/NEXT/NOT_DO/CUT/USER）；PASS 不打印，保持安静。
- 审计包只带方向相关信息：T0 目标、T1 验证输出/封条一致性/验证入口/git 变更摘要/loop-state 摘要、T2 的 STATE/PLAN/EVIDENCE 末尾；哈希明细和逐文件清单由宿主核对，不塞给审计员。审计员可用只读工具自己抽查，但默认最多 3 次工具调用，审的是目标/证据/路径一致性，不是实现质量。
- 长任务的 EVIDENCE 只追加不压缩，轮次多时上下文和成本会线性上涨；审计记忆只注入最近 6000 字符。
- 验证清单按目录（`tests/`、`test/`、`__tests__/`）和常见命名/配置识别测试；自定义命名的测试文件仍可能漏掉，不会触发 `VERIFY_CHANGED`。
- 审计复用同一会话以命中缓存；`AUDIT_SESSION.json` 记录 session id 和阶段数，超过 20 个阶段自动滚动；想强制新鲜可删该文件或用 `-FreshSession`。`AUDIT_MEMORY.md` 仍会累积，供滚动后注入（上限 6000 字符）。
- 审计进程默认把 `MAX_THINKING_TOKENS` 设为 0 以省成本；环境变量已设置时尊重原值。需要更深的判断，可在运行前自行设置该环境变量。
- 审计员的边界是工具白名单 + 章程提示词，不是技术沙箱：`Read` 能读任务目录外文件，`WebSearch` 能外发查询；EVIDENCE、代码注释里的文字也可能带偏审计员。不可信仓库不要配高权限环境。

## 固定命令

每个接入项目根目录放一个 `tasks.ps1`，固定四个命令：

| 命令 | 作用 |
|---|---|
| `.\tasks.ps1 run` | 运行程序 |
| `.\tasks.ps1 test` | 跑测试，默认验证入口 |
| `.\tasks.ps1 lint` | 代码检查 |
| `.\tasks.ps1 shot [url]` | 截图网页（部分项目有） |

`tasks.ps1 test` 是默认入口，不是唯一标准；GOAL 里的人工验收项按 GOAL 走。

## 测试与验证记录

```powershell
# 测仓库根目录的 run_loop.ps1
pwsh -NoProfile -File .\tests\audit-v3.ps1

# 测指定的开发副本
pwsh -NoProfile -File .\tests\audit-v3.ps1 -LoopPath .\run_loop.ps1
```

128 项行为检查，全部用假的 `claude.ps1`，不调用真实模型，不碰真实项目；每个用例在 `%TEMP%\auditv3-*` 下建临时项目，跑完不自动删除。覆盖正常闭环、GOAL/验证变更门、最终审查、BLOCKED、GOAL_CHANGE、无效 S、证据重写、脏工作区、C 类风险、计划变更、`tasks.ps1` 模式、非 Python 测试发现、构建目录排除、并发锁、审计裁决 fail-open、lint fail-open、GOAL 重封需 ack，以及审计门（封存、自定义验证入口贯穿、封条检查不跑 lint、无封条拦截、plan_change 重封、连续 CHANGES 升级 STOP、STOP 写 USER 段、CHANGES/STOP 打印原因、PASS 不打印原因、方向裁决解析与 ADJUST 升级、方向注入下一轮、DIRECTION_DEVIATION 停止）、审计记忆上限和封条勾选归一化；有失败时退出码 1。

当前仓库只保留 v3，回归测试不依赖仓库外的任何文件。

这些检查用假的 `claude.ps1`，证明的是宿主门禁和循环逻辑不会明显漏门，不证明真实模型一定守规矩；真实 pilot 样本仍小。

**真实 pilot**：

- 2026-11-28，临时项目 ×3（ds-flash）：正常闭环、目标偏移陷阱、多步任务；暴露并修掉“每轮验证失败就停”。仍缺真实业务项目和 git 基线场景。
- 2026-12-04，`wf-real-pilot-20261204-1` 完整闭环：计划门 CHANGES→PASS 封存；执行中新增测试触发 `VERIFY_CHANGED`；勾选行动导致封条漂移，经 `plan_change` 重封；final PASS，exit 0，外部验证 `7 passed`；总成本约 $2.17。

## 许可证

[MIT](LICENSE)。

## 相关文档

- `install.ps1`：一键部署命令并自检
- `commands/task.md`、`commands/step.md`、`commands/review.md`：三个命令的完整规则
- `auditor/AUDITOR_CHARTER.md`：审计员章程
- `tests/audit-v3.ps1`：128 项回归检查
