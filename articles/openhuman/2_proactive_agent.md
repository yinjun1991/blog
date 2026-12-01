# 02｜OpenHuman 的主动式 Agent：事项跟进、外部事件、上下文与多 Agent

- 对象：OpenHuman `0.64.18`（源码 `../../codes/openhuman/`，提交 `5be548452f`）
- 范围：只讨论"没有用户在聊天框里说话时，agent 怎么被驱动、怎么保持连续性、怎么协作"
- 关联：整体分层、RPC 协议与 turn 链路见 [01｜架构拆解](1_architecture_overview.md)
- 深挖：子 Agent 通信 [03](3_agent_communication.md)、外部事件与定时器 [04](4_trigger_mechanisms.md)、触发器与通信的关系 [05](5_trigger_and_communication.md)
- 流程图索引：模块关系 1.2、goal/todo 单轮 2.2、持续跟进时间线 2.5、新邮件 3.1、子 agent 生命周期 5.2。
- 前提：`vendor/tiny*` 是未初始化的 submodule。文中引擎内部机制（`StateBlockMiddleware`、`CompletionRouter`、`RunQueue`）以 host 侧调用点和仓库文档为准；标了"未验证"的地方就是本地看不到实现。

---

## 1. 先把"主动"拆开

"proactive agent"在 OpenHuman 里不是单一模块，而是四层机制叠出来的结果。混在一起谈会得出错误结论，所以先按"谁决定、谁执行、状态放哪"分开：

| 机制 | 触发者 | 执行体 | 持久状态 | 现在是否可用 |
|---|---|---|---|---|
| Thread Goal | 用户/agent 在对话里设定 | 下一轮对话或 cron turn | `graph.goals` KV，按 thread | 可用；**没有后台自动续跑** |
| Session Todo | agent 自己 | 当前 turn | session store，进程内 | 可用；turn 结束即失效 |
| Cron | 时间 | 新建的 headless agent session | TinyFlows 的 job/run store | 可用 |
| Workflow（TinyFlows） | schedule / app_event / 手动 / 审批恢复 | 持久 graph 的节点 | 模块持有的 run + checkpoint | 可用；webhook 触发未实现 |
| 外部事件（Composio / webhook / 通知） | 第三方 | triage 决定后交给 reactor 或 orchestrator | inbound 队列 + 通知表 | 可用 |
| Task Source 轮询 | 定时拉取 | dedup/enrich/route → triage | `task_sources` + `ingested_tasks` | **fetch 阶段已 stub** |

一句话：**OpenHuman 的"主动"= 事件/时间/审批恢复三种外部驱动 + 对话内的 goal/todo 连续性 + 一层可选的 LLM 分类器**。它没有"一个常驻 supervisor 扫描所有 thread 并推进"的组件，这点必须说清楚，否则会把 goal 误当成调度器。

### 1.1 核心模块与代码位置

| 职责 | 模块 | 关键代码 |
|---|---|---|
| 事件排队与投递 | `inbound/` + `tinyeventqueues` 模块 | [deliver.rs:453](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L453)、[pinned.rs:258](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs#L258)、[settings.rs](../../codes/openhuman/crates/openhuman-core/src/inbound/settings.rs) |
| 分类器 | `triage/` | [chain.rs:70](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/chain.rs#L70)（`run_triage`）、[escalation.rs:37](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs#L37)（`apply_decision`）、[parent_context.rs:27](../../codes/openhuman/crates/openhuman-core/src/triage/parent_context.rs#L27) |
| 分类/反应 agent | `agent_registry/agents/trigger_triage/`、`trigger_reactor/` | [trigger_triage/prompt.md](../../codes/openhuman/crates/openhuman-core/src/agent_registry/agents/trigger_triage/prompt.md)、[trigger_reactor/prompt.md](../../codes/openhuman/crates/openhuman-core/src/agent_registry/agents/trigger_reactor/prompt.md) |
| 通知评分与路由 | `desktop/notifications/` | [rpc.rs:38](../../codes/openhuman/crates/openhuman-core/src/desktop/notifications/rpc.rs#L38)（`handle_ingest`）、[store.rs](../../codes/openhuman/crates/openhuman-core/src/desktop/notifications/store.rs) |
| 触发源 | `integrations/composio/`、`integrations/task_sources/`、`skills/webhooks/` | [trigger_subscriber.rs](../../codes/openhuman/crates/openhuman-core/src/integrations/composio/bus/trigger_subscriber.rs)、[task_sources/README.md](../../codes/openhuman/crates/openhuman-core/src/integrations/task_sources/README.md) |
| 定时调度 | `cron/` | [agent_run.rs:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17)、[origin_context.rs:126](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/origin_context.rs#L126)、[job_builder.rs](../../codes/openhuman/crates/openhuman-core/src/cron/job_builder.rs) |
| 工作流 | `flows/` + TinyFlows 模块 | [bus/trigger.rs:94](../../codes/openhuman/crates/openhuman-core/src/flows/bus/trigger.rs#L94)、[ops/resume.rs:9](../../codes/openhuman/crates/openhuman-core/src/flows/ops/resume.rs#L9) |
| Goal | `agent/goals/` | [goals/mod.rs:30](../../codes/openhuman/crates/openhuman-core/src/agent/goals/mod.rs#L30)（`goal_store`）、[goals/mod.rs:73](../../codes/openhuman/crates/openhuman-core/src/agent/goals/mod.rs#L73) |
| Todo 与状态块 | `agent/tools/todo.rs`、`agent/tinyagents/state_block.rs` | [todo.rs:29](../../codes/openhuman/crates/openhuman-core/src/agent/tools/todo.rs#L29)、[state_block.rs:42](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs#L42)、[state_block.rs:95](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs#L95)（`close_finished_plan`） |
| 每轮上下文拼装 | `agent/session_host/` | [runtime_session_turn.rs:24](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_turn.rs#L24)、[prelude.rs:256](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prelude.rs#L256)（`enrich_request`） |
| 请求级记忆 | `memory/` + `tinyagents/middleware/` | [hooks.rs:222](../../codes/openhuman/crates/openhuman-core/src/memory/lifecycle/hooks.rs#L222)、[memory_pack.rs:30](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/memory_pack.rs#L30) |
| 子 agent 生命周期 | `agent/orchestration/`、`agent/subagent_host/` | [spawn_subagent_surface.rs:346](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L346)、[background_completions.rs](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs)、[background_delivery.rs:69](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L69) |
| 审批 | `security/approval/` | [gate.rs](../../codes/openhuman/crates/openhuman-core/src/security/approval/gate.rs)、[gate_intercept.rs](../../codes/openhuman/crates/openhuman-core/src/security/approval/gate_intercept.rs) |

### 1.2 模块关系与交互

```mermaid
flowchart TB
    subgraph SRC["触发源"]
        G["Gmail / Slack / GitHub<br/>Composio 触发器"]
        N["webview 通知"]
        W["agent webhook"]
        T["task source 轮询<br/>fetch 已 stub"]
        CT["cron tick"]
        WF["flow schedule / app_event"]
    end
    subgraph ING["接入与排队"]
        TS["Composio trigger subscriber"]
        NI["notification.ingest<br/>评分 + 设置门"]
        IQ["tinyeventqueues<br/>持久化/去重/防抖/死信"]
    end
    TR["triage<br/>drop / ack / react / escalate"]
    PA["ApprovalGate<br/>triage.react / triage.escalate"]
    RE["trigger_reactor"]
    OR["orchestrator"]
    CJ["cron agent job<br/>isolated session"]
    FLOW["TinyFlows run<br/>checkpoint / resume"]
    subgraph STATE["状态与上下文"]
        GOAL["Thread Goal<br/>graph.goals"]
        TODO["Session Todo"]
        SB["请求级注入<br/>StateBlock + MemoryPack"]
        MEM["Memory<br/>pack + 长期"]
        ST["storage<br/>inbound.results / notifications / runs"]
    end
    G --> TS
    N --> NI
    W --> TR
    T -.->|"恢复后"| TR
    TS --> IQ
    IQ --> TR
    NI -->|"后台 triage"| TR
    TR -->|"react / escalate"| PA
    PA --> RE
    PA --> OR
    CT --> CJ
    WF --> FLOW
    OR --> GOAL
    OR --> TODO
    GOAL --> SB
    TODO --> SB
    MEM --> SB
    SB --> OR
    CJ --> ST
    IQ --> ST
    NI --> ST
    FLOW --> ST
    OR --> MEM
    RE --> MEM
```

这张图里没有"agent 之间互相发消息"的边：事件侧只从 trigger 指向 agent，多 agent 协作只有父子方向（5.2）。路径 B 在 triage 之后还有一道 `score ≥ importance_threshold` 且 `route_to_orchestrator` 的设置门，图中没有单独画。

---

## 2. 事项持续跟进

### 2.1 三个对象，三种生命周期

```text
Thread Goal        完成契约         跨 turn，按 thread 持久      goal_set / goal_complete
Session Todo       本轮步骤         进程内，turn 结束即丢        todo
Workflow Run       可恢复的长任务   模块持有 graph + checkpoint   flows_run / flows_resume
```

**Goal 不是任务队列。** 它只表达"这个 thread 要完成什么"，状态有 `Active / Paused / BudgetLimited / Complete`，带可选 token 预算。存在 `graph.goals` KV store 里，通过 `thread_id` 读写，`GoalStore` 绑定 `DispatchCtx` 的 tenant，没有 tenant 时退到隔离的内存 store，不会跨租户串数据。

**Todo 不是看板。** 它是一份整写的 JSON 列表（`content` + `pending/in_progress/completed`），属于当前 agent session。产品文档明确说没有 per-thread task board、没有 `threads_task_board` RPC。

**Workflow 才是"可恢复的长事务"。** 已保存的 typed graph 和 run 是分开的对象；run 在审批点 park，模块保留 durable snapshot，`flows_resume` 从 checkpoint 继续。这是唯一一个"关掉进程、几天后再继续"的机制。

### 2.2 单轮之内：goal 和 todo 怎么持续影响模型

关键组件是 `StateBlockMiddleware`（TinyAgents 提供，OpenHuman 在 `agent/tinyagents/state_block.rs` 装配）：

```text
每次模型请求前
  ┌─────────────────────────────────────────────┐
  │ run-state block（只存在于请求里，不写 transcript）│
  │  - thread goal：objective / status / budget    │
  │  - todo 计划：每项内容与状态                     │
  │  - agent 自己的 notes：facts / blockers / approach│
  │  - 本轮 tool calls 派生出的 facts                │
  └─────────────────────────────────────────────┘
```

单轮内的时序：

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户
    participant WC as web_chat
    participant H as SessionHost / prelude
    participant SB as StateBlockMiddleware
    participant M as 模型
    participant T as todo / goal 工具
    participant ST as goal / session / conversation store
    participant MEM as memory

    U->>WC: 消息
    WC->>H: run turn → enrich_request
    H->>ST: 读 thread goal（当前值）
    H->>SB: 安装 block（仅 root orchestrator）
    loop 每次模型请求
        SB-->>M: 注入 goal / todo / notes / facts
        M->>T: todo 整写、goal_set / goal_complete
        T->>ST: 写入
    end
    M-->>H: 最终回复
    H->>ST: transcript 提交
    H->>MEM: close_finished_plan → plan notes 入长期记忆
    H-->>WC: 回复文本
    WC->>ST: deliver_response 先落盘再通知
```

代码位置：[state_block.rs:42](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs#L42)、[prelude.rs:256](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prelude.rs#L256)、[todo.rs:29](../../codes/openhuman/crates/openhuman-core/src/agent/tools/todo.rs#L29)、[goals/mod.rs:30](../../codes/openhuman/crates/openhuman-core/src/agent/goals/mod.rs#L30)。

几个约束：

- **只挂在 root orchestrator 上**。子 agent 不装这个 block。
- **request-only**。它不写进 transcript，所以不会破坏前缀缓存，也不会在下一轮被重复读到。
- **goal 被 suppress 的 turn 不显示 goal**（conversational reply、flow、cron），但 todo、notes、facts 仍然显示 —— 这是为了不让一个后台 turn 误以为自己在继续用户的主动目标。
- goal 在 user message 里**不重复**出现，因为 block 已经给了。非 orchestrator 的 agent 没装 block，才退回 `active_goal_context_block` 把 goal 拼到 user message。

配套的 stop hook：`GoalBudgetStopHook`。goal 带 budget 时，累计用量到线就停，避免一个"长期目标"无限烧 token。

### 2.3 turn 结束后的写回

`close_finished_plan` 在最终回复落盘后做三件事：

1. 如果这一轮的 todo 计划完成了，把它的 notes 移到 thread 的 "last finished task"（活跃记忆，下一次 turn 还会展示）；
2. 把这些 notes 作为 plan notes 排进长期 memory 的写入队列；
3. 清空当前计划。

这条链把"本轮步骤"沉淀成"下一轮可用的记忆"，而不是让 todo 随着 session 消失。注意它是**事后写回**，不是边跑边总结。

### 2.4 真正的"事后唤醒"：只有 cron 和 workflow

如果用户说"下周帮我跟进这件事"，OpenHuman 里只有两种落法：

**A. 建一个 cron agent job。** 每次触发都会新建一个 headless agent session（`Isolated`/`Current`/`Main` 都不复用原 thread 的 transcript）。`SessionTarget::Isolated` 只加 `[cron:<id> <name>]` 标签；`SessionTarget::Current` 和 `Main` 会把**来源对话的最后 10 条消息、最多 1400 字符**拼进 prompt，并加一段"这是无人值守运行"的前言（`Main` 目前等同 `Current`）：

```text
This is a scheduled run, not a live chat. ...
When the task's condition is not met, reply exactly NO_REPLY.
```

也就是说：**cron 是"带上下文摘要的新会话"，不是"接着原会话继续"**。它刻意不复用 transcript，避免把一个已经结束的对话的 system prompt 和工具列表复活。

**B. 建一个 workflow。** schedule 触发、app_event 触发、或审批后 `flows_resume`。节点状态、checkpoint、审批暂停点都由 TinyFlows 管理，OpenHuman 只提供 host 回调和策略。

两条路都不自动发生。Goal 本身不会在后台被"下一轮检查一下"。

代码位置：[agent_run.rs:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17)（cron agent turn）、[origin_context.rs:126](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/origin_context.rs#L126)（对话尾摘要 + 无人值守前言）、[job_builder.rs](../../codes/openhuman/crates/openhuman-core/src/cron/job_builder.rs)（session target 默认值）、[flows/bus/trigger.rs:94](../../codes/openhuman/crates/openhuman-core/src/flows/bus/trigger.rs#L94)（flow 触发订阅）、[flows/ops/resume.rs:9](../../codes/openhuman/crates/openhuman-core/src/flows/ops/resume.rs#L9)（`flows_resume`）。

### 2.5 持续跟进的状态视图

把上面几个对象放在一条时间线上，能看清"连续性"到底由谁维持：

```mermaid
flowchart LR
    T0["T0 对话<br/>goal_set + todo"] --> T1["T1 同一 thread 下一轮<br/>goal 重读 + StateBlock"]
    T1 --> T2["T2 turn 结束<br/>notes 写回 last finished task / memory"]
    T2 --> T3{"需要无人值守推进？"}
    T3 -->|"固定时间"| C["cron agent job<br/>新 session + 对话尾摘要"]
    T3 -->|"多步 / 要审批"| W["workflow run<br/>checkpoint + approval park"]
    T3 -->|"否"| T4["等用户下次开口"]
    C --> T5["结果投递<br/>通知 / 渠道 / 新会话"]
    W --> T5
    T5 -.->|"结果在下次 turn / 通知中可见"| T1
```

这张图也暴露了缺口：**T2 → T3 的判断没有系统承担者**，只有用户或 agent 显式操作才会走向 cron/workflow。Goal 状态本身不会触发这条边。

代码位置：[state_block.rs:95](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs#L95)、[agent_run.rs:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17)、[origin_context.rs:126](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/origin_context.rs#L126)、[flows/ops/resume.rs:9](../../codes/openhuman/crates/openhuman-core/src/flows/ops/resume.rs#L9)。

### 2.6 不可用与未实现

- **Task Source 轮询是 stub。** `ComposioProvider::fetch_tasks` 上游被删，当前 `pipeline::fetch_tasks_unavailable` 对所有 toolkit 直接报错。dedup、enrich、route、存储、RPC 都还在，但"拉取"这一环没有实现。定时轮询会记录一次失败并发布 `TaskSourceFetchFailed`。
- **目标不会自动续跑。** host 侧没有 goal 轮询或 session 结束后的自动 nudge（这是和 OpenClaw 那种"goal 在每轮结束后排队续跑"最大的差异）。
- **跨 thread 没有关联。** Goal 绑 `thread_id`，新 thread 看不到旧 thread 的目标；想让"巴黎旅行"跨周推进，必须显式建 cron 或 workflow。

---

## 3. 外部事件：以"新邮件"为例

### 3.1 三条入口

```mermaid
flowchart TB
    subgraph P1["路径 A：Composio 触发器"]
        A1["Gmail 新邮件"] --> A2["TinyHumans 后端<br/>验签 / 清洗"]
        A2 -->|"Socket.IO composio:trigger"| A3["core：TriggerEnvelope"]
        A3 --> A4["tinyeventqueues 模块<br/>持久化 / 去重 / 防抖"]
        A4 -->|"Deliver 回调"| A5["triage"]
    end
    subgraph P2["路径 B：webview 集成通知"]
        B1["内嵌 webview 捕获 Gmail 通知"] --> B2["notification.ingest"]
        B2 --> B3["持久化 + 后台 triage"]
        B3 --> B4{"score ≥ 阈值<br/>且 route_to_orchestrator？"}
        B4 -->|是| A5
    end
    subgraph P3["路径 C：agent webhook"]
        C1["webhook tunnel 收到请求"] --> C2["webhooks.trigger_agent"]
        C2 --> A5
    end
    A5 --> D{"triage 决策"}
    D -->|drop| E1["只记 TriggerEvaluated"]
    D -->|acknowledge| E2["只记 TriggerEvaluated<br/>当前不写 memory"]
    D -->|react| E3["trigger_reactor<br/>1-2 个工具调用"]
    D -->|escalate| E4["orchestrator<br/>完整规划"]
    E3 --> F["审批门 → 执行 → 事件/记忆"]
    E4 --> F
```

把路径 A 展开成时序。注意队列可以在投递前先做一次 `ClassifySalience` 预分类并缓存决策，`Deliver` 时直接复用；没有缓存才在投递预算内现场 triage：

```mermaid
sequenceDiagram
    autonumber
    participant G as Gmail
    participant BE as TinyHumans 后端
    participant SK as core socket / subscriber
    participant IQ as tinyeventqueues
    participant D as inbound Deliver
    participant TR as triage
    participant AP as ApprovalGate
    participant AG as reactor / orchestrator
    participant ST as storage / BUS

    G->>BE: webhook
    BE->>BE: 验签 / 清洗
    BE-->>SK: composio:trigger
    SK->>IQ: InboundEvent（source:event_id）
    IQ->>IQ: 去重 / 防抖 / 按 key 合批
    opt 需要预判重要度
        IQ->>D: ClassifySalience
        D->>TR: run_triage（有超时）
        TR-->>D: decision（缓存到 dedupe_key）
        D-->>IQ: salience class
    end
    IQ->>D: Deliver，带 30s 回调上限
    D->>D: 取缓存决策，否则现场 triage
    alt drop / acknowledge
        D->>ST: TriggerEvaluated
    else react / escalate
        D->>AP: apply_decision → intercept_audited
        AP-->>D: allow
        D->>AG: 跑目标 agent（剩余预算内）
        AG->>ST: 结果 / 事件
    end
    D-->>IQ: Accepted / Retry / Rejected
```

三条路的共同收敛点是 `triage`，但**触发条件不同**：

- 路径 A：连接建立后自动订阅触发器，默认开启；`OPENHUMAN_TRIGGER_TRIAGE_DISABLED` 可关。
- 路径 B：通知先落库，永远进 triage 拿一个 score；但只有 `action ∈ {react, escalate}` **且** score 超过该 provider 的 `importance_threshold` **且** `route_to_orchestrator` 为真，才真正执行 `apply_decision`。否则只是打分、展示。
- 路径 C：tunnel 收到的 webhook 直接走 `run_triage`。

代码位置：[trigger_subscriber.rs](../../codes/openhuman/crates/openhuman-core/src/integrations/composio/bus/trigger_subscriber.rs)（路径 A 的 core 入口）、[rpc.rs:38](../../codes/openhuman/crates/openhuman-core/src/desktop/notifications/rpc.rs#L38)（路径 B 的 ingest + 后台 triage）、[deliver.rs:453](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L453)（`Deliver`）、[deliver.rs:417](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L417)（`ClassifySalience`）。

### 3.2 triage 的设计

`trigger_triage` 是一个**无工具**的 agent 定义，只输出 JSON。它的输入被压成四行 + 截断到 8 KB 的 payload：

```text
SOURCE: composio
DISPLAY_LABEL: composio/gmail/GMAIL_NEW_GMAIL_MESSAGE
EXTERNAL_ID: <uuid>
PAYLOAD: {...}
```

提示词明确写了取舍："拿不准就 drop，过度 escalate 浪费 agent 时间"。四个动作的语义：

| 动作 | 实际行为 | 成本 |
|---|---|---|
| `drop` | 只发 `TriggerEvaluated` | 0 |
| `acknowledge` | 只发 `TriggerEvaluated`；**代码注释明确说当前不写 memory** | 0 |
| `react` | 跑一次 `trigger_reactor`（窄工具、硬预算 1-2 次调用） | 1 次模型 + 少量工具 |
| `escalate` | 跑一次 `orchestrator`（完整工具、多步规划） | 完整 turn |

模型链是"云端优先 → 429/瞬时/解析失败重试一次 → 本地模型兜底"。预算耗尽和 prompt guard 拒绝直接跳过云端重试。两条路都不可用时返回 `Deferred { defer_until_ms }`（30 秒 tick 后再来），而不是报错；只有鉴权、registry 缺失这类不可重试错误才返回 `Err`。

`react` / `escalate` 在派发前还要过一次**审批门**（`triage.react` / `triage.escalate`），用户可以先整体拒绝一次升级，而不是逐个工具调用拒绝。子 agent 内部还有 per-tool 审批，属于纵深防御。

代码位置：[chain.rs:70](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/chain.rs#L70)（`run_triage`）、[decision.rs](../../codes/openhuman/crates/openhuman-core/src/triage/decision.rs)（四动作解析）、[escalation.rs:37](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs#L37)（`apply_decision` + 审批）。

### 3.3 升级时给 orchestrator 什么上下文

triage 产出的 `prompt` 必须"self-contained"——提示词要求它写成 orchestrator 不需要回读原始 payload 就能执行的完整任务描述。随后 `build_root_parent` 用一个 config 构建的 `Agent` 造 root `ParentExecutionContext`：

```text
agent_definition_id  triage
all_tools            config 构建出来的完整工具集
turn_model_source    与正常 turn 同源
model_name           解析后的模型
workspace_dir        当前 workspace
session_id           triage-<uuid>（一次性、不复用）
channel              triage
run_queue            None
```

所以 escalation 得到的是"完整能力 + 一次性会话"，不是"父对话的续集"。这是有意的：外部事件不该继承某个 thread 的私有历史，但应该能读 memory、workspace 和集成。

代码位置：[parent_context.rs:27](../../codes/openhuman/crates/openhuman-core/src/triage/parent_context.rs#L27)、[fork_context.rs:36](../../codes/openhuman/crates/openhuman-core/src/agent/subagent_host/fork_context.rs#L36)。

### 3.4 inbound 队列给了什么保证

`tinyeventqueues` 模块负责持久面，host 只实现回调：

| 保证 | 实现 |
|---|---|
| 至少一次投递 | 模块持久化事件，`Deliver` 回调；失败按 lane 退避重试 |
| 去重 | 按 `source:event_id` 去重 |
| 防抖/批量 | 外部源按 key 合并成一批，`max_batch` 封顶；这是 per-source `coalesce` |
| 死信 | 重试耗尽后进 dead，可 `inbound.redrive` |
| 结果留存 | `inbound.results`，带 `running/completed/failed`，按 TTL 清理 |
| 崩溃恢复（仅 pinned source） | 上次进程留下的 `running` turn，下次启动按存储的 message 重跑；普通 triage turn 没有这条恢复，只按队列重投重新决策 |
| 不再重跑 | 已完成的 turn 在重投时不会重跑 |

注意一个 host 侧的实现细节：`Deliver` 最多等 agent 28 秒（模块回调上限 30 秒）。没跑完就返回 accepted，由 run 自己在结束时写结果。这是"回调不能挂住模块"的典型取舍。

代码位置：[deliver.rs:453](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L453)、[pinned.rs:258](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs#L258)、[results.rs](../../codes/openhuman/crates/openhuman-core/src/inbound/results.rs)、[host.rs](../../codes/openhuman/crates/openhuman-core/src/inbound/host.rs)（`Deliver`/`ClassifySalience` 回调）。

### 3.5 外部事件的审批与信任

- 外部 payload 一律视为不可信：triage 的 payload 截到 8 KB；外部源每条事件先过 prompt-injection guard，被拦的记进 `blocked: [{event_id, reason}]`，不带原文。
- `AgentTurnOrigin` 是 task-local，**不跨 `tokio::spawn`**。所有 caller（composio 订阅、webhook、通知）都必须在 spawn 边界内重新 `with_origin`，否则 origin 读成 `Unknown`，审批门 fail closed。
- 远程触发用 `TrustedAutomation::Workflow { require_approval: true }`；本机产生的触发用 `local_trigger_origin`（Cli 信任根、不记审计行）。

代码位置：[triage/origin.rs](../../codes/openhuman/crates/openhuman-core/src/triage/origin.rs)、[turn_origin.rs](../../codes/openhuman/crates/openhuman-core/src/security/turn_origin.rs)、[gate_intercept.rs](../../codes/openhuman/crates/openhuman-core/src/security/approval/gate_intercept.rs)。

### 3.6 两处文档与代码不一致（按代码写）

1. **`acknowledge` 不写 memory**。`features/integrations/triggers.md` 和 `trigger_triage/prompt.md` 都说会"persist a short memory note"，`triage/escalation.rs` 的注释明确说这是刻意不写：connector sync 已经把同一封邮件入库，再写一份会重复占用 recall 槽位。
2. **cron 不走 triage**。`TriggerEnvelope::from_cron` 还存在，但只有手动 RPC 会构造它；[agent_run.rs:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17) 直接跑 job 的 agent，[delivery.rs](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/delivery.rs) 把 `triage_action` 硬编码成 `"react"` / `"Scheduled delivery"` 仅用于展示。

---

## 4. Agent 上下文管理

### 4.1 五层，各管一段

```text
L1 稳定层    IDENTITY / SOUL / STYLE / ROLE / USER
             工具目录、safety preamble、AGENTS.md
             → 只在首轮构建，之后逐字节复用（前缀缓存）

L2 会话层    memory context（新 session 的第一条 user message）
             connected integrations、skills
             → 构建一次，随 session 走

L3 请求层    StateBlock（goal / todo / notes / facts）
             MemoryPack（本轮召回）
             活跃子 agent 块
             → 每次模型请求注入，不写 transcript

L4 历史层    transcript：system + user + assistant + tool
             → 只追加；工具列表变化时写 {"kind":"tools"} 记录

L5 回收层    compaction（封 generation）
             TokenJuice / summarizer / offload
             → 唯一允许改写历史中段的操作
```

这个分层不是抽象概念，代码里是分开的：

- L1/L2 在 `session_host/builder` + `prompts/composition`；
- L3 在 `tinyagents/state_block.rs`、`middleware/memory_pack.rs`、`prelude.rs` 的 `enrich_request`；
- L4 在 TinyAgents session / transcript；
- L5 在 `middleware/tool_output.rs`、`tinyagents/context_wiring.rs`、`harness/artifact_offload`。

### 4.2 每轮请求的真实拼装顺序

```text
[system message 1]  稳定 tier + 上下文 tier（首轮渲染，之后不动）
[system message 2]  volatile tier（如有）
[user: memory context]  仅新 session 首条
...历史...
[user]  preamble + 动态块 + 本轮用户消息
        ├─ active goal（没装 StateBlock 的 agent 才有）
        ├─ 活跃子 agent 列表
        ├─ integration / MCP / skill 变更公告
        └─ 原始消息
[ephemeral] StateBlock + MemoryPack（请求级，不落盘）
```

`enrich_request` 的顺序值得注意：**目标是"当前值"，不是"设定时的值"**。goal 每轮从 store 重读，paused 的 goal 会带着"resume / replace / leave"三个选项一起出现，由模型用 goal 工具自己决定。这让"暂停"成为模型可感知的状态，而不是靠一个 flag 静默跳过。

### 4.3 为什么请求级块不进 transcript

三个原因叠在一起：

1. **缓存**。StateBlock / MemoryPack 可能每轮都变，写进 transcript 就会让上一轮的前缀失效。
2. **不污染语义**。goal 和 todo 是控制面状态，不是对话内容；模型看到的"历史"里不该出现一段"这是你的目标"的伪消息。
3. **可重放**。transcript 是模型看到的东西的持久记录；请求级注入可以重算，写进去就变成不可变事实。

代价是：**如果 agent 换了、或者同一 thread 换了 agent，StateBlock 的装配必须一致**。所以它只装在 root orchestrator，子 agent 通过 `child()` 继承运行上下文，但不继承块。

### 4.4 memory 的读与写

- **读**：每轮 `memory::lifecycle::prefetch::pre_turn` 召回一个 token-budgeted pack，放到 `OpenHumanRunContext::memory_turn`，middleware 把它当 ephemeral instruction 注入。pack 从不进 history。
- **写**：turn 结束后 `memory_post_turn` 写回复；计划完成时 `close_finished_plan` 把 notes 交给 `memory::lifecycle::plan_notes`；长期事实靠 agent 显式调 `memory` 工具的 `learn`，没有自动归档器。
- **隔离**：memory 身份来自 `Identity`（agent definition、team member），不是模型参数。子 agent 用 `Identity::child`，团队成员用 `team_member`，host 绑定（`[memory] agent_id/root`）优先级最高。

### 4.5 上下文失控时的兜底

| 情况 | 处理 |
|---|---|
| 单个工具结果过大 | 字节上限硬截断 + 说明标记 |
| 结果类型可压缩 | TokenJuice：JSON 表格化、代码保签名、日志按规则、搜索取 top-K、diff 保 hunk |
| 结果超语义阈值 | 一次 summarizer 调用，原文进 CCR |
| 长任务产物 | 落 `action_dir/outputs/`，父 agent 只收路径 |
| 历史整体过大 | microcompact（清旧工具结果正文）→ autocompact（总结中段） |
| 压缩失败 | 连续 3 次失败后，该 thread 停止摘要，回退到截断 |

代码位置：[state_block.rs:42](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs#L42)、[memory_pack.rs:30](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/memory_pack.rs#L30)、[prelude.rs:256](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prelude.rs#L256)、[tool_output.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/tool_output.rs)、[context_wiring.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/context_wiring.rs)、[artifact_offload/](../../codes/openhuman/crates/openhuman-core/src/agent/harness/artifact_offload/)。

微压缩和自动压缩是两层，不是一层。microcompact 只清掉较旧工具结果的正文、保留最近 N 条；autocompact 才真正总结。前者几乎无损，后者会改写中段并付出一次 re-prefill。

### 4.6 子 agent 的上下文是"派生 + 收窄"

`ParentExecutionContext` 显式携带：`all_tools`、`all_tool_specs`（与父 turn 逐字节一致，用于前缀复用）、`visible_tool_names`、`subagent_tool_ceiling_names`、模型名/温度、workspace、session key、`host_env`。子 agent 不通过 task-local 快照继承这些——因为 `tokio::spawn` 会丢掉 task-local。

子 agent 拿到的是：

- **窄 prompt**：定义里 `omit_*` 决定的段落被剥掉；
- **窄工具**：`tools` / `disallowed_tools` / `skill_filter` 过滤，`fork` 模式才原样继承；
- **独立 transcript**：key 是 `(thread_id, agent_id)`，与父不完全共享；
- **共享运行上下文**：取消、workspace、审批、memory 身份。

这里有个容易忽略的点：**子 agent 不继承父 agent 自己的工具限制**（因为 orchestrator 通常正是要委派掉它自己被禁的工具），只继承 operator 层和子 agent 自身定义层。

---

## 5. 多 Agent 架构与通信

### 5.1 层级与派发规则

```text
chat tier        orchestrator
                  ├─► reasoning tier   planner（只在特定 workflow 模板里）
                  │     └─► worker
                  └─► worker tier      image / vision / task_manager / ...
```

规则是硬约束，两层校验：

- **加载期**：`DefinitionSet::validate_tier_hierarchy` 拒绝同 tier 互派、worker 带 subagent 的注册表；
- **运行期**：`MAX_SPAWN_DEPTH = 3`，task-local 计数跨 `run_subagent` 累加，超了报 `SpawnDepthExceeded`。

`spawn_subagent` 的 `agent_id` enum 还会被 session 收窄成父 agent 的 `[subagents]` allowlist —— 否则模型在 schema 里看到 30 来个 id，调一个被拒一个，白付 schema token。

### 5.2 通信原语

| 原语 | 方向 | 语义 |
|---|---|---|
| `spawn_subagent { agent_id, prompt, ... }` | 父 → 子 | 默认异步、持久、返回 `[async_subagent_ref]`（`subagent_session_id` + `task_id`） |
| `steer_subagent` | 父 → 子 | 向运行中的子 agent 的 `RunQueue` 注入消息，可复用 durable session |
| `wait_subagent` | 父等子 | 按 durable id 或 transient task id 等结果/超时 |
| `list_subagents` / `close_subagent` | 父控制子 | 列出可复用子、标记不可复用并取消 |
| 子 turn 的最终文本 | 子 → 父 | 同步/inline 收取时是一段 compact tool result；默认异步是父 thread 上一条 user 消息（超限则落盘成路径 + abstract） |
| 宿主发起的完成投递 | 后台 → 父 thread | `CompletionRouter` 触发一轮宿主 turn；实际发给模型时是 user 消息，`client_id` 为 `system` |
| 进度事件 | 子 → UI | `subagent_spawned/completed/failed/awaiting_user`，带 `parent_call_id` 关联到发起它的工具调用 |

**没有 agent 之间的自由对话。** 通信只沿父子边，且父永远是发起方。这是有意的：worker 是叶子，父只看到一份结果，避免嵌套 transcript 泄漏回父上下文。

代码位置：[spawn_subagent_surface.rs:346](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L346)、[steering_forwarder.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/steering_forwarder.rs)、[subagent_host/fork_context.rs:36](../../codes/openhuman/crates/openhuman-core/src/agent/subagent_host/fork_context.rs#L36)、[orchestration/tools/](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/)。

一次异步派发的完整时序：

```mermaid
sequenceDiagram
    autonumber
    participant P as 父 agent
    participant SP as spawn_subagent
    participant REG as subagent_sessions
    participant C as 子 agent run
    participant RQ as RunQueue / steering
    participant CR as CompletionRouter
    participant D as background_delivery
    participant ST as 父 thread 存储
    participant UI as 前端

    P->>SP: spawn_subagent {agent_id, prompt, task_key}
    SP->>SP: 兼容性 selector（session/thread/agent/model/sandbox/action root/task key）
    SP->>REG: 查 durable session
    alt 兼容 worker 正在跑
        SP->>RQ: 注入指令，返回引用
    else 空闲/暂停且可复用
        SP->>C: 用同一 subagent_session_id 起 transient run
        Note over C: initial_history = 保存的子历史
    else 不兼容 / fresh / 无 session
        SP->>REG: 新建 durable session
        SP->>C: 启动 worker run
    end
    SP-->>P: [async_subagent_ref]（session_id + task_id）
    loop 运行期间
        P->>RQ: steer_subagent（可选）
        C-->>UI: subagent_* 进度事件（parent_call_id）
    end
    alt 正常完成
        C-->>CR: Completed + 最终文本
    else 需要澄清
        C-->>CR: AwaitingUser { question, options }
        Note over P: 父把问题抛给用户；下次同 task key 恢复
    else breaker 停掉 / 到迭代上限
        C-->>CR: Incomplete { reason }
    end
    CR->>CR: 按 task id 去重、记录尝试、写 tombstone
    CR->>D: 投递（父线程空闲时）
    D->>ST: 落宿主 turn（user 消息），message id = agent:<run_id>
    D-->>UI: chat_done（宿主 turn 已在父 thread）
```

`AwaitingUser` 是这套设计里最接近"多轮协作"的状态：子 agent 暂停，完整 checkpoint 挂在 TinyAgents task key 上；父 agent 下次用同一个 `task_key` 再 spawn，就能从暂停点继续，而不是从头重跑。

### 5.3 durable session 复用：同一份会话，不同的一次 run

`spawn_subagent` 默认是"持久且异步"的：

1. 用父 session/thread、agent id、模型覆盖、sandbox、action root、归一化 task key 算一个兼容性 selector；
2. 查 `orchestration::subagent_sessions`：
   - 兼容的 worker 正在跑 → 把指令注入它的 `RunQueue`，返回引用；
   - 兼容且空闲/暂停 → 用同一个 durable `subagent_session_id` 起一次新的 transient run，把保存的子历史作为 `initial_history`，新指令追加成 user-visible follow-up；
   - 形状不兼容、已关闭、`fresh: true`、或没有 session → 新建 durable session 和 worker thread。

这让"同一专家反复处理同一类任务"不需要每次重建上下文，同时保留"显式 fresh"的逃生口。

### 5.4 完成投递是"至少一次 + 幂等"

后台完成走 TinyAgents 的 `CompletionRouter`：

- 按 task id 去重；
- 为"已被内联收取 / 被 Stop / 父线程删除"的记录保留 tombstone；
- 记录投递次数，给出放弃清单；
- 状态持久化在 storage 的 `tasks.completions`，未投递的记录重启后重投。

host 侧在投递时做三件事：3 秒 idle debounce、把结果渲染成 `<background_agent_*>` 的宿主 turn（实际发给模型时是 user 消息）、以 `agent:<run_id>` 作为 message id 落盘后再发 `chat_done`。前端对 `agent:` 前缀的 id 做幂等 append，所以"投递 turn + 普通 turn"不会出现两条。

代码位置：[background_completions.rs](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs)、[store_adapter.rs:243](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions/store_adapter.rs#L243)（`router_for_workspace_ctx`）、[background_delivery.rs:69](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L69)（`kick_delivery`）、[delivery_drain.rs](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/delivery_drain.rs)。

### 5.5 并发与取消

- **thread 级**：默认 `Interrupt`（新消息取消旧 turn）；`Steer` / `Followup` / `Collect` 进 `RunQueue` 的不同 lane；`Parallel` fork 一个独立 agent，不碰共享的 `THREAD_SESSIONS` 缓存。
- **turn 级**：取消 token 沿 `host_env` 下发，子 agent 共享同一 scope，在下一个检查点退出；in-flight provider 流被丢弃。
- **子 agent 级**：手动取消走 `subagent.cancel` RPC，代理到 TinyAgents 的 driver-owned registry；暂停中的子保留 checkpoint，可通过同 task key 恢复。
- **审批**：子 agent 里 park 的审批 TTL 缩到 3 分钟，可标 `detached` 路由回父线程；拒绝/超时一律 fail closed。
- **cron**：每个 job 每次执行一个新 run_id，`session_target` 不复用 thread；同一 scope + job id 有进程级 occurrence claim，避免重叠。

### 5.6 失败分类

工具失败不是字符串，而是 `ClassifiedFailure { class, category, cause_plain, next_action, recoverable }`：

```text
MissingPermission / MissingApp / ServiceUnavailable / BadCredentials
BlockedByPolicy / ModelConnection / Timeout / Denied / ApprovalExpired
```

分类映射到四种 UI 状态：可自动重试、被策略阻止（改设置）、需要用户确认（登录/安装/授权）、用户拒绝（永不自动重试）。子 agent 的失败同样带这个分类进入父 agent 的时间线。

子 agent 的结果则收敛成三种：`Completed` / `AwaitingUser { question, options }` / `Incomplete { reason }`。父 agent 不会把"被 breaker 停掉的子 agent"当成完成答案。

---

## 6. 把这套设计放回"主动式"语境

### 6.1 它成立的部分

- **成本分层**：事件先过便宜的 triage，再决定要不要付 orchestrator 的钱。分类器无工具、payload 截断、本地模型兜底、30 秒 defer，都是围绕"别为噪音付全价"。
- **信任边界清楚**：外部 payload 不可信、origin 必须显式 scope、审批在升级和工具两层、子 agent 继承 ceiling 而不是放大权限。
- **上下文有层次**：稳定/会话/请求/历史/回收五层各有明确归属，请求级注入不污染 transcript，写回有明确时机。
- **通信只走父子边**：没有任意 agent 互发消息的网状结构，调试和成本都可控。

### 6.2 它不成立的部分

- **没有统一的"主动工作对象"**。Goal、todo、workflow run、cron job、inbound event 各自持久化，彼此没有外键。想知道"这件事现在到哪一步了"，要把四五个地方的状态拼起来。
- **Goal 不会自己续跑**。它只是完成契约；"下周跟进"要靠用户或 agent 显式建 cron/workflow。
- **事件血缘不够强**。`TriggerEvaluated` / `TriggerEscalated` 事件带 `external_id`，但没有一条从 trigger → 子 agent run → 产物 → 记忆的完整链。`acknowledge` 甚至没有"事后记录"（代码注释 #5408 承认了这个缺口）。
- **两个主动入口是断的**：task_sources 的 fetch 被 stub；flow 的 webhook 触发未实现。
- **triage + orchestrator 是两次模型调用**，且 triage 的决策质量完全取决于那 8 KB payload 和当前 memory context。

### 6.3 如果要做"持续跟进"，现有零件怎么拼

不引入新组件的前提下，最接近的拼法是：

```text
用户目标
  ├─ Thread Goal        记录"完成什么"，跨 turn 可见
  ├─ Session Todo       记录"这一步做什么"
  ├─ Workflow           需要多步/可恢复/要审批时用它
  └─ Cron agent job     需要"某时间点被唤醒"时用它
       └─ session_target=current + 有界对话摘要
```

缺的是"谁来判断该唤醒"和"唤醒后怎么知道上次做到哪"。前者现在由用户或 triage 承担，后者由 goal/todo/workflow checkpoint 分别承担，但没有一个统一视图。

---

## 7. 参考资料与核对说明

优先读代码，其次读文档：

- `crates/openhuman-core/src/triage/README.md`：四动作、模型链、审批、origin
- `crates/openhuman-core/src/inbound/README.md`：队列、投递、结果、崩溃恢复
- `crates/openhuman-core/src/integrations/task_sources/README.md`：轮询、dedup、enrich、route、fetch stub
- `crates/openhuman-core/src/cron/README.md`：调度器、job 类型、agent job、session target
- `crates/openhuman-core/src/flows/README.md`：graph、trigger、审批 park、resume
- `crates/openhuman-core/src/agent/tinyagents/state_block.rs`：goal/todo/notes 的请求级块
- `crates/openhuman-core/src/agent/orchestration/README.md` + `subagent_host/README.md`：spawn、复用、生命周期
- `crates/openhuman-core/src/desktop/notifications/README.md`：webview 通知评分与路由
- `crates/openhuman-core/src/agent/goals/mod.rs`：goal store 与 tenant 解析
- `docs/gitbooks/en/features/integrations/triggers.md`：产品视角（注意 acknowledge 与 cron 两处与代码不一致）
- `docs/gitbooks/en/features/goals-and-todos.md`：goal/todo 的产品语义
- `docs/gitbooks/en/developing/architecture/agent-harness.md`：子 agent、triage、hooks、Sessions 与 Web channel events

核对说明：

- 本文结论来自当前 checkout 的 host 代码与仓库内 README；`vendor/tinyagents` 未初始化，`StateBlockMiddleware`、`CompletionRouter`、`RunQueue` 的内部实现未逐行核实，文中只描述 host 如何调用它们。
- 两处产品文档与代码不一致已在 3.6 标出，以代码为准。
- `task_sources` 的 fetch stub 是上游删除导致，不是本地临时注释，恢复需要 tinyconnectors 暴露结构化 task-fetch 能力。
