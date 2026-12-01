# 04｜OpenHuman 的触发机制：外部事件与定时器

- 对象：OpenHuman `0.64.18`（源码 `../../codes/openhuman/`，提交 `5be548452f`）
- 范围：**什么能让 agent 在没有用户输入时动起来**。覆盖外部事件（Composio/通知/webhook/task source）、inbound 队列、triage，以及定时器（cron、flow schedule、审批恢复）。不讨论子 agent 完成回流（见 [03](3_agent_communication.md)），也不讨论 goal/todo 的对话内连续性（见 [02](2_proactive_agent.md) §2）。
- 读法：1 给结论和触发器清单；2 是统一生命周期图；3 是代码地图；4 用"新邮件"把外部事件链走穿；5 讲定时器；6 回答"有没有统一协议、加一个要改哪里"；7～8 是数据格式与失败恢复。
- 关联：[01｜架构拆解](1_architecture_overview.md) §6.5、[02｜主动式 Agent](2_proactive_agent.md) §3、[03｜Agent 间通信](3_agent_communication.md)、[05｜触发器与通信机制的关系](5_trigger_and_communication.md)。
- 前提：`vendor/tiny*` 未初始化。`tinyeventqueues`、`tinyflows` 的调度/队列内部实现不可见；本文以 host 侧接口、配置、回调与仓库 README 为准，引擎内部标"未验证"。

---

## 1. 结论

1. **触发器不是一类对象，而是四套并行机制**：inbound 事件队列（Composio / webhook）、triage 直调（webview 通知 / 手动 RPC）、cron（shell / agent / flow / system 四类 job）、TinyFlows 的 trigger 节点（schedule / app_event / manual / resume）。它们只共享"把外部事实变成一次 agent turn"这个结果，不共享接口。
2. **外部事件有两条消费路径**：入队（持久、去重、防抖、死信、可重投）和直调（进程内 spawn 一个 task，失败只有日志）。默认入队；模块不可用、事件过大、队列停用时退直调。
3. **triage 是外部事件的唯一分类器，但它不是必经之路**：pinned source 完全跳过 triage；cron 不走 triage；flow 也不走 triage。只有 Composio / webhook / webview 通知这三类"外部 payload"过 triage。
4. **triage 的产物是四个动作 + 一段自包含 prompt**，不是"重要/不重要"两档。`react` 派 `trigger_reactor`（窄工具、1～2 次调用），`escalate` 派 `orchestrator`（完整能力、一次性 session），两者都要过 `triage.react` / `triage.escalate` 审批门。
5. **定时器只有 cron 一个真调度器**，flow 的 schedule 是"cron 里的一种 job"，flow 的 app_event 是"Composio 事件的一个额外订阅者"。**没有 heartbeat 触发器**；`local_ai.usage.heartbeat` 是遗留配置项，源码里没有消费者；审批超时也不是 durable timer，而是 `expires_at` + 读时清扫。
6. **"统一触发器协议"不存在**。有四套扩展点（envelope/runner、inbound source、cron job-kind、flow trigger），加一种新触发器通常要改 3～7 处，成本取决于它落在哪一套。

---

## 2. 全景：触发器清单与统一生命周期

```mermaid
flowchart TB
    subgraph EXT["外部"]
        CO["Composio 触发器<br/>Gmail / Slack / GitHub"]
        WV["内嵌 webview 通知<br/>Gmail / Slack / WhatsApp"]
        WH["webhook tunnel<br/>第三方 POST"]
        TS["task source 轮询<br/>fetch 已 stub"]
    end
    subgraph TIME["时间"]
        CR["cron job<br/>shell / agent / flow / system"]
        FS["flow schedule<br/>JobType::Flow"]
    end
    subgraph RESUME["恢复"]
        FR["flow 审批恢复<br/>flows_resume"]
        AP["工具审批恢复<br/>approval.decide"]
    end
    subgraph ING["接入"]
        IQ["inbound 事件队列<br/>持久/去重/防抖/死信"]
        NI["notification.ingest<br/>去重 60s + 后台 triage"]
        DIR["直调<br/>triage 或 pinned agent"]
    end
    TR["triage<br/>drop / ack / react / escalate"]
    PA["审批门<br/>triage.react / triage.escalate"]
    RE["trigger_reactor"]
    OR["orchestrator"]
    PIN["pinned agent<br/>per-source 固定 agent"]
    CJ["cron agent turn<br/>isolated session"]
    FL["TinyFlows run<br/>graph + checkpoint"]
    CO --> IQ
    WH --> IQ
    WV --> NI
    IQ -->|"Deliver"| TR
    IQ -->|"pinned source"| PIN
    NI --> TR
    TS -.->|"恢复后"| TR
    CO -->|"app_event"| FL
    CR --> CJ
    CR -->|"ScheduleTrigger"| FS
    FS --> FL
    FR --> FL
    AP -.->|"恢复 park 的工具调用"| OR
    TR --> PA
    PA --> RE
    PA --> OR
```

| 触发器 | 产生的事实 | 是否入队 | 分类 | 执行体 | 是否有持久状态 |
|---|---|---|---|---|---|
| Composio 触发器 | `TriggerEnvelope{Composio}` → `InboundEvent` | 默认是（`composio:<toolkit>`） | triage | reactor / orchestrator | 队列 + `inbound.results`（pinned） |
| webview 集成通知 | `notification.ingest` 写一行 + 后台 triage | 否 | triage | reactor / orchestrator（分数与路由条件都满足才执行） | `notifications.*` |
| agent webhook | `TriggerEnvelope{Webhook}` → `InboundEvent` | 默认是（`webhook:<tunnel>`） | triage | reactor / orchestrator | 队列 |
| `[inbound.sources.*]` | `ExternalItem` 批 | 是（`inbound.offer`） | **无** | 配置的 `agent_id` | `inbound.results` |
| task source 轮询 | `TaskSourceTaskIngested` | 否（fetch stub） | triage（设计上） | reactor / orchestrator | `task_sources.*` |
| cron `shell` | 命令退出码 + 输出 | 否 | 无 | TinyBox 执行 | `CronJob` / `CronRun` |
| cron `agent` | 一次 turn 的文本 | 否 | 无 | 新建 headless session | 同上 |
| cron `flow` / `system:<name>` | 一次 flow run 或 handler | 否 | 无 | TinyFlows / 注册的 handler | 同上 |
| flow `schedule` | `FlowRunTrigger::Schedule` | 否（每 flow 一个内存队列） | 无 | TinyFlows run | 模块 checkpoint |
| flow `app_event` | `FlowRunTrigger::AppEvent` | 否 | 无 | TinyFlows run | 同上 |
| flow `manual` | 手动 `flows_run` | 否 | 无 | TinyFlows run | 同上 |
| flow 审批恢复 | 人决定 approvals/rejections | 否 | 无 | 继续同一 run | 同上 |
| 工具审批超时 | `expires_at` 到期 | 否 | 无 | 读时清扫，写 Deny | `approvals.requests` |

统一生命周期可以压成五步，但每一步的实现都不一样：

```text
事实产生 → 持久化/去重 → 分类或直接路由 → 执行（turn / run / command）→ 结果投递
   │             │                    │                    │                │
   │        inbound 队列          triage LLM          agent_chat_for    父 thread / 通知
   │        notifications.dedup   （可跳过）          cron session      / 渠道 / 渠道回复
   │        cron store                               TinyFlows run
```

---

## 3. 核心模块与代码位置

| 职责 | 模块 | 关键代码 |
|---|---|---|
| inbound 配置解析（队列 manifest、pipeline、source policy） | `inbound/settings.rs` | [resolve:80](../../codes/openhuman/crates/openhuman-core/src/inbound/settings.rs#L80)、[with_sources:97](../../codes/openhuman/crates/openhuman-core/src/inbound/settings.rs#L97) |
| `Deliver` / `ClassifySalience` 回调 | `inbound/deliver.rs` | [deliver:453](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L453)、[classify:417](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L417)、[apply 预算:622](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L622) |
| 入队与直调回退 | `inbound/route.rs` | [offer:84](../../codes/openhuman/crates/openhuman-core/src/inbound/route.rs#L84) |
| 事件形态（trigger / external / digest） | `inbound/events.rs` | [composio:140](../../codes/openhuman/crates/openhuman-core/src/inbound/events.rs#L140)、[webhook:167](../../codes/openhuman/crates/openhuman-core/src/inbound/events.rs#L167)、[digest:310](../../codes/openhuman/crates/openhuman-core/src/inbound/events.rs#L310) |
| pinned source 的 turn 与恢复 | `inbound/pinned.rs` | [deliver:258](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs#L258)、[render_prompt:110](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs#L110)、[boot resume:444](../../codes/openhuman/crates/openhuman-core/src/inbound/pinned.rs#L444) |
| pinned 结果存储 | `inbound/results.rs` | [collection:28](../../codes/openhuman/crates/openhuman-core/src/inbound/results.rs#L28)、[list 过滤 acked:298](../../codes/openhuman/crates/openhuman-core/src/inbound/results.rs#L298) |
| triage 分类链 | `triage/evaluator/chain.rs` | [run_triage:70](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/chain.rs#L70) |
| 单臂调用 + 错误分类 | `triage/evaluator/arm.rs` | [try_arm:64](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/arm.rs#L64)、[classify_error:228](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/arm.rs#L228) |
| triage 的 user message 与 payload 截断 | `triage/evaluator/prompt.rs` | [8KB:12](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/prompt.rs#L12)、[render_user_message:59](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/prompt.rs#L59) |
| 动作落地（审批、派发） | `triage/escalation.rs` | [apply_decision:37](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs#L37)、[dispatch:231](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs#L231) |
| 升级用的 root parent | `triage/parent_context.rs` | [build_root_parent:27](../../codes/openhuman/crates/openhuman-core/src/triage/parent_context.rs#L27) |
| runner 抽象 + remote origin | `triage/runner.rs` | [TriageRunner:28](../../codes/openhuman/crates/openhuman-core/src/triage/runner.rs#L28) |
| Composio 订阅者 | `integrations/composio/bus/trigger_subscriber.rs` | [handle](../../codes/openhuman/crates/openhuman-core/src/integrations/composio/bus/trigger_subscriber.rs#L44)、[route_trigger:194](../../codes/openhuman/crates/openhuman-core/src/integrations/composio/bus/trigger_subscriber.rs#L194) |
| webview 通知入口 | `desktop/notifications/rpc.rs` | [handle_ingest:38](../../codes/openhuman/crates/openhuman-core/src/desktop/notifications/rpc.rs#L38) |
| webhook 入口 | `skills/webhooks/bus.rs` | [WebhookRequestSubscriber](../../codes/openhuman/crates/openhuman-core/src/skills/webhooks/bus.rs#L36)（agent tunnel 返回 202 后入队/直调） |
| cron 调度循环与 job 分发 | `cron/scheduler.rs`、`cron/scheduler/dispatcher.rs` | [dispatcher](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/dispatcher.rs) |
| cron agent turn | `cron/scheduler/agent_run.rs` | [run_agent_job_for_run:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17) |
| cron prompt（session target） | `cron/scheduler/origin_context.rs` | [build_run_prompt:126](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/origin_context.rs#L126) |
| cron 投递 | `cron/scheduler/delivery.rs`、`origin_delivery.rs` | [delivery](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/delivery.rs) |
| cron 回调对象 | `cron/bus_host.rs` | [ScheduleHost](../../codes/openhuman/crates/openhuman-core/src/cron/bus_host.rs) |
| flow 触发桥 | `flows/bus/trigger.rs` | [dispatch_schedule_tick:491](../../codes/openhuman/crates/openhuman-core/src/flows/bus/trigger.rs#L491)、[handle_app_event:546](../../codes/openhuman/crates/openhuman-core/src/flows/bus/trigger.rs#L546) |
| flow 审批恢复 | `flows/ops/resume.rs` | [flows_resume:9](../../codes/openhuman/crates/openhuman-core/src/flows/ops/resume.rs#L9) |
| 审批门与超时 | `security/approval/gate.rs`、`store.rs` | [TTL:98](../../codes/openhuman/crates/openhuman-core/src/security/approval/gate.rs#L98)、[expire_stale:68](../../codes/openhuman/crates/openhuman-core/src/security/approval/store.rs#L68) |

---

## 4. 新邮件：三条入口走穿

### 4.1 三条入口与它们的协议/鉴权

| 入口 | 链路 | 鉴权/信任 | 是否入队 |
|---|---|---|---|
| A. Composio 触发器 | Gmail → TinyHumans 后端验签清洗 → Socket.IO `composio:trigger` → core `ComposioTriggerReceived` → `composio::trigger` 订阅者 | 后端负责第三方验签；core 只信任自己的 socket 传输。`config.composio.mode == direct` 时丢弃后端租户事件（防止切换模式后的"幽灵触发"） | 默认入队（`composio:<toolkit>`） |
| B. webview 通知 | 内嵌 webview 捕获 Gmail 页面通知 → RPC `notification.ingest` | 本机 RPC bearer；内容按 provider 设置门控 | 否，直接写库 + 后台 triage |
| C. agent webhook | 第三方 POST 到 tunnel → socket 送回 `WebhookIncomingRequest` → `webhook::request_handler` | tunnel 注册与上游鉴权（**具体验签位置未验证**）；agent tunnel 只回 202 | 默认入队（`webhook:<tunnel>`） |

A 和 C 在入队前还各有一道开关：A 受 `OPENHUMAN_TRIGGER_TRIAGE_DISABLED`、`composio.triage_disabled`、`composio.triage_disabled_toolkits` 控制；C 的 tunnel 若注册为 `skill` 或 `echo`，根本不进 triage（skill 直接回 501，echo 回显）。

### 4.2 入队：格式、去重键、防抖与上限

`InboundEvent` 的字段由 `inbound/events.rs` 决定：

| 字段 | Composio | webhook | 外部 source（`inbound.offer`） |
|---|---|---|---|
| `source` | `composio:<toolkit>` | `webhook:<tunnel>` | 配置名 `<kind>:<name>` |
| `event_id` | `metadata.uuid`（缺则 `metadata.id`，再缺则新 uuid） | 请求 correlation id | 调用方给的 `event_id` |
| `conversation_key` | `source:event_id`（每事件一条，不合并） | 同左 | 调用方的 `key`（**按 key 合批**） |
| `kind` | `Trigger` | `Trigger` | `Trigger` |
| `text` | `display_label` + payload 前 512 字符 | 同左 | 调用方原文 |
| `raw` | 完整 envelope（≤192 KiB） | 同左 | `{kind:"external", text, payload, received_at_ms}` |

去重键是 `source:event_id`（模块侧 `Ingest` 幂等）。注意 webhook 的 `event_id` 是**每次请求**的 correlation id，所以"重发同一封邮件但换了 correlation id"会被当成新事件；这是刻意的，注释写在 `events.rs` 里。

队列侧的保证（配置在 `[inbound]` + 模块的 `pipeline.json`）：

| 项 | 值/来源 |
|---|---|
| 队列后端 | `queue_url` 默认 `storage`（host storage scope）；也可 `amqp(s)://`，带凭据必须 TLS |
| 消息上限 | 模块 256 KiB/条；host 自己先卡 `MAX_RAW_BYTES = 192 KiB`，超了走直调 |
| triage 超时 | `[inbound] triage_timeout_ms`，默认/上限 25 s |
| 单次投递预算 | 28 s（低于模块 30 s 回调上限） |
| 合批 | 外部 source：`debounce_ms` 5 s / `max_wait_ms` 60 s / `max_batch` 25 |
| 重试 | 每 lane 的 `max_attempts`；耗尽进死信，`inbound.dead` 可查、`inbound.redrive` 可重投 |
| 决策缓存 | `ClassifySalience` 的决定保留 10 分钟、最多 256 条；已接受的 turn 记 1024 条，避免重投二次决策 |

### 4.3 消费：`Deliver` 的完整语义

`Deliver` 是模块回调 host 的唯一入口（[deliver.rs:453](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L453)）：

```text
已经 Accepted 过这个 turn？
  └─ 是 → 直接 Accepted（不再 triage，不再执行）

这个 turn 是否全部来自某个 pinned source？
  └─ 是 → 跑 pinned agent，等最多 28s
        ├─ 完成 → Accepted，结果落 inbound.results
        ├─ 预算内失败 → Retry（最后一次则记 failed）
        └─ 预算到仍在跑 → Accepted，run 自己在结束时写结果

混合 turn？
  └─ 先按 (source, conversation_key) 拆成 pinned 分片，每片单独跑；剩下的再 triage
```

非 pinned 的 turn 走 triage：

| triage 结果 | `Deliver` 的答复 |
|---|---|
| 有决策，且在预算内应用完（或仍在应用） | `Accepted` |
| 应用失败（预算内） | `Retry` + 队列退避 |
| `Deferred{defer_until_ms}` | `Retry{after_ms = defer_until_ms - now}`，并发布 `InboundDeferred` |
| `Terminal` | `Rejected`，进死信，发布 `InboundDeadLettered` |
| 报错 / 超时 | `Retry`，退避后重来，次数耗尽进死信 |

一个细节：决策在**独立的 task** 里应用，`Deliver` 只等到预算（[deliver.rs:622](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs#L622)）。因为"长时间 agent run / 等 10 分钟审批"必然超过 30 s 回调上限；继续等会让模块认为投递失败并重投，于是同一事件被决策两次。ack 之后失败只上报，不重试。

### 4.4 triage：模型链、四动作、升级门

**输入**（[prompt.rs:59](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/prompt.rs#L59)）：

```text
SOURCE: composio
DISPLAY_LABEL: composio/gmail/GMAIL_NEW_GMAIL_MESSAGE
EXTERNAL_ID: <uuid>
PAYLOAD:
{...pretty JSON，超过 8 KiB 截断并标 [...truncated N bytes]...}
```

digest turn（队列把溢出折成一批）会变成一个 `external/inbound-digest/<turn_id>` 的 envelope，payload 是 `{kind:"inbound_digest", count, events:[{source,event_id,label,payload}]}`，**一次 triage 处理一批**。

**模型链**（[chain.rs:70](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/chain.rs#L70)）：

```text
解析云端 provider → 云端臂
  ├─ 成功 → 决策
  ├─ Retryable（429/5xx/超时/连接）→ 退避一次（Retry-After ≤30s，否则 500ms）→ 再试
  │    └─ 仍失败 → 本地臂
  ├─ BudgetExhausted / SafetyFlagged → 不重试，直接本地臂
  └─ Fatal（鉴权、缺模型、解析失败且不可重试）→ Err
本地臂（存在时）→ 持有全局 LLM 单并发 permit
  ├─ 成功 → 决策（used_local=true）
  └─ 失败 → Deferred（30s 后重试）
没有本地臂：
  ├─ 云重试耗尽 → 断路器（8 次失败、30s 起、上限 15min）→ Deferred 或 Terminal
  └─ 预算/安全拦截 → Terminal
```

**四个动作的落点**（[escalation.rs:37](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs#L37)）：

| 动作 | 代码实际行为 | 成本 |
|---|---|---|
| `drop` | 只发 `TriggerEvaluated` | 0 |
| `acknowledge` | 只发 `TriggerEvaluated`，**不写 memory**（见 02 §3.6 的文档/代码不一致） | 0 |
| `react` | 先过 `triage.react` 审批门，再 `agent_chat_for(trigger_reactor)` | 1 次模型 + 1～2 次工具 |
| `escalate` | 先过 `triage.escalate` 审批门，再 `agent_chat_for(orchestrator)` | 完整 turn |

审批门在派发前，不在工具循环里：用户可以整体拒绝一次升级。子 agent 内的逐工具审批仍然存在，属于纵深防御。triage 派发时 root parent 的 subagent allowlist 只留 `target_agent`；同步子 run 又把 `spawn_subagent` / `delegate_*` 加进禁用列表，所以被升级的 agent 本身不能再嵌套派发。

webview 通知这条路还有第二道门，因为它不经过队列：`notification.ingest` 把 triage 动作折算成 0～1 的分数（drop 0.1、acknowledge 0.35、react 0.65、escalate 0.9），只有 `score >= settings.importance_threshold` **且** `settings.route_to_orchestrator` 为真才 `apply_decision`。阈值在设置里按 provider 存，写入时 clamp 到 0..1；路由前会重读一次设置，所以中途改开关对在飞的通知也生效。也就是说，同一个 `escalate` 决定，走队列的会执行，走 webview 的可能只停留在"打过分"。

### 4.5 升级时给 orchestrator 什么上下文

`build_root_parent` 用一个 config 构建的 `Agent` 造 root `ParentExecutionContext`（[parent_context.rs:27](../../codes/openhuman/crates/openhuman-core/src/triage/parent_context.rs#L27)）：

```text
agent_definition_id  triage
allowed_subagent_ids {target_agent}
all_tools            完整工具集
turn_model_source    与正常 turn 同源
model_name           解析后的模型
workspace_dir        当前 workspace
session_id           triage-<uuid>（一次性）
channel              triage
run_queue            None
```

所以升级得到的是"完整能力 + 一次性会话"，不是某个 thread 的续集：它读得到 memory、workspace、集成，但读不到父对话的私有历史。这是有意的隔离。

### 4.6 LLM 上下文格式（外部事件）

| 阶段 | system | user | 备注 |
|---|---|---|---|
| triage | `trigger_triage/prompt.md` 全文（无工具、`sandbox_mode=read_only`、`max_iterations=2`） | 四行 + payload（≤8 KiB） | 定义 `omit_identity=true`、`omit_memory_context=false`，所以带用户记忆 |
| reactor | 该定义自己的 prompt | `decision.prompt` | 工具只有 `memory`、`read_workspace_state` |
| orchestrator | 完整动态 prompt | `decision.prompt` | 要求 prompt 自包含（可直接执行，不必回读 payload） |
| pinned agent | 该 agent 定义 | `render_prompt`：源 prompt（`{{events}}` 替换成 JSON 数组）或默认指令 + JSON | 每事件文本先过 prompt-injection guard，被拦的只记 `blocked:[{event_id,reason}]` |
| digest | 同 triage | 一个 envelope 里列出 N 条事件 | 一次模型调用处理一批 |

`TriggerEnvelope` 的 payload 一律按不可信处理：triage 截 8 KiB，pinned 逐事件过 guard，Composio 的原始事件先落 trigger-history JSONL 再进 triage。

### 4.7 限流与失败（外部事件）

| 位置 | 机制 |
|---|---|
| 队列入口 | 256 KiB/条、`max_batch`、debounce/max_wait |
| triage 并发 | 本地臂拿全局单 permit（`platform::llm_gate`），避免笔记本上并发跑本地模型 |
| triage 时长 | ≤25 s；`Deliver` 总预算 28 s |
| 断路器 | 云端不可用时按 30 s 起指数退避，8 次失败后进入长退避（上限 15 min） |
| 退避重投 | `Retry{after_ms}`；Deferred 精确到 `defer_until_ms` |
| 死信 | 次数耗尽 `Rejected`；`inbound.dead`（最多 500 条）/`inbound.redrive` |
| 生命周期事件 | `InboundEventDropped`、`InboundDeferred`、`InboundDeadLettered`、`InboundTurnCompleted/Failed` |

---

### 4.8 邮件的 thread、频繁回复与批量消费

- **没有 thread 级组织**：Composio Gmail 每个事件是 `source:event_id`，`conversation_key` 也是每事件一条；host 不保存 thread 状态，也不按 thread 去重。payload 里可能有 thread 信息，但只作为 triage 输入。
- **频繁回复**：每个新 message 都是新 event，都会单独 triage；只有同一个 `event_id` 的重投会被队列拒绝。webview 通知另有 `provider + account + title + body` 的 60 秒去重；Composio 没有 thread 级抑制，也没有按 thread 的通知预算。
- **是否通知**：不是每个事件都会通知；triage 可以 `drop` / `ack`，只有 `react` / `escalate` 才执行动作，且两者还要过 `triage.react` / `triage.escalate` 审批门。
- **批量消费**：普通邮件不批。只有两类会批：队列溢出折成 `inbound_digest`，一次 triage 看一批；pinned source 按 key 合批，`max_batch` 默认 25，一次 turn 看一批。普通 Composio trigger 的 `conversation_key` 唯一，不合并。
- **去重键**：`source:event_id`；通知 `provider + account + title + body` + 60 秒；已完成的 turn 不重跑。

---

## 5. 定时器

### 5.1 cron：job / run / origin / session target

cron 的调度器不在 core，在 `tinyflows` 模块；core 只驱动 tick 并实现回调（[cron/README.md](../../codes/openhuman/crates/openhuman-core/src/cron/README.md)）：

```text
每 reliability.scheduler_poll_secs（≥5s）
  tick_once → JobDispatcher.tick（每个 scope 一个：operator + 每个 live agent）
      → 模块 claim 到期 job（进程内 occurrence claim，按 scope+job）
      → 回调 ScheduleHost.Execute / Failed / Deliver / ScheduleTrigger
```

| 对象 | 字段/行为 |
|---|---|
| `CronJob` | `id`、`name`、`schedule`（`Cron`/`At`/`Every` + active hours）、`job_type`（`shell`/`agent`/`flow`）、`prompt`、`agent_id`、`model`、`session_target`（`isolated`/`current`/`main`）、`delivery`、`policy{retries,single_flight}`、`origin`、`enabled` |
| `CronRun` | 每次执行新 `run_id`（UUID）；同一 id 同时是 run 记录键、origin 投递键 `cron:<job>:<run>`、渠道消息 id |
| 执行 | 模块的重试循环包住三类 job；`shell`/`agent` 走 `Execute`，`flow` 走 `ScheduleTrigger` |
| 认领 | 进程内 per-scope+job 的 occurrence claim；`single_flight` 时重叠的槽记 `skipped` |
| 最小间隔 | agent job 不得密于 5 分钟（`MIN_AGENT_JOB_INTERVAL`）；存量高频任务只告警 |
| 回调期限 | 模块给 `Execute`/`Deliver`/`ScheduleTrigger` 2 小时（bus 默认 30 s 会切断 agent turn） |

**agent job 的 turn**（[agent_run.rs:17](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/agent_run.rs#L17)）有几个不显然的点：

- **新建 session，不复用 thread**。`start_cron_turn_clean` 设 `suppress_transcript_autoload`，否则无 thread 的 turn 会 resume 该 agent 名下最新的无 thread transcript（一段无关对话）。
- **`session_target` 只影响 prompt**：`isolated` → `[cron:<id> <name>] <prompt>`；`current`/`main` → 无人值守前言 + 来源对话最后 10 条/≤1400 字符 + `Scheduled task:`。`main` 目前等同 `current`。
- **`NO_REPLY` 有纠错轮**：job 的 prompt 没提 `NO_REPLY` 时，模型回空或 `NO_REPLY` 会触发一次禁用工具的重写轮；仍失败则投递 `Reminder: <job name>`。
- **trust 跟 origin**：来自渠道的 job 以 `ExternalChannel` 运行（外部副作用仍受门控）；Web/无 origin 的 job 以 `TrustedAutomation{Cron}` 运行，只拿到"读 + 投递到配置目标"的授权，shell/网络/写/cron 变更永远拒绝。

**投递**（[delivery.rs](../../codes/openhuman/crates/openhuman-core/src/cron/scheduler/delivery.rs)）：

| mode | 行为 |
|---|---|
| `none` | 静默，只写 `last_output` |
| `proactive` | 发 `ProactiveMessageRequested`；web 必达，另按 `channels_config.active_channel` 镜像到外部渠道 |
| `announce` | 同步发到指定 `channel`+`to`，渠道接受才算 `Delivered` |
| `origin` | 回到创建 job 的对话；web 线程写 `run_reply_message_id("cron:<job>:<run>")` 并追加到该 thread 的 transcript |

空输出、`NO_REPLY`、被抑制的 run 记 `Suppressed`，不投递也不告警。失败 run 无论 mode 都写通知中心。

### 5.2 TinyFlows schedule / app_event / 手动 / 审批恢复

| 触发 | 绑定方式 | 消费 |
|---|---|---|
| `schedule` | `flows_set_enabled` 用 `cron::add_flow_schedule_job` 挂一条 `JobType::Flow` 行；启动时 `reconcile_schedule_triggers_on_boot` 重建 | tick → `ScheduleTrigger` → `FlowTriggerSubscriber::dispatch_schedule_tick` → 校验 enabled/trigger kind/pinned inputs → 入队 |
| `app_event` | 不绑定；订阅者每次在 `ComposioTriggerReceived` 上扫描所有 enabled flow | 用模块的 `AppEventBinding` 匹配 toolkit/slug，命中的每个 flow 各起一次 run |
| `manual` | `flows_run` RPC / UI Run 按钮 | 直接 `ops::flows_run` |
| 审批恢复 | 人在 Flow Approval 卡上批准 | `flows_resume{flow_id, thread_id, approvals, rejections}` |

并发与去重：

- 每个 `(tenant, flow_id)` 一个内存队列（容量 32）。`schedule` tick 在已有 outstanding 时**合并丢弃**，而不是排队；`app_event` 则入队，由 worker 串行跑。
- `flows_create` 对 `schedule`/`app_event`/`webhook` 触发的图强制 born-disabled；对带 `tool_call`/`http_request`/`code` 节点的图强制 `require_approval=true`。所以"新 workflow 自己跑起来"不会发生。
- 每次 run 在审批点 park，模块保留 durable snapshot；`flows_resume` 重新绑一个同地址的 CapsHost 继续，`flows_resume` 自己还要检查 pending 节点（引擎不校验 `approvals` 参数）。

**flow run 的模型上下文**：图里的 `agent` 节点拿到的是节点配置的 prompt（可以引用 `=run.trigger.…` / `=inputs.…`），不是某条聊天消息；run 结束后 `FlowRunDigestSubscriber` 把一段摘要写进 memory，标签 `flow:<id>`。所以 flow 的"LLM 格式"由图的节点决定，host 只提供 CapsHost 回调（工具、memory、HTTP、审批）与 trust origin。去重靠模块的 run 生命周期与 `dedup` 节点，不靠消息 id。

**webhook 触发 flow 未实现**：`flows_set_enabled` 只记一条警告，收到的 webhook 请求会被观察但不会启动 run。

### 5.3 有没有 heartbeat

**没有 heartbeat 触发器。** 证据：

- 唯一的 `heartbeat` 配置是 `local_ai.usage.heartbeat`（[local_ai.rs:21](../../codes/openhuman/crates/openhuman-core/src/config/schema/local_ai.rs#L21)），只出现在遗留配置迁移的注释里，没有任何消费者。
- 其他同名物都不是触发器：`inference_heartbeat` 是 UI 的 20 秒存活事件；SaaS 的 lease heartbeat 是租约续期。
- "后台主动工作"只有两条：cron（含 memory 的两个 system job）和 workflow。没有"每 N 分钟扫一遍所有 thread"的 supervisor——这点 02 §1 已经指出。

### 5.4 审批超时：不是 durable timer

- 工具审批默认 park 10 分钟（`DEFAULT_APPROVAL_TTL`），copilot 与子 agent 缩到 180 秒；`expires_at` 写进持久化的 pending 行。
- 到期不是由定时器触发，而是**读时清扫**：`list_pending` / `list_pending_for_agent` 调 `expire_stale(now)`，把过期行写成 `Deny` 并发布 `ApprovalDecided{resolution:"expired"}`（[store.rs:68](../../codes/openhuman/crates/openhuman-core/src/security/approval/store.rs#L68)）。
- park 的那一侧另有 `tokio::time::timeout` 等待 oneshot；超时一律 fail closed（Deny）。
- 后果：进程不在时"到期"不会立刻发生；下次有人读 pending 才结算。对审计行没有影响（行还在），对"及时性"有影响。

---

## 6. 有没有统一的"触发器协议"

### 6.1 四套扩展点，四个注册表

| 抽象 | 类型/函数 | 注册位置 | 谁在用 |
|---|---|---|---|
| 事件 envelope + 分类 | `TriggerEnvelope` + `TriageRunner` | `triage::runner`（编译期一个实现 `RemoteTriage`） | Composio、webhook、webview、手动 RPC、cron `from_cron`（仅手动构造） |
| inbound source | `[inbound.sources.<name>]` + `inbound.offer` | `InboundConfig.sources`（配置即注册） | 外部推送方（X bot 之类） |
| cron job kind | `JobType` → `JobKindHandler` | `cron::handlers::register_kind` / `system_job_handlers::register` | shell / agent / flow / `system:<name>` |
| flow trigger | graph 的 `trigger` 节点 + `FlowRunTrigger` | TinyFlows `Authoring`/`Portability` + `FlowTriggerSubscriber` | schedule / app_event / manual / resume |

它们的共同点只有四个：都有一个"来源标识"、都要在某个 origin 下执行、都有去重键、都要过审批/安全策略。**没有共同的 trait、没有统一的 registry、没有统一的 envelope**：`TriggerEnvelope` 与 `InboundEvent` 是两种结构，cron job 与 flow trigger 完全在另一套模型里。

### 6.2 新增一种触发器要改哪里

| 场景 | 必改 | 可能要改 | 成本 |
|---|---|---|---|
| 新的 Composio 类外部事件（已有 inbound 队列） | 订阅者把后端事件转成 `TriggerEnvelope`；`inbound/events.rs` 加映射（或复用 `composio`）；`pipeline.json` 的 source policy | triage prompt（若 payload 形状特殊）、UI 展示 | **小**：1～2 个文件 + 一条 source policy |
| 新的 webhook 型入口 | 在 socket/HTTP 层发布一个 `WebhookIncomingRequest` 式事件；复用 `webhook:<tunnel>` | tunnel 注册、202 语义、鉴权 | **小～中** |
| 新的外部推送源（自带 agent） | `[inbound.sources.<name>]` 配置；推送方调 `inbound.offer`；消费方读 `inbound.results` | 若要 triage 则不要 pinned，改走 `TriggerEnvelope` | **小**（配置为主） |
| 新的定时执行体 | 新的 `JobType`/handler：`cron::handlers::register_kind` + `ScheduleHost` 回调 | 若需要新调度语义（如 interval/active hours 之外），要改 tinyflows 契约 | **中～大**：跨 core/module |
| 新的 flow 触发类型 | TinyFlows 的 trigger 节点与 `DescribeTrigger`/`AppEventBinding`/`PinnedInputs`；host 侧 `flows_set_enabled` 绑定与 `FlowTriggerSubscriber` 分发 | 若需要新 cron 行类型，回到上一行 | **大**：跨仓库 |
| 新的通知来源（webview） | provider 配置 + `notification.ingest` 调用方；`importance_threshold` / `route_to_orchestrator` | 去重键（provider+account+title+body） | **小** |

一个经验判断：**如果新触发器能表达成"一个 envelope + 一次 triage"，成本很低；一旦需要自己的持久状态、重试语义或调度语义，就会变成跨 crate / 跨仓库改动**。这也是 cron 和 flow 各自长成一套的原因。

---

## 7. 数据格式速查

**`TriggerEnvelope`**（[envelope.rs:63](../../codes/openhuman/crates/openhuman-core/src/triage/envelope.rs#L63)）

| 字段 | 说明 |
|---|---|
| `source` | `Composio{toolkit,trigger}` / `WebviewIntegration{provider,account_id}` / `Webhook{tunnel_id,method,path}` / `Cron{job_id,job_name}` / `External{caller_id,reason}` |
| `external_id` | 每次出现的稳定 id；事件血缘就靠它 |
| `display_label` | 日志与 UI 用的一行标签 |
| `payload` | 原始 JSON，triage 前截 8 KiB |
| `received_at` | 收件时间，用于 `latency_ms` |

**`TriageDecision`**（[decision.rs:72](../../codes/openhuman/crates/openhuman-core/src/triage/decision.rs#L72)）

```json
{"action":"drop|acknowledge|react|escalate",
 "target_agent":"trigger_reactor|orchestrator|null",
 "prompt":"给目标 agent 的自包含任务|null",
 "reason":"一句话理由"}
```

解析是宽松的：取最后一个完整 JSON 对象、`action` 大小写归一、`react`/`escalate` 缺 target 或 prompt 视为解析失败（触发重试）。

**`InboundEvent`**：见 4.2 的表。**`InboundResult`**：`turn_id`、`source`、`key`、`agent_id`、`status(running|completed|failed)`、`text`/`error`、`event_ids`、`blocked[]`、`created_ms`/`completed_ms`，外加存储侧的 `message`（重跑用）与 `acked`。

**`CronJob`**：见 5.1 的表；`Schedule` 支持 cron 表达式、单次时刻、固定间隔与 active hours。

---

## 8. 失败、限流、恢复

| 场景 | 行为 |
|---|---|
| inbound 模块不可用 | `offer` 退直调，triage 在进程内跑；日志标"queues unavailable" |
| ingest 答复丢失（超时/传输错） | 重发（幂等），最多 3 次尝试（单次等待上限 60s/10s/10s）；仍无答复才退直调，并记录"可能重复 triage" |
| triage 失败/超时 | `Retry`，退避；耗尽进死信 |
| triage 两臂都不可用 | `Deferred(+30s)`；队列按 `defer_until_ms` 重投；直调路径只记日志（没有 scheduler） |
| agent 派发失败 | `Retry`（预算内）；预算外只上报 |
| pinned agent 失败 | 预算内 `Retry`；最后一次写 `failed` + `InboundTurnFailed` |
| pinned turn 进程中断 | 结果行仍是 `running`；下次启动 `resume_at_boot` 用存下的 message 重跑；同 turn 进程内只跑一次（in-flight claim） |
| cron 失败 | 模块重试 + 退避；永久失败（session 过期、余额不足、key 未设、本地模型不可用）首轮即停；用户可见文案是固定串 |
| cron 重叠 | `single_flight` → 重叠槽记 `skipped`；否则 claim 保证同一 scope+job 不并发 |
| flow 失败 | 模块负责 run 行与 checkpoint；host 只投影事件 |
| 审批超时 | 读时清扫写 Deny，`resolution:"expired"`；park 侧 timeout 也 Deny |
| 重启 | 队列（持久）与 cron/flow（模块 store）恢复；进程内 task、内存队列、park 中的 oneshot 都丢失 |

---

## 9. 参考

- `crates/openhuman-core/src/inbound/README.md`：队列、pinned source、结果与恢复
- `crates/openhuman-core/src/triage/README.md`：四动作、模型链、审批、origin
- `crates/openhuman-core/src/cron/README.md`：调度循环、job 类型、agent turn、投递、限制
- `crates/openhuman-core/src/flows/README.md`：trigger 绑定、run、审批 park、resume
- `crates/openhuman-core/src/desktop/notifications/README.md`：ingest、去重、评分与路由条件
- `crates/openhuman-core/src/config/schema/inbound.rs` 与 `inbound_sources.rs`：全部默认值与上限
- `docs/gitbooks/en/features/workflows.md`：四种 live trigger 的用户视角
- `docs/gitbooks/en/developing/architecture/agent-harness.md`：triage 与 turn 的关系
- [02｜主动式 Agent](2_proactive_agent.md) §3：新邮件的三条入口与时序（本文补足了格式、上限、恢复）
- [05｜触发器与通信机制的关系](5_trigger_and_communication.md)：这些触发器哪些复用了通信通道

核对说明：`tinyeventqueues` 的 `pipeline.json` 默认 lane/cadence/retry 数值、`tinyflows` 的 claim 与 store 实现都在 vendor 模块内，本地不可见；文中涉及这些内部数值时只写 host 配置能确定的部分，其余标"未验证"。
