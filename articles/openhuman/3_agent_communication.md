# 03｜OpenHuman 的 Agent 间通信：子 Agent、完成投递与唤醒

- 对象：OpenHuman `0.64.18`（源码 `../../codes/openhuman/`，提交 `5be548452f`）
- 范围：一次 agent 之间（或宿主与 agent 之间）的消息**怎么产生、存在哪、谁消费、以什么 role 进模型上下文**。不讨论 triage 的决策质量，也不讨论 cron/flow 的调度细节（见 [04｜触发机制](4_trigger_mechanisms.md)）。
- 读法：先看 1 的结论和 2 的通信图，再看 4 的消息格式与 5 的存储；6～8 是"生产者 / 消费者 / 模型看到什么"三条正交视角；9 回答"是不是都是 mailbox"；10 是失败与恢复。
- 关联：[01｜架构拆解](1_architecture_overview.md) 的 6.4/6.5、[02｜主动式 Agent](2_proactive_agent.md) 的 5.2～5.6；触发器与通信的关系见 [05｜触发器与通信机制的关系](5_trigger_and_communication.md)。
- 前提：`vendor/tiny*` 是未初始化的 submodule。`CompletionRouter`、`RunQueue`、`run_queue` 的 lane 语义、`SubAgentMessageTool`、`wait_subagent` 的引擎实现都不可见；文中只描述 host 侧调用点与仓库文档，并对引擎内部标"未验证"。

---

## 1. 结论

1. **通信只沿父子边，父永远是发起方。** 没有 peer 通道，没有"agent 给 agent 发消息"的工具、RPC 或事件订阅。子 agent 能做的最后一件事是产生一个终态结果；它不能给父发一条"随手的消息"，也不能给兄弟 agent 发任何东西。
2. **"父 → 子"有两条路：一次新 run，或往正在跑的 run 里塞一条 steer。** 前者走 `spawn_subagent`（默认异步、持久、可复用 session），后者走 `steer_subagent` 往子 run 的 `RunQueue` 注入。
3. **"子 → 父"有且只有一条投递路径：完成记录 + 一次 host 发起的 turn。** 子 agent 结束时写一条 `CompletionRecord`（按父 thread 归集），父线程空闲后宿主在父 thread 上跑一轮"系统 turn"，把结果作为**用户消息**（不是 system，也不是 tool result）交给父 agent。
4. **真正的 mailbox 只有两个**：inbound 事件队列（触发器用）和 `CompletionRouter`（子 agent 完成用）。`RunQueue` 是内存车道，`subagent_sessions` 是登记表，thread transcript 是只追加日志，RPC 事件是广播。它们的"投递"语义差别很大，混称 mailbox 会得出错误结论。
5. **投递是至少一次 + 幂等**：完成记录按 task id 去重、投递按 lease 认领、落盘 id 固定为 `agent:<run_id>`；父线程被 Stop/删除后不再投递（tombstone 与 parent_epoch 校验）。但**子 run 本身不是持久的**：进程重启后运行中的子 agent 不会续跑，只有已经写下的完成记录会重投。

---

## 2. 谁和谁通信

```mermaid
flowchart TB
    subgraph U["用户侧"]
        WEB["应用内聊天<br/>channel.web_chat / chat:start"]
        CH["外部渠道<br/>Telegram / Slack / …"]
    end
    subgraph P["父 turn（thread 上）"]
        OR["orchestrator<br/>OpenHumanSessionHost"]
        RQ["RunQueue<br/>steer / followup / collect"]
        TR["thread transcript<br/>SessionRef(thread, agent)"]
    end
    subgraph S["子 agent（独立 session）"]
        C1["worker A<br/>durable subagent_session"]
        C2["worker B"]
    end
    subgraph T["triage 侧"]
        TG["trigger_triage<br/>无工具、一次性 session"]
        RE["trigger_reactor"]
    end
    subgraph D["投递面"]
        CR["CompletionRouter<br/>tasks.completions"]
        BD["background_delivery<br/>3s debounce + idle gate"]
    end
    WEB --> OR
    CH --> OR
    OR -->|"spawn_subagent<br/>tool call"| C1
    OR -->|"spawn_subagent"| C2
    OR -->|"steer_subagent"| RQ
    RQ -->|"下一检查点注入"| C1
    C1 -->|"终态：Completed / Cancelled /<br/>Incomplete / AwaitingUser"| CR
    C2 --> CR
    CR --> BD
    BD -->|"host 发起的 turn<br/>role=user"| TR
    TR --> OR
    TG -->|"react<br/>直接跑一次 turn"| RE
    TG -->|"escalate"| OR
    OR -.->|"没有：peer 互发、子→父主动消息"| C1
```

| 关系 | 是否存在 | 机制 | 谁发起 | 载体 |
|---|---|---|---|---|
| 用户/渠道 → agent | 是 | `start_chat` / 渠道 inbound 调同一 runner | 用户 | `channel.web_chat`、socket `chat:start`、渠道消息 |
| 父 → 子（派活） | 是 | `spawn_subagent` | 仅父 | tool call，返回 `[async_subagent_ref]` |
| 父 → 子（追加要求） | 是 | `steer_subagent`，或同 `task_key` 再 spawn | 仅父 | 子 run 的 `RunQueue`；或一次新 run |
| 父等子 | 是 | `wait_subagent`（durable id 或 task id） | 仅父 | 阻塞在 driver 的 job registry |
| 父关闭子 | 是 | `close_subagent`；用户侧 `subagent.cancel` RPC | 父/用户 | 取消 token + 会话标记 |
| 子 → 父（终态结果） | 是 | `CompletionRouter` → `background_delivery` | 子（写记录） | 父 thread 上一次 host-authored turn |
| 子 → 父（要澄清） | 是 | `AwaitingUser` + checkpoint | 子 | 独立 completion record（`background_agent_needs_input`） |
| triage → reactor/orchestrator | 是 | `dispatch_target_agent` 直接跑一次 turn | triage | 一次性 session `triage-<uuid>` |
| orchestrator → worker | 是 | 同 `spawn_subagent`，只是父本身是 orchestrator | 父 | 同上 |
| 任意 agent ↔ 任意 agent | **否** | 无工具、无 RPC、无总线 | — | — |

### 2.1 为什么可以断定"没有 peer"

三条硬证据，分别来自注册表、工具面和 RPC 面：

- **tier 只允许向下**：`chat` 只能派 `reasoning` / `worker`，`reasoning` 只能派 `worker`，`worker` 不能派。加载期 `validate_tier_hierarchy` 拒绝同 tier 互派；运行期 `MAX_SPAWN_DEPTH = 3` 兜底（见 [agent-harness.md](../../codes/openhuman/docs/gitbooks/en/developing/architecture/agent-harness.md) 的 "Spawn hierarchy and tiers"）。
- **派发工具在子侧被剥掉**：triage 派发时把 `spawn_subagent`、`delegate_*` 加进 `disallowed_tools`（[escalation.rs:270](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs#L271)）。父给子的 `all_tools` 是父的工具注册表按定义过滤后的结果，子不继承父自己的限制，但也不因此拿到"能联系父"的工具。
- **RPC 面只有一个控制方法**：`agent/orchestration/README.md` 写明 `subagent` 命名空间只暴露 cancel。没有 `subagent.send`、`agent.message` 之类的方法。

因此"多个 agent 协作"在这套系统里等于"一棵由父发起的调用树 + 一条向上回流的结果通道"，不是消息网。

---

## 3. 核心模块与代码位置

| 职责 | 模块 | 关键代码 |
|---|---|---|
| 派发入口（tool schema、`[async_subagent_ref]`、accepted 文案） | `agent/orchestration/tools/spawn_subagent_surface.rs` | [schema:229](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L229)、[accepted 文案:379](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L379)、[ref 载荷:393](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L393)、[Background Contract:437](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L437)、[复用 follow-up:560](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L560) |
| 派发主流程（selector、复用、driver 调用、失败回写） | `spawn_subagent_host_impl.rs` | [execute_with_context_inner:4](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_host_impl.rs#L4)、[selector:147](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_host_impl.rs#L147)、[spawn_async:686](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_host_impl.rs#L686) |
| 子 run 终态 → 完成记录 | `spawn_subagent_completion.rs` | [make_completion:90](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_completion.rs#L90) |
| durable 子会话与兼容匹配 | `orchestration/subagent_sessions/` | [selector 字段:38](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/subagent_sessions/types.rs#L38)、[matches_selector:130](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/subagent_sessions/types.rs#L130)、[collection:23](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/subagent_sessions/storage_schema.rs#L23) |
| 完成队列（host 适配层） | `orchestration/background_completions.rs` | [record_outcome:203](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs#L203)、[boot 恢复:492](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs#L492)、[store 适配:243](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions/store_adapter.rs#L243) |
| 完成文案（`<background_agent_*>`） | `orchestration/completion_notice.rs` | [format_batch:77](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_notice.rs#L77)、[render_results:166](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_notice.rs#L166)、[失败投递:222](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_notice.rs#L222) |
| 投递（debounce、idle gate、turn、落盘） | `orchestration/background_delivery.rs` | [DEBOUNCE:61](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L61)、[try_deliver:227](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L227)、[turn:373](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L373)、[boot 恢复:173](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L173) |
| 哪个事件触发哪个 thread 的 drain | `orchestration/delivery_events.rs` | [drain_target:27](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/delivery_events.rs#L27) |
| 父线程忙不忙 | `orchestration/busy_guard.rs` | [is_busy:71](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/busy_guard.rs#L71) |
| 每个 spawn 的投递句柄 | `orchestration/completion_target.rs` | [new:56](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_target.rs#L56)、[pause key:34](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_target.rs#L34) |
| 宿主发起的 turn | `web_chat/ops/system_turn.rs` | [run_system_turn_on_thread:44](../../codes/openhuman/crates/openhuman-core/src/web_chat/ops/system_turn.rs#L44) |
| 父 turn 的上下文拼装 | `agent/session_host/runtime_session/prelude.rs` | [enrich_request:256](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prelude.rs#L256)、[active subagents:297](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prelude.rs#L297) |
| `[active_subagents]` 文案 | `orchestration/running_subagents/roster.rs` | [block:119](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/running_subagents/roster.rs#L119) |
| 双向 steer 的 host seam | `agent/tinyagents/steering_forwarder.rs` | [queue_feed:89](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/steering_forwarder.rs#L89)、[共享 steering 注册:100](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/steering_forwarder.rs#L100) |
| RPC/事件出口 | `openhuman-rpc` + `web_chat/event_bus.rs` | [socket 桥:584](../../codes/openhuman/crates/openhuman-rpc/src/server/socketio.rs#L584)、[SSE:events.rs](../../codes/openhuman/crates/openhuman-rpc/src/server/http/events.rs) |

一条读法：**入口看 `spawn_subagent_surface`，复用看 `subagent_sessions`，回流看 `background_completions → background_delivery`，模型视角看 `prelude` 与 `system_turn`。**

---

## 4. 每条路径的消息格式

### 4.1 `spawn_subagent` 的入参与返回

入参（[schema:256](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L256)）：

| 字段 | 必填 | 含义 |
|---|---|---|
| `agent_id` | 是 | 子 agent 定义 id；session 会把 enum 收窄到父的 `[subagents]` allowlist |
| `prompt` | 是 | 自包含指令；子 agent 默认不能再问用户（Background Contract 明确禁止 `ask_user_clarification`） |
| `context` | 否 | 前置结果，渲染成 `[Context]` 块放在 prompt 前 |
| `model` | 否 | 仅本次 spawn 的模型覆盖；同时是复用 selector 的一部分 |
| `task_title` | 否 | worker 线程标题 |
| `task_key` | 否 | 复用身份键；不给时用 `prompt + [Context]` 派生 |
| `image_paths` | 否 | 图片附件 |
| `fresh` | 否 | 强制新建，不复用 |

返回给模型的是两段：一句人话 + 机器可读引用。

```text
Accepted async sub-agent `researcher`. Its result is delivered automatically. To continue or
answer a clarification, call `spawn_subagent` again with the same task_key.

[async_subagent_ref]
{"task_id":"sub-…","subagent_session_id":"…","task_key":"…","agent_id":"researcher",
 "mode":"async","status":"running","worker_thread_id":"…","reused":true,
 "reuse_decision":"reused_idle","result_delivery":"automatic",
 "instructions":{"answer_or_resume":{"tool":"spawn_subagent", …}},
 "next_actions":["reuse the same task_key to continue or answer a clarification",
                 "continue without waiting; the result is delivered automatically"]}
[/async_subagent_ref]
```

复用时的状态文案不同：仍在跑的 worker 返回 `status: "running"` 并注明"会在下一个步骤取到新指令"（[host_impl:429](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_host_impl.rs#L419)）。子 agent 的 prompt 会被前置一段 `[Background Contract]`（禁止问用户、缺信息就做最安全推进），复用 follow-up 则是 `[Follow-up instruction for reusable sub-agent]` + `[Context]` + `[Task]`。

### 4.2 `steer_subagent` 注入什么

host 侧把引擎的 `SubAgentMessageTool` 包成名为 `steer_subagent` 的工具，参数字段 `task_id` / `subagent_session_id` / `message` / `__request_id`，lane 字段 `mode`（[surface:143](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L143)）：

```json
{"subagent_session_id":"…","message":"[Follow-up instruction for reusable sub-agent]\n…","mode":"steer"}
```

- 语义是"下一个安全点应用"，不是"立即打断"：消息进子 run 的 `RunQueue`（`QueueLane::Steer`），由 forwarder 在迭代边界推给 `SteeringHandle`。
- 传递是可观测的：成功投递发 `RunQueueMessageDelivered`，turn 结束前没用上的残留发 `RunQueueSteerRequeued` 并回到 session 队列（[steering_forwarder:59](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/steering_forwarder.rs#L59)）。
- **未验证**：`InjectMessage` 在引擎里最终以什么 role 进入子 agent 的 messages（工具描述称会在下一检查点注入），host 侧看不到。

同一条队列也接用户消息：`start_chat` 在已有 in-flight turn 时把消息包成 `QueuedTurn` 推进 lane（[start_chat:394](../../codes/openhuman/crates/openhuman-core/src/web_chat/ops/start_chat.rs#L394)）：

| 字段 | 含义 |
|---|---|
| `id` | 队列项 id（`Uuid`），用于 `channel.web_queue_remove` 与事件关联 |
| `text` | 原文 |
| `client_id` / `thread_id` | 路由 |
| `queued_at_ms` | 入队时间 |
| `model_override` / `temperature` / `locale` | 该项自己的覆盖，不继承 turn |

lane 由 `QueueMode` 决定（`steer` / `followup` / `collect`）；`Interrupt` 不进队列，直接取消旧 turn；`Parallel` 另开 fork。队列只在进程内存里，重启即空。

### 4.3 子 agent 的最终文本

三种形态，取决于它怎么结束：

| 终态 | 父看到的载荷 |
|---|---|
| `Completed` | 子 agent 的最终文本（一次 compact 结果）；超限时由 artifact offload 换成 `[artifact] path=…` + abstract |
| `Incomplete` | `[SUBAGENT_INCOMPLETE] the sub-agent … did not finish. Partial progress:\n…` |
| `Failed` | `[SUBAGENT_FAILED] the async sub-agent errored before producing a result: …` |
| `AwaitingUser` | `[SUBAGENT_NEEDS_INPUT]` 包裹的问题 + `task_key`（可据此恢复） |

`Completed` 的文本还有一道兜底：若子 agent 只返回"未执行的工具调用"存根，会被降级成 `Incomplete`（[completion.rs:139](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_completion.rs#L146)）。这条规则防止父把"我要去查一下"当成结果。

### 4.4 `<background_agent_*>` 投递 turn 的正文

一批结果合成一条消息（[completion_notice:81](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_notice.rs#L81)）：

```text
[2 background sub-agents finished while you were busy. Review each result below — including
any that FAILED or NEED INPUT — and present what is relevant to the user (never silently drop
a failure or an awaiting-input pause). Each is tagged with its sub-agent process id.]

<background_agent_result id="sub-…" agent="researcher">
…child final text…
</background_agent_result>

<background_agent_failure id="sub-…" agent="image_agent">
…error…
</background_agent_failure>

<background_agent_needs_input id="sub-…" agent="vision_agent">
…question…
</background_agent_needs_input>
```

两个防伪造处理：子 agent 文本里的 `</background_agent_` / `<background_agent_` 被替换成 `&lt;…`，tag 属性做 HTML 转义（[completion_notice:114](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_notice.rs#L114)）。原因是这段文本可能被原样落进 thread，成为后续每一轮都读到的"事实"。

### 4.5 投递 turn 的回复如何落盘

| 项 | 值 |
|---|---|
| 运行器 | `run_system_turn_on_thread`，走目标 thread 自己的 session（`CheckoutPolicy::AdoptCached`） |
| `client_id` | `"system"`（[system_turn:29](../../codes/openhuman/crates/openhuman-core/src/web_chat/ops/system_turn.rs#L29)） |
| `run_id` | `bgdeliver-<uuid>` |
| 回复消息 id | `run_reply_message_id(run_id)`，即 `agent:<run_id>` |
| `sender` | `"agent"` |
| `extraMetadata` | `{"scope":"background_delivery","success":bool,"requestId":run_id}` |
| 事件 | 先 `persist_delivery_reply`，再 `chat_done`；失败则 `chat_error`（`error_type: agent_error`） |

同一套 `agent:<id>` 前缀也用于普通聊天回复（`deliver_response` 用 `agent:<request_id>`），前端对这类确定性 id 做幂等 append，所以"投递回复 + 前端自己的 chat_done"不会写两行。

### 4.6 RPC / 事件

通信本身不产生 RPC 方法，只产生事件。两层：

| 层 | 事件 | 关键字段 |
|---|---|---|
| `DomainEvent`（进程内） | `SubagentSpawned` / `SubagentCompleted` / `SubagentFailed` / `SubagentAwaitingUser` | `parent_session`、`task_id`、`agent_id`、`output_chars`、`error`、`question` |
| `WebChannelEvent`（socket/SSE） | `subagent_spawned` / `subagent_completed` / `subagent_failed` / `subagent_awaiting_user` | 上述字段 + `parent_call_id`、`output`（capped） |

`parent_call_id` 是发起这次 spawn 的工具调用 id，`spawn_parallel_agents` 的一次调用派出的所有 worker 共享它——前端靠它把 worker 挂回具体那一步。事件不带子 agent 全文，只是通知；全文在 completion record 或工具结果里。

---

## 5. 存储：六个容器，六种语义

| 容器 | 物理位置 | key | 写入者 | 保留 / 清理 |
|---|---|---|---|---|
| thread transcript | `session.transcripts` / `session.transcript_entries`（tinyagents-session） | transcript stem ← `SessionRef(thread_id, agent_id)` | 父 turn、投递 turn（同一 session） | 只追加；compaction 封 generation 不删 |
| 会话消息日志 | `conversations.threads` / `conversations.appends` | 消息 id（`agent:<run_id>` 等） | `threads::store::append_message` | 按 thread 生命周期；thread 删除即清 |
| durable 子会话 | `subagents.sessions` + `subagents.session_epochs`（agent scope） | `subagent_session_id` | `upsert_driver_session` / `mark_finished` | **永不删除**；`Closed` 只是状态；`save` 只替换同 id |
| 完成队列 | `tasks.completions`（tinyagents-tasks，索引 `by_parent`/`by_state`） | `task_id`（父 thread 作 `parent_key`） | `record_outcome` → `CompletionRouter` | 已结算记录保留 7 天（`SETTLED_RETENTION`），compaction 时才丢 |
| 子 run 车道 | 进程内存 `Arc<RunQueue<QueuedTurn>>` | 队列内 `item_id` | `start_chat` / `steer_subagent` | turn 结束即丢；残留 steer 回 session 队列 |
| RPC 事件 | 无（广播） | — | `publish_web_channel_event` | 不落盘；只有通知中心另存 `notifications.core` |

> 代码注释里仍写 `orchestration_completions`（[background_completions.rs:12](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs#L12)），实际 collection 已换成 TinyAgents 的 `tasks.completions`（见 `docs/storage-schema.md`）。旧版文档曾写 `orchestration_completions`；本文与 01/02 现已统一按 `tasks.completions` 表述。

### 5.1 三个幂等 id

1. **`task_id`**（`sub-<uuid>`）：完成记录的去重键。同 task 重复 record 是 no-op；`awaiting_input` 例外，它用独立 key（`\u{1}host-awaiting-input:<hex(task_id)>:<uuid>`），这样一个任务可以多次暂停、最后仍以原 task id 结算（[completion_target:34](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/completion_target.rs#L34)）。
2. **`agent:<run_id>`**：回复行 id。父 thread 的读侧用它去重，前端也用它幂等 append。
3. **`subagent_session_id`**：复用身份。selector 由 `parent_session`、`parent_thread_id`、`agent_id`、`model`、`sandbox_mode`、`action_root`、`task_key` 七项组成，全等且 `reusable` 才复用（[types:130](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/subagent_sessions/types.rs#L130)）。

### 5.2 tombstone 与代际

- 完成记录的 tombstone 由 `CompletionRouter` 持有：被 inline 收取、被 Stop、父 thread 删除，都会留下墓碑，之后同 task 的结果直接丢。父线程重启后 `resume_stopped_thread` 才重新接受投递。
- `parent_epoch` 是父线程的"代际"：spawn 时 `admit_child_generation` 拿一个 epoch，投递时 epoch 不符的记录不投。这样"上一个被 Stop 的 turn 派出的子 agent"不会把结果塞进新对话。
- 进程内还有两层兜底：`stopped_threads` / `deleted_threads` 两个集合在 `record_outcome` 入口拦截（[background_completions:229](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs#L234)），避免 router 的取消标记写失败时漏进来。
- `subagents.sessions` 用 `write_if_newer`（比较写入方自己的 `updated_ms`）防止旧快照覆盖新会话；关闭用 `close` / `close_if_current`，不删除。

---

## 6. 生产：两条完整调用链

### 6.1 spawn：从 tool call 到子 agent 开始跑

```mermaid
sequenceDiagram
    autonumber
    participant P as 父 turn
    participant ST as SpawnSubagentTool
    participant SS as subagent_sessions
    participant CT as CompletionTarget
    participant D as TinyAgents driver
    participant C as 子 run
    participant BUS as BUS / progress

    P->>ST: spawn_subagent{agent_id,prompt,task_key,…}
    ST->>ST: preflight（父上下文、tier、allowlist、深度）
    ST->>SS: 打开 caller 作用域的 session store
    ST->>ST: 算 selector，查可复用会话
    alt 可复用且 Running
        ST->>D: steer（SubAgentMessageTool）
        ST-->>P: [async_subagent_ref] status=running
    else 可复用且空闲/暂停
        ST->>SS: upsert（同一 subagent_session_id，新 task_id）
        ST->>CT: new（admit_child_generation → parent_epoch）
        ST->>D: resume_async_via_driver_tool(initial_history / checkpoint)
    else 新建
        ST->>SS: 建 worker thread + upsert durable session
        ST->>CT: new（parent_epoch）
        ST->>D: spawn_async_via_driver_tool(prompt + Background Contract)
    end
    D->>C: 起子 run（新 session，独立 transcript）
    ST-->>P: accepted + [async_subagent_ref]
    C-->>BUS: SubagentSpawned
```

事务与持久化边界：

- **spawn 返回前**必须完成：durable session upsert（失败即返回 `ToolResult::error`）、`CompletionTarget::new` 的父代际准入（失败直接返回，此时还没有会话可标记）、`completion_owners::note_driver_task` 的 owner 登记（失败会 `mark_failed` 并写一条失败完成记录）。目的是不留"接受了但永远不会回报"的孤儿。
- **spawn 返回后**子 run 完全脱离父 turn；父 turn 结束、socket 断开、甚至进程重启都不影响它已经写下的记录（但运行中的子 run 会随进程消失）。
- 子 run 的终态回调 `emit_lifecycle_effects` 负责：`mark_finished`/`mark_failed` 更新 durable session → `completion_target.completed/failed/awaiting_input` 写记录 → 发 `SubagentCompleted/Failed/AwaitingUser` → 推进度。
- 写记录失败时不放弃：awaiting-input 路径显式重试 3 次；普通终态失败则把 router 换成内存 store 继续投递（`degrade_to_memory`），磁盘上的日志留到下次启动重放。

### 6.2 回流：从终态记录到父 thread 落一条 turn

```mermaid
sequenceDiagram
    autonumber
    participant C as 子 run 终态
    participant CR as CompletionRouter
    participant EV as delivery_events
    participant BD as background_delivery
    participant BG as busy_guard
    participant WC as run_system_turn_on_thread
    participant T as 父 thread

    C->>CR: record(task_id, parent_key=thread_id, status, text)
    CR-->>EV: BUS SubagentCompleted/Failed/AwaitingUser
    EV->>EV: session → thread 映射，按 profile 解析 context
    EV->>BD: schedule(3s debounce)
    BD->>BD: sleep 3s（租约 fence 可中断）
    BD->>BG: is_busy(thread)?
    alt 父线程忙
        BG-->>BD: busy
        BD->>BD: 保留 pending，busy_poll 后再试（最多 max_busy_polls）
    else 空闲
        BD->>CR: deliver_once（认领一批，lease）
        BD->>WC: run_turn(format_batch(records))
        WC->>T: 用户消息 + assistant 回复（id=agent:<run_id>）
        WC-->>BD: 成功
        BD->>CR: mark_delivered（释放 lease）
    end
```

关键点：

- **队列入、turn 出**。`CompletionRouter` 只保证"记录不丢、按 task 去重、投递有次数"；什么时候投、投成什么形状是 host 的策略。
- **批处理**：`batch_size: usize::MAX`，投递那一刻所有 pending 的记录合成一条消息（[background_delivery:258](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_delivery.rs#L258)）。一次 3 秒窗口内的多个完成只花一轮 turn。
- **lease 跨 turn**：记录被认领后保持 leased，直到 `mark_delivered`；投递 turn 失败则释放，下一轮再投。进程在中间死掉，记录仍是 pending，下次启动重投。
- **失败也有出口**：超过尝试上限的记录不再重试，改为由 `build_undelivered_notice` 原样写进 thread（`[BACKGROUND_DELIVERY_FAILED]` + 逐条结果），并明确写"这是投递失败，不是 agent 的总结"。

---

## 7. 消费：谁读、什么游标、什么时候

| 消费者 | 读什么 | 去重/游标 | 时机 |
|---|---|---|---|
| 父 agent（模型） | `<background_agent_*>` 消息 + `[active_subagents]` 名册 | 无游标；名册最多 12 条 durable 会话（`DURABLE_ROSTER_CAP`） | 下一轮 turn 的请求里 |
| `background_delivery` | `tasks.completions` 的 pending 记录 | task id 去重 + lease + `parent_epoch` | 事件触发后 3 秒，且线程空闲 |
| 前端 | socket `subagent_*`、`chat_done` | `parent_call_id`、`request_id`；`agent:` id 幂等 | 实时 |
| `list_subagents` 工具 | durable 会话表 | 按父 session + thread 过滤 | 模型主动调用 |
| 启动恢复 | 按 thread 归集的 pending 完成记录 | 每个 workspace 每进程只扫一次 | 启动后 15 秒（`RECOVERY_DELAY`） |

### 7.1 3 秒 idle debounce 到底在等什么

等两件事：**同一批完成凑齐**，和**父线程空闲**。`drain_target` 只在四类事件上排 drain：`AgentTurnCompleted`、`AgentError`（300ms）、`Subagent*`（3s）。所以：

- 父 turn 刚结束时，300ms 后就会尝试投递——用户看到回复后很快看到"后台结果"。
- 子 agent 在父 turn 已经空闲之后才完成，走 3 秒 debounce，把可能的连击合并。
- 投递过程中如果父线程又忙了，`try_deliver` 返回 `ParentBusy`，记录保持 pending，按 `busy_poll` 再等，超过上限就留给下一次事件或下一次启动。

### 7.2 wake 与不 wake

| 情况 | 结果 |
|---|---|
| `Completed` / `Failed` / `Incomplete` | 写记录 → 触发 drain → 父线程**被唤醒**（一轮 host turn） |
| `AwaitingUser` | 写独立记录 → 同样唤醒；父 agent 看到"需要用户输入"，可以选择转述或再次 spawn 恢复 |
| 父线程被 Stop | 记录被丢弃（tombstone），**不唤醒** |
| 父线程被删除 | 同上，且 `deleted_threads` 永不再开 |
| spawn 时 `parent_thread_id` 为空（headless：cron / flow / triage） | 没有投递目标；headless owner 在返回前自己 `settle` 子结果，拼进最终输出（[runtime_session_turn:208](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_turn.rs#L208)） |
| 子 agent 仍在跑 | 无记录，无唤醒；父只能 `wait_subagent` 或等它结束 |

最后一行是这套设计最容易被误解的地方：**"异步子 agent"不会周期性汇报**。它只在终态说一次话。

---

## 8. 模型上下文里长什么样

### 8.1 role 一览

| 注入物 | 线上 role | 是否写进 transcript | 说明 |
|---|---|---|---|
| 子 agent 的 inline 结果 | `tool` | 是 | 父调 `wait_subagent` 或同步等待时拿到的工具结果，含 `[async_subagent_ref]` 或结果文本 |
| 后台完成通知 | **`user`** | 是（作为该轮 user 消息） | 宿主发起的一轮 turn，正文就是 `<background_agent_*>` 块 |
| 投递 turn 的回复 | `assistant` | 是 | 会话日志里 `sender: "agent"`，id `agent:<run_id>` |
| `[active_subagents]` | `user` | 是 | 拼在本轮 user 消息最前面（`enrich_request` 返回的 enriched message），因此会落进历史 |
| thread goal（无 StateBlock 时） | `user` | 是 | 同上，拼在 user 消息里 |
| StateBlock（goal/todo/notes/facts） | 请求级注入 | **否** | 只有 root orchestrator 安装，见 02 §2.2 |
| MemoryPack | 请求级注入 | 否 | 每轮召回，不落盘 |
| triage 输入 | `system` + `user` | 一次性 session，不落父 thread | system 来自 `trigger_triage/prompt.md`，user 是四行 + payload |
| triage 升级的任务描述 | `user` | 一次性 session `triage-<uuid>` | `decision.prompt` 直接作为目标 agent 的 user message |
| RPC 事件 | 不进模型 | — | 只给 UI |

**"system turn" 指的是作者，不是 role。** 仓库文档把这个投递称为 system turn / system-injected，指它由宿主发起、`client_id = "system"`；但在实际发给模型的请求里它是一条普通 user 消息（`SessionTurnRequest::new(user_message_from_text(...))`）。如果按字面理解成 `role: "system"`，会错判它对前缀缓存和历史的影响。

### 8.2 summary / runtime 这类内部 role

在这套 host 代码里**没有** `summary` 或 `runtime` 的消息 role。transcript 只出现 `system` / `user` / `assistant` / `tool`；工具声明是另一条 `{"kind":"tools"}` 记录，不是消息。运行态（goal、todo、memory、cancellation、budget）走 `OpenHumanRunContext`，是内存对象，不序列化成消息。若引擎内部另有 role，本仓库看不到——**未验证**。

### 8.3 OpenAI 与 Anthropic 的投影差异

role 和正文两边一致，差异只在缓存标记和路由提示（见 [agent-harness.md](../../codes/openhuman/docs/gitbooks/en/developing/architecture/agent-harness.md) 的 "A stable prefix only pays out when the wire says so"）：

| 维度 | OpenAI 兼容 / 托管 | Anthropic 原生 Messages |
|---|---|---|
| role 映射 | 原样 | 原样 |
| 缓存 | 由服务端自动前缀缓存；客户端传 `prompt_cache_key`（按 thread 稳定） | 必须显式 `cache_control`：最后一个 tool、最后一个 system 块、最后一条 message |
| OpenRouter | 走兼容端点，但对 Anthropic/Gemini 会转发标记；OpenHuman 在 `openrouter.ai` 上补最后 system + 最后 user 标记 | 同左（由 OpenRouter 转发） |
| 提示 | 托管后端额外收 `thread_id` 与 `prompt_cache_key` 顶层字段 | 无此概念，适配器丢弃 |

对通信的影响：`<background_agent_*>` 是纯文本，不改变任何一家的 role 或缓存结构；但它作为**一条新的 user 消息**追加在历史尾部，会延长前缀，不会让已有前缀失效。

---

## 9. "都是 mailbox-like 吗"：逐机制矩阵

| 机制 | 持久 | 寻址 | 投递语义 | ack / 租约 | 去重 | 失败处理 | 算 mailbox 吗 |
|---|---|---|---|---|---|---|---|
| inbound 事件队列（`tinyeventqueues`） | 是（storage） | `source:event_id` + per-key 合批 | 至少一次，`Deliver` 回调 | 有：`Accepted`/`Retry`/`Rejected` | `source:event_id` | 退避重试 → 死信 → `inbound.redrive` | **是** |
| `CompletionRouter`（`tasks.completions`） | 是 | `parent_key`（thread）+ `task_id` | 至少一次，父线程空闲时投 | 有：lease + `mark_delivered` + 尝试计数 | `task_id` + tombstone | 次数上限 → 原文写 thread | **是** |
| `RunQueue`（steer/followup/collect） | 否（进程内） | thread + lane | 尽力：下一检查点或下一轮 | 只有事件通知（`Delivered`/`Requeued`），无租约 | `item_id` | 残留 steer 回队列；进程死即丢 | 半 mailbox（队列，不持久） |
| `subagent_sessions` | 是 | `subagent_session_id` | 无投递；是登记表 + 历史快照 | 无 | selector 全等 + `write_if_newer` | 标记 `Failed` / `Closed` | 否 |
| thread transcript | 是 | `SessionRef(thread, agent)` | 只追加；读侧决定看到哪一段 | 无 | 确定性消息 id | compaction / 截断 | 否（日志） |
| 会话消息日志 | 是 | thread + message id | 产品视图，模型不读 | 无 | `agent:<run_id>` 等确定性 id | thread 删除 | 否（投影） |
| WebChannelEvent / socket | 否 | `client_id` + `thread:<id>` 房间 | 广播，无重放 | 无 | 无 | 丢帧（lag 日志） | 否（pub/sub） |
| SSE `/events` | 否 | 同上，按 client 过滤 | 广播 | 无 | 无 | 断线重连丢中间事件 | 否 |

结论：**只有 inbound 队列和完成队列是"投递系统"**。其余要么是日志，要么是内存车道。把它们统称 mailbox 会掩盖两个真正重要的性质：持久 inbox 能跨重启，session input 不能。

---

## 10. 并发、限流、失败分类、重启恢复

### 10.1 并发

| 层 | 规则 |
|---|---|
| 层级/深度 | tier 静态校验 + `MAX_SPAWN_DEPTH = 3`（运行期 task-local 计数） |
| 并发数量 | host 侧没有全局并发上限；一次 `spawn_parallel_agents` 会一次派多个；`SubAgentJobRegistry` 管在飞任务（**引擎侧上限未验证**） |
| 同 thread turn | 默认 `Interrupt`（新消息取消旧 turn）；`Steer`/`Followup`/`Collect` 进 `RunQueue`；`Parallel` fork 独立 agent，不碰缓存（[web_chat/types.rs:17](../../codes/openhuman/crates/openhuman-core/src/web_chat/types.rs#L17)） |
| session 复用 | 同一 thread 的 agent 在 turn 期间从缓存取出，两个 turn 不会驱动同一个 agent |
| 投递 | 每个 thread 同时只有一个 drain（lease + `ThreadDeliveryLeases`）；`ParentBusyGate` 保证不和用户 turn 重叠 |

### 10.2 限流

| 位置 | 限制 |
|---|---|
| 完成投递 | 3 秒 debounce；`busy_poll` 轮询上限；每记录尝试上限（`DEFAULT_MAX_ATTEMPTS`）；批大小不设上限 |
| 投递 turn | 一轮 turn 的超时与普通 turn 相同（web backstop / idle guard） |
| 子 agent | 各自定义的 `max_iterations`、预算 stop hook、共享父的取消 scope |
| 名册 | `DURABLE_ROSTER_CAP = 12`，避免 prompt 无限长 |
| 完成文案 | 子 agent 输出超限走 artifact offload；投递失败的错误文本截 500 字符 |

### 10.3 失败分类

- 子 run 有四个终态：`Completed` / `AwaitingUser` / `Incomplete` / `Cancelled`，映射到 durable 状态 `Idle` / `AwaitingUser` / `Idle` / `Failed`（`Incomplete` 刻意映射成 `Idle`，因为可以被复用/恢复）。
- 父看到的不是异常，是带前缀的文本（`[SUBAGENT_FAILED]` / `[SUBAGENT_INCOMPLETE]` / `[SUBAGENT_NEEDS_INPUT]`）；工具失败另有 `ClassifiedFailure`，随 `AgentProgress` 进入时间线（见 02 §5.6）。
- 投递失败分三类处理：turn 失败 → 释放 lease 重试；次数耗尽 → 原文写 thread；记录写不进 → 降级到内存队列继续投。

### 10.4 重启恢复

| 对象 | 重启后 |
|---|---|
| 运行中的子 run | **不续跑**（进程内任务）。durable session 仍标记 `Running`，spawn 时会复用或判为不可复用 |
| 已写下、未投递的完成记录 | 启动 15 秒后按 thread 重投（每 workspace 一次） |
| 已投递的记录 | `mark_delivered` 过，不再投 |
| 暂停（`AwaitingUser`）的 checkpoint | 可从 `.openhuman/subagent_checkpoints` 恢复；用原 `task_key` / lifecycle key |
| 孤儿子任务账本 | `reconcile_orphaned_tasks_on_boot` 把上一个进程留下的 running 任务结算成孤儿（[bootstrap.rs:157](../../codes/openhuman/crates/openhuman-core/src/core/runtime/bootstrap.rs#L157)） |
| 会话缓存 | 冷启动从 transcript 恢复，投递仍落在同一 session |

---

## 11. 参考

- `crates/openhuman-core/src/agent/orchestration/README.md`：host 适配层职责、RPC（只有 cancel）、持久化边界
- `crates/openhuman-core/src/agent/subagent_host/README.md`：TinyAgents 生命周期与 OpenHuman 策略的分工
- `crates/openhuman-core/src/agent/tinyagents/steering_forwarder.rs`：RunQueue → steering 的 host seam
- `crates/openhuman-core/src/agent/orchestration/subagent_sessions/store_documents.rs`：durable session 的布局与"永不删除"约束
- `docs/gitbooks/en/developing/architecture/agent-harness.md`：子 agent 契约、`CompletionRouter`、`<background_agent_*>`、3 秒 debounce、`agent:<run_id>`
- `docs/storage-schema.md`：`tasks.completions`、`subagents.sessions`、`session.transcripts` 的实际 collection
- [02｜主动式 Agent](2_proactive_agent.md) §5.2～5.6：通信原语表、生命周期时序、失败分类
- [04｜触发机制](4_trigger_mechanisms.md)：inbound 队列与 triage 的完整细节
- [05｜触发器与通信机制的关系](5_trigger_and_communication.md)：为什么只有父子边，以及触发器如何复用/不复用这些通道

核对说明：`CompletionRouter` 的 lease 实现、`RunQueue` 的 lane 调度、`SubAgentMessageTool` 的注入 role 都在 `vendor/tinyagents`，本地不可见；本文只把 host 侧能观察到的契约写成结论，其余标"未验证"。
