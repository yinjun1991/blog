# 05｜Comma 的触发器与通信机制的关系

- 对象：Comma（源码 `../../codes/Comma/`，提交 `ddcdcc5b`，2026-10-20）。
- 范围：哪些触发器复用了会话通信，哪些直接调用执行器；一条触发事实在系统里走到哪一层；端到端时序；这样分工的代价。
- 读法：第 1 节给结论和判据，第 3 节是可查的映射表，第 4 节是五条时序，第 5、6 节解释"通知"与"消息正文"的区别以及为什么这样设计。细节不在这里重复，按链接回 03/04。
- 关联：会话、游标、角色映射见 [03｜Agent 间通信](3_agent_communication.md)；每个触发器的协议、限额与失败语义见 [04｜触发机制](4_trigger_mechanisms.md)；系统边界与术语见 [01｜架构拆解](1_architecture_overview.md)；业务流程叙事见 [02｜业务流程与主动关注](2_flows_and_proactive.md)。
- 前提：描述现有实现，不是目标架构。文中路径相对 `codes/Comma/`；`codes/` 只读。
- 流程图索引：全景 2、新邮件 4.1、Schedule agent 4.2、Schedule task 4.3、Loop notify 4.4、Durable timer 4.5。

---

## 1. 结论先行

**触发器分成两类：把事实写成会话消息的，和把事实直接塞进 Session 的。**

复用了会话通信的（事实先成为 Conversation Message，再由 Participant 游标投递）：

1. 用户消息 → Router（Home `user_chat`）。
2. Router → Worker 的 Task command（`agent_task` 首条 Message）。
3. Worker → Router 的汇报（同一 Task 的 Message，经 delegator 席位）。
4. 用户的 Task 插话（同一 Message 同时到 worker 和 delegator）。
5. proactive 投递（Home 里的 `app_event`，带 `agent_input`）。
6. Loop 的产品侧唤醒（先记 matter，再走第 5 条）。
7. **Task Schedule**（`receiver: "task"`）：追加一条 Task Message，再投递。

直接调用执行器的（不产生 Conversation Message）：

8. **Agent Schedule**（`receiver: "agent"`）：`SalixAgent.deliver/3`。
9. **Loop 唤醒**（非产品侧）：`SalixAgent.deliver/3`，`kind: "loop"`。
10. **Durable timer**：`SalixAgent.deliver/3`，`kind: "wait_timeout"`。
11. **Provider 直入**：Slack/飞书/Telegram 等直接进 canonical Router Session（有意的例外）。

判据只有一句：**这条事实需不需要第二个读者、需不需要 Conversation 的权限与来源语义。**

- Task Schedule 需要：Worker 要和 Task 的历史放在一起，Router 也要看到，客户端还要显示"这是定时触发的"。
- Agent Schedule 不需要：它是给某个 Agent 的一句提示，没有受众，也没有"谁看得到"的问题。
- proactive 需要：matter 是一份要长期维护、要被用户看到的账本，而账本就挂在 Home 会话上。

---

## 2. 全景图

```mermaid
flowchart TB
    subgraph facts[事实源]
        MAIL[新邮件事件]
        POOL[收件池轮询]
        SCH[Schedule 到期]
        LOOP[Loop 条件成立]
        TMR[Wait 截止]
        USER[用户消息]
    end

    subgraph conv[会话路径：先写 Message]
        AP[ConversationServer.append]
        MSG[(Conversation Message<br/>seq + delivery_filter)]
        SRC[Participant source]
        MSG --> SRC
        AP --> MSG
    end

    subgraph direct[直投路径：写 Session 输入]
        DEL[SalixAgent.deliver]
    end

    subgraph exec[执行体]
        RS[Router Session]
        WS[Worker Session]
    end

    MAIL --> POOL
    MAIL -->|Loop 订阅| LOOP
    POOL --> PC[ProactiveCheck]
    PC -->|app_event + agent_input| AP
    SCH -->|receiver task| AP
    SCH -->|receiver agent| DEL
    SCH -->|receiver comma_mail| AP
    LOOP -->|agent.notify| DEL
    LOOP -->|产品适配器| AP
    TMR --> DEL
    USER --> AP

    SRC -->|ConversationConsumer| RS
    SRC -->|ConversationConsumer| WS
    DEL --> RS
    DEL --> WS
```

同一张图里，两条进入 Session 的箭头在 `InternalSessionActor` 汇合——这就是"所有触发最终都变成一条 durable input"的位置。

---

## 3. 逐触发器映射表

列的含义：触发器产生什么事实、有没有形成 Message、目标是谁、谁消费、什么时候被唤醒、进模型时是什么 role。

| 触发器 | 产生的事实 | Conversation Message？ | Session input？ | 目标 Agent | 消费者 | 唤醒时机 | LLM role |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 用户消息 | Home Message（`actor_type: user`） | 是 | 是 | Router | ConversationConsumer | 提交后立即 | `user` |
| Router 建 Task | Task metadata + 首条 command | 是（同一次提交） | 是 | Worker | ConversationConsumer | 提交后立即 | `user` + `summary` 来源说明 |
| Worker 汇报 | Task Message（`actor_type: agent`） | 是 | 是 | Router（经 delegator 席位） | ConversationConsumer | 提交后立即；Router 忙则排队 | `user` + `summary` |
| 用户插话 Task | Task Message（`actor_type: user`） | 是 | 是（两路） | Worker + delegator | ConversationConsumer ×2 | 提交后立即 | `user` |
| proactive 投递 | Home `app_event` + `agent_input` | 是（`content: []`） | 是 | Router | ConversationConsumer | 提交后立即 | `user` |
| Loop notify（产品） | matter + Home `app_event` | 是 | 是 | Router | ConversationConsumer | deliver 后 | `user` |
| Task Schedule | Task Message（`actor_type: system`） | 是 | 是 | Worker | ConversationConsumer | 30 秒 tick 内 | `user` |
| Agent Schedule | 一次触发（`schedule_runs`） | 否 | 是 | 指定 Agent + session | 无（直投） | 30 秒 tick 内 | `user` |
| Loop notify（普通） | `run_count` + 输入 | 否 | 是 | Loop 的 `session_id` | 无（直投） | guest 调用时 | `user` |
| Durable timer | marker + 输入 | 否 | 是 | 等待中的 Session | Timer sweeper | 5 秒扫描 | `runtime` |
| Provider 直入 | provider 事件 | 否（例外） | 是 | Router canonical Session | 无（直投） | 即时 | `user` |
| 每日简报 | matter（`routine`/`briefing`） | 由 `comma_recommendation` receiver 决定（内部未逐行核对） | 由 receiver 决定 | Router | 依 receiver | 30 秒 tick | 依 receiver |

三点补充，避免表格被误读：

- **"Message？"是"是否先落 Conversation"，不是"用户能不能看到"。** 一条 `app_event` 是 Message，但用户看不到正文；一条 Agent Schedule 的输入根本不是 Message，模型也一样收到。
- **同一份事实可能同时产生两样东西。** Task Schedule 既写 occurrence（`schedule_runs`），又写 Task Message；proactive 既写 item 的 `attention`，又写 Home Message。事实与唤醒是两层。
- **role 与触发器无关。** Schedule 和 Loop 都投 `user`，只有 timer 是 `runtime`。原因见 [03 §8.1](3_agent_communication.md#81-actor_type-与-role-的映射)。

---

## 4. 端到端时序

### 4.1 一封新邮件

```mermaid
sequenceDiagram
    participant G as Gmail
    participant CO as Composio
    participant WH as SalixWeb.ComposioWebhook
    participant TR as MemberSourceTriggers
    participant OB as Oban comma_external
    participant IN as MemberSourceIngest
    participant POOL as Member Source Item 池
    participant PC as ProactiveCheck
    participant LLM as Router 模型（无工具）
    participant CS as ConversationServer / Actor
    participant RS as Router Session

    G->>CO: 新邮件
    CO->>WH: POST /v1/composio-webhooks/:secret
    WH->>WH: secret / scope / 账号 ACTIVE / 三层限流
    WH->>TR: signal(group, trigger_id, account)
    TR->>OB: enqueue_source（同来源 60 秒合并）
    WH-->>CO: 202 accepted
    OB->>IN: perform(profile_id, source_id)
    IN->>G: 官方 API 读取（受权账号）
    IN->>POOL: record（唯一索引 + fingerprint）
    IN->>PC: 有 pending 则 enqueue
    PC->>PC: 24 条候选 / 预算 / 已覆盖过滤
    PC->>LLM: system + user(JSON)，45 秒，1024 token
    LLM-->>PC: most_urgent{urgency, message, cost, due}
    PC->>PC: 校验 + 地板（48 小时 / 7 天）
    PC->>CS: mail_interaction(present)
    CS->>CS: reserve matter（预算同写）
    CS->>CS: append app_event + agent_input，filter=[Router]
    CS-->>RS: Participant source → 一条 role:user 输入
    RS->>RS: 读 proactive.state，决定 notify / quiet
```

两处容易看错：

- `202` 发生在**读邮件之前**。事件只是"该读了"，事实来自 `IN -> G` 的那次读取。
- 到 Router 的不是邮件正文，而是一段 evidence JSON。正文要 Router 自己按 `read` 配方去读。

字段级格式见 [04 §4.6–4.9](4_trigger_mechanisms.md#46-模型看到什么)；`app_event` 的完整形态见 [03 §4.4](3_agent_communication.md#44-app_event-与-agent_input)。

### 4.2 一个 Schedule：agent receiver

```mermaid
sequenceDiagram
    participant SW as SalixCluster.Schedules<br/>30s + S3 lease
    participant DB as Postgres schedules / schedule_runs
    participant AG as Agent Session

    SW->>DB: due_candidates(now)
    DB-->>SW: 定义行（next_fire_at ≤ now）
    SW->>SW: 重新推导精确窗口
    SW->>DB: INSERT schedule_runs (id, scheduled_for) ON CONFLICT DO NOTHING
    alt claimed
        SW->>AG: SalixAgent.deliver(prompt, kind: schedule,<br/>source: schedule:<id>:<ts>)
        AG-->>SW: 输入已接纳
        SW->>DB: advance last_run = scheduled_for
    else exists
        SW->>DB: 读 disposition
        SW->>SW: 按 disposition 照办（dispatch / skipped_stale / undeliverable）
    end
```

关键点：投递与推进是两步。崩在中间时，下一次扫描会用**同一个 occurrence** 重投，所以接受方要按 `(schedule_id, scheduled_for_ms)` 幂等。这条输入没有 Conversation，也没有第二读者。

### 4.3 一个 Schedule：task receiver

```mermaid
sequenceDiagram
    participant SW as SalixCluster.Schedules
    participant TS as SalixCluster.TaskSchedules
    participant CS as ConversationServer
    participant CA as ConversationActor
    participant W as Worker Session
    participant R as Router Session

    SW->>TS: dispatch(task_schedule)
    TS->>CS: notify_task_schedule(group, cnv, schedule_id, scheduled_for)
    CS->>CA: handle_call({:notify_task_schedule, …})
    CA->>CA: 校验 Task 仍是 active、schedule 仍匹配
    CA->>CA: 追加一条 system Message（task_schedule 元数据）
    CA-->>W: worker 席位 source → 输入
    CA-->>R: delegator 席位 source → 输入（role:user）
    CA-->>TS: task_schedule_status: fired
    TS-->>SW: :fired
```

与 4.2 的差别只有一个动作，但后果完全不同：**这里多了一次会话写入**，于是有了受众、有了历史、有了 Task 状态检查，也要付一次 S3 提交的代价。Task 已结束或 schedule 不匹配时返回 `settled`/`inactive`，receiver 会把定义删掉。

### 4.4 一个 Loop notify

```mermaid
sequenceDiagram
    participant SP as spinfoam guest
    participant H as Loops.Host
    participant CAP as Loops.Capabilities
    participant AD as 产品适配器 / 直投
    participant CS as ConversationServer
    participant S as Session

    SP->>H: sf_host_call agent.notify {content, dedup_key}
    H->>CAP: admit_notification（incarnation、6 次/10 分钟）
    alt 产品 Loop（proactive）
        CAP->>AD: deliver(row, content, dedup, origin)
        AD->>CS: mail_interaction(present)
        CS-->>S: Home app_event → Router 输入
    else Task Loop
        CAP->>CS: task_loop_wake
        CS-->>S: Task 内 Worker 的 private input
    else 普通 Loop
        CAP->>S: SalixAgent.deliver(kind: loop)
    end
    SP->>H: loop.ack(event_id)
```

三个分支的差别不在"唤醒"，而在**唤醒的事实记在谁身上**：产品 Loop 记在 matter，Task Loop 记在 Task，普通 Loop 只记 `run_count`。这也是为什么只有产品 Loop 的唤醒会出现在用户能看到的账本里。

### 4.5 一个 Durable timer

```mermaid
sequenceDiagram
    participant K as kernel / Session
    participant ST as SalixStore.Timers
    participant SW as SalixCluster.Timers
    participant S as Session

    K->>K: wait_set（deadline_ms）
    K->>ST: register(marker, bucket = deadline 所在分钟)
    Note over SW: 每 5 秒扫描一次，持有 timers 租约
    SW->>ST: sweep(当前桶 + 前 5 个)
    ST-->>SW: 到期 marker
    SW->>S: deliver(wait_timeout, role: runtime,<br/>source: wait-timeout:<session>:<wait_id>)
    S-->>SW: 已接纳
    SW->>ST: 清除 marker
```

这条路上没有"事件"，也没有"事实源"：到期就是到期。它的价值是把"等待"从轮询里拿出来，让一个 Session 可以在没有输入的情况下被自己的截止时间叫醒。错过窗口的桶由 catch-up 补，不靠下一次正常扫描。

---

## 5. 通知/唤醒 与 消息正文

这三样东西经常被混成一件，实际是三个层次：

| 层 | 是什么 | 例子 | 能不能省 |
| --- | --- | --- | --- |
| delivery hint | "这个 source 有新东西了" | `ConversationSource.notify/2`、`source_pending` | 能。丢了靠 recovery 或下一次 append |
| durable input | 真正进 Session 的那条记录 | `input_queue` 里的 `queue_append`、`agent_input` 载荷 | 不能。它是唯一副本 |
| Message | 会话里可见的事实 | `Conversation` 的 `seq` 行 | 视路径。直投路径没有 |

**hint 不带正文。** `notify/2` 只传 `group_id`、`conversation_id`、`participant_id`；正文由 consumer 回读。所以 hint 丢了不会丢消息，只会延迟。反过来，`SalixAgent.deliver/3` 的载荷就是正文本身，丢了就真丢了——这是它必须有 durable input 身份的原因。

**没有正文的唤醒是合法的。** 三种情况：

1. **只推进游标**：`scan-only`（比如消息的目标不是这个席位，或已被拒绝）。
2. **只有来源说明**：`pre_deliveries` 里的 `summary`，`wake: false`，只做上下文。
3. **只有 milestone**：`content` 全是 milestone 的 Message 默认 `delivery_filter: []`，不通知任何人，只进 Activity。

**`no_wake` 是另一个维度。** 它表示"这条输入要落库、进上下文，但不要开新一轮"。当前用于 `meeting.completed` 的 `context_only` 激活模式。它和 `wake: false` 的 `summary` 不是一回事：前者是"这次投递整体不唤醒"，后者是"这条附带内容不唤醒"。

一句话：**hint 负责及时，input 负责不丢，Message 负责可见与可授权。**

---

## 6. 设计判断：为什么有的走会话，有的直接 deliver

| 选择 | 收益 | 代价 |
| --- | --- | --- |
| 走会话（proactive、Task Schedule） | 有受众与 `delivery_filter`；有 seq 顺序与历史；能被多个席位读（worker + delegator）；可被客户端展示；来源说明与 IFC 随 Message 封存 | 一次 S3 复合提交；Participant/游标多一层；matter、Task、Conversation 三处状态要对齐 |
| 直投（Agent Schedule、Loop、timer） | 一次 `deliver` 就到位；高频触发不产生存储增长；没有"谁该看到"的问题 | 没有历史与受众；只能有一个读者；排查要靠触发侧的表（`schedule_runs`、`run_count`、marker） |
| Provider 直入（例外） | 外部聊天延迟最低，不把外部消息伪造成产品 Message | 失去 Conversation 的顺序与回执；回复要靠 provider API；来源信息只存在 Session 里 |

**为什么 Task Schedule 不能走直投？** 因为它的输入是给一个 Task 的，而 Task 的状态、参与者和历史都在 Conversation 上。直投会绕过 Task 是否还 `active` 的检查（4.3 里的第一步），也会让 Router 看不到这次触发。

**为什么 Agent Schedule 不走会话？** 因为它没有 Conversation。`schedule.create` 的目标恒为"调用它的 Agent + 当前 Session"；硬造一个会话等于给每条提醒建一个只有一个人的房间，成本高、语义也没有增加。

**为什么 proactive 必须走会话？** 三个理由叠在一起：matter 存在 Home 会话的 metadata 里，投递与记账要在同一个 owner 里串行完成；`delivery_filter` 是"只给 Router 看、不给用户看"的唯一表达方式；重复请求的去重要落在 Message 的幂等键上。

代价是真实的：一次主动打扰要经过 `ProactiveCheck -> mail_interaction -> ConversationActor -> S3 -> ConversationSource -> Session`，中间任何一段慢都会推迟提醒。这条链的每一段都有超时与预算，但没有跨段的事务。

**为什么不统一成一条？** 时钟精度、所有权和失败语义都不同：消息是毫秒级、按 Conversation 串行；Schedule 是 30 秒、跨节点抢 claim；Loop 是"程序自己说了算"；Oban 是分钟级可重试批处理。合成一根管道，就要在一个调度器里同时表达四种精度、三种所有权和两套失败策略。

---

## 7. 参考

### 7.1 关键代码位置

| 环节 | 代码 | 关键符号 |
| --- | --- | --- |
| Conversation 追加与单写者 | [`conversation_actor.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_actor.ex)、[`conversation_server.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_server.ex) | `ConversationActor.handle_call/3`、`ConversationServer.mail_interaction/5` |
| Participant source 与游标 | [`conversation_source.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_source.ex)、[`conversation_participant_actor.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_participant_actor.ex) | `agent_source/2`、`batch/2`、`delivery_log_cursor_seq` |
| 消费到 Session | [`conversation_consumer.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/conversation_consumer.ex) | `consume/4`、`stage/5` |
| 直接投递到 Session | [`salix_agent.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent.ex)、[`internal_session_store.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/internal_session_store.ex) | `SalixAgent.deliver/3`、Session CAS |
| Schedule：agent receiver | [`salix_cluster/schedules.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/schedules.ex) | `fire/3`、`deliver_schedule_payload/2` |
| Schedule：task receiver | [`task_schedules.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/task_schedules.ex)、[`conversation_server.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_server.ex) | `ConversationServer.notify_task_schedule/5` |
| Loop 唤醒 | [`loops/capabilities.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops/capabilities.ex)、[`proactive_watch.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/proactive_watch.ex) | `deliver_notification/4`、`agent.notify` |
| proactive 投递 | [`proactive_check.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/proactive_check.ex)、[`mail_interaction.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/mail_interaction.ex) | `attention_input/5`、`reserve/5` |
| Durable timer | [`salix_cluster/timers.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/timers.ex)、[`salix_store/timers.ex`](../../codes/Comma/systems/apps/salix_store/lib/salix_store/timers.ex) | marker 扫描与投递确认 |
| provider 请求投影 | [`Provider/Messages.lean`](../../codes/Comma/systems/native/verified_kernel/runtime/VerifiedKernel/Provider/Messages.lean) | `syntheticRuntime/3` |

### 7.2 延伸阅读

- 会话、游标、role 映射：[03｜Agent 间通信](3_agent_communication.md)
- 每个触发器的协议、限额、失败语义：[04｜触发机制](4_trigger_mechanisms.md)
- 系统边界与领域对象：[01｜架构拆解](1_architecture_overview.md)
- 业务流程叙事：[02｜业务流程与主动关注](2_flows_and_proactive.md)

