# 01｜Comma 架构拆解：产品控制面与 Salix 执行面

- 对象：Comma（源码 `../../codes/Comma/`，提交 `ddcdcc5b`，2026-10-20）。Comma 产品与 Salix 平台同属 `systems/` 一个 Elixir umbrella，随同一个 release 发布。
- 定位：面向个人的 Agent 产品。Comma 拥有用户、Workspace 与产品授权；执行能力来自共享平台 Salix，具体是 Agent/Session 运行、Conversation 与 Task、消息投递、调度和工具调用。
- 读法：先看系统边界和身份链，再看领域对象、数据所有权与权限，最后看容易混淆的地方。业务流程、Schedule/Loop 与主动关注拆在 [02｜业务流程与主动关注](2_flows_and_proactive.md)。
- 关联：一次 Chat turn（02 §1）、Task 委派与回报（02 §2）、三种时间驱动（02 §3）、新邮件与 matter（02 §4）、触发器设计（02 §5）、上下文拼装（02 §6）。
- 深挖：Agent 间通信 [03](3_agent_communication.md)、触发机制 [04](4_trigger_mechanisms.md)、触发器与通信的关系 [05](5_trigger_and_communication.md)。
- 前提：描述现有实现，不是目标架构。文中路径相对 `codes/Comma/`；`codes/` 只读。
- 流程图索引：组件依赖 1.3、身份链 2.1、数据归属 3.1；时序图均在 02。

---

## 1. 先认识 Comma 与 Salix

### 1.1 两个名词

- **Salix** 是 Comma 使用的共享 Agent 执行平台，负责 Agent/Session 运行、Conversation 与 Task 协作记录、消息投递、调度和工具调用。它不是 Comma 用户直接操作的另一个产品；Comma 负责用户、Workspace 和产品授权，再通过明确的边界调用 Salix。Salix 的多个模块虽有独立职责，但大多运行在同一个 Elixir umbrella/release 中。
- **Tenant** 是 Salix 的隔离范围；**Group** 是 Tenant 内的 Agent 工作范围。Comma 的标准 Workspace 记录当前对应的 Tenant 和 Group；Guest Workspace 共用 guest Tenant。Router、Task Agent、固定 Chat Conversation 和 Task 都在 Group 范围内协作，因此 Group 既不是 Agent 本身，也不是每个 Task 单独创建的容器。

可以先把关系理解为：`Comma User → Workspace → Salix Tenant → Group → Agents / Conversations / Tasks`。其中 Workspace 是产品侧的授权边界，Group 是 Salix 侧的 Agent 工作边界。

### 1.2 系统边界

Comma 不是一个独立的 Agent 服务。它由产品控制面和共享执行面组成：

- **Comma 控制面**负责 Comma 用户、Workspace、产品授权、客户端 API，以及把 Workspace 映射到 Salix 执行范围。
- **Salix 执行面**负责 Agent、Conversation、Task、运行时 Session、工具授权和外部能力调用。
- **外部 Provider** 提供模型、协作平台、邮箱、日历和计算环境等能力。

在 Comma 中，Workspace 是产品授权范围，并关联 Salix Tenant 与当前 Group；Group 承载 Agent 工作范围。Comma 用户不是 Salix Agent；Conversation、Task、Session 也不是同一个对象。

Comma 当前没有统一 Goal 实体。长期工作分别落在 Task Conversation、Schedule（含 heartbeat 行）、Background Loop 和主动关注来源状态等对象中；这些对象有不同的事实所有者与生命周期。三种"到点让 Agent 做事"的机制见 [02 §3](2_flows_and_proactive.md#3-没有用户消息时的三种驱动scheduleheartbeat-与-background-loop)；"收到新邮件怎么叫醒 Agent"见 [02 §4](2_flows_and_proactive.md#4-主动关注一封新邮件怎么叫醒-agent)。

产品 ID、UI projection 和 `source_refs` 都不替代服务端授权：进入 Salix 前，Comma 先验证当前用户对 Workspace/Group 的权限。

### 1.3 主要组件与依赖

```mermaid
flowchart TB
    subgraph clients[客户端]
        WEB[Comma Web]
        DESKTOP[Electron Main / Renderer]
        MOBILE[iOS / Android]
        SHARED["@comma/app 与 @comma/core"]
        WEB --> SHARED
        DESKTOP --> SHARED
        MOBILE --> SHARED
    end

    subgraph product[Comma 产品控制面]
        CW[comma_web<br/>HTTP API、鉴权、SSE]
        CC[comma_core<br/>用户、Workspace、Chat binding、产品流程]
        CW --> CC
    end

    subgraph salix[Salix 共享执行面]
        SW[salix_web<br/>Salix API、Provider/Connector ingress]
        IM[salix_im<br/>Conversation、Task、Participant、消息投递]
        AG[salix_agent<br/>Agent、Session、LLM、工具执行]
        CL[salix_cluster<br/>放置、调度、恢复]
        ST[salix_store<br/>持久化、CAS、搜索与运行记录]
        AD[能力适配器<br/>salix_llm / mcp / env / calendar / meet / media]
        SW --> IM
        SW --> AG
        IM --> AG
        AG --> AD
        CL --> AG
        CL --> ST
        IM --> ST
        AG --> ST
    end

    SHARED -->|HTTPS；Web Cookie / Electron Main bearer| CW
    CC -->|Comma.Salix 边界| IM

    subgraph data[主要存储]
        CPG[(Comma PostgreSQL<br/>账户、Workspace、产品 projection)]
        SPG[(Salix PostgreSQL<br/>Schedule、Loop、索引与协调数据)]
        S3[(S3-compatible<br/>Conversation、Message、Session、CAS 对象)]
        CH[(ClickHouse<br/>分析与消息搜索组件)]
        REDIS[(Redis<br/>短期认证与限流协调)]
    end
    CC --> CPG
    ST --> SPG
    ST --> S3
    ST --> CH
    CW --> REDIS

    subgraph external[外部系统]
        LLM[模型 Provider]
        COLLAB[Slack / Feishu / Telegram / 邮箱 / 日历等]
        COMPUTE[Station / Cloud VM / Compute Provider]
    end
    AD --> LLM
    AD --> COLLAB
    AD --> COMPUTE
    COLLAB -->|已验证回调或连接事件| SW
    COMPUTE <-->|受控运行时连接| AD
```

图中的组件是逻辑边界。多数 Elixir 模块和 OTP 应用同属 Comma Systems umbrella/release；不能把每个 `systems/apps` 子目录都当成独立微服务。部署位置以对应 release 配置为准。

### 1.4 模块职责

| 模块 | 主要职责 | 主要依赖 |
| --- | --- | --- |
| `comma_web` | Comma Web/Admin API、认证、SSE、产品入口编排 | `comma_core`、Salix 边界、产品存储 |
| `comma_core` | 用户与 Workspace、当前 Chat binding、产品授权和产品投影 | Ecto/PostgreSQL、Salix 客户端边界 |
| `salix_web` | Salix HTTP/API、Provider 与 Connector ingress、共享 API 授权入口 | `salix_im`、`salix_agent`、`salix_store` |
| `salix_im` | Conversation/Task 命令、消息日志、Participant、投递和 Provider 适配 | `salix_store`、Agent delivery port |
| `salix_agent` | Agent 与 Session 生命周期、上下文、LLM round、工具策略和授权 | `salix_llm`、工具/能力适配器、`salix_store` |
| `salix_cluster` | 分布式放置、Schedule 到期扫描、租约与恢复协调（Loop 的放置与恢复跟随 Agent lease，由 `salix_agent` 的 Reconciler 负责） | `salix_store`、Agent/IM owners |
| `salix_store` | S3-compatible 条件写、PostgreSQL 数据访问、CAS 与可重建索引 | S3、PostgreSQL、ClickHouse 等 |
| `salix_llm`、`salix_mcp`、`salix_env` 等 | 模型协议、MCP、设备/计算和其他 Provider 能力 | 对应外部系统 |
| `verified_kernel`（native） | 用 Lean 写的 Agent/Session 状态机：输入准入、对话状态、压缩决策、工具调用状态、provider 请求投影、每步做什么 | 由 `salix_agent` 通过 NIF 调用；I/O 全在 Elixir 宿主 |

产品代码通过 Salix seam 调用共享执行能力。Salix 不拥有 Comma 的用户身份和产品 RBAC；Comma 在进入 Salix 前先授权当前用户和 Workspace/Group。

### 1.5 代码组织

| 路径 | 角色 |
| --- | --- |
| `clients/` | Web、Electron、iOS/Android 共享前端包（`@comma/app`、`@comma/core`） |
| `systems/apps/comma_*` | Comma 产品应用：`comma_web`（API/SSE）、`comma_core`（账户/Workspace）、`comma_tui` 等 |
| `systems/apps/salix_*` | Salix 执行平台应用：`salix_web`、`salix_im`、`salix_agent`、`salix_cluster`、`salix_store` 及各能力适配器 |
| `systems/native/verified_kernel` | Lean 状态机与证明；编译为 NIF 供 `salix_agent` 调用 |
| `systems/native/spinfoam` | Background Loop 的 guest 运行时（加载并执行 Agent 编写的 ELF 程序） |
| `docs/architecture/` | `PRODUCT_MODEL.md`、`DOMAIN_CONCEPTS.md`、`landscape.c4`：产品模型、领域概念与 C4 模型 |
| `systems/mix.exs` | umbrella 的 OTP 应用与 release 定义 |

读代码的顺序：先看 `systems/apps/salix_im` 的 Conversation/Task，再看 `salix_agent` 的 Session 与工具，最后看 `salix_cluster`/`salix_store` 的调度与持久化。

---

## 2. 核心领域对象与身份关系

### 2.1 身份链

```text
Comma User（一个人）
└── Workspace（一个空间：有 owner；授权、计费、Drive 的边界）
    ├── 成员表：当前只在创建时写入 owner（角色值支持 owner/admin/member/viewer）
    └── Salix Tenant（隔离边界）+ 当前 Group（工作范围）
        ├── Router Agent ── canonical Router Runtime Session
        ├── Task Agent（内部 Worker role）
        ├── 固定 Router user_chat Conversation（Group 级，不是每人一份）
        └── 多个 agent_task Conversation
            ├── Conversation.status：Task lifecycle
            ├── Participants：发送/接收身份与投递配置
            └── Messages：有序、可见的协作记录
```

### 2.2 对象辨析

| 概念 | 是什么 | 不是什么 |
| --- | --- | --- |
| Comma User | 一个人的账号 | 不是 Agent，也不是 Group |
| Workspace | 一个空间；产品授权、计费、Drive 的边界。成员表存在，但当前代码只写 owner，没有邀请入口 | 不是 Salix Group |
| Salix Tenant | 隔离边界：数据、计费、配额按它分 | 不是"一个用户" |
| Salix Group | Tenant 里的一块工作范围：一组 Agent、它们的会话和任务、Group 级设置（Cloud VM 开关、默认模型、默认执行位置、Condensed Workspace、SSH 密钥、IFC 模式） | 不是"一个用户"，也不是"一个 Agent" |
| Agent | 干活的执行体（Router、Task agent 等） | 不是人 |

- 一个标准 Workspace 今天对应**一个 Tenant + 一个 Group**（`comma_workspaces.salix_group_id` 上有唯一索引）；guest Workspace 共用 guest Tenant，但有自己的 Group。
- **Group 里没有用户表。** Salix 不存 Comma 的账号与成员关系，Group 只认 Agent、Conversation、Participant。人是以 Conversation 的 participant 身份出现的，能不能进这个 Group 由 Comma 授权。
- Home Chat 是 Group 级的固定会话（`user_chat`），不是每人一份。文档口径是 Workspace 成员共用它；当前成员表通常只有 owner，所以实际上就是 owner 自己在用。
- 一个用户可以拥有多个 Workspace，也就对应多个 Group；反过来一个 Group 只属于一个 Workspace。
- 配额按 Group 算（例如 Loop 100 个/Group），是"整个 Workspace 共用"的上限，不按人头分。

### 2.3 Agent 角色

- **Router** 接收用户意图、判断是否委派、创建 Task、协调结果并负责 Task 状态流转。一个已配置 Group 使用一个当前 Router 和其 canonical Session。
- **Task Agent** 是 Group 级内部 Agent，代码 role 为 `worker`。每个 Task 有对应 Worker Participant/执行 Session。当前产品已退役由 Router 挑选和配置普通 Worker 的路径；新 Task 默认交给 Group 的 Task Agent。Salix 还支持隐藏的 `meeting` role，用于会议处理，不是通用 Task Worker。
- Task Agent 的固定 identity 记在 Group 的 `task_agent_id`。Comma 既有的 Workspace Worker 可在迁移/初始化时被 Salix 接管为 Task Agent；它不是每个 Task 新建一个 Agent identity。Task 仍可有各自 Session 或运行在 Station/Cloud VM。

### 2.4 Conversation、Participant 与 Session

- **Conversation** 是用户/Agent 协作消息的持久化边界。Comma 的 Assistant Chat 复用 Group 的固定 `user_chat` Conversation；一个 Task 是 `kind: agent_task` 的 Conversation。
- **Participant** 是 Conversation 里的"席位"，回答"谁该收到消息"，不是发送者。ID 形如 `ptp1_...`，一条记录包含：
  - `actor_type`：`agent` / `user` / `provider` / `system`；
  - `agent_id` 或 `user_id`；
  - `role_label`：`router`、`worker`、`delegator`、`triager`、`telegram_topic` 等；
  - `state`：`active` / `inactive`；
  - `notification_filter`：`messages` 取 `all` / `mentioned` / `none`，另有 `statuses`；
  - `payload`：Worker 的 `session_id`、`session_model`、`runs_on`；
  - 投递状态：Provider 消费用 `delivery_log_cursor_seq`，另有 `delivery_cursor_seq`、receipt 和重试状态；Agent 的消费进度不在 Participant 上，而在 Runtime Session 的 `conversation_sources`。

  Message 上单独保存 sender（`actor_type` / `agent_id`）。投递时先用 `delivery_filter.participant_ids` 收窄候选，再排除发送者、非 active、`notification_filter.messages: "none"`，最后按 `mentions` 过滤。一个 Task 通常有 worker（执行者）和 delegator（发起它的 Router）两个 Agent Participant；Home 有 Router 和用户 Participant。
- **Runtime Session** 是某个 Agent 的模型、工具、等待和执行上下文。它与可见 Conversation 历史分开保存。Session 结束不代表 Task 完成。
- **Task 状态**只由 Conversation 的 `status` 持有。Worker 的 Session 运行状态、`activity_status`、milestone Activity 和 Task 生命周期不是同一状态。

---

## 3. 主要数据格式与存储

### 3.1 数据所有权与存储介质

| 数据 | 权威存储 | 说明 |
| --- | --- | --- |
| Comma User、Workspace、产品登录与授权关系 | Comma PostgreSQL / Ecto | `comma_core` 拥有产品身份和产品授权；Workspace 映射 Salix Tenant/Group/Router |
| Agent/Group 配置和执行控制记录 | Salix 控制记录与配置存储（依实体而异） | 不等同 Comma Workspace 表；产品通过显式 seam 调用 Salix |
| Conversation metadata、Message slots、Participant records、tombstones | S3-compatible canonical store | 不同记录分集合/分段存；Conversation 是 Task 事实权威 |
| Internal Runtime Session history/state、inbox、lease/CAS 对象 | S3-compatible execution store | Session transcript 与可见 Conversation transcript 分离；使用 revision/CAS 与 owner fencing |
| Schedule / Schedule Run、Background Loop / Loop ACK | Salix PostgreSQL | Schedule 定义与 occurrence 分开；Loop checkpoint/pending event 与 Loop row 同属 Loop 生命周期 |
| Task search 与 Activity/UI 索引 | PostgreSQL/S3 上的可重建 projection | 便于查找和展示，不是 Conversation/Task 状态权威 |
| Message Search 与分析 | ClickHouse + PostgreSQL publication/intent 状态 | 搜索/分析投影不能替代 canonical Message |
| Recommendation profile/run/snapshot、Member Source Items | Comma PostgreSQL | Member×Workspace 产品侧投影；不是 Task Conversation 或 Goal |
| 登录挑战、分布式限流等短期协调数据 | Redis | 不作为业务历史或 Task 生命周期来源 |

存储物理位置可能依部署配置组合；逻辑 owner 与物理数据库/Pod 不等价。详见 [Storage and search](../../codes/Comma/docs/storage-search.md) 与架构模型 [`landscape.c4`](../../codes/Comma/docs/architecture/model/landscape.c4)。

### 3.2 Task 是 Conversation，不是 SQL Task 表

示意 Conversation metadata（字段会因来源、Task 类型而有差异）：

```json
{
  "agent_group_id": "grp_...",
  "conversation_id": "cnv1_...",
  "kind": "agent_task",
  "title": "整理巴黎行程",
  "status": "active",
  "created_by_agent_id": "agt_router",
  "task_worker_agent_id": "agt_group_task",
  "owner_user_id": "usr_...",
  "source_refs": {
    "parent_conversation_id": "cnv1_home...",
    "parent_message_id": "msg_..."
  },
  "created_at": 1793000000000,
  "updated_at": 1793000000000
}
```

`conversation_id` 是 Task identity；`status` 是生命周期事实。`source_refs` 保存来源关联，**不授予访问原会话或外部来源的权限**。Schedule/Loop 的完整状态不嵌进 Task JSON。

### 3.3 Participant 与 Message

Participant 是独立记录，概略示例：

```json
{
  "participant_id": "ptp_...",
  "conversation_id": "cnv1_...",
  "actor_type": "agent",
  "agent_id": "agt_group_task",
  "role_label": "worker",
  "state": "active",
  "notification_filter": {
    "messages": "all",
    "statuses": "none"
  },
  "payload": { "session_id": "ses_..." }
}
```

Message 保存有序事实、发送者、结构化内容与可选投递/回复信息：

```json
{
  "message_id": "msg_...",
  "seq": 4,
  "participant_id": "ptp_worker...",
  "actor_type": "agent",
  "agent_id": "agt_group_task",
  "kind": "message",
  "content": [
    { "type": "milestone", "title": "比较了三家航班价格" },
    { "type": "text", "text": "航班候选已整理，接下来需要确认预算。" }
  ],
  "metadata": {},
  "created_at": 1793000000000
}
```

一个 milestone 是 Message 的 content block：仅标题，最多 20 个/Message，标题 1–80 个字符。只追加、不带步骤状态。客户端从 Message history 派生 Task Activity；Activity 不是另一份 canonical Task 记录。只有 milestone 的 Message 默认不通知 Participant，也不出现在普通 transcript。

Activity 的简化客户端投影示例：

```json
{
  "groups": [
    {
      "request": { "kind": "brief", "text": "" },
      "entries": [
        {
          "title": "比较了三家航班价格",
          "at": 1793000000000,
          "messageId": "msg_..."
        }
      ]
    }
  ]
}
```

### 3.4 Schedule、Heartbeat 与 Loop 的数据轮廓

Schedule 的 Postgres row 主要列包括 `id`、`receiver`、`agent_id`、`session_id`、`prompt`、`payload`、`interval_minutes`、`cron`、`timezone`、`run_at`、`status`、`kind`、`last_run` 和 `next_fire_at`；历史/扩展字段保留在 `attrs` JSONB。Occurrence 在 `schedule_runs`，以 `schedule_id + scheduled_for_ms` 唯一认领，`disposition` 记录这次 occurrence 的终局（`dispatch` / `skipped_stale` / `undeliverable`）。调度与失败语义见 [02 §3](2_flows_and_proactive.md#3-没有用户消息时的三种驱动scheduleheartbeat-与-background-loop)。

Heartbeat 不单独建表，就是同表里 `kind: "heartbeat"` 的一行。它的额外字段（`cron_expr`、`last_result`、`last_title`、`last_summary`、`last_error`、`last_surface_*`）都在 `attrs` 里；`cron_expr` 只用于展示，真实周期是 `interval_minutes`：

```json
{
  "id": "sch1_...",
  "kind": "heartbeat",
  "agent_id": "agt_router",
  "receiver": "agent",
  "prompt": "",
  "interval_minutes": 720,
  "cron_expr": "0 */12 * * *",
  "timezone": "UTC",
  "status": "active",
  "last_run": null,
  "next_fire_at": 1793028800000
}
```

Loop 的 Postgres row 字段包含 `id`、`tenant_id`、`group_id`、`agent_id`、`session_id`、可选 `task_conversation_id`、`trigger`、`max_runs`、`ends_at`、`stop_condition`、`run_count`、`next_run_at`、`status`、`elf_path`、`elf_sha256`、`config`、`checkpoint`、`pending_events`、`incarnation` 和 IFC 信息。示例仅表示形状：

```json
{
  "id": "loop_...",
  "group_id": "grp_...",
  "agent_id": "agt_group_task",
  "session_id": "ses_...",
  "task_conversation_id": "cnv1_...",
  "trigger": { "every_minutes": 60 },
  "max_runs": 5,
  "run_count": 1,
  "status": "active",
  "elf_path": "/loops/watch-pr.elf",
  "elf_sha256": "...",
  "config": {},
  "checkpoint": {},
  "pending_events": {}
}
```

ELF 字节保存在 Agent VFS，row 只记录路径与 hash；每次加载检查 hash。`checkpoint` 和 `pending_events` 是 Loop 自己的运行状态，不是 Task Message 历史；`run_count`/`next_run_at` 也只服务于 Loop 自己的生命周期。

---

## 4. 权限、事实所有权与可靠性

### 4.1 权限边界

- Comma 产品 API 先验证 User 对 Workspace/Group 的权限；产品 ID、UI projection 和 `source_refs` 都不替代服务端授权。
- Salix ToolPolicy 决定某角色可以调用哪些工具；IFC（信息流控制）和每个 Provider operation 在执行时检查来源、受众、工具和目标。
- Task 的 `content` 是工作指令，不是访问凭证。外部事件 payload 是数据，不可增加 Agent 权限或授权发送目标。
- Worker 的 Task audience 与 Router Home audience 分开；需要把结果返回 Home/Slack 等目标时，Router 按当前来源和工具授权显式完成交付。

### 4.2 单写者、去重与故障恢复

- `ConversationServer` 路由到精确的 `ConversationActor`；Actor 串行化 Conversation metadata、Message append 与 Participant membership 变更。对应 Store 只由 owner 调用。
- Participant 有独立 owner，负责自己的投递游标、Provider receipt、重试与状态。Agent Message 则通过 durable Conversation source/cursor admission 到 Session。
- Agent Session owner 以 revision/CAS 持久提交；分布式 placement 只选择运行节点，S3 epoch/ETag/CAS fence 才阻止旧 owner 写入。
- Schedule occurrence、Loop event、Task create 和可见发送分别有去重 identity/receipt；这能约束重复提交，但不能保证外部 Provider side effect 恰好一次。
- 许多投递提示是可恢复通知。消息或事件先持久化，再投递/唤醒；storage unavailable、owner 移动和 provider ambiguity 都必须显式失败或有界重试，不能把读失败当成空历史。

---

## 5. 架构上容易混淆的地方

| 容易混为一谈 | 实际关系 |
| --- | --- |
| Comma Workspace 与 Agent Workspace/VFS | 前者是产品授权与执行范围；后者是单个 Agent 的文件系统。 |
| Conversation 与 Runtime Session | 前者是可见协作事实；后者是模型/工具运行上下文。二者独立持久化。 |
| Task 与 Session | Task 是 `agent_task` Conversation；一个 Task 可跨多个 Session/执行活动，Session 结束不完成 Task。 |
| Worker Agent 与 Task Agent | 当前 Comma 新 Task 由 Group 内部 Task Agent 承接；它的代码 role 是 `worker`。独立 Worker 管理路径已退役。 |
| Message sender 与 Participant | sender 标在 Message 上；Participant 是 Conversation 中的投递/订阅目标。 |
| Message 与 milestone | milestone 是 Agent Message 的 content block，不是单独子任务/状态。 |
| Task Activity 与 `activity_status` | Task Activity 是从 milestone/history 派生的展示时间线；`activity_status`/Session Activity 表示运行活动。 |
| Schedule 与 Loop | Schedule 记录时间触发和 occurrence；Loop 记录 Agent 程序、checkpoint、事件与运行生命周期。 |
| Schedule/Heartbeat 与 Loop | 不是上下游：三者各走各的，只在"往 Session 塞一条输入"时汇合；Loop 不是 Schedule 的执行器。 |
| Heartbeat 与 Schedule | Heartbeat 不是独立机制，就是 `kind: "heartbeat"` 的一条 Schedule 行；它是 Agent 级、session-less 的周期提示。 |
| Heartbeat 与 Connector/Runner/SSE heartbeat | 后者都是连接或机器存活信号，不产生 Agent 输入，不占 Schedule 行。 |
| Loop 与 Session | Loop 不是 Session：它没有 transcript，只靠 `agent.notify` 把一条输入投进 Session；Loop 自己的状态在 row 的 checkpoint 里。 |
| Comma User / Workspace / Group | 三层不同的东西：人是账号，Workspace 是带成员的空间，Group 是这个空间在 Salix 里的工作范围；Group 里没有用户表。 |
| Provider 成功与业务完成 | Provider API 成功、Message 已记录、Task 已完成、用户已接受是不同事实。 |
| 提醒/推荐与 Task | Routine/Recommendation 常生成待办线索或草稿，不一定创建 Task；用户发送或 Router 明确委派后才进入相应流程。 |

---

## 6. 关键取舍

| 取舍 | 选择 | 代价 |
| --- | --- | --- |
| 产品面与执行面 | Comma 管用户与授权，Salix 管执行，通过显式 seam 调用 | 两套 ID 与状态投影要对齐；Salix 不认识 Comma 成员关系 |
| Task 的表示 | 用 `agent_task` Conversation，而不是独立 Task 表 | 单一事实源和消息模型复用；复杂查询依赖可重建 projection |
| 可见历史与运行上下文 | Conversation 与 Runtime Session 分开持久化 | 两套历史要靠 cursor 和投递语义对齐，读失败不能当空历史 |
| 触发器 | Schedule、Loop、事件、Oban 各管一种时钟与失败语义 | 排障要跨四套机制，没有统一调度视图（02 §5） |
| 事实与唤醒的顺序 | 先落事实，再投递/唤醒 | 多一次写和读，换来崩溃后可从事实恢复 |
| Background Loop | 把周期性判断写成 guest 程序，平台只负责放置与恢复 | 程序正确性由 Agent 承担；能力面是闭集，写工具不在内 |
| 主动关注的状态 | matter 由代码状态机维护，不是模型自由写 | 幂等、可限额、可审计；只能按固定 action 流转 |

---

## 7. 参考资料与 TODO

- 架构层次与概念：[`PRODUCT_MODEL.md`](../../codes/Comma/docs/architecture/PRODUCT_MODEL.md)、[`DOMAIN_CONCEPTS.md`](../../codes/Comma/docs/architecture/DOMAIN_CONCEPTS.md)、[`landscape.c4`](../../codes/Comma/docs/architecture/model/landscape.c4)
- Agent Runtime 与存储：[`agent-runtime.md`](../../codes/Comma/docs/agent-runtime.md)、[`storage-search.md`](../../codes/Comma/docs/storage-search.md)
- Conversation ownership：[`conversation-owner-actor.md`](../../codes/Comma/docs/salix/conversation-owner-actor.md)、[`ConversationActor`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_actor.ex)、[`ConversationServer`](../../codes/Comma/systems/apps/salix_im/lib/salix_im/conversation_server.ex)
- 业务流程、Schedule/Loop、主动关注与上下文：见 [02｜业务流程与主动关注](2_flows_and_proactive.md)

### TODO（后续可拆分的深挖方向）

- [ ] `verified_kernel`：Lean 状态机如何做输入准入、压缩决策和 provider 请求投影
- [ ] `salix_store`：S3 条件写、CAS fence 与 ClickHouse 搜索投影的可重建流程
- [ ] Station / Cloud VM 的 Task 执行通道（`SalixWeb.StationTasks` 与设备侧协议）
- [ ] 前端 `@comma/app`：SSE/会话投影、乐观更新与断线恢复
- [ ] 成员表与邀请入口的现状（当前只写 owner）
- [ ] 与 OpenClaw、OpenHuman 的 proactive 机制对比（放 [`proactive-agent.md`](../../proactive-agent.md)）
