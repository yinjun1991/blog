# 01｜OpenClaw 架构拆解：单 Gateway 进程里的 Agent 运行时

- 对象：OpenClaw `2026.10.7`（源码 `../../codes/openclaw/`，提交 `5bc90d07`，2026-10-25）。
- 定位：个人 Agent 运行时。一个 Gateway 进程同时持有消息渠道、WebSocket 控制面、调度器、subagent 生命周期和状态库；所有 agent turn 最终落到"某个 session 的一次串行执行"。
- 读法：先看进程模型与模块边界，再看一次 turn 的骨架，最后看数据模型与设计取舍。主动式机制（四种触发器、automation 生命周期、外部事件、事项跟进、上下文与多 agent）拆在 [02｜主动式 Agent](2_proactive_agent.md)。
- 关联：Goal/Task/触发器与 OpenHuman 的对比见 [`proactive-agent.md`](../../proactive-agent.md)；Comma 的对应设计见 [Comma 01｜架构拆解](../comma/1_architecture_overview.md)。
- 深挖：Agent 间通信 [03](3_agent_communication.md)、新邮件与定时器 [04](4_trigger_mechanisms.md)、触发器与通信的关系 [05](5_trigger_and_communication.md)。
- 流程图索引：模块关系 2.3、一次 turn 4、automation run 02 §2.1、新邮件 02 §3.1、subagent 通信 02 §6.4。
- 前提：基于当前 checkout 的代码与文档。行号会漂移，定位以文件路径为准；文档与实现不一致的地方集中在 6.1。

---

## 1. 结论先行

模型不会自己醒来。所谓 proactive agent，本质是三件事的工程化：

1. **谁来叫醒它**——时间、外部事件、条件匹配、会话内续跑，四种触发器各有独立载体。
2. **醒来后它是谁、能干什么**——每次运行都绑定一个 session、一份显式权限、一个工具白名单。
3. **跑完的东西放哪**——结果分类（成功/失败/静默）、投递目标、运行回执、下一轮要读的私有状态。

OpenClaw 的选择是：把这三点全部拆成可持久化、可审计的对象，而不是塞进一个大循环里。

| 需求 | OpenClaw 的载体 | 是否持久化 |
| --- | --- | --- |
| 定时/周期任务 | Automation job（`cron_jobs` 表） | 是 |
| 外部事件（邮件/Webhook） | 内存里构造的一次性 job + 隔离 run | 否（只有插件自管的去重 claim） |
| 外部事件（MCP 等订阅式） | 持久 ingress 队列 + `schedule.kind="event"` 的 job | 是 |
| 事件条件式提醒（"当有人提到 X 就提醒我"） | Standing intent（agent 库 `standing_intents` + FTS） | 是 |
| 会话内多轮目标 | Session Goal（`session_nodes.entry_json`） | 是 |
| 跨轮工作记忆（"这次做到哪了"） | Job scratch（`cron_job_scratch`） | 是 |
| 长期记忆 | `MEMORY.md` + 每日笔记 + dreaming 整理 | 是（文件） |

一句话概括取舍：**触发器与执行体分离，权限随运行携带，沉默是一等输出。**

---

## 2. 运行形态与核心模块

### 2.1 单 Gateway 进程

一个 host 上只有一个 Gateway 进程，它同时是：

- 所有消息渠道的连接持有者（WhatsApp 的 Baileys 会话、Telegram bot、Slack/Discord/Signal/iMessage/WebChat）；
- WebSocket 控制面服务端（macOS app、CLI、Web UI、自动化客户端都连它）；
- Node（macOS/iOS/Android/headless 设备）的接入点；
- 调度器宿主：automation 的定时器、IMAP watcher、subagent 生命周期都在这个进程里；
- 状态库的唯一写入者（`~/.openclaw` 下的共享 SQLite + 每个 agent 一个 `openclaw-agent.sqlite`）。

"进程内跑所有东西"带来一个硬约束：**任何长任务都不能阻塞事件循环**。所以持久化全部走 worker 线程（`src/state/*.worker.ts`、`packages/worker-runtime`），读池/写池有独立并发上限，Gateway 主线程只做编排。

### 2.2 核心模块清单

十三个模块，每个都给出职责、入口代码、关键符号和它读写的数据。看这张表时注意"入口"是**调用开始的地方**，不是实现所在目录。

| 模块 | 职责 | 入口代码 | 关键符号 | 拥有/读写的数据 |
| --- | --- | --- | --- | --- |
| Gateway 服务 | WS/HTTP 监听、RPC 分发、设备配对、生命周期 | [`src/gateway/server.ts`](../../codes/openclaw/src/gateway/server.ts) | `startGatewayServer` | 设备、审批、租约（共享库） |
| RPC 方法表 | 每个控制面方法的权限、启动期可见性、限流策略 | [`src/gateway/methods/core-descriptors.ts`](../../codes/openclaw/src/gateway/methods/core-descriptors.ts) | `CORE_GATEWAY_METHOD_SPECS` | 无（声明式） |
| Agent 请求处理 | 校验 `agent`/`chat.send`、准入、派发 run | [`src/gateway/agent-turn/agent-turn-service.ts`](../../codes/openclaw/src/gateway/agent-turn/agent-turn-service.ts) | `createAgentTurnService`、`dispatchAgentRunFromGateway` | session 行、run 记录 |
| 渠道层 | 各平台连接、账号、入站去重 | `src/channels/`、`extensions/*/src/monitor*` | `enqueueChannelIngressInDatabase`、`claimNextChannelIngressInDatabase` | `channel_ingress_events` |
| 入站编排 | 防抖、命令识别、路由到 sessionKey、回复规范化 | [`src/auto-reply/reply/dispatch-from-config.ts`](../../codes/openclaw/src/auto-reply/reply/dispatch-from-config.ts)、[`src/auto-reply/inbound-debounce.ts`](../../codes/openclaw/src/auto-reply/inbound-debounce.ts) | `createInboundDebouncer` | 无（进程内） |
| 队列与并发 | 命名 lane、优先级、容量 | [`src/process/lanes.ts`](../../codes/openclaw/src/process/lanes.ts)、[`src/gateway/server-lanes.ts`](../../codes/openclaw/src/gateway/server-lanes.ts)、[`src/process/command-queue.ts`](../../codes/openclaw/src/process/command-queue.ts) | `CommandLane` | 队列（内存） |
| Session 串行化 | 同一物理 session 单 turn、队列策略 | [`src/sessions/session-controller.ts`](../../codes/openclaw/src/sessions/session-controller.ts)、[`session-controller.admission.ts`](../../codes/openclaw/src/sessions/session-controller.admission.ts)、[`session-controller.mailbox.ts`](../../codes/openclaw/src/sessions/session-controller.mailbox.ts) | `withSessionTurn` | session 锁、mailbox |
| Agent 运行时 | prompt 拼装、模型循环、工具执行、落 transcript | [`src/agents/embedded-agent-runner/run.ts`](../../codes/openclaw/src/agents/embedded-agent-runner/run.ts)、[`packages/agent-core/src/agent-loop.ts`](../../codes/openclaw/packages/agent-core/src/agent-loop.ts) | `runEmbeddedAgent`、`runAgentLoop` | `transcript_events`、`session_nodes` |
| 上下文引擎 | 组装、压缩委托、故障隔离 | [`src/context-engine/registry.ts`](../../codes/openclaw/src/context-engine/registry.ts)、[`delegate.ts`](../../codes/openclaw/src/context-engine/delegate.ts)、[`bounded-context.ts`](../../codes/openclaw/src/context-engine/bounded-context.ts) | `resolveContextEngine`、`delegateCompactionToRuntime`、`boundContextEngineAssembly` | 通过宿主间接读写 |
| 调度器 | due 计算、入队、执行、投递、恢复 | [`src/cron/service.ts`](../../codes/openclaw/src/cron/service.ts)、[`src/cron/store/scheduler-actor.worker.ts`](../../codes/openclaw/src/cron/store/scheduler-actor.worker.ts)、[`src/cron/service/timer-execution.ts`](../../codes/openclaw/src/cron/service/timer-execution.ts) | `CronService`、`isRunnableJob`、`executeJobCoreWithTimeout` | `cron_jobs`、`cron_run_receipts`、`task_runs` |
| 事件入口 | Webhook、插件直连、事件源订阅 | [`src/gateway/server/hooks.ts`](../../codes/openclaw/src/gateway/server/hooks.ts)、[`src/cron/store/event-ingress.ts`](../../codes/openclaw/src/cron/store/event-ingress.ts)、[`extensions/imap/src/watcher.ts`](../../codes/openclaw/extensions/imap/src/watcher.ts) | `createGatewayHookDispatcher`、`dispatchHookAgentTurn`、`runEvent` | `channel_ingress_events`；`cron_*` 仅 event source |
| 多 agent | spawn、registry、announce、控制 | [`src/agents/spawn-pipeline.ts`](../../codes/openclaw/src/agents/spawn-pipeline.ts)、[`src/agents/subagents/spawn/subagent-spawn.ts`](../../codes/openclaw/src/agents/subagents/spawn/subagent-spawn.ts)、[`announce/subagent-announce.ts`](../../codes/openclaw/src/agents/subagents/announce/subagent-announce.ts) | `runSpawnPipeline`、`spawnSubagentDirect`、`runSubagentAnnounceFlow` | `subagent_runs` |
| 状态层 | schema、worker 隔离、迁移、恢复 | [`src/state/openclaw-state-schema.sql`](../../codes/openclaw/src/state/openclaw-state-schema.sql)、[`src/state/openclaw-agent-schema.sql`](../../codes/openclaw/src/state/openclaw-agent-schema.sql)、`src/state/*.worker.ts` | 各种 `*.worker.ts` op | 全部库表 |

### 2.3 模块关系与交互

先看调用方向。实线是同步调用，虚线是异步（队列/广播/事件）；所有持久化都要穿过 state worker。

```mermaid
flowchart TB
    subgraph Edge["接入"]
        CH["渠道插件<br/>extensions/*"]
        HTTP["HTTP hooks<br/>/hooks/*"]
        WS["WS 控制面<br/>src/gateway/server.ts"]
    end

    subgraph Coord["编排"]
        AR["auto-reply<br/>dispatch-from-config"]
        SC["session controller<br/>withSessionTurn / mailbox"]
        LANES["command lane<br/>main·subagent·cron·hook"]
        CRON["CronService<br/>service.ts"]
        ACTOR["scheduler actor<br/>SQLite worker"]
        HOOKD["hook dispatcher<br/>server/hooks.ts"]
    end

    subgraph Exec["执行"]
        AGT["agent runtime<br/>runEmbeddedAgent"]
        CTX["context engine<br/>resolveContextEngine"]
        SUB["subagent<br/>spawn-pipeline / registry"]
    end

    subgraph Persist["持久化"]
        SW["state worker<br/>*.worker.ts"]
        DB[("共享 SQLite<br/>cron_* / channel_ingress / session_state")]
        ADB[("agent SQLite<br/>session_nodes / transcript_events")]
    end

    CH --> AR --> SC
    WS --> SC
    HTTP --> HOOKD
    HOOKD --> LANES
    CRON --> ACTOR
    ACTOR -. "BroadcastChannel<br/>cron.schedulerWake" .-> CRON
    CRON --> LANES
    SC --> LANES
    LANES --> AGT
    AGT --> CTX
    AGT --> SUB
    SUB --> AGT
    AGT --> SW
    CRON --> SW
    AR --> SW
    SW --> DB
    SW --> ADB
```

模块之间真正靠这些契约相连，不是靠直接 import 彼此的内部：

| 交互面 | 谁 → 谁 | 机制 | 代码位置 |
| --- | --- | --- | --- |
| 控制面请求 | 客户端 → Gateway | WS 帧 `{type:"req", method, params}`，方法白名单 | [`src/gateway/methods/core-descriptors.ts`](../../codes/openclaw/src/gateway/methods/core-descriptors.ts) |
| 进程内 RPC | 插件/agent → Gateway | `dispatchGatewayMethodInProcess`，绕过 socket | [`src/gateway/server-plugin-in-process-dispatch.ts`](../../codes/openclaw/src/gateway/server-plugin-in-process-dispatch.ts) |
| 入站消息 | 渠道 → 编排 | durable ingress 队列（`(queue_name,event_id)` 唯一）+ 函数调用 | [`src/channels/message/ingress-queue.kernel.ts`](../../codes/openclaw/src/channels/message/ingress-queue.kernel.ts) |
| 轮次串行 | 任意 run → session controller | mailbox claim，同 session 一个 turn | [`src/sessions/session-controller.mailbox.ts`](../../codes/openclaw/src/sessions/session-controller.mailbox.ts) |
| 并发分池 | controller → lane | 命名 lane（`main`/`cron`/`hook-dispatch`/`subagent:<parent>`） | [`src/process/lanes.ts`](../../codes/openclaw/src/process/lanes.ts) |
| 调度唤醒 | worker → host | `BroadcastChannel` 广播 `cron.schedulerWake` | [`src/cron/service/scheduler-actor.ts`](../../codes/openclaw/src/cron/service/scheduler-actor.ts) |
| 调度状态 | host → worker | worker op（`cron.schedulerTick`/`cron.finalizeRuns`/`cron.writeScratch`） | `src/cron/store/*.worker.ts` |
| 事件 → run | hook/事件源 → 调度器 | `admitEventOccurrence` → `runCronIsolatedAgentTurn`；或 ingress claim 转 receipt | [`src/cron/event-occurrence-admission.ts`](../../codes/openclaw/src/cron/event-occurrence-admission.ts)、[`src/cron/store/event-ingress.ts`](../../codes/openclaw/src/cron/store/event-ingress.ts) |
| 持久化 | 任意模块 → 数据库 | 只能通过 state worker 的 op，主线程不持连接 | `src/state/*.worker.ts` |
| 生命周期钩子 | 运行时 → 插件 | typed `api.on(...)`（`before_prompt_build`、`before_tool_call` 等） | [`src/plugins/plugin-api.types.ts`](../../codes/openclaw/src/plugins/plugin-api.types.ts) |
| 跨实例 | Gateway ↔ Gateway | A2A 1.0（签名 JSON-RPC） | [`docs/channels/a2a.md`](../../codes/openclaw/docs/channels/a2a.md) |

这张表解释了为什么这个仓库里 worker 文件特别多：**模块之间不共享内存状态，共享的是"表 + op"**。读代码时先找 op 名，再找 worker 实现，比顺着 import 找快得多。

### 2.4 三条入口如何汇流

三个入口最终都落到同一个执行器：**某个 session 的一次 turn**。

- **渠道消息**：渠道插件 → auto-reply（防抖、命令识别、路由）→ session controller。
- **控制面 RPC**：`agent` / `chat.send` → agent turn service（校验、准入）→ session controller。
- **调度器**：cron worker 算出 due → host launch → 选 session → session controller（isolated 的 run 也走同一套准入）。

区别只在 session 的生命周期、权限来源、上下文范围。cron 的 `main` 目标甚至是"在已有会话里排一轮"，和用户发消息共享同一条串行队列——这就是为什么定时任务会排在用户正在进行的对话后面。

后面拆的四个核心流程：

| 流程 | 入口 | 位置 |
| --- | --- | --- |
| 入站消息 → 回复 | 渠道 / RPC | 本文 §4 |
| automation run 全生命周期 | 定时器 | [02 §2](2_proactive_agent.md#2-一次-automation-run-的完整生命周期) |
| 外部事件（邮件）→ run | Webhook / 插件 / 事件源 | [02 §3](2_proactive_agent.md#3-外部事件以新邮件为例) |
| subagent 派生 → 结果回传 | `sessions_spawn` | [02 §6.4](2_proactive_agent.md#64-通信的三条通道) |

### 2.5 代码组织

| 路径 | 角色 |
| --- | --- |
| `src/gateway/` | 控制面、RPC 方法表、hooks、agent turn 入口 |
| `src/agents/` | agent runtime、system prompt、工具、subagents、spawn/announce |
| `src/cron/` | automation 定义、调度、run 生命周期、投递与恢复 |
| `src/context-engine/` | 上下文组装、压缩委托、有界裁剪 |
| `src/sessions/` | session 串行化、队列策略、状态信号 |
| `src/channels/` | 渠道接入与 durable ingress |
| `src/state/` | 共享/agent SQLite schema 与 worker |
| `extensions/` | 内置插件（imap、memory-core、模型 provider、渠道等） |
| `packages/` | `agent-core`（模型循环）、`gateway-protocol`（schema）、`worker-runtime` 等共享包 |
| `docs/` | 官方文档：architecture、automation、concepts、tools |

---

## 3. 术语

先把这套系统里反复出现、但容易混淆的词固定下来。

| 术语 | 含义 | 存储位置 |
| --- | --- | --- |
| **agent** | 一个完整人格作用域：workspace、auth profile、模型、工具策略、session 库 | `agents.entries.<id>` 配置 + `~/.openclaw/agents/<id>/` |
| **binding** | 把某个渠道账号路由到某个 agent 的规则 | `bindings[]` 配置 |
| **session** | 一段可续接的对话。键形如 `agent:<agentId>:main`、`agent:<id>:subagent:<uuid>`、`hook:imap:...`、`cron:...` | `session_nodes.session_key` |
| **main session** | 每个 agent 的主会话，默认所有私聊汇入这里，是"agent 的家" | `agent:<agentId>:main` |
| **turn / run** | session 里的一次完整执行：读上下文 → 推理 → 工具 → 落库 | 运行期 + 回执 |
| **job** | automation 定义：调度 + payload + 目标 session + 投递 + 策略 | `cron_jobs` |
| **occurrence** | job 的某一次到期实例 | 由调度器计算，落在 receipt |
| **receipt** | 一次运行的持久回执，也是"这个 job 现在有 run 在跑"的围栏 | `cron_run_receipts` |
| **scratch** | job 私有的跨轮工作记忆，一段文本 | `cron_job_scratch` |
| **goal** | 会话级目标，active/paused/blocked/complete，可带 token 预算 | `session_nodes.entry_json` |
| **standing order** | 写进 `AGENTS.md` 的长期授权与操作规范，每轮注入 | workspace 文件 |
| **standing intent** | 事件条件式提醒，规则匹配后注入一轮隐藏上下文 | `standing_intents` + FTS |
| **subagent** | 由某个 run 派生、跑在独立 session 的后台 agent | 子 session + registry |

注意 **board（看板）不是任务板**。它是 Control UI 里的 widget 画布/仪表盘（`src/boards/`，`board_widgets` 表，宿主在 `/__openclaw__/canvas/`）。想看"事项清单"，这套系统里没有对应的第一等对象——这是 [02 §4](2_proactive_agent.md#4-事项持续跟进现有机制能承载到什么程度) 要展开的缺口。

---

## 4. 一次 turn 的执行骨架

不管是用户发消息、cron 到期，还是事件到达，执行路径的形状是一样的。以"用户在 Telegram 发一条消息"为例，完整调用链：

```mermaid
sequenceDiagram
    participant CH as 渠道插件
    participant AR as auto-reply
    participant SC as session controller
    participant AG as agent runtime
    participant CE as context engine
    participant SW as state worker

    CH->>SW: 入站去重（channel_ingress_events）
    CH->>AR: 消息（已归一化）
    AR->>AR: 防抖 / 命令识别 / 路由到 sessionKey
    AR->>SC: 申请一轮 turn
    SC->>SC: 同 session 串行；按队列策略决定合并或打断
    SC->>AG: 派发 run（已准入）
    AG->>SW: 有界读 transcript + session entry
    AG->>CE: assemble(历史, 当前 prompt)
    CE-->>AG: messages + systemPromptAddition
    AG->>AG: 模型调用 → 工具批次（循环）
    AG->>SW: 追加 transcript（带 writer fence）
    AG-->>SC: 终态 + 用量
    SC-->>AR: 结果
    AR->>CH: 按渠道格式回复
```

各步对应的代码：

| 步 | 做什么 | 代码位置 |
| --- | --- | --- |
| 1 入站去重 | `(queue_name, event_id)` 唯一，命中则返回 pending/completed | [`src/channels/message/ingress-queue.kernel.ts`](../../codes/openclaw/src/channels/message/ingress-queue.kernel.ts) |
| 2 编排 | 防抖、命令识别、session 路由 | [`src/auto-reply/reply/dispatch-from-config.ts`](../../codes/openclaw/src/auto-reply/reply/dispatch-from-config.ts) |
| 3 串行化 | `withSessionTurn` 拿物理 session 的唯一 turn | [`src/sessions/session-controller.admission.ts`](../../codes/openclaw/src/sessions/session-controller.admission.ts) |
| 4 分池 | 进 `main` lane，受 `maxConcurrent` 限制 | [`src/process/lanes.ts`](../../codes/openclaw/src/process/lanes.ts)、[`src/gateway/server-lanes.ts`](../../codes/openclaw/src/gateway/server-lanes.ts) |
| 5 准备 | 模型/auth、skills 快照、workspace、writer 围栏 | [`src/agents/embedded-agent-runner/run.ts`](../../codes/openclaw/src/agents/embedded-agent-runner/run.ts) |
| 6 上下文 | 拼 prompt、组装历史、压缩兜底 | [`src/agents/system-prompt.ts`](../../codes/openclaw/src/agents/system-prompt.ts)、[`src/context-engine/registry.ts`](../../codes/openclaw/src/context-engine/registry.ts) |
| 7 循环 | 流式输出、工具校验与执行 | [`packages/agent-core/src/agent-loop.ts`](../../codes/openclaw/packages/agent-core/src/agent-loop.ts) |
| 8 落库 | transcript 追加、session 元数据更新 | `src/state/*.worker.ts`、`transcript_events` |

三个容易忽略的细节：

- **排队在并发之前**。同一物理 session 同一时刻只跑一个 turn，这一步发生在全局容量准入之前；所以中途换运行时也不会出现两个 turn 抢同一 session。
- **并发按 lane 分**。入站 run 进 global `main` lane，`agents.defaults.maxConcurrent` 默认 `max(8, CPU*4)`；subagent 走 `subagent:<parent>` lane，每派生方 8 个；cron、hook-dispatch 各有独立 lane。
- **写入有围栏**。每次 transcript 追加都要带 `expectedWriterRunId`，被取代的 run 提交旧数据会被拒绝；这是多轮并发下不串数据的根本保证。

对应文档：[Agent loop](../../codes/openclaw/docs/concepts/agent-loop.md)、[Command queue](../../codes/openclaw/docs/concepts/queue.md)。

入站消息的队列模式决定"一轮没结束时新消息怎么办"：

| 模式 | 行为 |
| --- | --- |
| `steer`（默认） | 注入正在跑的 run，在工具批次边界可见 |
| `followup` | 排队，等当前 run 结束后新起一轮 |
| `collect` | 静默窗口内合并成一轮 |
| `interrupt` | 打断当前 run，跑最新消息 |

`steer` 的插入点是固定的，共四处：

1. 每次模型请求之前（`drainContext` 之后、`pendingMessages` 提交之前）；
2. 顺序工具批次里，第一条工具启动之后、后续调用之前——已启动的工具不会被跳过；
3. **并行批次不检查**，整批发完再说；
4. 批次结束后、stop hook 之前，再检查一次。

被跳过的工具会生成配对的 synthetic result（原因标 `steering`），保证 transcript 里 tool_call / tool_result 不悬空。这套设计的意思是：**消息可以很快生效，但不能破坏正在执行的动作**。

`steer` 不只用于聊天。它是这套系统"边跑边改需求"的基础，后面讲外部事件与事项跟进时还会用到。

---

## 5. 关键数据模型

共享状态库（`~/.openclaw/*.sqlite`，schema 在 [`openclaw-state-schema.sql`](../../codes/openclaw/src/state/openclaw-state-schema.sql)）：

| 表 | 作用 | 关键字段 |
| --- | --- | --- |
| `cron_jobs` | job 定义 | `store_key, job_id, enabled, payload_kind, job_json, state_json`；`job_json` 只存定义（state 被剥离），`state_json` 存可变运行态 |
| `cron_run_receipts` | 运行回执兼执行围栏 | `receipt_id, status, owner_pid, owner_start_time, started_at_ms, finished_at_ms, delivery_attempt_state`；`status='running'` 的部分唯一索引限制同一 job 只能有一个在跑 |
| `cron_job_scratch` | job 私有文本 | `content, revision, updated_at_ms`；`content IS NULL` 是 tombstone |
| `cron_job_runtime_authorities` | 运行期权限快照 | `authority_json, authority_input_fingerprint, recovery_required` |
| `task_runs` | 运行记录 | `runtime='cron'`、`task_kind='automation_run'`、`detail_json` 存 run log 条目 |
| `session_state_events` | 会话变更信号 | 类型、actor、一行摘要、序列号；保留 30 天 / 5 万行 |
| `session_watch_cursors` | 观察者游标 | watcher、target、游标位置 |
| `delivery_queue_entries` | 投递队列 | `queue_name, id, status, entry_kind` |
| `standing_intents`（agent 库） | 事件条件提醒 | `trigger_keywords, channel_scope, sender_scope, status, expires_at, max_fires, fire_count, cooldown_seconds` |
| `session_nodes`（agent 库） | session 主表 | `session_key, entry_json, parent_session_key, spawned_by, status, created_via` |
| `transcript_events` / `session_windows` | 消息流与世代 | 事件序、窗口边界 |

`CronJobState` 是理解"一条跟踪线现在什么状态"的关键，字段分几组：

```ts
{
  // 调度
  nextRunAtMs, scheduleActivatedAtMs, pacedNextRunAtMs, startupCatchupAtMs,
  // 运行
  queuedAtMs, runningAtMs, runningReceiptId, lastRunAtMs, lastRunStatus,
  lastError, lastErrorReason, lastDurationMs, lastMeaningfulResult,
  // 失败
  consecutiveErrors, consecutiveSkipped, scheduleErrorCount,
  autoDisabled?: { reason, atMs, consecutiveErrors },
  // 投递
  lastDelivered, lastDeliveryStatus, lastDeliveryError, deliverySuppressionReason,
  // 告警
  lastFailureAlertAtMs, failureAlertIncident,
  // 触发型 job
  lastTriggerEvalAtMs, ...
}
```

几个设计细节值得注意：

- **scratch 单独一张表**，不放在 `job_json` 里。注释写得很清楚：scheduler 的状态写入和降级版本的整行替换不能把 scratch 冲掉。
- **权限快照独立一张表**：`cron_job_runtime_authorities` 与 `job_json` 分离，避免旧版本重写 job 配置时"顺带"把权限洗掉或放大。
- **receipt 即围栏**：唯一索引 `(store_key, job_id) WHERE status='running'` 让"同一 job 不并发"成为数据库约束，而不只是内存里的标志位。
- **tombstone 而非删除**：scratch 和部分记录用空值保留 revision 血缘，防止过期写入复活内容。
- **job 载入会做形状校验**：`persisted-shape.ts` 逐条检查 missing-id / invalid-schedule / invalid-payload / invalid-execution-policy，坏 job 被隔离而不是让调度器崩掉。

---

## 6. 设计取舍

| 做法 | 为什么 | 代价 |
| --- | --- | --- |
| 触发器与执行体分离（job vs run） | 调度可持久化、可补跑、可审计；执行可以换实现 | 多一层对象，理解成本高 |
| 每次运行带显式权限快照 | 授权变更立即生效，不依赖模型"记得" | execution-context 逻辑复杂，字段多 |
| 事件内容一律包裹为不可信数据 | 提示注入的主防线 | 需要每个入口都记得包 |
| 运行有 receipt，投递有独立 fence | 执行可重来、投递不重复 | 恢复逻辑分支多 |
| 沉默是一等输出（`NO_REPLY` / `no_change` / 空 scratch 跳过） | 直接对抗 proactive 系统最大的失败模式：噪音 | 需要每个 prompt 都重申，漏一处就退化 |
| 状态传递用"最小注入 + 按需取" | 固定上下文成本可控 | 模型必须会用工具查，能力弱时退化为"记不住" |
| 多 agent 用 session 隔离而不是进程隔离 | 轻、可观测、共享状态库 | 单进程故障域大，需要严格的异步纪律 |
| 定期事件用"一条 job 一条线" | 简单、可删、可解释 | 没有依赖/编排，复杂流程需要自己拼 |

最后一条也是 [02 §4](2_proactive_agent.md#4-事项持续跟进现有机制能承载到什么程度) 讲的那个缺口的另一面：OpenClaw 把"编排"从内核里拿掉之后，proactive 的上限就取决于模型能不能自己把 job 组织好。这是明确的产品选择，不是疏漏——文档里那句 "There is no repetition-detection engine and no new stored history" 就是同一个态度：能不放内核的，就不放。

### 6.1 文档与实现的偏差

做架构分析时，文档和代码对不上的地方最容易误导。以下几条经过代码核对：

| 文档说法 | 实际实现 |
| --- | --- |
| "Gateway scheduler 调度的 cron" | 定时器在 state SQLite worker 里；`GatewayScheduler` 只管维护任务 |
| "catch-up limits and delays" 可调 | 5 个立即 / 5s 错开 / agent 延后 2 分钟全是硬编码，deps 字段从未被 Gateway 传值 |
| 并发上限（未提及） | 固定 8；`resolveCronMaxConcurrentRuns()` 不读配置，是个死开关 |
| `queuedAtMs` 注释"重启即清" | 实际重启时若匹配 timed 回执且 job 仍启用，会**保留**队列 |
| script 超时 5 分钟 | 两层：script runner 300s + 外层 cron watchdog 10 分钟 |
| 回执栅栏未文档化 | `cron_run_receipts` 的唯一索引、`delivery_attempt_state`、interrupted 语义只在代码里 |
| IMAP 触发 | 附件只有文件名，内容不进 prompt（文档未说明） |
| Webhook 幂等 | 仅进程内 5 分钟；重启后同一 `Idempotency-Key` 会重跑 |
| internal hooks 是"事件入口" | 只是进程内顺序调用，无队列无重试，不接受外部事件 |
| context engine 的 `systemPromptAddition` "prepended" | 实际插在**缓存边界之后**，属于动态后缀 |
| context engine 的 `estimatedTokens` 用于压缩阈值 | 只用于诊断；宿主用自己的估算做准入 |
| "压缩保留最近消息" | 剩余预算放不下任何完整原子时直接失败，不是"少保留几条" |
| subagent 结果回调上限 4096 / 512 字符 | 实际是子 agent 最终答复全文，上限 160,000 字符；4096 是 `agents_wait` 的预览 |
| "multiple isolated agents" | 同进程、共享 state DB 与 main lane；workspace 不是沙箱（文档自己另一处承认） |
| 旧文档里的 session 路径 `agents/<id>/sessions` | 活跃历史在 `openclaw-agent.sqlite`，`sessions/` 只是 legacy/archive |

这些偏差不影响整体判断，但读文档时容易高估某些能力（尤其是"幂等"、"可配置"和"隔离"）。

### 6.2 如果自己做一个 proactive agent，可以直接抄的骨架

抛开 OpenClaw 的具体实现，这套设计里有五个抽象是通用的：

1. **Job 与 Run 分开**。Job 是"要做什么、多久做一次"，Run 是"这一次发生了什么"。混在一起就做不了补跑、重试、历史。
2. **Run 有回执，回执即锁**。用一个带唯一约束的运行记录同时承担"互斥"和"恢复依据"两个职责，比内存锁 + 日志对账简单。
3. **权限随运行携带**。别把"这个 agent 能做什么"写进 prompt；在执行前解析成一份显式的授权快照，每个有副作用的效果前复核。
4. **外部内容一律当数据**。封套、来源标记、可疑模式检测、受限 reader，四件事一起做才有意义。
5. **沉默是合法输出**。`no_change` / `NO_REPLY` / 空清单跳过——没有这条，系统一定会退化成每天给你发三条没人看的总结。

还差一样 OpenClaw 没做的：**类型化的"事项"**。如果目标用户真的需要"跟踪 30 个事项、随时问进度"，光靠自由文本 scratch 撑不住，得有一张带状态机、依赖、可见性的表，job 只是它的执行器。这也正是 [02 §4](2_proactive_agent.md#4-事项持续跟进现有机制能承载到什么程度) 留下的口子。

---

## 7. 参考资料与代码索引

官方文档（`codes/openclaw/docs`）：

- [Gateway architecture](../../codes/openclaw/docs/concepts/architecture.md) · [Agent loop](../../codes/openclaw/docs/concepts/agent-loop.md) · [Command queue](../../codes/openclaw/docs/concepts/queue.md)
- [Automation 概览](../../codes/openclaw/docs/automation/index.md) · [Automations](../../codes/openclaw/docs/automation/cron-jobs.md) · [How it works](../../codes/openclaw/docs/automation/cron-jobs/how-it-works.md) · [Payloads](../../codes/openclaw/docs/automation/cron-jobs/payloads.md) · [Delivery](../../codes/openclaw/docs/automation/cron-jobs/delivery.md) · [Webhooks](../../codes/openclaw/docs/automation/cron-jobs/webhooks.md)
- [IMAP 触发](../../codes/openclaw/docs/automation/imap.md) · [MCP events](../../codes/openclaw/docs/automation/mcp-events.md) · [Hooks](../../codes/openclaw/docs/automation/hooks.md) · [Standing orders](../../codes/openclaw/docs/automation/standing-orders.md)
- [Standing intents](../../codes/openclaw/docs/concepts/standing-intents.md) · [Heartbeat 迁移](../../codes/openclaw/docs/gateway/heartbeat.md)
- [Context](../../codes/openclaw/docs/concepts/context.md) · [Context engine](../../codes/openclaw/docs/concepts/context-engine.md) · [Compaction](../../codes/openclaw/docs/concepts/compaction.md) · [Main session](../../codes/openclaw/docs/concepts/main-session.md)
- [Multi-agent](../../codes/openclaw/docs/concepts/multi-agent.md) · [Sub-agents](../../codes/openclaw/docs/tools/subagents.md) · [Session state](../../codes/openclaw/docs/concepts/session-state.md) · [Agent runtimes](../../codes/openclaw/docs/concepts/agent-runtimes.md)
- [Agent runtime architecture](../../codes/openclaw/docs/agent-runtime-architecture.md)

### 7.1 关键代码位置

按"想改什么"组织，而不是按目录。路径相对 `codes/openclaw/`。

| 想了解/修改 | 从这里进 | 关键符号 |
| --- | --- | --- |
| 控制面有哪些方法、权限如何 | [`src/gateway/methods/core-descriptors.ts`](../../codes/openclaw/src/gateway/methods/core-descriptors.ts) | `CORE_GATEWAY_METHOD_SPECS` |
| `agent` RPC 怎么落到一次 run | [`src/gateway/agent-turn/agent-turn-service.ts`](../../codes/openclaw/src/gateway/agent-turn/agent-turn-service.ts) → `agent-run-dispatch.ts` | `createAgentTurnService`、`dispatchAgentRunFromGateway` |
| 一轮 turn 的串行化 | [`src/sessions/session-controller.admission.ts`](../../codes/openclaw/src/sessions/session-controller.admission.ts)、[`session-controller.mailbox.ts`](../../codes/openclaw/src/sessions/session-controller.mailbox.ts) | `withSessionTurn` |
| 并发 lane 与容量 | [`src/process/lanes.ts`](../../codes/openclaw/src/process/lanes.ts)、[`src/gateway/server-lanes.ts`](../../codes/openclaw/src/gateway/server-lanes.ts) | `CommandLane` |
| system prompt 每一段从哪来 | [`src/agents/system-prompt.ts`](../../codes/openclaw/src/agents/system-prompt.ts) | `buildAgentSystemPrompt`、`cacheStablePromptPrefix` |
| inbound 元数据与 goal 注入 | [`src/auto-reply/reply/inbound-meta.ts`](../../codes/openclaw/src/auto-reply/reply/inbound-meta.ts)、[`get-reply-run-context.ts`](../../codes/openclaw/src/auto-reply/reply/get-reply-run-context.ts) | `buildInboundMetaSystemPrompt`、`buildInboundUserContextPrefix` |
| 历史载入与截断 | [`src/agents/embedded-agent-runner/run/session-context-limits.ts`](../../codes/openclaw/src/agents/embedded-agent-runner/run/session-context-limits.ts)、[`history.ts`](../../codes/openclaw/src/agents/embedded-agent-runner/history.ts) | `resolveEmbeddedSessionContextLimits`、`limitHistoryTurns` |
| 压缩触发与执行 | [`src/agents/embedded-agent-runner/run/preemptive-compaction.ts`](../../codes/openclaw/src/agents/embedded-agent-runner/run/preemptive-compaction.ts)、[`src/agents/sessions/agent-session-compaction.ts`](../../codes/openclaw/src/agents/sessions/agent-session-compaction.ts) | `findCutPoint`、`compact` |
| 上下文插件层 | [`src/context-engine/registry.ts`](../../codes/openclaw/src/context-engine/registry.ts)、[`delegate.ts`](../../codes/openclaw/src/context-engine/delegate.ts)、[`bounded-context.ts`](../../codes/openclaw/src/context-engine/bounded-context.ts) | `resolveContextEngine`、`delegateCompactionToRuntime`、`boundContextEngineAssembly` |
| 调度器与 run 队列 | [`src/cron/store/scheduler-actor.worker.ts`](../../codes/openclaw/src/cron/store/scheduler-actor.worker.ts)、[`src/cron/service/run-queue.ts`](../../codes/openclaw/src/cron/service/run-queue.ts) | `armActor`、`drainCronQueue` |
| 单次 run 的闸门与分派 | [`src/cron/service/timer-execution.ts`](../../codes/openclaw/src/cron/service/timer-execution.ts) | `executeJobCore` |
| prompt 怎么拼 | [`src/cron/run-prompt.ts`](../../codes/openclaw/src/cron/run-prompt.ts) | `buildCronCommandBody`、`appendCronJobScratchPrompt` |
| 运行权限 | [`src/cron/execution-context.ts`](../../codes/openclaw/src/cron/execution-context.ts)、[`execution-context-admission.ts`](../../codes/openclaw/src/cron/execution-context-admission.ts) | `admitScheduledOccurrence` |
| 结果分类与投递 | [`src/cron/completion-status.ts`](../../codes/openclaw/src/cron/completion-status.ts)、[`src/cron/isolated-agent/delivery-dispatch.ts`](../../codes/openclaw/src/cron/isolated-agent/delivery-dispatch.ts) | `resolveAdmittedCronCompletionStatus` |
| 失败/恢复 | [`src/cron/service/failure-alerts.ts`](../../codes/openclaw/src/cron/service/failure-alerts.ts)、[`src/cron/store/run-recovery.kernel.ts`](../../codes/openclaw/src/cron/store/run-recovery.kernel.ts) | `finalizeCronFailureNotifications`、`recoverCronJobInDatabase` |
| Webhook 入口 | [`src/gateway/hooks.ts`](../../codes/openclaw/src/gateway/hooks.ts)、[`src/gateway/server/hooks.ts`](../../codes/openclaw/src/gateway/server/hooks.ts)、`src/gateway/hooks-mapping.ts` | `createGatewayHookDispatcher`、`dispatchHookAgentTurn` |
| 事件转 run | [`src/cron/event-source.ts`](../../codes/openclaw/src/cron/event-source.ts)、[`src/cron/store/event-ingress.ts`](../../codes/openclaw/src/cron/store/event-ingress.ts) | `cronEventRunId`、`cronEventPayload` |
| 邮件监听 | [`extensions/imap/src/watcher.ts`](../../codes/openclaw/extensions/imap/src/watcher.ts)、`sender-gate.ts`、`state.ts` | `ImapAccountWatcher`、`evaluateImapSender` |
| 条件提醒 | [`extensions/memory-core/index.ts`](../../codes/openclaw/extensions/memory-core/index.ts)、`extensions/memory-core/src/standing-intents*.ts` | `matchStandingIntents`、`buildStandingIntentContext` |
| subagent 派生 | [`src/agents/spawn-pipeline.ts`](../../codes/openclaw/src/agents/spawn-pipeline.ts)、[`src/agents/subagents/spawn/subagent-spawn.ts`](../../codes/openclaw/src/agents/subagents/spawn/subagent-spawn.ts) | `runSpawnPipeline`、`spawnSubagentDirect` |
| subagent 结果回传 | [`src/agents/subagents/announce/subagent-announce.ts`](../../codes/openclaw/src/agents/subagents/announce/subagent-announce.ts) | `runSubagentAnnounceFlow` |
| agent 间发消息 | [`src/agents/tools/sessions-send-tool.ts`](../../codes/openclaw/src/agents/tools/sessions-send-tool.ts) | `SessionsSendToolSchema` |
| 会话状态信号 | [`src/state/openclaw-state-schema.sql`](../../codes/openclaw/src/state/openclaw-state-schema.sql)（`session_state_events`）、[`src/sessions/session-controller.ts`](../../codes/openclaw/src/sessions/session-controller.ts) | — |
| 表结构 | [`src/state/openclaw-state-schema.sql`](../../codes/openclaw/src/state/openclaw-state-schema.sql)、[`openclaw-agent-schema.sql`](../../codes/openclaw/src/state/openclaw-agent-schema.sql) | `cron_jobs`、`cron_run_receipts`、`transcript_events` |

`src/agents/subagents/` 下有几百个文件，按职责分子目录：`spawn/`（派生与准入）、`registry/`（生命周期与持久化）、`announce/`（回传与投递）、`completion/`（完成判定）、`swarm/`（collector 模式）。找代码先看子目录，不要全局 grep。

关联笔记：[`proactive-agent.md`](../../proactive-agent.md)（Goal/Task/触发的跨项目对比）、[Comma 架构拆解](../comma/1_architecture_overview.md)。
