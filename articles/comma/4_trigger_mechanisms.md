# 04｜Comma 的触发机制：新邮件与定时器

- 对象：Comma（源码 `../../codes/Comma/`，提交 `ddcdcc5b`，2026-10-20）。
- 范围：所有"在没有用户消息时让 Agent 做事"的机制：新邮件事件、Schedule、Heartbeat、Background Loop、Durable timer；以及它们是否有统一协议。
- 读法：先看第 1 节的结论和第 2 节的生命周期模板，再按第 4 节（邮件）/第 5 节（定时器）查具体机制，最后看第 6 节的协议判断与新增成本。
- 关联：系统边界见 [01｜架构拆解](1_architecture_overview.md)；业务流程与主动关注的叙事见 [02｜业务流程与主动关注](2_flows_and_proactive.md)；这些触发器怎么落到通信机制、端到端时序如何，见 [05｜触发器与通信机制的关系](5_trigger_and_communication.md)；会话与游标的字段级说明见 [03｜Agent 间通信](3_agent_communication.md)。
- 前提：描述现有实现，不是目标架构。文中路径相对 `codes/Comma/`；`codes/` 只读。
- 流程图索引：统一生命周期 2、新邮件 4.1、Schedule 5.1、Loop 5.3、Durable timer 5.4、协议形态 6.1。

---

## 1. 结论

Comma 现在有六类触发来源，落在四个执行面上：

| # | 触发来源 | 事实源 | 执行面 |
| --- | --- | --- | --- |
| 1 | 新邮件（Composio 事件） | Webhook POST | Oban 任务 → 收件池 → 模型判断 → Home 会话 |
| 2 | 收件池轮询 | Postgres `member_source_items` | 同上（没有事件时的兜底） |
| 3 | Schedule | Postgres `schedules` + `schedule_runs` | Session 输入**或** Task Conversation |
| 4 | Heartbeat | 同一张 `schedules`，`kind = "heartbeat"` | Session 输入（产品未接入） |
| 5 | Background Loop | Postgres `agent_loops` + `agent_loop_acks` | guest 程序 → `agent.notify` → Session 输入 |
| 6 | Durable timer | S3 分钟桶 marker | Session 输入（`wait_timeout`） |

三句结论：

1. **没有统一的触发器协议。** 六类来源对应四套互不复用的机制：HTTP ingress + Oban、Postgres 认领 + 30 秒扫描、guest 程序 + host call、S3 marker + 5 秒扫描。它们只在"给某个 Session 增加一条 durable 输入"这一点汇合。
2. **邮件是唯一"外部事件驱动"的产品能力**，而且事件本身不带正文：它只是"该去读一次"的信号，事实来自随后的官方 API 读取。
3. **能否补跑、补几次，是区分这些机制的第一性问题。** interval 每次只补一个窗口，cron 超过 10 分钟直接跳过，Loop 只返回最近一个错过的窗口，timer 有专门的 catch-up 桶，Oban 靠重试与唯一任务。

---

## 2. 统一生命周期

把六类机制摊开，它们都能套进同一个五段模板。差别只在每段的具体实现。

```mermaid
flowchart LR
    F[事实源<br/>event / clock / guest] --> P[落库或认领<br/>insert-once / claim / marker]
    P --> A[admission<br/>去重 / 限额 / 预算 / 权限]
    A --> E[执行体<br/>Session / Task / guest / 模型调用]
    E --> W[唤醒或投递<br/>deliver / send_message]
    W --> R[记录<br/>disposition / attention / run_count / 回执]
    A -->|拒绝| R
    E -->|失败| R
```

| 阶段 | 要回答的问题 | Schedule | Loop | 邮件 | Timer |
| --- | --- | --- | --- | --- | --- |
| 事实源 | 谁说什么发生了 | Postgres `next_fire_at` 到期 | guest 的 sleep/event，或外部 POST | Composio POST，或 15 分钟轮询 | 截止时间到期 |
| 落库/认领 | 这次发生怎么记住 | `schedule_runs` 主键认领 | 事件进 `pending_events` | Oban 任务 + 池子唯一索引 | S3 marker 写入 |
| admission | 允不允许做 | `status != paused` + 冻结投递目标 | 配额、incarnation、通知预算 | 预算、开关、去重、候选上限 | 无（已认领即投递） |
| 执行体 | 谁来干 | receiver 模块 | spinfoam 里的 ELF | Oban worker + 一次模型调用 | Session 内的一条 runtime 消息 |
| 唤醒/投递 | 怎么让人知道 | `SalixAgent.deliver` 或追加 Task Message | `agent.notify` | Home `app_event` + `agent_input` | `SalixAgent.deliver` |
| 记录 | 结果记在哪 | `schedule_runs.disposition` | `run_count` / `status` | item 的 `attention` + matter | marker 清除 |

**共同规则只有一条**：先落事实，再唤醒。邮件事件先成为 item，Schedule 先插 claim，Loop 事件先落 `pending_events`，timer 先写 marker。任何"先通知、后落库"的顺序都会在崩溃时丢事实。

---

## 3. 核心模块与触发器清单

### 3.1 核心模块

| 模块 | 在这一层做什么 | 明确不是 |
| --- | --- | --- |
| `SalixWeb.ComposioWebhook` | 验 secret/scope/账号、三层限流、分发到 Loop 与读信号 | 不读邮件、不碰收件池 |
| `CommaWeb.MemberSourceTriggers` | 建触发器；把事件降级成"该读一次" | 不保存事件数据 |
| `CommaWeb.MemberSourceIngest` | Oban worker：真读来源、写池子、自排下一次 | 不做判断、不叫醒 Router |
| `CommaWeb.ProactiveCheck` | Oban worker：取候选、查预算、一次模型调用、送 Router | 不建 Task、不发可见消息 |
| `SalixIM.MailInteraction` | matter 的值与状态机、两本预算 | 不投递、不写 Message |
| `SalixIM.ConversationActor` | 把 `present` 写成 Home `app_event` + `agent_input` | 不判断轻重 |
| `SalixCluster.Schedules` | 30 秒扫描、occurrence 认领、按 receiver 分发 | 不实现 receiver 的业务 |
| `SalixCluster.TaskSchedules` | `task` receiver：把触发转成 Task Message | 不新建 Task |
| `SalixAgent.Loops` | Loop 行、配额、incarnation、通知预算 | 不决定 Loop 何时醒来 |
| `SalixAgent.Loops.Host` / `Capabilities` | guest 的 host call：`agent.notify`、`loop.next_run`、`loop.ack` | 不给 guest 额外权限 |
| `SalixCluster.Timers` | 5 秒扫到期 marker、投递、确认后清除 | 不解释等待的业务含义 |

代码入口：

- 邮件链：[`composio_webhook.ex`](../../codes/Comma/systems/apps/salix_web/lib/salix_web/composio_webhook.ex)、[`member_source_triggers.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/member_source_triggers.ex)、[`member_source_ingest.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/member_source_ingest.ex)、[`proactive_check.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/proactive_check.ex)、[`mail_interaction.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/mail_interaction.ex)
- 定时链：[`salix_cluster/schedules.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/schedules.ex)、[`task_schedules.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/task_schedules.ex)、[`loops.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops.ex)、[`loops/host.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops/host.ex)、[`loops/capabilities.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops/capabilities.ex)、[`salix_cluster/timers.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/timers.ex)

### 3.2 触发器清单

| 触发器 | 事实源 | 落库 | 认领/去重键 | 检查频率 | 执行体 | 落到哪 |
| --- | --- | --- | --- | --- | --- | --- |
| Composio webhook | `POST /v1/composio-webhooks/:secret` | Oban 任务 + Loop `pending_events` | `event_id`；Oban `(worker, args)` | 即时 | Ingest / guest | 收件池 / Loop |
| 收件池轮询 | Oban 自排 | 同上 | 同上 | 15 分钟 | Ingest | 收件池 |
| 主动判断 | 池子里有 pending | Oban 任务 | `(worker, args)` | 有新 item 时 | 模型 + `mail_interaction` | Home 会话 |
| Schedule | Postgres `schedules` | `schedule_runs` | `(schedule_id, scheduled_for_ms)` | 30 秒 | receiver 模块 | Session 或 Task |
| Heartbeat | 同表 `kind=heartbeat` | 同上 | 同上 | 30 秒 | agent receiver | Session |
| Loop 定时 | guest 程序 | `next_run_at`（记账） | `loop:<id>:<dedup_key>` | 程序自己 | spinfoam | Session |
| Loop 事件 | `pending_events` | Postgres | `event_id` | 即时 | guest | guest |
| Durable timer | S3 分钟桶 | marker | `wait-timeout:<session>:<wait_id>` | 5 秒 | timer sweeper | Session |
| 每日简报 | Schedule receiver `comma_recommendation` | occurrence | 同上 | 30 秒 | 产品 receiver | matter |

---

## 4. 新邮件：从 webhook 到 Router

### 4.1 Composio 协议与鉴权

入口在 `SalixWeb.Router`：

```elixir
post "/v1/composio-webhooks/:secret" do
  SalixWeb.ComposioWebhook.receive_event(conn)
end

post "/v1/loop-webhooks/:secret" do
  SalixWeb.LoopWebhook.receive_event(conn, secret)
end
```

**鉴权就是 URL 里的 secret。** Composio 的签名不校验（注释原文：`Composio signatures are not checked.`）。所以这个 URL 是凭证，不能外泄；未知 secret 返回 `404`。

请求体必须是 JSON 对象，`Content-Type: application/json`（否则 `415`）。协议固定为 v3 触发器事件：

```json
{
  "type": "composio.trigger.message",
  "id": "evt_...",
  "metadata": {
    "user_id": "grp_...",
    "trigger_id": "ti_...",
    "trigger_slug": "GMAIL_NEW_GMAIL_MESSAGE",
    "connected_account_id": "ca_..."
  },
  "data": { "...": "provider 原始载荷，Comma 不保存" }
}
```

校验链（`route/2`）：

1. `type`、`id`、`metadata`、`data` 齐备；
2. `id` ≤128 字节，`trigger_slug` ≤128，`user_id`/`trigger_id`/`trigger_slug`/`connected_account_id` 各 ≤256 且非空；
3. `metadata.user_id` 就是 Group ID，Group 存在；
4. 该 Group 的有效 Composio 设置 `scope` 与 URL secret 对应的 scope 一致；
5. 向 Composio 查 `connected_account_id`，要求 `user_id == group` 且 `status == "ACTIVE"`；
6. 每 Group 每分钟 60 次；
7. 找出订阅该 trigger 的 Loop 行（每 Group ≤100 个活跃订阅者），逐条投递。

限流三层，按此顺序（`admit/1`）：

| 桶 | 额度 | 窗口 |
| --- | --- | --- |
| `global` | 6000 | 60 秒 |
| `scope:<scope>` | 600 | 60 秒 |
| `group:<group>` | 60 | 60 秒 |

失败语义：

| 情况 | 响应 |
| --- | --- |
| 超限、Loop 邮箱满 | `429` + `Retry-After: 5` |
| 存储/依赖不可用 | `503` + `Retry-After: 5` |
| scope 不匹配、账号不是 ACTIVE | `422 invalid_event_scope` |
| secret 不存在 | `404` |
| body 过大 | `413` |
| 非 JSON | `415` |
| 非 v3 事件 | `422 expected_v3_trigger_event` |
| 成功 | `202 {status: "accepted", event_id, subscribers}` |

**`202` 只表示"已接纳"**：Loop 事件已落 Postgres，或读信号已排进 Oban；不表示 guest 处理完，也不表示邮件被读过。

### 4.2 MemberSourceTriggers：事件降级成信号

[`member_source_triggers.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/member_source_triggers.ex) 只有两个动作：

- `ensure/2`：为已收集且支持 trigger 的来源补建触发器。当前只有一条映射：`gmail → GMAIL_NEW_GMAIL_MESSAGE`。**只有在 Composio webhook 已配置时才创建**（`webhook_configured == true`），否则直接返回。
- `signal/3`：把事件当成"该读一次"的信号。

`signal/3` 的合并逻辑：

```elixir
at = Enum.max([now, DateTime.add(target.attempted_at, @spacing_s, :second)], DateTime)
MemberSourceIngest.enqueue_source(target.profile_id, target.source_id, at)
```

- `@spacing_s 60`：同一来源两次读取至少隔 60 秒，即每小时最多 60 次信号读。
- `enqueue_source` 的 Oban unique 是 `[worker, args]`，`states: [:available, :scheduled]`——已经排着的读会吸收后续信号，不会排第二条。
- 事件里的 `data` 在 Comma 这条路**既不保存也不展示**（`@moduledoc` 明确写了）。真正的内容靠随后的官方 API 读。

### 4.3 MemberSourceIngest：真读一次

[`member_source_ingest.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/member_source_ingest.ex)：Oban 队列 `comma_external`，`max_attempts: 3`，`timeout 120_000`，`backoff 60`。

两条入口：

| 入口 | args | 行为 |
| --- | --- | --- |
| 全量链 | `%{"group_id", "user_id"}` | 读全部启用来源；结束后自排 15 分钟后下一次 |
| 单来源信号 | `%{"profile_id", "source_id"}` | 只读这一个来源 |

全量链的自排细节：用 `unique: [fields: [:worker, :args], states: [:scheduled]]`，所以正在运行的这次不参与唯一性，两次链在"已排程"处合并。它同时是"事件的兜底"：事件丢了、没配、账号重连，最晚 15 分钟内也会被读到。

读之前的前置条件（任一不满足就静默结束，`{:ok, :idle}` 或 `:ok`）：

- profile 存在、用户 `active`、用户是该 Workspace 的 owner；
- `RelevanceMode == "member"`；
- 主人的自动消息开关是开着的（`Proactive.automatic?/2`）。

读的动作复用 Routine 的成员采集器（`RecommendationSourceCollector.collect/3`），最多一次读若干来源，单来源 10 秒、整轮 30 秒（采集器的既有预算）。

写池子的那一步是一个 Postgres 事务：

```text
BEGIN
  SELECT profile FOR UPDATE          -- 与设置变更、来源清除互斥
  member_subjects_valid? 过滤        -- 账号绑定已变的来源直接丢
  MemberSourceItems.retain_sources   -- 撤下已移除的来源
  MemberSourceItems.record           -- upsert + fingerprint 比较
COMMIT
```

读完之后的排程（仅当 `proactive: true`）：

1. `MemberSourceTriggers.ensure/2` 补触发器；
2. `MemberPortrait.enqueue/1` 更新画像；
3. `ProactiveNotebook.enqueue/2` 刷新笔记本；
4. 池子里有 pending 就 `ProactiveCheck.enqueue/1`。

### 4.4 池子：写入去重与"待判"的定义

`Member Source Item` 是 Comma 自己的事实源，不是模型上下文。去重靠两层：

| 层 | 依据 | 效果 |
| --- | --- | --- |
| 行唯一性 | `(profile_id, source_id, item_key)` 唯一索引 | 同一封邮件只有一行 |
| 内容版本 | `fingerprint` | 内容没变不新增；变了才重置判断状态 |

"待判"的查询条件（`MemberSourceItems.pending/2` 与 `pending_items/1`）：

- `attention` 为空，或 `attention.outcome == "retry"` 且 `attempts < judge_attempts`；
- `not baseline`：首次收集、或该来源超过保留期（`@retention_days`，当前 **5 天**）没有再次收集时，这一批算历史，不算新到达；
- `item_key` 仍在该来源最近一次收集的 `current_keys` 里（被撤下的来源不再参与）；
- 该来源没有未解决的失败（`s.failure` 为空，或失败早于最后一次成功收集）。

排序是每来源轮流取（先读 `limit * 3` 条再按来源分组、逐轮），然后把重试项排在新到达之后，最后截到 `limit` 条。

`attention` 的取值就是判断结果的账本：`routed` / `quiet` / `off` / `retry` / `invalid` / `routed_earlier`。

### 4.5 ProactiveCheck：一次只打扰一条

[`proactive_check.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/proactive_check.ex)：Oban 队列 `comma_external`，`max_attempts 3`，`timeout 90_000`，`unique: [period: :infinity, fields: [:worker, :args], states: :incomplete]`。

一次运行的顺序：

1. 取最多 **24** 条待判（`@judged_limit`）。
2. 分成"已覆盖"和"新的"：
   - matter key 已被某个 active watch 覆盖 → `routed_earlier`；
   - 同一条 message 已经记进 matter → 也跳过。
3. 先查预算，再决定要不要花模型调用：
   - 主人关了自动消息 → 全部标 `off`，返回 `:off`；
   - 自动投递预算用完 → 返回 `:deferred`，item 保持待判；
   - 连 critical 通知都发不出去 → 也 `:deferred`（省一次调用）。
4. 组输入（见 4.6），调一次模型，超时 **45 秒**（`@judge_timeout_ms`），输出上限 **1024 token**。
5. 校验与加地板（见 4.7）。
6. 命中 `critical` / `high` / `ask` 时，**只送这一条**给 Router；其余继续 pending。
7. 记账：`settle/4` 把 outcome 写回 `attention`。

`unclear` 有两条处理：摘要被截断（`context.truncated`）就先读一次全文再判，最多重判 2 次（`@unclear_rejudgments`）；读不到全文就把这一条标 `retry`，其余条目继续判。

### 4.6 模型看到什么

两条消息（`RecommendationRenderer.attention_messages/4`）：

```text
system: <注意力判断规则，约 100 行；要求只回一个 JSON 对象>
user:   {"candidates":[…],"conversation":[…],"member":[…],"matters":[…],
         "outputLanguage":"zh-CN","currentTime":"2026-10-26T06:50:00Z",
         "timezone":"Asia/Shanghai","contentSchema":{…}}
```

`candidates` 每项的形状（`model_view/2`）：

```json
{
  "minutesAgo": 2,
  "id": "i0b4f0c2e-...",
  "app": "Gmail",
  "title": "Your invoice from Northwind is due in 2 days",
  "excerpt": "Invoice INV-2041, 4,280 CNY, due 2026-10-28.",
  "relationship": "to_me",
  "recipient": "usr_...",
  "context": { "scope": "message", "text": "…" },
  "facts": { "from": "billing@northwind.example" },
  "related": [ { "title": "…", "excerpt": "…" } ]
}
```

其余三项：

- `conversation`：Home 最近 12 条**可见**消息（`kind == "message"` 且 `actor_type in [user, agent]`），纯文本，单条截 400 字符，合计不超过 **2400 字节**；从最新往回装，装不下就停。
- `member`：Router 的记忆文件 `/memory/semantic/user.md` 里的句子（Comma 管的画像段在前，其余事实在后），合计最多 4096 字节。
- `matters`：最近 **60 天**、最多 **20** 条 matter，按 `changed_at` 倒序，排除每日简报那条；每条给一个运行内 ID（`m1`、`m2`…），供模型回答 `continues`。

调用参数：`LLM.complete_stream(messages, [], …)`，工具列表为空，不建 Session；`entrypoint: "comma_proactive"`、`actor_type: "system"`、`max_tokens: 1024`，并在调用前 `Map.delete("response_format")`——**JSON schema 写在 user 消息的 `contentSchema` 里，不靠 provider 的结构化输出**。模型用的是该 Workspace Router 自己的模型（`RecommendationRuntime.model(workspace["router_agent_id"])`）。

### 4.7 模型回答什么，代码怎么加地板

```json
{
  "most_urgent": {
    "id": "i0b4f0c2e-...",
    "continues": null,
    "cost": "逾期会产生滞纳金，且供应商会暂停发货",
    "due": "2026-10-28T09:00:00+08:00",
    "reversible": true,
    "urgency": "high",
    "message": "Northwind 的 4,280 元发票后天到期，逾期会有滞纳金。要我起草一封说明周五付款的回复吗？"
  }
}
```

校验（`choice/4`）：

- `most_urgent` 可以是 `null`；
- `id` 必须命中本轮候选，`urgency` 必须在枚举内，`message` 非空且 ≤2400 字节；
- 任何一条不满足 → `{:error, :invalid_attention_decision}`，item 记 `retry`（有次数上限）。

加地板（`with_floor/3`）只对 `low/normal/high/critical` 生效：

| 条件 | 至少 |
| --- | --- |
| `cost` 非空且 `due` 落在 48 小时内 | `critical` |
| `cost` 非空、不可逆、`due` 落在 7 天内 | `critical` |
| `cost` 非空，其余 | `high` |
| `ask` / `unclear` | 保持原级 |

只有 `critical` / `high` / `ask` 会送 Router。

### 4.8 matter：代码维护的账本

matter 存在 Home 会话 metadata 的 `mail_interactions` 里，key 是 `MailInteraction.key(account, thread)`，即 `Jason.encode!([account, thread])`。上限 128 条、合计 256 KB；只淘汰 `handled`/`quiet`/`failed`、无 pending、无预约、无挂 Task 的最旧条目。

`MailInteraction.reserve/5` 是唯一入口，它做四件事：

1. 校验 key、owner、generation；
2. 检查重复请求（`request_id` 相同且命令相同 → `:unchanged`；命令不同 → `:mail_request_conflict`）；
3. 查预算；
4. 写 `pending`，提交后清掉。

预算有两本，都存在 `metadata.proactive[owner]`：

| 预算 | 上限 | 窗口 | 间隔 |
| --- | --- | --- | --- |
| 自动投递（`sent_at`） | 12 | 24 小时 | 无 |
| 通知（`notified_at`） | 5 | 24 小时 | 30 分钟；`critical` 跳过间隔但不跳日限 |

`automatic_present?` 花第一本，`automatic_notify?` 花第二本；用户主动要求的回复和提醒不限额。

允许建 matter 的只有 `present` 和 `track` 两个 action；其余 action 在没有记录时返回 `:mail_source_not_found`。

### 4.9 投递 Router

`present` 走到 `ConversationActor.apply_mail_interaction/4`，做一次复合提交：

```text
mail_schedule_effect（snooze 时建/删一次性 Schedule）
mail_task_effect（task_followup_id 时把决定写回 Task）
mail_router_input（拼 evidence JSON，见下）
  → do_append_group_conversation_message(attrs, :system, [router_participant])
  → 清掉 pending
```

`request_id` 由判断侧给出：`"check:" <> sha256(matter_key <> observation_id)` 的十六进制。同一个 matter + 同一封邮件重算，得到同一个 ID，于是重复请求返回 `unchanged`/`duplicate`。

投递的事实形态见 [03 §4.4](3_agent_communication.md#44-app_event-与-agent_input)：`kind: "app_event"`、`content: []`、`delivery_filter` 只有 Router、`agent_input` 带 `role: "user"` 的正文。

### 4.10 限流与配额总表（邮件这条链）

| 项 | 值 | 位置 |
| --- | --- | --- |
| Webhook 全局 | 6000 / 分钟 | `ComposioWebhook.admit/1` |
| Webhook 每 scope | 600 / 分钟 | 同上 |
| Webhook 每 Group | 60 / 分钟 | 同上 |
| 每来源信号读 | 1 / 分钟 | `MemberSourceTriggers.@spacing_s` |
| 全量收集链 | 1 / 15 分钟 / owner（约 96 次/天） | `MemberSourceIngest.@interval_s` |
| 判断候选 | 24 条 | `ProactiveCheck.@judged_limit` |
| 判断超时 | 45 秒（Oban 任务 90 秒） | `@judge_timeout_ms` / `timeout/1` |
| 判断输出 | 1024 token | `RecommendationRenderer.attention/5` |
| Home 背景 | 12 条 / 2400 字节 | `@history_bytes` |
| matters 背景 | 20 条 / 60 天 | `@matters_limit` / `@matters_days` |
| 自动投递 | 12 / 24 小时 | `MailInteraction` |
| 通知 | 5 / 24 小时，30 分钟间隔 | `MailInteraction` |
| matter 容量 | 128 条 / 256 KB | `MailInteraction` |
| Loop 事件（旁路） | 32 条 / 单条 16 KiB / 15 分钟 ACK | `SalixAgent.Loops` |

### 4.11 丢了怎么办

| 失败 | 兜底 |
| --- | --- |
| 事件没来 | 15 分钟全量链 |
| 事件重复 | Oban unique + 池子唯一索引 + matter `request_id` |
| 触发器没建 | 下一次收集 `ensure/2` 重建 |
| 上游限流 | `429`/`503`，上游不重试就丢；15 分钟链补 |
| 判断超时 | Oban 重试（≤3 次），item 保持 pending |
| 模型答案无效 | `retry`，超过次数记 `invalid` |
| 投递时 matter 已变 | `mail_source_changed` / `mail_source_handled` → 判 `quiet` |

---

### 4.12 邮件的 thread、频繁回复与批量消费

| 问题 | 行为 |
| --- | --- |
| item 与 thread | item 按 message 记；matter 按 `[account, thread]` 记。同一 thread 的新邮件是新的 item，但更新同一条 matter，不会新建 matter，也不会新建第二条 Task 关联。 |
| 判断阶段怎么合并 | `ProactiveMatters.group/1` 按"同一对象"合并；邮箱的键是**发件人地址**，不是 thread。所以同一 thread 不同发件人可能分开判；同一发件人的不同 thread 反而可能合成一条候选。 |
| 频繁回复会不会多次通知 | 会，但不是每封都通知。判断前到达的多封若属于同一候选（同一对象）会一起判；选中的候选只把 lead item 交给 Router，同一候选的成员一起记为 `routed`，其他候选保持 pending 等下一次判断。判断后到达的新邮件会再次 `present`，更新同一条 matter。是否真的打扰由 Router 决定，且受自动消息 12/24h、通知 5/24h + 30 分钟间隔限制。 |
| 多条通知会批量消费吗 | 传输层会：`ConversationConsumer` 一次最多读 32 条，Router 一轮可以接纳多条排队输入。判断层不会：`ProactiveCheck` 一次最多看 24 条候选，但只把最紧急的一条交给 Router，其余留在池子里。 |

判 `quiet` / `off` 时，所有被判断候选一起结算；判 `routed` 时只结算选中的那个候选，其他候选留到下一次检查。

去重键速查：

- 事件合并：同一来源 60 秒；
- 消息：`(profile_id, source_id, item_key)` 唯一 + `fingerprint`；
- 判断：`attention` 状态；
- matter：`request_id = check:sha256(matter_key + observation_id)`；
- Session：`source_message_id`。

---

## 5. 定时器

### 5.1 Schedule

**定义与 occurrence 是两个对象。** 定义一行在 `schedules`，一次发生在 `schedule_runs`。

定义行的平铺列与用途：

| 列 | 用途 |
| --- | --- |
| `id` | 服务端生成，创建者不能指定 |
| `receiver` | 决定分发到哪个模块；六选一 |
| `agent_id` / `session_id` | 投递目标；`session_id` 在认领时冻结，空串表示"这次显式无 session" |
| `prompt` | agent receiver 的正文 |
| `payload` | receiver 自用的结构化字段（如 `group_id`、`conversation_id`、`key`、`generation`） |
| `interval_minutes` / `cron` / `timezone` / `run_at` | 时间表达，三选一 |
| `status` | `active` / `paused`；扫描排除 `paused` |
| `kind` | 普通 schedule 与 `heartbeat` 共用表 |
| `last_run` | 单调推进的 anchor |
| `next_fire_at` | 只是索引下界；扫描会重新推导精确窗口 |
| `attrs` | 其余历史/扩展字段，JSONB 原样往返 |

时间表达**三选一**，由 `validate/1` 强制互斥：

| 形式 | 下一窗口 | 错过时 |
| --- | --- | --- |
| `interval_minutes` | `(last_run \|\| created_at) + interval*60_000` | 每次扫描只补一个 |
| `cron` + `timezone` | 严格晚于 anchor 的第一个 occurrence | 超过 10 分钟（`@stale_grace_ms`）直接 `skipped_stale`，不补播 |
| `run_at` | 该毫秒 | 成功投递后定义行被删除 |

**扫描与认领**：

```text
每 30 秒（@interval_ms 30_000）
  仅当持有 S3 :schedules singleton lease
  SalixStore.Schedules.due_candidates(now)   -- next_fire_at <= now 且 status != 'paused'
  对每行重新推导精确的下一窗口（next_fire_at 只是索引下界）
  ScheduleRuns.claim(schedule_id, scheduled_for_ms, disposition: "dispatch")
    {1, _} -> :claimed     -- 本次赢
    {0, _} -> :exists      -- 别人先到，读它的 disposition 照办
```

claim 的属性里带 `receiver`、`agent_id`、`agent_group_id`、`conversation_id`、`node`、`fired_at`、`session_id`。`session_id` 在认领时冻结：空串表示"这次显式无 session"，`NULL` 表示旧 claim（列还不存在时写的）。

**dispatch**：`fire/3` 赢下 claim 后按 receiver 分发，然后原子推进 `last_run = scheduled_for_ms`。

| `receiver` | 模块 | 投到哪 | 形态 |
| --- | --- | --- | --- |
| `agent`（默认） | `SalixCluster.Schedules` | `SalixAgent.deliver(agent_id, …)` | Session 输入，`kind: "schedule"`，`source_message_id: schedule:<id>:<scheduled_for>` |
| `task` | `SalixCluster.TaskSchedules` | `ConversationServer.notify_task_schedule/5` | **追加一条 Task Message**（`actor_type: "system"`），再走 Participant 投递 |
| `triage_follow_up` | `SalixIM.Triage.FollowUpReceiver` | Triage 上下文 | 不走通用投递 |
| `meeting_publication` | `Salix.Bindings.MeetingPublicationReceiver` | provider 卡片 | 无 LLM turn |
| `comma_mail` | `Salix.Bindings.CommaMailReceiver` | 重读来源 → `mail_interaction` | 一条 Home `app_event` |
| `comma_recommendation` | `Salix.Bindings.CommaRecommendationReceiver` | 每日简报 | matter（key 固定 `routine` / `briefing`） |

agent receiver 的载荷（`deliver_schedule_payload/2`）：

```elixir
%{
  content: payload["prompt"],
  session_id: payload["session_id"],
  kind: "schedule",
  role: "user",
  source_sent_at_ms: scheduled_for_ms,
  source_timezone: payload["timezone"]
}
```

外加 `put_ifc_origin`：一次 fire 以 `{:schedule, id, creator}` 作委托人，按 creator **当前**的成员/权限判断。

**崩溃语义**：如果"投递成功、推进失败"，下次扫描看到 claim 已存在，会用**同一个 occurrence** 重新投递再推进。所以 receiver 必须对 `(schedule_id, scheduled_for_ms)` 幂等。`undeliverable` 必须先落库为事实，再推进 anchor。

**工具面**：`schedule.create` / `schedule.list` / `schedule.delete`。目标恒为"调用它的 Agent + 当前 Session"，时间参数三选一，id 由服务端生成。`schedule.list` 不返回 heartbeat 行。

### 5.2 Heartbeat

Heartbeat 不是独立机制，就是 `schedules` 表里 `kind: "heartbeat"` 的一行，id 等于 Agent 控制记录上的 `heartbeat_schedule_id`。

| 项 | 值 | 依据 |
| --- | --- | --- |
| 维度 | Agent，一个 Agent 至多一行 | `upsert_heartbeat/3` |
| 默认周期 | `interval_minutes: 720`（12 小时） | 同上 |
| `cron_expr` | 默认 `"0 */12 * * *"`，**只用于展示** | 同上；sweeper 不解析 |
| 可写字段 | `prompt`、`cron_expr`、`timezone`、`interval_minutes`、`status`、`reasoning_effort` | 同上 |
| 不可写字段 | `session_id` | 同上：所以永远 session-less 投递 |
| 投递 | 走普通 agent receiver，`kind: "schedule"`、`surface: "schedule"` | 无独立输入类型 |
| 管理面 | `GET/PUT /v1/runtime/agents/:id/heartbeat`、`.../pause`、`.../resume` | `salix_web` runtime 路由 |
| 创建时机 | 只有第一次 `PUT` 才建行；Agent 创建时只分配 id | — |

**产品未接入。** Comma 的 `comma_web` / `comma_core` 里没有任何创建或启用 heartbeat 的调用点；只有在 Salix 的 runtime API 上才存在。今天的"到点主动做事"走 Schedule、Loop 与邮件链。

为什么 session-less 会成为限制：`upsert_heartbeat` 不接受 `session_id`，投递时由 role actor 解析该 Agent 的 canonical session；只有 `role: "router"` 有 canonical session，worker 这类角色会得到 `{:error, :missing_session_id}`。所以 heartbeat 事实上只能是 Router 级提示。

### 5.3 Background Loop

Loop 是 Agent 自己写的一段 C 程序，编译成 ELF，由 spinfoam 跑在持有该 Agent lease 的节点上。它没有 occurrence，也没有 Message 历史。

**创建与加载**：

- `loop.build` 编译；`loop.create` 把 `elf_path`、`elf_sha256`、`config`、创建者权限写进 `agent_loops`。
- 每次加载重读文件并校验 hash；文件被改或删除即失败。
- 每次加载 `incarnation + 1`；所有 host call 必须带当前 incarnation。

**trigger 三选一**（写在行上）：

| 形式 | 约束 | 下一窗口怎么算 |
| --- | --- | --- |
| `every_minutes` | 5–1440 | 按 `next_run` 的 `after_ms` 推 |
| `cron` + `timezone` | IANA 时区 | `SalixCluster.Cron` |
| `events` | 标签 ≤32 字符 | 无时间语义，只描述来源与变化 |

**`loop.next_run`**：宿主按声明的 trigger 算出 `after_ms` 之后的下一次，返回并写 `next_run_at`。错过的窗口只返回"最近一个已错过的"，所以宕机恢复后只跑一次，不补跑 N 次。单次 guest 等待上限 24 小时。

**一次 run 的定义**：一次成功投递的 `agent.notify`，计数在 `run_count`；`loop:<id>:<dedup_key>` 相同只算一次。达到 `max_runs` 即结束；`ends_at` 由唤醒、`loop.next_run`、重新加载或 reconciler 扫描判掉。

**外部事件入口**：

| 入口 | 鉴权 | 事件主题 |
| --- | --- | --- |
| `POST /v1/agent-groups/:group_id/loops/:loop_id/events` | Group API key | 请求既有 envelope |
| `POST /v1/loop-webhooks/:secret` | URL secret（无需 Authorization） | `webhook`，载荷为整个 JSON 对象 |

`Idempotency-Key` 可提供 ≤128 字节的 event ID；不提供则每次新 ID。每个 Loop 最多 32 条、单条 16 KiB；重复 ID 保留原 payload 与原期限。`202` 只表示 Postgres 存下了。

**ACK 与失败**：

- guest 处理完（决定安静，或已把结果交到下游）调 `loop.ack`；ACK 插入与 pending 移除在同一事务里，按 incarnation fence。
- 15 分钟没 ACK，下一次 owner sweep 把 Loop 判 `failed`，**事件保留**。
- 显式 resume 再给 15 分钟；进程重启不给。

**通知预算**：`agent.notify` 每 10 分钟最多 6 次；持续被限流 1 小时后 `paused(budget)`，并释放 Loop 对象。这个预算记在行上（`notify_window_start_ms` / `notify_window_count`），不是进程内计数。

**配额**：每 Agent 同时 `active` ≤20，每 Group ≤100；每次进入 `active`（create / resume / unarchive / 绑定 pending）在同一个按 Group 的 Postgres advisory lock 里"先数再写"，不会超卖。Task Loop 共用 Task Agent 的 20，另受"每 Task 最多一个 Loop"的唯一索引约束。

**放置**：`Loops.Reconciler` 每 60 秒一页，按 Agent lease 的持有者 adopt/release，给 stranded 的 Loop 拉起 Agent Server，并结束已过 `ends_at` 的。它不负责业务定时。

**能力面是闭集**：`agent.notify`、`loop.state.put/get`、`loop.ack`、`loop.log`、`loop.next_run`，加所有 `safety: "read"` 的注册工具、`env.*`/`device.*`、`ssh.*`、`im_api.internal.read_conversation`、`composio.execute`、`web.http_request`、`decide`。写工具（发消息、memory、workspace、schedule）不在内。

### 5.4 Durable timer

Session 等待超时用一个独立的一次性定时器，不靠轮询 Session。

| 项 | 值 |
| --- | --- |
| 存储 | S3，key 为 `timer(agent_id, session_id, timer_id, minute_bucket)` |
| 扫描 | `SalixCluster.Timers` 每 5 秒（`@interval_ms 5_000`），持 `:timers` lease |
| 窗口 | 当前分钟桶 + 前 5 个桶（`lookback_minutes`） |
| catch-up | 每 12 个 tick 一次，最多 10 个桶、100 个 marker |
| 载荷 | `kind: "wait_timeout"`、`role: "runtime"`、`source_message_id: wait-timeout:<session>:<wait_id>` |
| 清除 | 只在 `SalixAgent.deliver/3` 确认后才清 marker；投递失败留到下一轮 |

marker 的键包含 deadline 所在的分钟桶，所以扫描不需要遍历全表；catch-up 处理"窗口之外的旧桶"，并做单桶与单轮双重有界。目标状态拒绝（Agent 已归档、无控制记录）是终态，marker 直接结算，不无限重试。

### 5.5 五种计时器对照

| 机制 | 精度 | 谁拥有 | 错过时 | 失败时 |
| --- | --- | --- | --- | --- |
| Schedule sweeper | 30 秒 | Cluster，S3 lease | interval 补一个；cron >10 分钟跳过 | claim 已存在 → 同 occurrence 重投 |
| Durable timer | 5 秒 + catch-up | Cluster，S3 lease | catch-up 补桶 | marker 保留到投递 ack |
| Oban | 秒级投递 | Comma 应用 | 按 `scheduled_at` | ≤3 次尝试 + unique 合并 |
| Loop guest | 程序自己（最小 5 分钟） | spinfoam + Reconciler | 只返回最近一个 | checkpoint；重启 3 次/小时 |
| Session wait | 截止时间 | kernel + durable timer | — | 到点写 runtime 消息 |

---

## 6. 存在"触发器协议"吗

### 6.1 四种协议形态

严格说，存在四个**局部**协议，没有统一抽象：

| 协议 | 契约 | 谁实现 |
| --- | --- | --- |
| Schedule receiver | `receiver` 枚举 → 模块；`fire/3` 传 `(group_id, conversation_id, schedule_id, scheduled_for_ms, opts)` | 6 个 receiver 模块 |
| Oban worker | `perform/1` + `unique` + `timeout` + `max_attempts` | Ingest、Check、Notebook、Portrait、Task reconcile |
| Loop event API | `POST` JSON 对象 + `Idempotency-Key` + `202` + `loop.ack` | `SalixWeb.LoopWebhook` / group-key 端点 |
| Composio webhook | v3 事件 JSON + URL secret + `202` + 三层限流 | `SalixWeb.ComposioWebhook` |

它们的共同点只有两个：都先落事实再返回 `202`；都有幂等键。除此之外，错误码、重试策略、容量上限、观测口径都不同。

### 6.2 新增一种触发机制要改哪些位置

以"再加一个外部事件源"为例，最小改动面：

1. **入口**：`salix_web/lib/salix_web/router.ex` 加路由；新模块做鉴权、限流、body 校验。
2. **事实落库**：要么复用 Oban（给 worker + unique），要么在 Postgres 加表/列（认领键必须唯一）。
3. **admission**：写清三条——谁有权限触发、每次最多做多少、预算从哪查。
4. **执行体**：决定是"追加 Conversation Message"还是"直接 `SalixAgent.deliver/3`"。这条选择决定可观测性、权限和去重语义（见 [05 §6](5_trigger_and_communication.md)）。
5. **唤醒**：如果走会话，必须经过 `ConversationServer -> ConversationActor`；如果走 Session，必须给 `source_message_id` 与 `role`。
6. **记录**：终局写在哪张表/哪个字段，供排障与重放。
7. **保留与清理**：像 `schedule_runs` 那样定保留期，否则会无限增长。

改动量最小的是接进现有 Oban 链（一个新 worker + 一个 enqueue 点）；最大的是新加一套时钟（需要自己的 lease、扫描、claim、补跑语义）。

### 6.3 成本与限制

- **四套排障口径。** 邮件看 `attention` 与 matter，Schedule 看 `schedule_runs.disposition`，Loop 看 `run_count` 与 `pending_events`，timer 看 marker。没有一张统一的"最近触发了什么"视图。
- **精度不可统一。** Schedule 30 秒、timer 5 秒、Oban 秒级、Loop 由程序决定。把它们合成一根管道，就等于在一个调度器里同时表达四种精度与三套所有权。
- **补跑语义必须逐机制记住。** interval 补一个、cron 跳过、Loop 只跑最近一次、timer 有 catch-up。写错一处就是重复打扰或永久漏掉。
- **跨机制没有事务。** 事件落库与投递成功是两个事实；任何"以为 202 就等于做完了"的假设都会出错。

---

## 7. 失败与恢复汇总

| 机制 | 崩溃点 | 结果 | 恢复 |
| --- | --- | --- | --- |
| Webhook | 落库前 | 事件丢失 | 15 分钟轮询 |
| Webhook | 落库后、响应前 | 上游重试 | `event_id` 去重 |
| Ingest | 读之后、写池子前 | 这次读作废 | 下次收集重读（读是观测，无副作用） |
| ProactiveCheck | 判断后、投递前 | item 仍 pending | 下次判断重来；matter 未建 |
| ProactiveCheck | 投递后、记账前 | matter 已建，item 仍 pending | 下次判断命中 `already_routed` → `routed_earlier` |
| Schedule | claim 后、dispatch 前 | claim 存在、无投递 | 下次扫描用同 occurrence 重投 |
| Schedule | dispatch 后、advance 前 | 可能重复投递 | receiver 必须按 `(id, scheduled_for)` 幂等 |
| Loop | 事件落库后、ACK 前 | 事件保留，Loop 可能 `failed` | 显式 resume 再给 15 分钟 |
| Loop | 进程崩溃 | checkpoint 恢复 | 每小时最多 3 次，超了 `failed` |
| Timer | 投递前 | marker 还在 | 下一轮（5 秒）或 catch-up |
| Timer | 投递后、清 marker 前 | 重复投递 | Session 按 `source_message_id` 去重 |

**统一边界**：所有机制都不承诺外部副作用恰好一次。它们承诺的是"这一次发生有一个稳定的身份，重复提交不会变成两条事实"。

---

## 8. 参考

- 权威契约：[`tasks-background-execution.md`](../../codes/Comma/docs/salix/tasks-background-execution.md)（Loop、Schedule、decide）、[`agent-runtime.md`](../../codes/Comma/docs/agent-runtime.md)（输入、压缩、等待）、[`conversation-owner-actor.md`](../../codes/Comma/docs/salix/conversation-owner-actor.md)（日志与投递）
- 代码：
  - Webhook：[`composio_webhook.ex`](../../codes/Comma/systems/apps/salix_web/lib/salix_web/composio_webhook.ex)、[`router.ex`](../../codes/Comma/systems/apps/salix_web/lib/salix_web/router.ex)
  - 邮件链：[`member_source_triggers.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/member_source_triggers.ex)、[`member_source_ingest.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/member_source_ingest.ex)、[`proactive_check.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/proactive_check.ex)、[`home_mail.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/home_mail.ex)
  - matter：[`mail_interaction.ex`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/mail_interaction.ex)
  - 模型输入：[`recommendation_renderer.ex`](../../codes/Comma/systems/apps/comma_web/lib/comma_web/recommendation_renderer.ex)
  - Schedule：[`schedules.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/schedules.ex)、[`task_schedules.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/task_schedules.ex)、[`salix_store/schedules.ex`](../../codes/Comma/systems/apps/salix_store/lib/salix_store/schedules.ex)、[`schedule_runs.ex`](../../codes/Comma/systems/apps/salix_store/lib/salix_store/schedule_runs.ex)
  - Heartbeat：[`salix_agent/schedules.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/schedules.ex)
  - Loop：[`loops.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops.ex)、[`loops/capabilities.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops/capabilities.ex)、[`loops/reconciler.ex`](../../codes/Comma/systems/apps/salix_agent/lib/salix_agent/loops/reconciler.ex)
  - Timer：[`salix_cluster/timers.ex`](../../codes/Comma/systems/apps/salix_cluster/lib/salix_cluster/timers.ex)、[`salix_store/timers.ex`](../../codes/Comma/systems/apps/salix_store/lib/salix_store/timers.ex)
- 相邻主题：[03｜Agent 间通信](3_agent_communication.md)、[05｜触发器与通信机制的关系](5_trigger_and_communication.md)

> 核对说明：Loop 配额与 Group advisory lock、Reconciler 分页、`Schedules.due/1` 的 heal 细节、`comma_recommendation` receiver 的内部投递未逐行核对；Composio 上游遇 429/503 是否真的重试属于外部行为。
