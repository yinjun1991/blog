# 03｜Comma 的 Agent 间通信：会话、游标与唤醒

- 对象：Comma（源码 `../../codes/Comma/`，提交 `ddcdcc5b`，2026-10-20）。
- 范围：谁和谁通信、每条路径的字段级格式、消息怎么落库、怎么被消费、怎么进模型上下文、哪些机制算 mailbox。
- 读法：先看第 1 节的结论和拓扑，再看第 4 节的格式与第 6/7 节的生产消费，最后看第 8 节的角色映射与第 9 节的矩阵。限流与失败集中在第 10 节。
- 关联：系统边界与领域对象见 [01｜架构拆解](1_architecture_overview.md)；Chat turn、Task 委派、三种时间驱动与新邮件流程见 [02｜业务流程与主动关注](2_flows_and_proactive.md)；触发器的完整清单与生命周期见 [04｜触发机制](4_trigger_mechanisms.md)；两者的关系与端到端时序见 [05｜触发器与通信机制的关系](5_trigger_and_communication.md)。
- 前提：描述现有实现，不是目标架构。文中路径相对 `codes/Comma/`；`codes/` 只读。
- 流程图索引：通信拓扑 2、生产链路 6.1、消费链路 7、角色投影 8.2。

---

## 1. 结论

Comma 里没有一个通用的 "Agent 消息总线"。Agent 之间的每一次通信都归结为同一个动作：**在某个 Conversation 里追加一条 Message，再让接收者的 Participant source 从自己的游标把这条记录读进 Session**。

按这个动作是否发生，通信分成两条路：

| 路径 | 事实载体 | 是否产生 Conversation Message | 唤醒方式 |
| --- | --- | --- | --- |
| 用户 → Router | 固定 `user_chat` Conversation | 是 | Participant source → Session input |
| Router → Task Worker | `agent_task` Conversation 的首条 command | 是（与 Task metadata 同一次提交） | Participant source → Worker Session |
| Worker → Router（汇报） | 同一个 `agent_task` Conversation | 是 | delegator Participant source → Router Session |
| 用户 → Task（插话） | `agent_task` Conversation | 是 | 同一 Message 同时进 worker 和 delegator |
| proactive / 系统 → Router | Home `user_chat` 里的 `app_event` | 是（`content: []` + `agent_input`） | Message 上的 `agent_input` 直接作为 Session 输入 |
| Loop → Router（产品侧） | 先记 matter，再走上面这条 | 是 | 同上 |
| Loop / Schedule / Timer → Session | 无 Conversation | **否** | 直接 `SalixAgent.deliver/3` |
| Provider 入站（Slack/飞书/Telegram…）→ Router | 无 Conversation（有意的例外） | 否 | 直接进 canonical Router Session |

明确不存在的通道，先说清楚，避免误读：

- **没有 peer-to-peer Agent 消息通道。** 工具目录里没有任何 `agent.*` 的发送工具，也没有 Agent 之间的 RPC。`env.copy` 的 `src_agent_id` / `dst_agent_id` 只是同 Group 内的 VFS 文件复制限定，不是消息。
- **没有子 Agent 派生（spawn）。** Agent 身份由 Group 配置持有；`internal.task.create` 的 `roles` 只有 `["router"]`，Worker 不能建 Task，也就不能在 Task 里继续委派。
- **没有全局 dispatcher。** Conversation 的变更只由 `ConversationActor` 提交，投递提示只由 `ConversationSource` 发出，没有绕过 owner 的第二条路径。
- **没有 Agent 之间的共享会话。** 一个 Task 就是一个 Conversation；跨 Task 不共享上下文，要靠显式读取或 Router 转述。

所以"Agent 之间怎么说话"这个问题，准确的答案是：**它们不直接说话，它们在同一个会话日志里各自写、各自按游标读。** 唯一不需要会话的中转是"系统给某个 Session 塞一条输入"，而那条输入没有第二个读者。

---

## 2. 全景图

```mermaid
flowchart TB
    subgraph ingress[入口]
        U[用户<br/>Web / Electron / Mobile]
        P[Provider 入站<br/>Slack / 飞书 / Telegram]
        X[外部事件<br/>Composio / Loop / Schedule]
    end

    subgraph im[salix_im：会话事实层]
        CS[ConversationServer<br/>命令路由]
        CA[ConversationActor<br/>单写者：metadata + Message + Participant]
        PA[ConversationParticipantActor<br/>provider 投递游标与回执]
        SRC[ConversationSource<br/>生成 source 与投递载荷]
        ST[(S3 canonical records<br/>meta / segments / participants)]
        CS --> CA --> ST
        CA --> PA
        CA -->|提交后提示| SRC
    end

    subgraph agent[salix_agent：执行层]
        CC[ConversationConsumer<br/>按游标读日志]
        IS[InternalSessionActor<br/>Session 单写者]
        K[verified_kernel<br/>准入 / 去重 / 投影]
        LLM[模型调用]
        CC --> IS --> K --> LLM
    end

    U --> CS
    P -->|例外：不落 Message| IS
    X -->|Schedule / Loop / Timer| IS
    X -->|Composio 事件| CA
    SRC -->|提示 + 载荷| CC
    LLM -->|internal.send_message| CS
```

两条箭头的区别是全文的关键：`ConversationSource -> ConversationConsumer` 送的是**位置提示**（哪个 Conversation、哪个 Participant），正文由 consumer 自己回读；`X -> InternalSessionActor` 送的是**完整载荷**，没有第二个读者，也不可回读。

---

## 3. 核心模块与代码位置

| 模块 | 职责 | 明确不是 |
| --- | --- | --- |
| `SalixIM.ConversationServer` | 参数校验与命令路由；把命令送到精确的 Conversation owner | 不是状态机，不持有会话状态 |
| `SalixIM.ConversationActor` | 单个 Conversation 的唯一写者：metadata、Message append、Participant membership、幂等记录 | 不做 provider I/O |
| `SalixIM.ConversationStore` | 该 owner 私有的持久化能力；S3 分段、索引、CAS | 不接受外部 PID 调用 |
| `SalixIM.ConversationSource` | 由 Conversation + Participant 计算 source；把 Message 物化成投递载荷 | 不决定"该不该投"，只按 `target?` 判断 |
| `SalixIM.ConversationDelivery` | 已认领的一次投递：provider I/O 与 Agent 载荷物化 | 不认领、不结算回执 |
| `SalixIM.ConversationParticipantActor` | Participant 自己的投递游标、provider 回执、重试、状态 | 不改 Conversation |
| `SalixAgent.ConversationConsumer` | 从 source 游标读日志、准入到 Session、失败重试与拒绝记账 | 不写 Conversation |
| `SalixAgent.InternalSessionActor` | `{agent_id, session_id}` 的 Session 单写者，提交经 kernel | 不读 Conversation 目录 |
| `verified_kernel` | 输入准入、去重、连续性、provider 请求投影 | 不做任何 I/O |

写者与读者的对应关系只有一句：**Conversation 侧一个写者（Actor），Session 侧一个写者（InternalSessionActor），中间靠 Participant 的游标连接。** 两侧都不允许第三方写。

代码：

- [`conversation_server.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_server.ex)
- [`conversation_actor.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_actor.ex)
- [`conversation_source.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_source.ex)
- [`conversation_delivery.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_delivery.ex)
- [`conversation_consumer.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/conversation_consumer.ex)
- [`conversation-owner-actor.md`](../../codes/Comma/docs/salix/conversation-owner-actor.md)

---

## 4. 消息格式（字段级）

### 4.1 Conversation Message

一条 Message 是会话日志里的一行，`seq` 由 owner 在提交时分配。字段见 `ConversationMessage.delivery_record/4` 与 `build/3`：

| 字段 | 类型 | 含义 |
| --- | --- | --- |
| `message_id` | `msg_…` | 规范 ID；也是 append 的幂等身份之一 |
| `seq` | 整数 | Conversation 内单调递增，从 1 开始；唯一的顺序依据 |
| `participant_id` | `ptp1_…` | 发送者的席位 ID |
| `actor_type` | `user` / `agent` / `system` / `provider_user` / `provider_system` | 作者类别 |
| `agent_id` / `user_id` / `provider` | 字符串 | 与 `actor_type` 对应的具体身份 |
| `role_label` | 字符串 | `router` / `worker` / `delegator` / `requester` / `product` 等 |
| `kind` | `message` / `app_event` / `platform_message` | 记录类别；`app_event` 的 `content` 必须为空 |
| `content` | block 数组 | `text`、`milestone`、`file`、`image`、`dynamic_ui`、`question`、`conversation_ref` |
| `metadata` | map | 来源附加事实，如 `task_command`、`event_type`、`client_timezone` |
| `delivery_filter` | `%{"participant_ids" => [...]}` | 收窄投递范围；空数组表示只记录不通知 |
| `mentions` | `%{"participant_ids" => [...]}` | 定向提及；与 filter 取交集 |
| `reply_to_message_id` / `thread_root_message_id` | 字符串 | 回复与线程关系，不选择投递目标 |
| `agent_input` | map | **仅 owner 可写**：预置的 Session 输入（`role`、`content`、`trusted_origin`、`no_wake`…） |
| `source_message_id` | 字符串 | 与 `agent_input` 配套的输入身份；决定去重键 |
| `idempotency_key` | 字符串 | 写入幂等键 |
| `request_identity` / `request_fingerprint` | 字符串 | 请求身份与内容指纹；同身份不同指纹 → `idempotency_conflict` |
| `delivery_log_skip` | 布尔 | 该 Message 不进入消费（拒绝时置位） |
| `created_at` | unix ms | owner 盖的时间 |

三个约束值得单独记：

1. `content: []` 只允许 `kind: "app_event"`（`validate_content/2`）。
2. `agent_input` 只能由 owner 写入；公开的 append 接口不能提供 owner-only 字段。
3. 只有 milestone 的 Message 默认得到空的 `delivery_filter`，因此不通知任何 Participant。

### 4.2 Participant（含游标）

Participant 是"该谁收到"，不是发送者。

| 字段 | 含义 |
| --- | --- |
| `participant_id` | `ptp1_…` |
| `actor_type` | `agent` / `user` / `provider` / `system` |
| `agent_id` / `user_id` / `provider` | 身份 |
| `role_label` | `router` / `worker` / `delegator` / `requester` / `triager` / `telegram_topic` … |
| `state` | `active` / `inactive` |
| `notification_filter` | `%{"messages" => "all" \| "mentioned" \| "none", "statuses" => ...}` |
| `payload.session_id` | Agent 的投递 Session（Router 由 role actor 覆盖为 canonical） |
| `payload.session_model` | 该 Session 出生时的模型选择 |
| `payload.runs_on` | Station/Cloud VM 目标；有它就不走普通投递 |
| `source_start_seq` | 该席位开始订阅的位置；与 `log_start_seq` 取最大值 |
| `delivery_log_cursor_seq` | provider Participant 的已完成位置（Agent 的进度不在这里，见 7.3） |

注意最后一个区别：**Agent Participant 的游标不存在 Participant 记录上**，而是存在 Session 的 `conversation_sources[participant_id]` 里；Participant 上的 `delivery_log_cursor_seq` 供 provider 投递使用。这是排查"消息到了没进模型"时最容易看错的地方。

### 4.3 投递载荷：从 Message 到 Session 输入

`ConversationDelivery.materialize_agent/1` 生成的载荷就是 Session 收到的东西：

```json
{
  "content": "航班候选已整理，接下来需要确认预算。",
  "session_id": "ses_...",
  "role": "user",
  "created_at": 1793000000000,
  "source_sent_at_ms": 1793000000000,
  "source_timezone": "Asia/Shanghai",
  "name": "整理巴黎行程",
  "billing_context": { "...": "..." },
  "model": { "...": "仅在该投递创建 Session 时读取" },
  "trusted_origin": {
    "provider": "internal",
    "source_message_id": "msg_...",
    "conversation_id": "cnv1_...",
    "conversation_kind": "agent_task",
    "message_id": "msg_...",
    "participant_id": "ptp1_...",
    "source_actor_type": "agent",
    "source_sent_at_ms": 1793000000000,
    "source_timezone": "Asia/Shanghai",
    "agent_group_id": "grp_...",
    "principal_ref": { "subject_id": "..." },
    "ifc": { "...": "..." }
  },
  "pre_deliveries": [
    {
      "source_message_id": "msg_...:source-context",
      "role": "summary",
      "content": "Inbound message source:\n- provider: internal\n- source_message_id: msg_...\n- conversation_id: cnv1_...\n- conversation_kind: agent_task\n- message_created_at: 2026-10-20T09:00:00Z\n- message_id: msg_...\n- agent_group_id: grp_...\n- participant_id: ptp1_...\n- participant_role_label: delegator\n- parent_conversation_id: cnv1_home...\n- message_type: quick_chat\n- from_participant_id: ptp1_worker...\n- from_role_label: worker\n- from_actor_type: agent\n- from_agent_id: agt_group_task",
      "created_at": 1793000000000
    }
  ]
}
```

上面把可选的 `parent_conversation_id`、`message_type`、`client_device` 也列了出来；实际投递只出现适用于这条消息的行。

三个要点：

- **`pre_deliveries` 就是来源说明**，`role: "summary"`、`wake: false`。它和正文是两条队列项，同一激活批次，但只有正文能唤醒。
- **`trusted_origin` 是身份，不是权限。** 它在 Conversation owner 提交时被封好，模型不能改；IFC 和工具授权在执行时另算。
- **`name` 来自 `delivery_session_name`，其次会话标题**。Session 首次创建时用它命名。

### 4.4 `app_event` 与 `agent_input`

系统给 Router 的主动输入走同一条日志，但正文不写在 `content` 里：

```json
{
  "actor_type": "system",
  "kind": "app_event",
  "content": [],
  "idempotency_key": "router-input:mail-interaction:<matter key>:<request_id>",
  "source_message_id": "router-input:mail-interaction:<matter key>:<request_id>",
  "metadata": {
    "event_type": "mail.present",
    "mail_source": "[\"ca_gmail_9f2\",\"18f3c2a1b7d4e5\"]",
    "generation": 3,
    "proactive_owner": "usr_...",
    "proactive_automatic": true
  },
  "delivery_filter": { "participant_ids": ["ptp1_router..."] },
  "agent_input": {
    "role": "user",
    "content": "A background reminder needs your decision. …\n{…evidence json…}",
    "trusted_origin": {
      "provider": "internal",
      "conversation_id": "cnv1_home...",
      "agent_group_id": "grp_...",
      "source_actor_type": "system",
      "principal_ref": { "subject_id": "usr_..." }
    }
  }
}
```

`ConversationSource.materialize/3` 有一个专门分支：只要 Message 带 `agent_input` 和 `source_message_id`，就直接用这份载荷，**不再从 `content` 重新构造**。它只允许 owner 写过这两个字段的路径使用（provider 入站与 Task Loop 唤醒），所以这段文本的来源是被封过的。

用户看得到这条记录吗？看不到正文：`content` 为空，客户端只在应用事件里用到 `event_type`。用户看到的是 Router 之后自己发的消息。

### 4.5 工具参数

**`im_api.internal.send_message`**（`SalixIM.Provider.Manuals`，`required_params` 为 `conversation_id`、`content`）：

| 参数 | 必填 | 说明 |
| --- | --- | --- |
| `conversation_id` | 是 | 目标会话；Home 或某个 Task |
| `content` | 是 | block 数组，按可见语序 |
| `reply_to_message_id` | 否 | 省略时引用本轮被接纳的源 Message；只记关系，不选目标 |
| `delivery_filter` | 否 | `{"participant_ids": [...]}`；空数组 = 只记录不通知 |
| `mentions` | 否 | 定向提及；与 filter 取交集 |
| `request_id` | 否 | 主动重试同一条可见回复时才用；服务端另有稳定幂等键 |

**`im_api.internal.task.create`** 的关键参数：`content`（必填、自包含）、`title`、`model`、`runs_on`、`loop`、`label_ids`、`source_message_id`、`triage_delegation_ref`、`execution_requests`。`agent_id` 已退役（"the Group's own Task agent runs every Task"）。

**`end_turn`** 的 `reply={tool, params}` 是结算时的等价发送路径；`outcome: "done"` 不带 `reply` 就是不回复。

### 4.6 对照：不走会话的三种输入

| 输入 | `kind` | `role` | `source_message_id` | `surface` |
| --- | --- | --- | --- | --- |
| Schedule（agent receiver） | `schedule` | `user` | `schedule:<id>:<scheduled_for>` | `schedule` |
| Loop 唤醒 | `loop` | `user` | `loop:<id>:<dedup_key>` | `loop` |
| Wait 超时 | `wait_timeout` | `runtime` | `wait-timeout:<session>:<wait_id>` | — |

它们没有 `conversation_id`，也没有第二个读者；正文直接在这条输入里。`content` 的包装也是固定的：Loop 是 `"Background loop <name> (<id>):\n" <> content`。

---

## 5. 存储

### 5.1 对象布局

Conversation 的 canonical 记录都在 S3-compatible 存储，按 Group/Conversation 分目录：

| 用途 | key（`SalixStore.Keys`） |
| --- | --- |
| metadata + 日志头 | `ctl/group_conversations/<group>/<cnv>/meta.json` |
| Message 分段 | `…/messages/segments/<segment_id>.jsonl` |
| 分段索引 | `…/messages/segment_index/<segment_id>.json` |
| seq 定位 | `…/messages/seq_index/<18 位 seq>.json` |
| 按 ID 定位 | `…/messages/by_id/<hash>.json` |
| 写入幂等 | `…/idempotency/messages/<hash>.json` |
| Participant | `…/participants/<hash>/…` |
| Participant 状态 | `…/participant_states/<hash>.json` |
| provider 待发 | `…/participants/<hash>/outbox/segments/<segment>.jsonl` |
| 会话列表投影 | `ctl/group_conversation_list/<group>/<sort_key>/<hash>.json` |

分段上限 `@seg_message_segment_max_messages 1_000`、`@seg_message_segment_max_bytes 1_000_000`。一条 Message 单个对象上限同为 1 MB。

### 5.2 顺序：seq 只有一个来源

`seq = (meta["message_tail_seq"] || meta["message_count"] || 0) + 1`，在 `ConversationStore` 里、在 owner 进程内计算。没有任何客户端或消费者参与分配。

发布顺序是:写分段 → 写全部定位符（分段索引、seq 索引、by_id、恢复标记）→ **最后用 `If-Match: etag` 写 meta**。读者只认 `seq <= message_tail_seq`，所以"分段已写、meta 未写"的记录对所有人不可见；崩溃后由 `conversation_log_recovery` 续完这次 append。

### 5.3 幂等键

三层，从外到内：

1. `idempotency_key` → `idempotency/messages/<hash>.json`，写一次即占位。
2. `request_identity` → `message_by_request_identity`；重试返回同一条 Message。
3. `request_fingerprint` → 同一身份但内容不同时返回 `idempotency_conflict`，不覆盖。

工具调用层的 `request_id` 是第四层，只用于"有意重发同一条可见回复"；服务端为每次工具调用另给稳定键，所以普通调用不需要模型自己编。

### 5.4 保留、淘汰与下界

- **Message 没有 TTL。** 只有删除会话（tombstone）和归档（只读）；没有"过期清理"。
- **`log_start_seq` 是消费下界。** 首次 append 或首次 Agent source 读取一个已存在的 Conversation 时，owner 把当时的 Message 尾部存为下界。早于它的输入被 owner 决定丢弃，但已提交的 Message、已接纳的 Session 输入、回执都保留。重启不会把下界往前挪（`initialize_delivery_log/2`）。
- **`schedule_runs` 保留 30 天**，由 schedule lease 持有者每小时清一次；未结算的 claim 不受保留期影响。这类保留策略属于触发器，见 [04 §5.1](4_trigger_mechanisms.md#51-schedule)。

---

## 6. 生产：从工具调用到落库

### 6.1 调用链

```mermaid
sequenceDiagram
    participant M as 模型
    participant T as Tools / 工具分发
    participant P as SalixIM.Provider.Manuals
    participant CS as ConversationServer
    participant CA as ConversationActor
    participant ST as ConversationStore
    participant S3 as S3
    participant SRC as ConversationSource

    M->>T: tool_call im_api.internal.send_message
    T->>P: 校验参数与 disclosure
    P->>CS: append_group_conversation_message/3
    CS->>CS: 校验 ID、owner 范围
    CS->>CA: handle_call({:append_group_conversation_message, attrs})
    CA->>CA: 准备：sender、content、filter、mentions、request_identity
    CA->>ST: message_request_disposition（幂等查）
    CA->>ST: reserve_message / append_message
    ST->>S3: 分段 append + 索引 + 恢复标记
    ST->>S3: meta CAS（If-Match）发布尾部
    CA->>CA: notify_conversation_consumers
    CA-->>SRC: notify_targets（异步任务）
    SRC-->>CA: 每个目标一个提示（不阻塞提交）
    CA-->>M: {message_id, seq, delivery_status}
```

真实符号顺序在 `do_append_group_conversation_message/8`：`prepare_group_conversation_message` → `initialize_append_log` → `prefetch_append` → `message_request_disposition` → `assign_reply_thread` → `admit_question_answer` → `admit_archive_message` → `maybe_validate_inline_task_ref_targets` → `ConversationStore.reserve_message` → `commit_conversation_message` → `notify_conversation_consumers`。

### 6.2 单写者与事务边界

- 一个 Conversation 只有一个 `ConversationActor`；它拥有一个私有 `ConversationStore` 进程，只有 owner 能调用。Participant 的 membership 变更与 Message append 都串行经过这里。
- "事务"是 S3 的条件写，不是数据库事务。**可见性边界是 meta 的那次 CAS**：它之前写的一切都是不可见的准备数据。
- Task 创建是唯一的复合提交：同一次 owner 调用里先建 Participants，再用**一次** meta 写入提交 Conversation 与首条 command Message（`ConversationStore.put_new_with_message/3`）；meta 写失败会回滚刚建的 Participants，所以外部看不到半个 Task。

### 6.3 提交后通知失败

`notify_conversation_consumers/3` 在提交之后调用，失败返回 `{:error_after_commit, reason, committed}`——事实已经成立，但没人被叫醒。补的办法不在写路径上：

- consumer 的 5 秒重试；
- `conversation_log_recovery` 索引（每条待发布/待消费的 Conversation 一行），由 `ConversationSource.recover/1` 重新提示未推进的 source；
- 客户端读 canonical 记录，不依赖提示。

这是"先落事实，再唤醒"的具体代价：多一次读、多一条恢复路径，换崩溃后不丢消息。

---

## 7. 消费：游标、过滤、准入、唤醒

### 7.1 binding：五个条件

`ConversationSource.binding/2` 决定一个 source 还能不能读：

1. Agent 存在，且 `agent["group_id"] == source.group_id`；
2. Group 存在；
3. Participant 是 `actor_type: "agent"`、`agent_id` 匹配、`state != "inactive"`；
4. `notification_filter.messages != "none"`；
5. 能解析出 `session_id`：Router 用 `agent["router_session_id"]`，其他角色用 `participant.payload.session_id`；且 `log_start_seq` 是有效整数。

任何一条不成立就返回 `{:error, :conversation_source_retired}`，consumer 停止这条 source 的排空（`missing and retired bindings stop that source drain`）。

起始位置 = `max(conversation.log_start_seq, participant.source_start_seq || 0)`。

### 7.2 批量与连续性

- 一次最多读 32 条（`@batch_size 32`），`after_seq: cursor`。
- 读回来的 seq 必须正好是 `cursor+1 … cursor+n`，否则 `{:error, :conversation_source_gap}`。这个检查在 Elixir 侧和 kernel 侧各有一份：`ConversationSource.batch/2` 校验 `expected_sequences`，kernel 的 `conversationInput` 再校验 `seq <= before+1`。
- 处理完一条若还没到尾部，返回 `:more`，consumer 立刻再排一次自己。

### 7.3 单条准入

`ConversationConsumer.admit/8` 的顺序：

```text
adapter.binding(agent, source)         # 重新读，防止消费期间 binding 变了
same_binding?(binding, current)        # conversation/participant/start_seq/session 四项一致
Control.ensure_not_stopped(agent)
adapter.entry(binding, message)        # target? → 物化载荷；否则 scan-only
stamp_input_time(entry)                # 打上到达时间
stage(agent, entry, owner, binding, runtime)
wake(agent, staged)                    # 提交后才唤醒
```

`entry/2` 里的分叉是"过滤"发生的地方：

- `target?`（`delivery_log_skip != true` 且 `targets_participant?`）为真 → 构造载荷；
- 为假 → `%{source_message_id: nil, conversation_scan_only: true}`，即**只推进游标，不产生输入**。

`targets_participant?/2` 的条件：`addressed_to?`（filter 与 mentions 的交集）+ `notification_filter.messages`（`all` / `mentioned` / `none`）+ 不是发送者 + `state != "inactive"`。

**游标与输入在同一次 CAS 里提交。** kernel 的 `conversationInput` 会把自己追加的 `conversation_source_advance` 事件和输入事件放进同一个 write batch，注释写得很直白：`The source frontier and its accepted input share the Session CAS.` 于是"输入已接纳但游标没动"和"游标动了但输入没接纳"都不可能出现。

去重键是 `source_message_id`：kernel 的 `input_dedupe` 是一个持久集合，命中即 `duplicateInput`，不再入队。队列上限 `session_input_queue_limit`（默认 1000），超了返回 `saturated`。

### 7.4 唤醒：空闲、忙、批量

- **空闲**：提交后 `wake_targets_after_commit` 直接激活一轮。
- **忙**：输入进 `input_queue`，本轮结束后按准入进入下一轮，不并行跑两轮。人发的消息保序、各自成 scope；报告类输入可以合并进同一轮（`Reports can batch at activation`）。
- **提示合并**：consumer 每个 Agent 只有一个消费任务；`source_pending` 是有界队列（64），同一 source 在队列里不重复。带着读作用域、并且发出不到 50 ms 的提示走快路径，直接开始消费；更旧的提示先入队再排。
- **source 忙**：`{:error, :source_busy}` 时登记 `watch_source`，等槽位释放后由 owner 通知，不空转。

### 7.5 失败与重试

| 情况 | 行为 |
| --- | --- |
| 临时错误 | 同一条最多 3 次，每次间隔 100 ms（`admit/8`） |
| 仍失败 | `adapter.reject/3`：记录 `last_rejection`（message_id、seq、reason），把该 Message 标 `delivery_log_skip`，**游标仍然前进** |
| 拒绝也写不下去 | 游标不动，5 秒后重试（`{:retry_conversation_source, source}`） |
| binding 失效 | 停止该 source，不重试 |
| owner 不在本节点 | `redirect`：把提示转给当前 owner，不转发旧 PID |
| `saturated` | 不 reject，保留游标，5 秒后重试 |

`last_rejection` 会在 kernel 的 `conversationSourceAdvance` 里随游标一起保留（新 source 不带它时沿用旧的），所以"哪些消息被拒过"在 Session 里可查。

---

## 8. 进入 LLM 上下文

### 8.1 `actor_type` 与 `role` 的映射

两个字段属于不同的层：`actor_type` 回答"谁写的"，`role` 回答"相对模型从哪来"。

| Conversation `actor_type` | 谁写 | 投递后的 Session `role` | 唤醒 |
| --- | --- | --- | --- |
| `user` | 人 | `user` | 是 |
| `agent`（worker/router） | Agent | `user`（正文）+ `summary`（来源说明） | 是（正文） |
| `system`（`app_event`） | 产品/系统 | 由 `agent_input.role` 决定，通常是 `user` | 是 |
| `provider_user` | 外部聊天用户 | `user` | 是 |
| `provider_system` | Provider 事件 | `user`，或 `no_wake: true` | 视 `no_wake` |
| 无（Schedule / Loop / Timer） | 服务端 | `user`（Schedule、Loop）或 `runtime`（超时） | 是 |
| 无（compaction、工具完成、等待） | 运行时内核 | `runtime` | 视情况 |

结论：**没有 `assistant` 这一层用于别的 Agent。** Worker 的报告在 Router 的 transcript 里是 `user`，因为 Router 没有生成它。身份由 source context 和 `trusted_origin` 另存。

### 8.2 一条 Worker 报告的完整形态

按 `source_context_content/3` 的拼装顺序，Router 实际收到的两条队列项是这样：

```text
summary: Inbound message source:
         - provider: internal
         - source_message_id: msg_01J...
         - conversation_id: cnv1_aaa
         - conversation_kind: agent_task
         - message_created_at: 2026-10-20T09:12:04Z
         - message_id: msg_01J...
         - agent_group_id: grp_...
         - participant_id: ptp1_delegator...
         - participant_role_label: delegator
         - parent_conversation_id: cnv1_home...
         - from_participant_id: ptp1_worker...
         - from_role_label: worker
         - from_actor_type: agent
         - from_agent_id: agt_group_task

user:    GitHub 上有 4 个 open issue：
         1. #812 上传超时 …
         2. #809 …
         （正文是 Worker 写的 content block）
```

`parent_conversation_id` 只在"Task + delegator"这一组出现；`from_*` 是发送者的席位与身份。这些行不是提示词装饰，而是模型区分"人说的"与"另一个 Agent 说的"的唯一依据。

### 8.3 `get_runtime_message` 如何改写

改写发生在内核的 provider 请求投影，不在 Elixir 业务代码：

```text
runtime/VerifiedKernel/Provider/Messages.lean
  syntheticRuntime/3     扫描"前导上下文之后"的 system 类消息
  asReminder/1           把 summary/system 改成 runtime，type = system_reminder
  runtimeCall/3          生成 assistant tool_call + tool 结果
  runtimeToolName        "get_runtime_message"
```

规则：

- 前导的 `system`/`summary`/`runtime` 保持原样，作为前缀。
- 之后的 `summary` 与 `system` 转成一次合成调用：assistant 消息 `content: ""`，`tool_calls: [{name: "get_runtime_message", args: {runtime_message_id}}]`，紧跟一条 `tool` 结果，内容是 `runtimePayload` 的 JSON。
- `runtime` 角色不转换（它本来就是运行时消息），但走同一个合成调用通道。
- 调用 ID 是内容哈希 `rtm_<base64url(sha256(身份))[:16]>`，重复的提醒加 `_2`、`_3` 后缀，保证前缀可缓存。
- Anthropic 不需要这个技巧：中途的 `system` 是合法消息；带外部内容的 `runtime` 改成 user 文本，避免给外部内容 operator 权限。
- 只有出站副本被改写；transcript 里仍是原来的 `summary`。

### 8.4 五种内部 role 是什么

| 内部 role | 是什么 | 本文章景里的例子 |
| --- | --- | --- |
| `system` | 规则/提示类文本 | 平台能力提醒、部分策略注入 |
| `summary` | 只做上下文、不唤醒 | 投递附带的来源说明；compaction 摘要 |
| `runtime` | 运行期事件 | 等待超时、工具完成/失败/交接、重启恢复 |
| `user` | 模型外部输入 | 人的消息、Worker 报告、Schedule/Loop 唤醒、主动关注 evidence |
| `tool` | 模型自己发起的工具结果 | `internal.send_message` 的返回值 |

两条硬约束在队列层：`summary` 必须 `wake: false`；队列项的 role 只允许 `user` 和 `summary`。

---

## 9. "都是 mailbox-like 吗"

逐个判断。标准是三条：有没有持久队列、有没有独立游标、读走之后还在不在。

| 机制 | 持久队列 | 独立游标 | 读后保留 | 判定 |
| --- | --- | --- | --- | --- |
| Conversation 日志 | 是（S3 分段） | 每个 Participant 一个 | 是（无 TTL） | **共享日志 + 每读者游标**，不是队列 |
| Participant 游标 | — | 是（`delivery_log_cursor_seq`） | — | 读位置，仅是日志的偏移量 |
| Session durable input | 是（Session 状态里的 `input_queue`） | 无（队列本身） | 消费后出队 | **真 mailbox**：一份输入只有一个读者 |
| Loop `pending_events` | 是（Postgres，≤32 条/16 KiB） | 无（guest 自己 ack） | ack 后删除 | **有界 mailbox** |
| Oban 任务 | 是（Postgres） | 无 | 完成后按保留期删除 | 任务队列，不是消息队列 |
| Schedule occurrence | 是（`schedule_runs`） | 无 | 30 天 | **认领记录**，不是消息 |
| Durable timer marker | 是（S3，按分钟桶） | 无 | 投递 ack 后清除 | 一次性唤醒票据 |
| 幂等记录 | 是（S3/Postgres） | 无 | 长期 | 去重表 |

三句话总结：

1. **会话日志不是 mailbox**：一条 Message 有多个读者（worker、delegator、provider、owner），各自有游标；消费不移除记录。这是"日志（log）"，不是"队列（queue）"。
2. **Session 输入是真 mailbox**：一个 Session 一个队列，读走就没了，重复靠 `source_message_id` 去重。
3. **Loop 事件是有界 mailbox**：容量、单条大小、ack 期限都写死，超期不 ack 就把 Loop 判失败，事件仍然保留。

所以"Comma 的通信都是 mailbox-like"这句话只在第二个层面成立。**Agent 之间的可见协作是日志语义，系统对单个 Session 的唤醒是队列语义。** 把两者混为一谈，就会误以为"消息被读走就没了"，或者误以为"同一条消息只会有一个 Agent 看到"。

---

## 10. 限流、去重、顺序、失败恢复

### 10.1 限额

| 项 | 值 | 位置 |
| --- | --- | --- |
| 一次读取批量 | 32 条 | `ConversationSource.@batch_size` |
| Participant 上限 | 200 / 会话 | `ConversationLimits` |
| `delivery_filter.participant_ids` | ≤100 | `ConversationMessage` |
| `mentions.participant_ids` | ≤100 | `ConversationMessage` |
| inline Task 引用 | ≤16 / Message | `ConversationLimits` |
| Session 输入队列 | 1000（可配） | kernel `session_input_queue_limit` |
| consumer 提示队列 / 进度缓存 | 64 | `ConversationConsumer.@pending_limit` |
| Message 对象 | ≤1 MB | `ConversationStore.@seg_message_record_max_bytes` |
| 分段 | 1000 条或 1 MB | `ConversationStore` |

### 10.2 去重

| 层 | 键 | 重复的结果 |
| --- | --- | --- |
| append | `message_id` | 返回已存在的那条（`status == :exists`） |
| append | `idempotency_key` | 返回已存在，不重写 |
| append | `request_identity` + `request_fingerprint` | 同身份同指纹 → 已存在；不同指纹 → `idempotency_conflict` |
| 投递 | `source_message_id` | kernel `input_dedupe` 命中 → `duplicate`，不入队 |
| 投递 | `(participant_id, generation)` | 换 Session 后 `generation` 不匹配 → 旧进度作废 |
| 重发 | `agent_redelivery.request_id` | 生成 `…:redelivery:<hash>` 后缀，成为新的输入身份 |

### 10.3 顺序

- 会话内顺序由 `seq` 唯一决定，投递与读取都按 seq 严格递增；出现空洞就报 `gap` 并停，不跳读。
- 跨会话没有顺序：两个 Worker 的报告谁先完成谁先到 Router。
- 同一轮里可以有多条输入，顺序按接纳顺序；合并只发生在"报告类"输入上。

### 10.4 失败恢复

| 失败 | 恢复 |
| --- | --- |
| 提交前崩溃 | 分段与索引是准备数据，`message_tail_seq` 未推进，对读者不可见；恢复流程重放这次 append |
| 提交后、通知前崩溃 | `conversation_log_recovery` 索引仍在，`ConversationSource.recover/1` 重新提示 |
| consumer 崩溃 | 游标停在最后一个已提交位置；提示重发或 recovery 兜底 |
| Session 提交失败 | 输入与游标同批失败，重试整批；不会出现游标前进而输入丢失 |
| Router Session 轮换 | `reset_source/3` 把旧的 `generation` 换成新 session id，旧进度不重放 |
| 输入被永久拒绝 | `last_rejection` + 游标前进；事实与拒绝原因都留痕 |

**边界**：以上保证的是"恰好一次接纳"，不是"外部效果恰好一次"。`send_message` 之后 provider 是否发出、发了几次，属于 provider 投递语义，见 [`conversation-owner-actor.md`](../../codes/Comma/docs/salix/conversation-owner-actor.md) 的 provider egress 一节。

---

## 11. 参考

- 权威契约：[`conversation-owner-actor.md`](../../codes/Comma/docs/salix/conversation-owner-actor.md)、[`tasks-background-execution.md`](../../codes/Comma/docs/salix/tasks-background-execution.md)、[`agent-runtime.md`](../../codes/Comma/docs/agent-runtime.md)
- 产品模型：[`PRODUCT_MODEL.md`](../../codes/Comma/docs/architecture/PRODUCT_MODEL.md)（Single Session 与投递例外）
- 代码：
  - [`conversation_actor.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_actor.ex)、[`conversation_store.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_store.ex)
  - [`conversation_source.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_source.ex)、[`conversation_delivery.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_delivery.ex)
  - [`conversation_message.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_message.ex)、[`conversation_participant_actor.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_participant_actor.ex)
  - [`conversation_consumer.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/conversation_consumer.ex)、[`session_delivery.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/agent_actor/session_delivery.ex)
  - kernel：[`Session/Command.lean`](../../codes/Comma/systems/native/verified_kernel/runtime/VerifiedKernel/Session/Command.lean)、[`Session/Metadata.lean`](../../codes/Comma/systems/native/verified_kernel/runtime/VerifiedKernel/Session/Metadata.lean)、[`Provider/Messages.lean`](../../codes/Comma/systems/native/verified_kernel/runtime/VerifiedKernel/Provider/Messages.lean)
- 相邻主题：[04｜触发机制](4_trigger_mechanisms.md)、[05｜触发器与通信机制的关系](5_trigger_and_communication.md)

> 核对说明：Loop 的 Group advisory lock、Reconciler 分页、Schedule `due/1` 的 heal 细节来自 `tasks-background-execution.md` 与模块注释，未逐行核对实现；Provider 直入不落 Message 来自 `PRODUCT_MODEL.md` 的例外声明。
