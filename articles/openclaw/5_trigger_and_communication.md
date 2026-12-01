# 05｜OpenClaw 的触发器与通信机制的关系

- 对象：OpenClaw `2026.10.7`（源码 `../../codes/openclaw/`，提交 `5bc90d07`）。
- 范围：回答一个具体问题——**触发器触发之后，产生的"东西"走不走通信机制？** 按 `sessionTarget` 和 `payload` 分路径给结论，并解释为什么有的路径刻意不进通信。
- 读法：§1 结论 → §2 全景 → §3 映射表 → §4 五条端到端时序 → §5 "发给指定 agent"到底指什么 → §6 设计判断。细节不在这里重复，链到 03/04。
- 关联：[03｜通信](3_agent_communication.md)（session、mailbox、announce 的机制）、[04｜触发机制](4_trigger_mechanisms.md)（cron/IMAP/webhook/MCP 的入口与持久化）、[02 §2](2_proactive_agent.md#2-一次-automation-run-的完整生命周期)（run 生命周期）。
- 前提：本文把"通信"定义为"进入某个 session 的上下文，并可能叫醒它"。只落库、只写日志、只改状态不算。

---

## 1. 结论

先给一张总表，后面逐条展开。

| 触发后的执行形态 | 是否进入通信 | 进入哪 | 唤醒方式 |
| --- | --- | --- | --- |
| cron `sessionTarget=main`（`systemEvent` / `agentTurn`） | 是 | 主 session 的 system event 队列 → mailbox | 新起一轮（`followup`） |
| cron `sessionTarget=session:<key>`（`systemEvent` / `agentTurn`） | 是 | 指定 session 的 system event 队列 → mailbox | 新起一轮（`followup`） |
| cron `sessionTarget=isolated` / `current` | **否** | 新建的 detached session | 直接 run，不经过已有 session |
| cron `payload=command` | 否 | 无 session | 直接执行进程 |
| cron `payload=script` | 否（工具驱动） | 无对话 session | 直接执行脚本 |
| IMAP 新邮件 | **否** | 逻辑键 `hook:imap:...`；实际 run session 由 cron 生成 | 直接 run |
| HTTP webhook / plugin hook | **否** | 一次性 isolated（或 `session:` persistent） | 直接 run |
| MCP event | 视 job 的 `sessionTarget` | 通常是 isolated；也可 main/session | 直接 run / 排队 |
| standing intent | 不是"触发 run" | 当前轮 prompt 的 `prependContext` | 不唤醒，轮内注入 |
| announce（子→父） | 是 | 父 session | steer 或新起一轮 |
| `sessions_send` | 是 | 目标 session | 按 mode 决定 |

一句话概括：**触发器和通信是两个正交的维度。** 触发器决定"什么时候产生一个 run"，通信决定"这个 run 的输入输出落在哪个 session"。`sessionTarget` 是二者的交点：它同时决定"跑在哪"和"结果回到哪"。

---

## 2. 全景：触发 → 事实 → 投递

```mermaid
flowchart TD
    subgraph Trigger["触发"]
        CR["cron at/every/cron"]
        EV["event: MCP"]
        IM["IMAP"]
        WH["webhook / plugin hook"]
        SI["standing intent"]
    end

    subgraph Fact["产生的事实"]
        RC["receipt + 队列项"]
        IG["ingress 行 + claim"]
        CL["插件 claim"]
        EVT["内存 CronJob"]
        CTX["一段上下文"]
    end

    subgraph Route["路由"]
        MAIN["主/命名 session<br/>system event 队列"]
        ISO["新建 isolated session"]
        PROMPT["当前 turn 的 prompt"]
    end

    subgraph Comm["通信"]
        MB["session mailbox"]
        RUN["直接 run"]
        INJ["prependContext"]
    end

    CR --> RC
    EV --> IG --> RC
    IM --> CL --> EVT
    WH --> EVT
    EVT --> ISO
    SI --> CTX --> PROMPT --> INJ
    RC -->|"target=main/session"| MAIN --> MB
    RC -->|"target=isolated/current"| ISO --> RUN
    EVT -->|"sessionMode=persistent"| MAIN
```

注意两条没有画出来的边：

- `announce` 不在触发侧。它是 run 结束后的**结果投递**，走的是 03 的通信路径。
- `sessions_send` 不在触发侧。它是 agent 主动发起的通信，不是外部触发。

### 2.1 交界处的核心模块

| 职责 | 代码 | 关键符号 |
| --- | --- | --- |
| 决定触发后跑在哪个 session | [`src/cron/session-target.ts`](../../codes/openclaw/src/cron/session-target.ts)、[`src/cron/isolated-agent/run-prepare.ts`](../../codes/openclaw/src/cron/isolated-agent/run-prepare.ts) | `resolveCronSessionTargetSessionKey`、`forceNew` |
| 把 cron 结果放进已有 session | [`src/cron/session-run.ts`](../../codes/openclaw/src/cron/session-run.ts)、[`src/auto-reply/reply/session-event-handoff.ts`](../../codes/openclaw/src/auto-reply/reply/session-event-handoff.ts) | `runCronSessionTurn`、`enqueueSessionEventForHost` |
| 一次性 job 的构造与执行 | [`src/gateway/server/hooks.ts`](../../codes/openclaw/src/gateway/server/hooks.ts)、[`src/cron/isolated-agent/run.ts`](../../codes/openclaw/src/cron/isolated-agent/run.ts) | `dispatchAgentHook`、`runCronIsolatedAgentTurn` |
| 事件转 run | [`src/cron/service/ops-event.ts`](../../codes/openclaw/src/cron/service/ops-event.ts)、[`src/cron/store/event-ingress.ts`](../../codes/openclaw/src/cron/store/event-ingress.ts) | `runEvent`、`transferCronEventInDatabase` |
| 结果回传 | [`src/agents/subagents/announce/subagent-announce.ts`](../../codes/openclaw/src/agents/subagents/announce/subagent-announce.ts) | `runSubagentAnnounceFlow` |
| 轮内注入 | [`extensions/memory-core/src/standing-intents.ts`](../../codes/openclaw/extensions/memory-core/src/standing-intents.ts) | `before_prompt_build` → `prependContext` |

### 2.2 三类事实的字段

| 事实 | 关键字段 | 用途 |
| --- | --- | --- |
| cron receipt | `receipt_id`、`status`、`config_revision`、`delivery_attempt_state` | 互斥、恢复、投递去重 |
| event ingress | `queue_name`、`event_id`、`claim_token`、`sourceIdentity` | 去重、事务转移 |
| 一次性 job | `sessionKey`、`idempotencyKey`、`externalContentSource`、`deliver` | 串行、封套、投递 |
| mailbox 项 | `sequence`、`policy.mode`、`phase`、`claim` | 排序、合并、串行 |
| `task_completion` | `source`、`status`、`result`、`statsLine` | 父 agent 的输入 |

---

## 3. 逐触发器映射表

| 触发源 | 产生的事实 | 进 mailbox / 消息？ | 目标 session | 消费者 | 唤醒时机 | LLM 看到的 role |
| --- | --- | --- | --- | --- | --- | --- |
| `at`/`every`/`cron`，target=main | receipt + queued run | 是（system event → mailbox，`followup`） | `agent:<id>:main` | session controller | 当前 turn 结束后 | user（带 `[cron:job]` 前缀） |
| 同上，target=`session:k` | 同上 | 是 | `k` | session controller | 同上 | user |
| 同上，target=isolated | receipt + queued run | 否 | `agent:<id>:cron:<job>:run:<sid>` | 直接 `runCronIsolatedAgentTurn` | 立即（受 lane/并发） | user（由 isolated run 构造） |
| 同上，payload=command | receipt | 否 | 无 | command runner | 立即 | 无模型 |
| 同上，payload=script | receipt | 否 | 无对话 session | script runner | 立即 | 无（工具驱动） |
| `on-exit` | 退出事实 + receipt | 同时间型（按 target） | 同上 | 同上 | 进程退出且上一次结算后 | 同上 |
| `stream` | 每个 batch 一个 run | 同时间型（按 target） | 同上 | 同上 | stdout 行/匹配 + 静默窗口 | 同上 |
| `event`（MCP） | ingress claim + receipt（同事务） | 按 job 的 target | 由 job 决定 | cron run queue | 事件被接受后 | job 的 payload 文本 + 封套 JSON |
| IMAP | UID claim + 内存 job | 否 | `hook:imap:<acct>:<uidv>:<uid>` → isolated | `runCronIsolatedAgentTurn` | sweep 发现即可 | user（邮件摘要 + 不可信封套） |
| HTTP webhook | 内存 job + 5 分钟 replay | 否（默认） | isolated；`sessionMode=persistent` 时 `session:<key>` | 同上 | 请求被接受后 | user（映射后的消息） |
| plugin hook | 同上 | 否（默认） | 同上 | 同上 | 插件调用后 | user |
| standing intent | `fire_count` 增量 | **不是消息** | 当前 turn 所在 session | prompt hook | 当前轮构建 prompt 时 | 上下文片段（`prependContext`） |
| `next_check` | 改 `nextRunAtMs` | 否 | 原 job | scheduler | 新时间点 | 下一轮 normal prompt |
| `announce`（非触发） | `task_completion` 事件 | 是 | requester session | session controller / 新 turn | 子 run 终态 | user（运行时事件） |
| `sessions_send notify` | system event | 是（只入队） | 目标 session | 目标下一轮 | 目标下一次起 turn | user（inter-session 前缀） |

这张表里有两个容易被误读的格子：

- **"进 mailbox"不等于"被模型看到"。** 状态通知和 `notify` 都进队列，但只有目标下一次起 turn 时才会被 drain。它们不主动叫醒。
- **standing intent 的"消费者"是 prompt hook，不是 session controller。** 它没有 run、没有 receipt、没有投递。把它算成触发器只是为了对齐语义："未来某条消息满足条件时做一件事"。

---

## 4. 端到端时序

### 4.1 cron target=main：与用户消息共用队列

```mermaid
sequenceDiagram
    participant W as scheduler worker
    participant H as CronService (host)
    participant SE as system event 队列
    participant AR as auto-reply
    participant MB as session mailbox
    participant AG as agent runtime

    W->>H: cron.schedulerWake
    H->>W: tick，算 due，写 receipt
    H->>H: drain，启动 run
    H->>SE: enqueueSessionEvent(text, followup)
    SE->>AR: dispatchInboundMessage
    AR->>MB: withSessionTurn(sessionKey=main)
    Note over MB: 若用户 turn 正在跑，<br/>本次排在其后
    MB->>AG: runEmbeddedAgent
    AG-->>H: 终态
    H->>W: finalize（receipt + state + history）
```

关键点：

- **共用同一条串行队列。** 定时任务不是"插队执行"，它和用户消息一样申请同一个物理 session 的 turn。用户正在对话时，cron 会等。
- 队列模式固定为 `followup`（`session-event-handoff.ts` 里的 `queueModeOverride: "followup"`）。它不会 steer 用户正在跑的 turn，也不会 interrupt。
- prompt 在 dispatch 的准备阶段拼好（`preparePrompt`），包括时间行、无人值守后缀、scratch、上一轮结果；拼完才申请 mailbox。此时用的 `job` 是本次运行请求携带的定义，所以排队期间改 job 不会改这一轮的 prompt。
- LLM 看到的是 user 消息，前缀 `[cron:<jobId> <name>]`。它不是 system prompt，也不是 assistant 消息。

### 4.2 cron target=isolated：直接 run

```mermaid
sequenceDiagram
    participant W as scheduler worker
    participant H as CronService
    participant R as runCronIsolatedAgentTurn
    participant SC as session controller
    participant AG as agent runtime

    W->>H: due + receipt
    H->>R: launch(job, message)
    R->>R: 选 session：cron:<job>:run:<id>（forceNew）
    R->>SC: 新 session 的 turn
    SC->>AG: runEmbeddedAgent
    AG-->>R: 终态
    R->>R: 分类 + 投递
    H->>W: finalize
```

"直接 run"不等于"绕过 session controller"。它仍然是一个 session turn，只是这个 session 是新建的、没有历史、不进任何已有会话的 mailbox。所以：

- 同一 job 的两次 isolated run 不共享上下文，只共享 scratch 和 `lastMeaningfulResult`。
- 它不会和用户对话争抢"同一个 session"，但仍受 `cron` lane 和全局并发限制。
- 它的 transcript 在 24 小时后被 reaper 清理（`cron.sessionRetention`）。

### 4.3 IMAP：一次性 job 落到 isolated

```mermaid
sequenceDiagram
    participant IMAP as 邮箱
    participant W as ImapAccountWatcher
    participant G as Gateway hook dispatcher
    participant R as isolated run

    IMAP->>W: IDLE exists / poll
    W->>W: sweep UID，sender gate，claim
    W->>G: dispatchHookAgentTurn(sessionKey, deliver=false)
    G->>G: 构造内存 CronJob(at, isolated)
    G->>G: 按 sessionKey 串行进队
    G->>R: runCronIsolatedAgentTurn
    R-->>G: ok / error
    G-->>W: {ok, runId}
    W->>W: 成功则保留 claim + Message-ID
```

邮件路径**完全不进入通信**：

- 没有目标会话。`hook:imap:...` 只是逻辑 session key，实际 run session 由 cron 生成。
- `deliver: false` 是默认值，所以连"结果发到哪里"都没有。
- 它借用 cron 的执行器（prompt 封套、权限、超时、投递），但没有 cron 的调度、历史和 receipt。
- 如果希望结果进入某个会话，只有两条路：打开 `deliver: true` 按 `last` 路由投递；或让 reader 写某个 job 的 scratch，由另一个 job 消费。

### 4.4 MCP event：持久 ingress → run

```mermaid
sequenceDiagram
    participant S as MCP server
    participant P as mcp-events 插件
    participant IG as ingress 队列
    participant C as CronService
    participant R as run

    S->>P: POST 签名回调
    P->>P: 验签 + 时间戳 + source binding
    P->>IG: enqueueAuthorized（持久落库）
    P-->>S: 2xx（只代表持久接收）
    P->>C: runEvent(jobId, event, claim)
    C->>C: 同一事务：完成 ingress + 写 receipt
    C->>R: 入队 → 执行
```

与 IMAP 的本质差别：**事件先落库，再转 run。** 事务前崩溃可以重试；事务后崩溃只能按 interrupted 恢复，绝不重放。所以 MCP event 是唯一"能查历史、能对账"的外部事件路径。

job 的 `sessionTarget` 仍然决定它进不进通信：示例里是 `isolated`，所以不进；如果配成 `main`，它会走 §4.1 的队列。

### 4.5 standing intent：不是唤醒，是轮内注入

```mermaid
sequenceDiagram
    participant U as 用户消息
    participant AR as auto-reply
    participant PH as before_prompt_build
    participant M as memory-core
    participant AG as agent runtime

    U->>AR: "launch checklist 怎么样"
    AR->>PH: 构建 prompt 前的钩子
    PH->>M: FTS 预筛 + 逐条校验
    M-->>PH: {prependContext: "Standing intent ..."}
    PH-->>AR: 注入片段
    AR->>AG: 正常一轮
```

它没有 run、没有 receipt、没有投递、没有 session 目标。匹配路径不调模型；命中后只把一段有界文本塞进 `prependContext`。所以它既不是"触发器产生消息"，也不是"agent 间通信"，而是**上下文注入**。

---

## 5. 触发器产生的消息是否"发给指定 Agent"

这个问题经常被混淆，因为系统里有四个不同的"指定"：

| 说法 | 实际含义 | 决定什么 | 代码位置 |
| --- | --- | --- | --- |
| `agentId` | 选哪个 agent 的 store、workspace、auth | 跑在谁的人格与权限下 | `resolveCronAgentSessionKey`、`parseAgentSessionKey` |
| `sessionKey` | 选哪个会话（含 agent 前缀） | 上下文、串行队列、transcript | `resolveCronSessionTargetSessionKey` |
| `binding` | 渠道账号 → agent 的路由规则 | 入站消息归谁 | `bindings[]` 配置 |
| delivery target | 渠道 + 账号 + 会话/thread | 结果发到哪个外部对话 | `CronDelivery` |

四个是独立的：

- **`binding` 不是通信。** 它只处理"外部消息进来时归哪个 agent"，是单向路由。agent 之间不会因为 binding 而互相发消息。
- **`sessionKey` 路由不是"发给 agent"。** `agent:main:subagent:x` 是一个会话地址，不是 agent id。给它发消息，是让那个会话跑一轮。
- **`delivery target` 不是 agent。** 它是外部对话（Telegram chat、Slack thread）。投递成功不代表任何 agent 收到了消息。
- **没有"send to agent"原语。** 要"发给某个 agent"，实际做法是发给它的 main session（`agent:<id>:main`），或者用 `sessions_send` 指定 `agentId` 让它解析到该 agent 的 main session。

所以对"触发器产生的消息是否发给指定 Agent"的准确回答是：

1. **cron main/session**：发给指定 **session**（其 key 带 agent 前缀），不是"agent"这个抽象。
2. **cron isolated**：发给一个新建的匿名 session，agent 由 `job.agentId` 决定。
3. **IMAP/webhook**：发给一个一次性 session，agent 由插件配置或 hook 参数决定。
4. **MCP event**：由 job 的 `agentId` + `sessionTarget` 共同决定。
5. **announce**：发给 requester session（谁派的活回给谁），不是发给"父 agent"。
6. **standing intent**：不发给任何人，只改当前轮的 prompt。
7. **binding**：不产生消息，只决定入站归属。

一个边界情况值得注意：`sessions_send` 的 `agentId` 参数不是"发给这个 agent"，而是"在这个 agent 的 store 里解析目标 session"。如果同时给了 `sessionKey` 和 `agentId`，两者必须一致，否则拒绝。

---

## 6. 设计判断：为什么有些触发不进通信

### 6.1 三条理由

**理由一：安全边界。**

IMAP 和 webhook 的输入是外部内容。让它进入一个已有会话，等于让不可信文本进入一个有历史、有权限、有未完成工作的上下文。OpenClaw 的选择是：外部内容只进一个新建的 isolated session，reader agent 的工具面被收窄，默认不投递。这不是"图省事"，是把提示注入的影响面限制在一次性会话里。

反过来，cron main 的输入是**用户自己写的 prompt**（存在 `cron_jobs` 里），不是外部内容。所以它可以进主会话。event job 虽然来自外部，但它的 payload 文本是用户授权的指令，事件数据被 `wrapExternalContent` 包成 JSON 追加在末尾——指令与数据分开，这也是它能配 `main` 的前提。

**理由二：上下文隔离与成本。**

isolated 每次都是白纸。好处是：不会被无关对话污染，prompt 短、便宜、可预测。坏处是：没有连续性，只能靠 scratch 和 `lastMeaningfulResult` 传状态。OpenClaw 把这个取舍交给用户：要跟进就配 `main`/`session:`，要一次性处理就配 `isolated`。

**理由三：投递语义不同。**

通信路径的"送达"是"进入某个 session 的 transcript"；触发路径的"送达"是"发到某个外部对话"。两者的失败语义、重试策略、幂等键都不一样。混在一起会让"任务成功但没送到"和"送到了但任务失败"无法区分。所以系统把它们拆成 execution status 和 delivery status 两个维度（[`completion-status.ts`](../../codes/openclaw/src/cron/completion-status.ts)）。

### 6.2 代价

| 选择 | 代价 |
| --- | --- |
| cron main 与用户共用队列 | 定时任务会排在用户对话后面；长任务会延迟用户消息 |
| isolated 直接 run | 没有历史，跨轮状态要靠 scratch；调试只能看 transcript |
| IMAP 不进通信 | 结果默认不流出；要接后续流程得自己设计（02 §4.5） |
| webhook 无持久 job | 重启丢事件；`automations runs` 查不到 |
| event 无时间槽 | 事件驱动的任务不能 `next_check`，只能等下一个事件 |
| announce 需要第二次唤醒 | 父 agent 多跑一轮；日志上是两个 turn |
| `notify` 只入队 | 目标可能永远不起 turn，消息永不消费 |
| standing intent 只注入 | 不产生行动，模型可以选择忽略 |

### 6.3 边界

- **触发器不授予权限。** 无论哪条路径，工具权限来自 `execution-context` / `admitted-run-context`，不来自触发源。
- **触发器不改变 job 定义。** 事件 payload 只能追加到 prompt 末尾，不能改 `toolsAllow`、`delivery`、`schedule`。
- **触发器不保证送达。** "触发成功"只保证 run 被准入；模型是否产出、产出是否投递，是另外两件事。
- **通信不保证处理。** steer 成功只证明 transcript 持久化；`notify` 成功只证明入队。两者都不证明模型读了。
- **没有一个统一的"触发器协议"。** 新增触发机制的成本见 [04 §5.3](4_trigger_mechanisms.md#53-新增一种触发机制要改什么)。

### 6.4 如果要做"事项"，这条边界是关键

OpenClaw 没有"事项"对象（01 §6.2、02 §4）。现有机制里最接近的是 job：id 是事项 id，scratch 是工作记忆，schedule 是跟进节奏。但 job 的触发与通信是分离的：

- 一个 job 可以定时跑，但它的结果默认只留在自己的 run session 里。
- 要让结果进入主会话的上下文，得把 target 配成 `main`；要让它出现在聊天里，得配 `deliver`。两者不是一回事。
- 要让主会话"知道"某个 job 的进展，得靠 scratch 或 announce，而不是共享状态。

这意味着"事项层"要么建在 job 之上（用 scratch + 定期 main job 汇总），要么建在通信之上（用 `sessions_send` + 状态信号）。两条路都有明显缺口：前者没有类型化状态，后者没有调度。这是设计选择留下的空间，不是 bug。

---

## 7. 参考

### 7.1 关键代码位置

| 环节 | 代码 | 关键符号 |
| --- | --- | --- |
| session 串行与 mailbox | [`session-controller.mailbox.ts`](../../codes/openclaw/src/sessions/session-controller.mailbox.ts)、[`session-controller.admission.ts`](../../codes/openclaw/src/sessions/session-controller.admission.ts) | `getSessionControllerMailbox`、`withSessionTurn` |
| cron main/session | [`src/cron/session-run.ts`](../../codes/openclaw/src/cron/session-run.ts) | `runCronSessionTurn`、`enqueueSessionEvent` |
| cron isolated | [`src/cron/isolated-agent/run.ts`](../../codes/openclaw/src/cron/isolated-agent/run.ts) | `runCronIsolatedAgentTurn` |
| 执行分派 | [`src/cron/service/timer-execution.ts`](../../codes/openclaw/src/cron/service/timer-execution.ts) | `executeMainSessionCronJob`、`executeDetachedCronJob` |
| IMAP / hook | [`extensions/imap/src/watcher.ts`](../../codes/openclaw/extensions/imap/src/watcher.ts)、[`src/gateway/server/hooks.ts`](../../codes/openclaw/src/gateway/server/hooks.ts) | `ImapAccountWatcher`、`dispatchHookAgentTurn` |
| event ingress | [`src/cron/store/event-ingress.ts`](../../codes/openclaw/src/cron/store/event-ingress.ts)、[`src/cron/event-source.ts`](../../codes/openclaw/src/cron/event-source.ts) | `runEvent`、`cronEventPayload` |
| announce | [`src/agents/subagents/announce/subagent-announce.ts`](../../codes/openclaw/src/agents/subagents/announce/subagent-announce.ts) | `runSubagentAnnounceFlow` |
| sessions_send | [`src/agents/tools/sessions-send-tool.ts`](../../codes/openclaw/src/agents/tools/sessions-send-tool.ts)、[`src/sessions/input-provenance.ts`](../../codes/openclaw/src/sessions/input-provenance.ts) | `SessionsSendToolSchema`、`annotateInterSessionPromptText` |
| standing intent | [`extensions/memory-core/src/standing-intents-model.ts`](../../codes/openclaw/extensions/memory-core/src/standing-intents-model.ts) | `buildStandingIntentContext` |
| 持久面 | [`openclaw-state-schema.sql`](../../codes/openclaw/src/state/openclaw-state-schema.sql)、[`openclaw-agent-schema.sql`](../../codes/openclaw/src/state/openclaw-agent-schema.sql) | `session_pending_inputs`、`session_state_events`、`delivery_queue_entries` |

### 7.2 延伸阅读

- 细节：[03｜通信](3_agent_communication.md)（mailbox、announce、sessions_send、状态信号） · [04｜触发机制](4_trigger_mechanisms.md)（cron、IMAP、webhook、MCP、standing intent）
- 官方文档：[Automation](../../codes/openclaw/docs/automation/index.md) · [Automations](../../codes/openclaw/docs/automation/cron-jobs.md) · [Payloads: execution styles](../../codes/openclaw/docs/automation/cron-jobs/payloads.md) · [Session tools](../../codes/openclaw/docs/concepts/session-tool.md) · [Sub-agent announce](../../codes/openclaw/docs/tools/subagents/announce.md)
- 代码：[`src/cron/session-run.ts`](../../codes/openclaw/src/cron/session-run.ts)（main/session 路径） · [`src/cron/isolated-agent/run.ts`](../../codes/openclaw/src/cron/isolated-agent/run.ts)（isolated 路径） · [`src/gateway/server/hooks.ts`](../../codes/openclaw/src/gateway/server/hooks.ts)（一次性 job） · [`src/cron/service/ops-event.ts`](../../codes/openclaw/src/cron/service/ops-event.ts)（event 转 receipt）
- 未验证：`payload=script` 是否完全不产生 session transcript。脚本通过 code-mode 工具执行，理论上会写工具结果，但没有逐条核对它的 session 归属。
- 未验证：event job 配 `sessionTarget=main` 的端到端行为只按 `executeMainSessionCronJob` 的共用路径推断，没有跑真实 MCP 事件验证。
