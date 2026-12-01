# 05｜OpenHuman 的触发器与通信机制的关系

- 对象：OpenHuman `0.64.18`（源码 `../../codes/openhuman/`，提交 `5be548452f`）
- 范围：只回答一个问题——**触发器产生的东西，是不是也走 03 里那套 agent 间通信？** 用映射表和四条端到端时序把"持久 inbox / session input / 直接 run"三种落点分开。
- 读法：1 是结论，2 是一张总图，3 是逐触发器映射表，4 是四个时序，5 给出判定规则，6 讲这个结构的代价。细节全部指回 03/04，本文不复述格式与字段。
- 关联：[03｜Agent 间通信](3_agent_communication.md)（消息格式、存储、投递语义）、[04｜触发机制](4_trigger_mechanisms.md)（每条触发器怎么产生、限流、失败）、[02｜主动式 Agent](2_proactive_agent.md) §5（通信原语）。
- 前提：`vendor/tiny*` 未初始化。`tinyeventqueues` 的投递实现、`CompletionRouter` 的 lease、`RunQueue` 的 lane 调度不可见；本文只按 host 侧的"谁唤醒谁"下判断。

---

## 1. 结论

1. **真正复用通信机制的只有两条链路**：Composio/webhook（以及 pinned source）走 inbound 队列（持久 inbox），子 agent 完成走 `CompletionRouter`（持久 inbox，它不是触发器，放在这里只作对照）。两者都有地址、去重键、至少一次投递、ack/租约。
2. **其余触发器都是"直接调用执行器"**：webview 通知在 ingest 的同一进程里 spawn 一个 triage task；cron 新建 headless session 跑一次 turn；flow 起一次 run。没有收件箱，没有投递语义。
3. **cron 不算通信。** 它没有收件人：不写进任何已有 thread，不唤醒任何已存在的 agent，只是"用配置造一个新 session 并执行"。唯一像通信的一段是 `delivery=origin` 把结果写回来源 thread——那是**投递一条消息**，不是唤醒 agent。
4. **触发器消息的"地址"普遍弱于子 agent 完成消息。** 触发器只寻址到"triage"或"一个新 session"；子 agent 完成明确寻址到 `parent_thread_id`，所以它能唤醒一个正在等结果的父 agent。
5. **答案是 partial，不是 yes。** 三档：持久 inbox（是通信）/ session input（向某个会话注入输入，无 inbox）/ 直接 run（不是通信）。混为一谈会把"可重投的投递"和"执行一次"当成同一件事。

---

## 2. 一张图：触发器落在哪里

```mermaid
flowchart LR
    subgraph TRIG["触发源"]
        CO["Composio"]
        WH["webhook"]
        WV["webview 通知"]
        CR["cron"]
        FL["flow schedule / app_event"]
        AP["审批恢复"]
    end
    subgraph INBOX["持久 inbox（通信）"]
        IQ["inbound 队列<br/>source:event_id"]
    end
    subgraph EXEC["直接执行（不是通信）"]
        TG["triage run<br/>一次性 session"]
        PIN["pinned agent turn<br/>新 thread inbound:*"]
        CJ["cron agent turn<br/>新 session"]
        FR["flow run<br/>模块 checkpoint"]
    end
    subgraph OUT["结果落点"]
        TH["父/来源 thread"]
        RES["inbound.results"]
        NOT["通知中心"]
        CH["渠道"]
    end
    CO --> IQ
    WH --> IQ
    IQ -->|"Deliver → triage"| TG
    IQ -->|"Deliver → pinned"| PIN
    WV -->|"ingest 后台 task"| TG
    CR --> CJ
    FL --> FR
    AP --> FR
    TG --> TH
    TG --> NOT
    PIN --> RES
    CJ -->|"delivery: origin"| TH
    CJ -->|"proactive / announce"| CH
    FR --> TH
    FR --> NOT
```

读法：左半边是"有没有经过一个可重投的收件箱"，右半边是"执行体是什么"。只有 `inbound 队列` 和（图外的）`CompletionRouter` 属于前者。

### 2.1 判据字段（本文只用到这几个）

| 字段 | 出现在 | 它决定什么 |
|---|---|---|
| `thread_id` | `WebChannelEvent`、`CompletionRecord.parent_key`、会话消息 | 有没有"会话级收件人" |
| `session_id` / `parent_session` | `AgentTurnCompleted`、`Subagent*`、cron turn | 谁在跑、谁是父 |
| `task_id` | 完成记录、`Subagent*` 事件、`spawn_subagent` 返回 | 去重与幂等 |
| `event_id` + `source` | `InboundEvent` | 队列去重键 `source:event_id` |
| `key` / `conversation_key` | `inbound.offer`、pinned 合批 | 批次边界（不是收件人） |
| `parent_epoch` | `CompletionRecord`、durable session | 记录是否属于当前这一代父线程 |
| `defer_until_ms` | `TriageOutcome::Deferred` | 队列何时重投 |

### 2.2 核心模块（本文引用的判断点）

| 判断点 | 代码 |
|---|---|
| 入队是否有 ack/重试 | [inbound/deliver.rs:453](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L453) 的 `Deliver` 返回值 |
| 入队失败是否退直调 | [inbound/route.rs:84](../../codes/openhuman/crates/openhuman-core/src/inbound/route.rs#L84) 的 `Offered::Direct` |
| pinned 的收件人是谁 | [inbound/pinned.rs:85](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs#L85) 的 `thread_id = inbound:<source>:<turn_id>` |
| 完成记录写到哪个父 | [orchestration/completion_target.rs:56](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_target.rs#L56) |
| 谁唤醒父线程 | [orchestration/delivery_events.rs:27](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/delivery_events.rs#L27) 的 `drain_target` |
| 父线程忙时怎么办 | [orchestration/busy_guard.rs:71](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/busy_guard.rs#L71) 的 `is_busy` |
| cron 是否写入已有会话 | [cron/scheduler/agent_run.rs:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17)（新建 `OpenHumanSessionHost`） |
| flow 审批恢复是否新建 run | [flows/ops/resume.rs:9](../../codes/openhuman/crates/openhuman-core/src/flows/ops/resume.rs#L9)（`ResumeRun` 同一 run_id） |

---

## 3. 逐触发器映射表

列的含义：**是否进入队列/消息**指"有没有一个持久、可重投的收件结构"；**唤醒时机**指"什么让执行体开始跑"；**LLM role** 指执行体看到的最后一条输入是什么角色（system 之外）。

| 触发源 | 产生的事实 | 进入队列/消息？ | 目标 Agent / thread | 消费者 | 唤醒时机 | LLM role |
|---|---|---|---|---|---|---|
| Composio 触发器 | `TriggerEnvelope` → `InboundEvent` | **是**：inbound 队列（`composio:<toolkit>`） | triage（无 thread）；react/escalate 后是 reactor/orchestrator 的一次性 session | `Deliver` 回调 | 队列到期 + host `Deliver` | triage：user（四行 + payload）；escalate：user（`decision.prompt`） |
| agent webhook | 同上（`webhook:<tunnel>`） | **是**：inbound 队列 | 同上 | `Deliver` | 同上 | 同上 |
| webview 通知 | 一行 `notifications.integration` + 后台 task | **否**（库是记录，不是队列） | triage；过门后 reactor/orchestrator | ingest 里 spawn 的 task | ingest RPC 返回后立即 | triage：user |
| `[inbound.sources.*]` | 一批 `ExternalItem` | **是**：inbound 队列（按 `key` 合批） | 配置的 `agent_id`，thread `inbound:<source>:<turn_id>` | `Deliver` | 队列 debounce（默认 5s / 60s / 25 条） | user（源 prompt 或默认指令 + JSON） |
| task source 轮询 | `TaskSourceTaskIngested` | 否（设计上送 triage；fetch 已 stub） | triage | 轮询任务 | 定时轮询（当前不产出） | 未验证 |
| cron `shell` | 退出码 + 输出 | 否 | 无 agent | `Execute` 回调 | 调度器 tick | — |
| cron `agent` | 一次 turn 文本 | 否 | `agent_id`（默认 orchestrator），新 session，无 thread | `Execute` 回调 | 调度器 tick | user（`[cron:…]` + prompt，或 current 前言 + 尾摘要 + task） |
| cron `flow` / `system:` | 一次 flow run / handler 调用 | 否 | flow 或注册的 handler | `ScheduleTrigger` | 调度器 tick | 由 flow 的 agent 节点决定 |
| flow `schedule` | `FlowRunTrigger::Schedule` | 否（每 flow 一个内存队列） | flow 所属 agent 的 run | `FlowTriggerSubscriber` | cron tick → `dispatch_schedule_tick` | 由节点决定 |
| flow `app_event` | `FlowRunTrigger::AppEvent` + payload | 否（内存队列，容量 32） | flow run | `FlowTriggerSubscriber` | `ComposioTriggerReceived` 同步匹配后入队 | 由节点决定 |
| flow `manual` | 手动请求 | 否 | flow run | `flows_run` | 用户/RPC | 由节点决定 |
| flow 审批恢复 | approvals/rejections | 否 | 同一 run | `flows_resume` | 用户决定 | 由节点决定（恢复到 park 点） |
| 工具审批恢复 | 一个决定 | 否 | park 中的 turn | `approval.decide` / 聊天回复 | 用户决定或超时 | tool result（恢复点） |
| **子 agent 完成**（对照，不是触发器） | `CompletionRecord` | **是**：`CompletionRouter`（`tasks.completions`） | 父 thread（`parent_thread_id`） | `background_delivery` | 子终态事件 + 3s debounce + 父线程空闲 | **user**（`<background_agent_*>` 通知） |

三条一眼可见的差异：

- **地址强度**：只有"子 agent 完成"和"pinned source"有明确的会话地址；触发器普遍只寻址到分类器或新 session。
- **唤醒对象**：只有"子 agent 完成"会唤醒一个**已经存在、正在等结果**的 agent。触发器唤醒的都是"新建的执行体"。
- **可重投**：只有 inbound 队列与完成队列能跨重启重投；通知、cron、flow 靠各自的 store 或模块 checkpoint，不靠消息队列。

---

## 4. 四条端到端时序

### 4.1 一封新邮件（Composio → inbound → triage → orchestrator）

```mermaid
sequenceDiagram
    autonumber
    participant G as Gmail
    participant BE as TinyHumans 后端
    participant SUB as composio::trigger
    participant IQ as inbound 队列
    participant D as Deliver
    participant TR as triage
    participant AP as 审批门
    participant OR as orchestrator
    participant ST as storage / BUS

    G->>BE: webhook（验签、清洗）
    BE-->>SUB: socket composio:trigger
    SUB->>SUB: direct-mode 检查、trigger-history 归档、开关检查
    SUB->>IQ: Ingest（source=composio:gmail, event_id=uuid）
    IQ-->>SUB: Accepted（或 Duplicate）
    Note over IQ: 持久化、去重、按 lane 排队
    IQ->>D: Deliver(turn)
    D->>D: 取缓存决策，否则现场 triage（≤25s）
    D->>TR: run_triage(cloud→retry→local)
    TR-->>D: Decision{action, target, prompt}
    D->>AP: triage.escalate（用户可整体拒绝）
    AP-->>D: Allow
    D->>OR: agent_chat_for(orchestrator, prompt)<br/>session=triage-<uuid>
    OR->>ST: 工具执行、内存写入、事件
    D-->>IQ: Accepted（预算内；超出则先 ack，run 自己收尾）
```

要点：入队是**通信**（持久、可重投），triage 与 orchestrator 是**执行**（一次性 session，不写回任何父 thread）。用户看到的最终效果来自 reactor/orchestrator 的动作或通知，不来自一次"消息回复"。

### 4.2 一个 cron（isolated headless）

```mermaid
sequenceDiagram
    autonumber
    participant SCH as tinyflows 调度器
    participant H as ScheduleHost
    participant EX as executor
    participant A as 新 session（agent job）
    participant DL as 投递
    participant T as 来源 thread / 渠道

    SCH->>SCH: tick（≥5s），claim 到期 job
    SCH->>H: Execute(job, run_id)
    H->>EX: run_agent_job_for_run
    EX->>EX: build_run_prompt（isolated 或 current 尾摘要）
    EX->>A: 新建 host，suppress_transcript_autoload
    A-->>EX: 文本（可能触发 NO_REPLY 纠错轮）
    EX->>H: 结果 + run 记录
    H->>DL: Deliver(run, mode)
    alt delivery=origin
        DL->>T: 写回复（id=cron:<job>:<run>）+ 追加 transcript
    else proactive / announce
        DL->>T: web 事件 / 渠道发送
    else none
        DL->>DL: 只写 last_output
    end
```

这条链路里没有"收件人"：cron 不查"哪个 agent 在等"，也不写进任何已有会话（除非 `origin` 投递）。所以它**不是通信**，是"定时执行 + 可选的结果投递"。

### 4.3 一次子 agent 完成（不是触发器，作为通信对照）

```mermaid
sequenceDiagram
    autonumber
    participant C as 子 run
    participant CR as CompletionRouter
    participant BD as background_delivery
    participant BG as busy_guard
    participant P as 父 thread

    C->>CR: record(task_id, parent_key=thread_id, status, text)
    CR-->>BD: SubagentCompleted/Failed/AwaitingUser
    BD->>BD: 3s debounce
    BD->>BG: 父线程空闲？
    alt 忙
        BD->>BD: 保持 pending，busy_poll 后再试
    else 空闲
        BD->>CR: deliver_once（lease）
        BD->>P: 一轮 host turn（user 消息 = <background_agent_*>）
        BD->>CR: mark_delivered
    end
```

与 4.1/4.2 的关键差别：这里有**明确的收件人**（父 thread）、**明确的等待关系**（父 agent 下一轮会读到）、**至少一次 + 幂等**（lease + `agent:<run_id>`）、以及**父线程状态检查**（Stop/删除即丢弃）。这四点合起来才构成"通信"。

### 4.4 一次 workflow 审批恢复

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户
    participant UI as Workflows UI
    participant FL as flows::ops
    participant TF as TinyFlows
    participant ST as 模块 checkpoint

    TF-->>ST: 节点 park（pending_approval）
    TF-->>UI: Flow Approval 卡 / 通知
    U->>UI: 批准
    UI->>FL: flows_resume{flow_id, run_id, approvals}
    FL->>FL: 校验 pending 节点、owner scope、重绑 CapsHost
    FL->>TF: ResumeRun（同一 storage 地址）
    TF->>ST: 读 checkpoint，从 park 点继续
    TF-->>FL: PollRun 事件（后续节点 / 终止）
```

审批恢复既不是队列消息，也不是一次新 turn：它是**对同一份 durable run 的继续**。它和通信唯一的交集是"人 → 系统"的决定注入，这属于控制面，不是 agent 间消息。

---

## 5. 判定规则：什么时候算"走通信机制"

用四个问题判定，四个都"是"才算通信：

| 问题 | inbound 队列 | CompletionRouter | cron agent | flow run | webview 通知 |
|---|---|---|---|---|---|
| 有明确收件人（thread/session/agent）？ | 部分（triage 无，pinned 有） | 是（父 thread） | 否（新建） | 否（新 run） | 否（新 session） |
| 持久化并可跨重启重投？ | 是 | 是 | 模块 store，不是消息 | checkpoint，不是消息 | 否 |
| 有去重键与 ack/租约？ | 是 | 是 | claim（防重叠，非 ack） | 模块 claim | 否 |
| 唤醒一个已存在的等待者？ | 否（新建执行体） | **是** | 否 | 否 | 否 |

结论落成三档：

| 档位 | 机制 | 典型 |
|---|---|---|
| **持久 inbox** | 有地址、有持久、有 ack/去重、可唤醒 | inbound 队列（半档：地址弱）、CompletionRouter（满档） |
| **session input** | 向一个会话注入一条输入，但不经过 inbox | 父 thread 的 `run_system_turn_on_thread`；triage 的 `triage-<uuid>` session；pinned source 的新 thread |
| **直接 run** | 造执行体，跑完就结束 | cron agent job、flow run、`flows_resume` |

一句话：**触发器多数落在第三档，子 agent 完成落在第一档，pinned source 是两者之间的混血（有 inbox，但收件人是一个专用新 thread，不是已有对话）。**

### 5.1 四个容易判错的边界

- **pinned source**：走的是 inbound 队列（有持久、去重、ack），但收件人不是已有对话，而是每批新建的 `inbound:<source>:<turn_id>` thread。所以它"有 inbox，没有等待者"：算半通信，不能因为它有队列就当成唤醒机制。
- **flow `app_event`**：事实来自 Composio，但 flow 订阅者直接从 `ComposioTriggerReceived` 读取并 fan-out，不经过 inbound 队列。同一条 Gmail 事件可能同时被 triage（入队）和 N 个 flow（直调）消费——两条独立的消费路径，不能假设"事件只被处理一次"。
- **死信重投（`inbound.redrive`）**：是同一个 inbox 内的重投，不是新触发。它的 `external_id` 不变，重投后仍受同一去重键约束。
- **通知自动升级**：webview 通知过 triage，也有 `score ≥ threshold` 与 `route_to_orchestrator` 两个条件，但整条链在 ingest 的同一个进程/任务里完成，没有队列、没有地址。它"像触发器"，但落点是第二档（session input）。

---

## 6. 这个结构的代价

1. **"消息"没有统一语义**。同样是"一件事发生了"，走队列的能重投、有死信；走直调的失败只剩日志。运维要知道自己在看哪一条链路。
2. **触发器无法唤醒已有会话**。除了子 agent 完成，没有机制能对某个 thread 说"有件事你需要处理"。所以"持续跟进"只能靠 cron 新建 session 或用户下次开口（02 §2.4 的结论）。
3. **triage 是单点但只覆盖一半入口**。Composio/webhook/webview 过 triage，pinned/cron/flow 不过。想知道"这条事件被怎么判断的"，要区分入口。
4. **审批恢复与消息投递是两套恢复语义**。前者靠模块 checkpoint，后者靠队列租约；两者都会在重启后继续，但一个恢复"执行到一半的图"，一个恢复"还没送达的结果"。
5. **地址弱导致血缘弱**。`TriggerEvaluated`/`TriggerEscalated` 带 `external_id`，但没有一条从"触发 → 执行体 → 产物 → 记忆"的完整外键链（02 §6.2 已指出）。这也是为什么 03 的完成投递看起来"更像通信"——它是唯一一条地址、去重、投递、落盘都闭合的链。

### 6.1 如果要把触发器接入通信，三个方向

| 方向 | 做法 | 代价 | 值不值 |
|---|---|---|---|
| 统一 inbox | 所有触发先写 inbound 队列（cron/flow/通知都变成 source），由队列投递到目标 | 队列要新增"投递给已有 thread"的地址语义；cron 不需要 triage，得在 pipeline 里再开一条"不分类"的 lane；要改 `tinyeventqueues` 契约 | 低。收益只是"少一套重试"，而 cron/flow 已经有模块级 checkpoint |
| 统一投递 | 把 `CompletionRouter` 泛化成"事实 → thread"的通用通道，触发器也写一条记录 | cron 无父 thread、flow 无收件人，需要先发明地址模型；会把"执行"和"通知"耦在一起 | 低～中。除非产品要做"所有自动化结果都进同一个收件箱" |
| 只统一可观测 | 不动数据流，给每条链路加同一个 `trigger_id` + `run_id` 关联，做血缘 | 要改各入口的日志/事件字段，不改语义 | 中。对排障最划算，也是当前最缺的 |

结论：现状是**执行面统一（最终都进一次 agent turn 或 agent run），投递面不统一**。统一投递面的收益要等"产品需要一个跨来源的收件箱"才成立；在那之前，把地址和血缘补齐比造一套统一协议更实际。

---

## 7. 参考

### 7.1 关键代码位置

| 环节 | 代码 | 关键符号 |
| --- | --- | --- |
| inbound 队列与投递 | [`inbound/README.md`](../../codes/openhuman/crates/openhuman-core/src/inbound/README.md)、[`inbound/deliver.rs`](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs)、[`inbound/host.rs`](../../codes/openhuman/crates/openhuman-core/src/inbound/host.rs) | `Deliver`、`ClassifySalience`、`tinyeventqueues` |
| pinned source 消费 | [`inbound/pinned.rs`](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs)、[`inbound/results.rs`](../../codes/openhuman/crates/openhuman-core/src/inbound/results.rs) | `render_prompt`、`inbound.results` |
| triage | [`triage/evaluator/chain.rs`](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/chain.rs)、[`triage/escalation.rs`](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs) | `run_triage`、`apply_decision` |
| cron 执行 | [`cron/scheduler/agent_run.rs`](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs)、[`cron/scheduler/origin_context.rs`](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/origin_context.rs)、[`cron/scheduler/delivery.rs`](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/delivery.rs) | `run_agent_job_for_run`、`build_run_prompt` |
| flow 触发与恢复 | [`flows/bus/trigger.rs`](../../codes/openhuman/crates/openhuman-core/src/flows/bus/trigger.rs)、[`flows/ops/resume.rs`](../../codes/openhuman/crates/openhuman-core/src/flows/ops/resume.rs) | `FlowTriggerSubscriber`、`flows_resume` |
| 完成队列与投递 | [`background_completions.rs`](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs)、[`background_delivery.rs`](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs) | `CompletionRouter`（vendor）、`run_system_turn_on_thread` |
| 完成通知文本 | [`completion_notice.rs`](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_notice.rs) | `BackgroundCompletionFormatter`、`<background_agent_*>` |
| 宿主 turn | [`web_chat/ops/system_turn.rs`](../../codes/openhuman/crates/openhuman-core/src/web_chat/ops/system_turn.rs) | `run_system_turn_on_thread`、`SYSTEM_CLIENT_ID` |

### 7.2 延伸阅读

- [03｜Agent 间通信](3_agent_communication.md) §4（消息格式）、§5（存储）、§6（生产/消费）、§9（mailbox 矩阵）
- [04｜触发机制](4_trigger_mechanisms.md) §2（触发器清单）、§4（新邮件三条入口）、§5（定时器）、§6（统一协议与成本）
- [02｜主动式 Agent](2_proactive_agent.md) §1（四层机制）、§3（外部事件）、§5（通信原语）
- [01｜架构拆解](1_architecture_overview.md) §6.4/6.5（子 agent 与 triage 在 turn 链路里的位置）
- `crates/openhuman-core/src/inbound/README.md`、`crates/openhuman-core/src/cron/README.md`、`crates/openhuman-core/src/flows/README.md`：三条链路的边界

核对说明：本文的判断基于 host 侧"谁调用谁、谁写哪里"，不依赖 vendor 内部实现。`tinyeventqueues` 的投递是否严格按 `defer_until_ms` 唤醒、`CompletionRouter` 的 lease 续期细节属于引擎行为，标"未验证"，但不影响三档划分。
