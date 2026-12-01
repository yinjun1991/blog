# OpenClaw 与 OpenHuman：Goal、Task 与触发机制分析

> 基于 `codes/openclaw`、`codes/openhuman` 当前源码与项目文档整理。这里的 goal 指跨多轮、可能跨天的用户目标；并非只指模型上下文里的一个 prompt。

## 结论

| 项目 | 有没有 Goal 概念 | 持久化方式 | 是否会自行续跑 | 外部触发 |
| --- | --- | --- | --- | --- |
| OpenClaw | 有。每个 session 一个 Goal，带状态、目标文字、用量预算 | Goal 嵌在 session entry，由 Agent 状态数据库持久化（源码含 SQLite schema）；goal 操作另有 receipt 表处理可靠写入 | 内置聊天和受支持的 Codex cloud worker 在 active 状态下每轮结束后排队续跑；这不是后台定时扫描 | Automations/cron、webhook、渠道事件；heartbeat 已迁移为普通 Automation job |
| OpenHuman | 有。thread goal 表示该线程的完成目标；另有 session todo | Goal 存在 context-scoped 的 crate-backed KV store；todo 在进程内 session store。Workflow 定义和运行状态则是独立的持久化图与 checkpoint | 单轮 goal 本身不等于独立调度器；Workflow 可以按 cron、应用事件、手动运行或审批恢复 | Inbound event queues、集成 trigger、cron、workflow trigger |

**判断**：两个项目都有 Goal 对象，但分别绑定 session 和 thread。Goal 表达持续意图与完成约定；它本身不等于跨会话的完整事务记录，也不自动提供任务队列或后台调度能力。

## 1. Goal 怎么表示、存储与读写

### OpenClaw：会话级目标 + 受控续跑

- 一条 session 同时只能有一个 Goal（包括 paused、blocked、complete 等状态）；目标是文本，外加 `active / paused / blocked / budget_limited / complete` 等状态、可选 token budget 和状态说明。完成后要开始不同目标需先清除，Control UI 的替换操作会沿用同一 Goal 身份。它不是任务队列。
- 操作面有 `/goal` 命令与 `get_goal`、`create_goal`、`update_goal` 工具。Agent 可创建或报告完成/阻塞；暂停、恢复、清除和替换由操作者控制。
- Goal 随 session key 归属。源码的 `SessionEntry.goal` 写入 session 节点的 `entry_json`；SQLite `session_goal_operations` 只保存 Goal 操作 receipt，不是 Goal 本体。
- Goal 的持久化对象是版本化 JSON，包含 `id`、`objective`、`status`、创建/更新时间、token 起点/用量、续跑轮数与状态时间戳；可选 `tokenBudget` 和 `lastStatusNote`。字段定义见 [SessionGoalSchema](codes/openclaw/packages/gateway-protocol/src/schema/sessions-goal.ts)。
- 每次活动 Goal 的聊天轮次都会收到一条精简的目标上下文。正常结束后，内置聊天执行路径重新检查 Goal 状态，仍 active 就向同一个 session 的 follow-up queue 放一个内部 nudge。新用户输入、子任务结果、错误和暂停状态均参与 admission；不会另开全局扫描器。
- 这能让一项会话工作连续推进，但 active Goal 在服务停止期间不会自行创建进程或定时任务。Goal 也不代表有多个可独立重试的步骤。

参考：[Goal 说明](codes/openclaw/docs/tools/goal.md)、[session schema](codes/openclaw/src/state/openclaw-agent-schema.sql)、[goal operation schema](codes/openclaw/src/state/openclaw-agent-goal-operations-schema.ts)。

### OpenHuman：线程完成目标、session 待办、持久工作流分层

- 每个 thread ID 对应一个当前 `ThreadGoal` 槽位；`goal_set / goal_get / goal_complete / goal_resume` 操作该目标。它是线程的完成约定。`todo` 是当前 agent session 的步骤清单，状态为 `pending / in_progress / completed`，不是用户管理的任务板。
- Goal 的 `ThreadGoal` 由 TinyAgents harness 管理状态与存储。OpenHuman 按 workspace、tenant、agent 解析 KV store，再以 `thread_id` 读写 Goal，并发布 `ThreadGoalUpdated/Cleared` 事件供 RPC 与 WebChannel 展示。无 tenant 上下文时使用隔离的内存 store，避免跨租户读写。Todo 留在进程内 session store。
- todo 工具一次写入整份 JSON 列表，每项含 `content` 与状态；Goal 以 `ThreadGoal` JSON 通过 RPC/事件暴露。具体 Goal 字段由 TinyAgents harness 定义，OpenHuman host 不复制一份 schema。
- 需长期运行或重复执行时，OpenHuman 另用 Workflow：已保存的 typed graph、trigger、run history、审批状态与 checkpoint。Workflow 定义与 Goal 不混为一谈；Agent 提议 workflow 和真正启用也分开。
- 集成事件经 Inbound Queue 去重、合并/节流、重试、dead letter，再投递给 pinned agent 或 triage。队列只负责有界地交付事件；事件载荷不能增加工具权限。

参考：[Goals and todos](codes/openhuman/docs/gitbooks/en/features/goals-and-todos.md)、[agent harness](codes/openhuman/docs/gitbooks/en/developing/architecture/agent-harness.md)、[Workflows](codes/openhuman/docs/gitbooks/en/features/workflows.md)、[Inbound](codes/openhuman/crates/openhuman-core/src/inbound/README.md)。

## 2. Goal 如何加载到模型上下文

三个项目都把持久化状态与模型输入分开处理，但加载的范围不同：

- **OpenClaw**：活动 Goal 每个聊天轮次注入截断过的目标说明；非 active 状态不注入，避免绕过操作者的暂停。Goal 的自动续跑消息使用 queue，不伪装成用户消息。
- **OpenHuman**：Goal 存在 thread-scoped KV。工具读写时从 dispatch context 解析 tenant/workspace，事件驱动 UI 更新；todo 是 session 内工作状态。长 Workflow 的节点输入、输出和 checkpoint 由 run 恢复，而不是把整份图每轮都塞入 prompt。



## 3. Goal 的读写与上下文内容

### OpenClaw

- **写入/读取**：`/goal` 命令与 Goal composer 走 session goal 管理入口；模型可调用 `get_goal`、`create_goal`、`update_goal`。读写时按 session key 读取或 patch `SessionEntry.goal`；写入会同时记录 goal change。`get_goal` 返回当前目标、状态及 token 用量/预算等信息。
- **自动注入**：内置聊天每个 user/chat turn 在 prompt 准备阶段读取当前 SessionEntry；若状态为 `active`，把一条精简字符串放进该轮的 user-role inbound context。不是静态 system prompt，也不需要模型先调用 `get_goal`。
- **注入内容**：只有目标文本（空白折叠，最多 200 字符，超长加省略号）和固定的推进指令；不包含完整 Goal JSON、状态时间戳、token 统计或预算。示例：

  ```text
  Active goal: Finish the checklist — advance; keep active until fully achieved; block only after the same blocker on 3 consecutive turns; after update_goal, provide the requested visible final.
  ```

- 非 active Goal 不自动注入；需要查看 paused/blocked/complete 等状态时，模型或用户通过 Goal 工具/命令读取。排队中的 turn 在 admission 时会刷新这段目标文本，避免继续使用旧状态。

参考：[上下文构造](codes/openclaw/src/auto-reply/reply/inbound-meta.ts)、[Goal 工具与命令说明](codes/openclaw/docs/tools/goal.md#model-tools)。

### OpenHuman

- **写入/读取**：`goal_set`、`goal_get`、`goal_complete`、`goal_resume` 是模型可用的工具，按 dispatch context 解析 tenant/workspace，再用 thread ID 访问 Goal KV store。更新后 observer 发 `ThreadGoalUpdated/Cleared` 事件给 RPC/WebChannel。
- **自动注入**：OpenHuman 给 root orchestrator 安装 `StateBlockMiddleware`。它在每次模型请求前从 store 读取 run state，并把 thread goal、todo 计划、todo 工具记录的 facts/blockers/approach 作为 request-only block 加进模型请求；block 不写入对话 transcript。它不是依赖 `goal_get` 被调用才出现，也不是启动时只加载一次的静态 system prompt。host 代码未定义这个 block 使用 system/developer/user 哪种 message role。
- 用户消息的 prelude 不重复附加 Goal，避免重复；被显式 suppress 的 turn（例如某些 conversational reply、flow 或 cron）不把 Goal 放进该 block。Todo 和 run notes 仍可能进入 block。
- **具体内容边界**：本地 OpenHuman host 源码和测试确认 block 包含 thread goal 的 objective、todo 项和 run notes；host 把 `ThreadGoal` 交给 TinyAgents 的 `StateBlockMiddleware` 格式化。当前 checkout 的 `vendor/tinyagents` git submodule 未初始化，所以无法从本地核实它是否把 ThreadGoal 的每个字段原样放进模型请求，还是只格式化其中一部分。`goal_get` 则是读取完整结构化对象的显式工具。

参考：[Goal store 与 tools](codes/openhuman/crates/openhuman-core/src/agent/goals/mod.rs)、[state block adapter](codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs)、[state block 测试](codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block_tests.rs)。

## 4. 事件与定时触发：两个项目的实现

三个项目都有外部事件或定时触发，但触发器的持久化对象、去重方式和执行目标不同。

### OpenClaw

- Cron/Automation Job 将调度定义、payload、目标 session、执行记录与 delivery 设置保存在 Gateway 的共享状态存储中；调度器生成到期运行，按配置使用主 session、当前 session 或隔离 session。
- Webhook 与渠道入站消息走各自 ingress，再进入正常 session admission。Heartbeat 已迁移为普通 Automation job：scratch、schedule、执行策略和 delivery 都是 job 的配置。
- Goal 自动续跑不是 heartbeat：内置聊天轮次正常结束后检查同一 session 的活动 Goal，向 follow-up queue 排入内部 nudge；暂停、阻塞、预算限制或完成时不续跑。

参考：[Automations](codes/openclaw/docs/automation/cron-jobs.md)、[Heartbeat migration](codes/openclaw/docs/gateway/heartbeat.md)、[Goal 自动续跑](codes/openclaw/docs/tools/goal.md#automatic-continuation)。

### OpenHuman

- Workflow trigger 支持 cron、集成应用事件、手动运行和审批后恢复。保存的 graph 定义与 run/checkpoint 分离；启用 Workflow 需要显式用户操作。
- 入站 Composio/Webhook 事件先进入 EventQueues module，由队列持久化并处理重复投递、节流/合并、重试和 dead letter；到期后调用 host 的 `Deliver`。直接外部来源可按 key debounce 后批量交给 pinned agent。
- Cron job 与 Workflow schedule 是不同入口：Cron 可运行 agent、shell、system 或 flow 类型工作；Workflow 运行结构化的持久 graph。

参考：[Workflows](codes/openhuman/docs/gitbooks/en/features/workflows.md)、[Inbound queues](codes/openhuman/crates/openhuman-core/src/inbound/README.md)、[Cron](codes/openhuman/crates/openhuman-core/src/cron/README.md)。

## 5. 巴黎旅行：现有实体能承载什么

假设用户今天说“一个月后去巴黎，帮我规划、订机票和酒店、做攻略”，随后一周后询问进度：

- **OpenClaw**：若仍在原 session，Goal 文本和状态可继续使用；Goal 本身不含航班/酒店子任务、预订回执或一周后的唤醒计划。新 session 不会自动获得旧 session 的 Goal。
- **OpenHuman**：同一 thread 的 Goal 可继续；若旅行被建成 Workflow，则 Workflow 的 graph/run/checkpoint 可按其触发和恢复机制继续。Goal 不自动跨 thread 关联；新 thread 不能只凭 Goal 实体查到旧 thread 的完整旅行工作状态。

这说明三者都能保存部分长期工作事实，但当前模型中 Goal 与 Task/Workflow/Schedule 的关联范围不同；仅凭“Goal”字段无法推断完整事务状态。

## 6. Goal 与 Task 的数据格式、存储位置

### OpenClaw

- **Goal**：版本化 JSON，字段由 `SessionGoalSchema` 定义：`schemaVersion`、`id`、`objective`、`status`、时间戳、token 起点/用量、`continuationTurns`，以及可选预算、状态说明和各状态时间戳。它作为 `SessionEntry.goal` 嵌入 session entry，SQLite 的 `session_nodes.entry_json` 持久化该 entry。
- **操作 receipt**：SQLite `session_goal_operations` 按 operation identity 留操作结果，用于可靠重放/去重；它不是 Goal 记录。
- **Task**：Goal 文档明确说 Goal 不是 task queue。细分工作主要由对话、工具调用和运行时的 subagent/automation 等承载，不是 Goal 内嵌的 task list。

参考：[Goal schema](codes/openclaw/packages/gateway-protocol/src/schema/sessions-goal.ts)、[session storage schema](codes/openclaw/src/state/openclaw-agent-schema.sql)。

### OpenHuman

- **Goal**：TinyAgents 的 `ThreadGoal` 序列化为 JSON，存在 context-scoped KV store，以 `thread_id` 读写。OpenHuman host 使用该类型并发布更新事件；具体字段 schema 由 vendored TinyAgents harness 定义，而非 OpenHuman 自己复制。
- **Todo**：整份 JSON 列表写入 session 的 in-process store；每项含 `content` 与 `pending / in_progress / completed` 状态。它属于当前运行期工作状态，不是持久任务板。
- **Task/Workflow**：Workflow 以 typed graph 保存定义；每次 run 独立保存状态、步骤输出、审批暂停点与 checkpoint。它不是 Goal 的子表。普通 agent/subagent 执行状态由 TinyAgents session/runtime 管理。

参考：[OpenHuman Goal adapter](codes/openhuman/crates/openhuman-core/src/agent/goals/mod.rs)、[Goals and todos](codes/openhuman/docs/gitbooks/en/features/goals-and-todos.md)、[Workflow persistence and runs](codes/openhuman/docs/gitbooks/en/features/workflows.md)。

## 7. 参考资料

- [OpenClaw Goal](codes/openclaw/docs/tools/goal.md) · [Automation](codes/openclaw/docs/automation/cron-jobs.md)
- [OpenHuman Goals and todos](codes/openhuman/docs/gitbooks/en/features/goals-and-todos.md) · [Workflows](codes/openhuman/docs/gitbooks/en/features/workflows.md) · [Inbound queues](codes/openhuman/crates/openhuman-core/src/inbound/README.md)

Comma 架构拆解见 [01｜产品控制面与 Salix 执行面](articles/comma/1_architecture_overview.md)，业务流程与主动关注见 [02｜业务流程与主动关注](articles/comma/2_flows_and_proactive.md)。
