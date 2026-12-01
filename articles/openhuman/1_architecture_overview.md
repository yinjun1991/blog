# 01｜OpenHuman 架构拆解

- 对象：OpenHuman `0.64.18`（源码 `../../codes/openhuman/`，提交 `5be548452f`）
- 定位：桌面 AI Agent harness。一个 React + Tauri v2 外壳，把 Rust 写的 agent 内核跑在同一个进程里，通过 loopback HTTP 暴露 JSON-RPC。
- 读法：先看进程拓扑和分层，再看内核协议和一次 turn 的完整链路，最后看数据模型与扩展边界。文中所有路径相对 `codes/openhuman/`。
- 关联：主动式设计（事项跟进、外部事件、多 agent）单独拆在 [02｜主动式 Agent](2_proactive_agent.md)。
- 深挖：子 Agent 通信 [03](3_agent_communication.md)、外部事件与定时器 [04](4_trigger_mechanisms.md)、触发器与通信的关系 [05](5_trigger_and_communication.md)。
- 流程图索引：启动 3.3、模块关系 3.5、流程总表 3.6、RPC 4.3/4.5、turn 6.1、工具与审批 6.3、会话恢复 6.6；外部事件与子 agent 生命周期在 02 文档。

---

## 1. 它到底是个什么东西

一句话：**OpenHuman = 一个 Rust agent runtime（core）+ 若干宿主（desktop / CLI / TUI / 库）+ 一层可选的 TinyHumans 云服务适配**。

三个容易误解的点，先澄清：

1. **core 不是 sidecar**。桌面端没有独立的核心进程，core 是 Tauri 进程里的一个 tokio task。`app/package.json` 里的 `core:stage` 是保留的空脚本，明确写了 "sidecar removed"。
2. **前后端之间不走 Tauri IPC 跑业务**。业务调用是 renderer 直接 `fetch http://127.0.0.1:<port>/rpc`；Tauri IPC 只负责窗口、系统集成、文件选择、更新，以及非 loopback 时的 HTTP 中继。
3. **core 完全不知道 TinyHumans 的存在**。后端地址、鉴权、托管 RPC 代理全在 `openhuman-tinyhumans` 这一层，通过泛型 registry 注入 core。没有它，core 照样能跑 agent，只是所有托管能力回 `BACKEND_UNAVAILABLE:`。

这套边界的直接收益是：同一份 core 可以被桌面壳、CLI、TUI、第三方库、SaaS 网关复用，而"联网"只是可选项。

### 1.1 设计约束（决定了后面所有结构）

| 约束 | 具体表现 |
|---|---|
| 单进程多 agent | 一个 runtime 里可创建任意多个 agent；每个 agent 是 `CoreContext::derive_with` 派生的子上下文，不是新进程 |
| 前缀缓存优先 | 系统提示词只在首轮构建，续聊逐字节复用；transcript 只能追加；压缩是唯一允许改中间的操作 |
| 传输无关 | 业务能力统一声明为 controller，HTTP、Socket.IO、CLI、MCP、库调用共用同一份 schema 和 dispatch |
| 托管可选 | core 只依赖 port 和泛型 registry；hosted 实现全部在 `openhuman-tinyhumans` |
| 实现归属清晰 | agent loop、工具协议、存储驱动在 `vendor/tiny*`；OpenHuman 只保留宿主适配和产品策略 |

---

## 2. 仓库拓扑与 crate 分层

### 2.1 目录

| 路径 | 角色 | 规模（非测试行数） |
|---|---|---|
| `app/src/` | React 19 + Vite 前端 | ~262k TS/TSX |
| `crates/openhuman-app/` | Tauri v2 桌面宿主，独立 Cargo workspace | 薄壳 |
| `crates/openhuman-core/` | 业务域 + 内核（controller / dispatch / bus / runtime） | ~354k Rust |
| `crates/openhuman-embed/` | 库门面：`Runtime` / `RuntimeBuilder` / `Agent` | 适配层 |
| `crates/openhuman-tinyhumans/` | 唯一允许依赖 `tinyhumans-sdk` 的 crate；传输、托管代理、登录态 | 托管层 |
| `crates/openhuman-rpc/` | JSON-RPC 2.0 服务端与客户端、Socket.IO、`host::{cli,desktop,tui}` | 传输层 |
| `crates/openhuman-cli/` | `openhuman-core` 二进制、运维 bin、根测试 target | 入口 |
| `crates/openhuman-tui/` | ratatui 终端前端 | 入口 |
| `vendor/tiny*` | git submodule：引擎与模块实现 | 独立仓库 |

### 2.2 严格单向链

```text
openhuman-app      openhuman-cli      openhuman-tui
（桌面壳）           （openhuman-core）  （终端）
      \                  |                 /
       +-----------------+----------------+
                         v
                  openhuman-rpc          host::*、JSON-RPC server/client、
                         |                 session store
                         v
                openhuman-tinyhumans      SDK transport、托管 RPC 代理、
                         |                 登录态
                         v
                   openhuman-embed       Runtime/RuntimeBuilder、process、
                         |                各领域 facade
                         v
                   openhuman-core        域、registry、port
```

规则由 `scripts/ci/check-crate-chain.mjs` 强制：每个 crate 的**普通依赖**只能指向下一层；三个宿主只能出现 `openhuman-rpc`，且 `src/` 里不允许出现 `__host`、`core_host`、`openhuman_core::`。测试依赖豁免，所以根目录的 `tests/` 仍能直接摸到 core。

这个形状不是为了好看，而是为了让 `openhuman-core` 保持零宿主知识：它不知道 Tauri、HTTP server、登录、云服务，因此能被任何宿主嵌入。

### 2.3 feature gate 是一条纵向契约

每个域在 core 里是 `#[cfg(feature = "...")]` 编译的。桌面壳用 `default-features = false` + 显式 feature 列表（`crates/openhuman-app/Cargo.toml`），所以**任何一层漏转发一个 gate，功能会静默消失**：编译通过、测试通过，运行时那个 namespace 直接 "unknown method"。

因此有：
- `scripts/ci/product-features.txt` 定义"产品实际要发的 gate"；
- `scripts/ci/check-feature-forwarding.mjs` 校验 core → embed → tinyhumans → rpc → 宿主逐层转发；
- 编译期断言，例如 `VOICE_COMPILED_IN`、`HTTP_SERVER_COMPILED_IN`：desktop 壳少了对应 gate 直接编译失败。

这是整个仓库里最值得抄的一条工程实践：**用编译期断言兜住"静默降级"**。

### 2.4 核心模块与代码位置

| 层 | 模块 | 职责 | 关键代码 |
|---|---|---|---|
| 桌面宿主 | `openhuman-app` | 窗口/托盘/更新/权限、内嵌 core 生命周期、RPC bearer | [core_process.rs:141](../../codes/openhuman/crates/openhuman-app/src/core_process.rs#L141)（`ensure_running`）、[lib.rs:2749](../../codes/openhuman/crates/openhuman-app/src/lib.rs#L2749)（`generate_handler!`） |
| 宿主启动 | `openhuman-rpc::host` | `desktop`/`cli`/`tui` 三条构建路径；连接 TinyHumans | [host.rs](../../codes/openhuman/crates/openhuman-rpc/src/host.rs)、[serve.rs:26](../../codes/openhuman/crates/openhuman-rpc/src/server/serve.rs#L26) |
| HTTP 与实时 | `openhuman-rpc::server` | axum 路由、鉴权、SSE、Socket.IO、SaaS 网关 | [http/mod.rs:44](../../codes/openhuman/crates/openhuman-rpc/src/server/http/mod.rs#L44)、[rpc_handler.rs:35](../../codes/openhuman/crates/openhuman-rpc/src/server/http/rpc_handler.rs#L35)、[socketio.rs:584](../../codes/openhuman/crates/openhuman-rpc/src/server/socketio.rs#L584) |
| RPC 客户端 | `openhuman-rpc::client` + 前端 | 信封、bearer、30s 超时、mixed-content 中继 | [envelope.rs:96](../../codes/openhuman/crates/openhuman-rpc/src/envelope.rs#L96)、[coreRpcClient.ts:763](../../codes/openhuman/app/src/services/coreRpcClient.ts#L763) |
| 内核契约 | `openhuman-core::core` | `ControllerSchema`、注册表、dispatch、`Outcome` | [all.rs:286](../../codes/openhuman/crates/openhuman-core/src/core/all.rs#L286)、[invoke.rs:31](../../codes/openhuman/crates/openhuman-core/src/core/invoke.rs#L31)、[outcome.rs:97](../../codes/openhuman/crates/openhuman-core/src/core/outcome.rs#L97) |
| 运行时 | `core::runtime` | `CoreBuilder`/`CoreRuntime`/`CoreContext`/`DomainSet` | [builder.rs](../../codes/openhuman/crates/openhuman-core/src/core/runtime/builder.rs)、[context.rs](../../codes/openhuman/crates/openhuman-core/src/core/runtime/context.rs) |
| 事件总线 | `core::bus` + `core::events` | `BUS` 单例、事件目录、native 调用 | [bus.rs:108](../../codes/openhuman/crates/openhuman-core/src/core/bus.rs#L108)、[events.rs:38](../../codes/openhuman/crates/openhuman-core/src/core/events.rs#L38) |
| Agent 宿主 | `agent::session_host` | 会话恢复、prompt 拼装、工具装配、turn 生命周期 | [runtime_session_turn.rs:24](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_turn.rs#L24)、[prelude.rs:256](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prelude.rs#L256) |
| 引擎适配 | `agent::tinyagents` | `TurnSpec::run`、middleware 栈、state block、预算 | [tinyagents/mod.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/mod.rs)、[state_block.rs:42](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/state_block.rs#L42)、[middleware.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware.rs) |
| 对话入口 | `web_chat` | `start_chat`、`run_chat_task`、进度桥、事件投影 | [start_chat.rs:141](../../codes/openhuman/crates/openhuman-core/src/web_chat/ops/start_chat.rs#L141)、[run_task.rs:27](../../codes/openhuman/crates/openhuman-core/src/web_chat/run_task.rs#L27)、[progress_bridge_spawn.rs:7](../../codes/openhuman/crates/openhuman-core/src/web_chat/progress_bridge_spawn.rs#L7) |
| 工具 | `tools` | 工具注册、规则匹配、执行策略 | [ops.rs:73](../../codes/openhuman/crates/openhuman-core/src/tools/ops.rs#L73)、[rules/](../../codes/openhuman/crates/openhuman-core/src/tools/rules/) |
| 记忆 | `memory` + `vendor/tinymemory` | 引擎绑定、turn 前后 hook、`memory` 工具 | [hooks.rs:222](../../codes/openhuman/crates/openhuman-core/src/memory/lifecycle/hooks.rs#L222)、[memory_pack.rs:30](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/memory_pack.rs#L30) |
| 存储 | `storage` + `vendor/tinystoragedrivers` | URL/scope/collection、session store | [mod.rs:364](../../codes/openhuman/crates/openhuman-core/src/storage/mod.rs#L364)、[schema.rs](../../codes/openhuman/crates/openhuman-core/src/storage/schema.rs) |
| 安全 | `security` | 策略、审批、凭据、日志脱敏 | [enforcement.rs:101](../../codes/openhuman/crates/openhuman-core/src/security/policy/enforcement.rs#L101)、[approval/gate.rs](../../codes/openhuman/crates/openhuman-core/src/security/approval/gate.rs) |
| 托管层 | `openhuman-tinyhumans` | SDK transport、hosted 代理、登录态 | [lib.rs](../../codes/openhuman/crates/openhuman-tinyhumans/src/lib.rs)、[register.rs](../../codes/openhuman/crates/openhuman-tinyhumans/src/register.rs)、[transport/port.rs](../../codes/openhuman/crates/openhuman-tinyhumans/src/transport/port.rs) |
| 可加载模块 | `modules` + `vendor/tinybus` | 下载/校验/准入/挂载/调用 | [modules/README.md](../../codes/openhuman/crates/openhuman-core/src/modules/README.md) |
| 前端 | `app/src` | provider 链、Redux、RPC/socket 客户端 | [CoreStateProvider.tsx](../../codes/openhuman/app/src/providers/CoreStateProvider.tsx)、[ChatRuntimeProvider.tsx](../../codes/openhuman/app/src/providers/ChatRuntimeProvider.tsx)、[coreRpcClient.ts](../../codes/openhuman/app/src/services/coreRpcClient.ts) |

表中行就是读代码的顺序：先看宿主和传输，再看 `core/` 的契约，最后进各业务域。

### 2.5 core 业务域分工

业务域都在 `crates/openhuman-core/src/<domain>/` 下，内部文件形状固定（`schemas.rs` → `ops.rs` → `store.rs`），见 5.1。分工：

| 域 | 负责 | 主要入口 |
|---|---|---|
| `agent/` | turn 宿主、prompt 装配、subagent、triage、state block | 经 `web_chat` / `channels` / `cron` 进入，自身不注册 RPC |
| `agent_runs/` | 运行账本、triage RPC、子 agent 控制 | `agent.*`、`subagent.*` |
| `agent_registry/` | 内置/自定义 agent 定义、启停、工具可见性 | `agent_registry.*` |
| `web_chat/` | 应用内聊天 turn 执行、`WebChannelEvent` 投影 | `channel.web_*` |
| `threads/` | 消息日志、turn 快照、transcript 投影、token 用量 | `threads.*` |
| `tools/` | 工具注册、规则、执行策略、工具注册表 | `tools.*`、`tool_registry.*` |
| `memory/` | 引擎绑定、turn 前后生命周期、`memory` 工具 | `memory.*`、`learnings.*` |
| `inference/` | provider registry、模型路由、`ChatModel` 构造 | `inference.*`、`embeddings.*`、`tokenjuice.*` |
| `security/` | 策略、审批、凭据、设备配对、脱敏 | `auth.*`、`approval.*`、`devices.*` |
| `storage/` | 后端安装、scope、collection、会话存储 | `storage.*`、`session_import.*` |
| `channels/` | 渠道配置、模块 runtime、入站路由 | `channel.*` |
| `cron/` | 定时任务、shell/agent/flow 三类执行 | `cron.*` |
| `flows/` | 工作流定义、触发、运行、审批恢复 | `flows.*` |
| `integrations/` | Composio、task sources、Gmail、连接身份 | `composio.*`、`task_sources.*` |
| `modules/` | 可加载模块的下载、准入、挂载、调用 | `modules.*` |
| `profiles/` | SaaS profile、租约、归属、网关 | `profiles.*` |

域之间的协作有三条路：直接的 Rust 函数调用（最常见，如 `web_chat` 调 `agent` 的 session host）、`BUS.native()`（携带 trait object/channel 的跨域请求）、port（宿主向下注入）。边界不在"能不能 use"，而在**规则只有 owner 一份**：调用方用被调方的公开函数，不复制它的业务规则。

---

## 3. 运行时拓扑：进程、任务与端口

### 3.1 一张图

```mermaid
flowchart TB
    subgraph Desktop["OpenHuman 进程 Tauri"]
        direction TB
        UI["Renderer<br/>React + Redux + socket.io client"]
        SHELL["Tauri 壳<br/>窗口/托盘/深链/更新/文件选择"]
        CORE["openhuman-core<br/>tokio task"]
        STORE[("Storage<br/>默认 sqlite 在 workspace 下")]
        MOD["TinyBus 模块<br/>cdylib：docs/voice/wallet/mcp/..."]
        UI -->|"HTTP JSON-RPC + Socket.IO<br/>127.0.0.1 port + bearer"| CORE
        UI -->|"Tauri IPC：窗口、token、文件、更新"| SHELL
        SHELL -->|"host::desktop"| CORE
        CORE --> STORE
        CORE <-->|"进程内 bus 调用"| MOD
    end
    CORE <-->|"HTTPS：推理 / 集成 / 搜索 / 语音 / 托管 memory"| BACKEND["TinyHumans 后端"]
    CORE <-->|"HTTPS"| THIRD["第三方 API<br/>BYOK provider、MCP server、渠道"]
```

### 3.2 一个进程只有一个 embed runtime

`openhuman_embed::Runtime` 是进程级单例槽位（`RuntimeBuilder::build()` 负责 claim）。所有宿主都遵守这条：

- 桌面壳重启内嵌 server 时，`CoreProcessHandle` 必须等旧 task 及其 runtime drop 之后，才 spawn 新的；
- CLI/TUI 也一样，`openhuman_rpc::host::*` 把"连接 TinyHumans + 构建 embed runtime"收口到一处。

原因：runtime 持有全局状态（feature 集、服务集、后端 URL、API key、storage 槽、session store、master key）。两个 runtime 并存会互相覆盖。

### 3.3 启动时序

```mermaid
sequenceDiagram
    autonumber
    participant U as 用户
    participant T as Tauri 壳
    participant C as core task
    participant F as Renderer
    participant B as TinyHumans 后端

    U->>T: 启动应用
    T->>T: 生成 256-bit bearer，仅内存
    T->>C: spawn host::desktop
    C->>C: 连接 TinyHumans 传输层 + 注册托管 controller 扩展
    C->>C: 安装 storage / session store
    C->>C: RuntimeBuilder::build() → serve(router)
    C->>B: 可选：恢复会话、拉配置
    C-->>T: ready 信号，带实际端口
    T-->>F: core_rpc_url / core_rpc_token
    F->>C: POST /rpc app_state_snapshot
    C-->>F: 登录态、onboarding、服务状态
    F->>C: Socket.IO 握手 auth.token
    C-->>F: ready + 后续 chat 事件
```

几个细节值得留意：

- **bearer 不落环境变量**。只有进程内生成的一份，经 `DesktopOptions.rpc_token` 传入 server，避免出现在 `/proc/<pid>/environ` 或 `ps eww`。
- **端口选择有策略**：桌面端若发现端口被另一个 OpenHuman core 占着，会先探测 `GET /` 确认身份，再接管（terminate 旧监听）；如果占端口的是别的东西，直接报冲突而不是盲连。headless `serve` 则退到下一个空闲端口。
- **就绪是显式的**：`serve` 先跑 `start_services()`（含启动迁移），完成后再发 ready 信号；所以 renderer 拿到 URL 时，schema 和 storage 已经可用。

代码位置：[core_process.rs:141](../../codes/openhuman/crates/openhuman-app/src/core_process.rs#L141)、[serve.rs:26](../../codes/openhuman/crates/openhuman-rpc/src/server/serve.rs#L26)、[core/auth.rs](../../codes/openhuman/crates/openhuman-core/src/core/auth.rs)、[server/auth.rs](../../codes/openhuman/crates/openhuman-rpc/src/server/auth.rs)。

### 3.4 四种宿主形态

| 宿主 | 入口 | 形态 | 特点 |
|---|---|---|---|
| 桌面 | `host::desktop` | 进程内 task | 固定 bearer、端口接管、`ServiceSet::desktop()`、Socket.IO |
| CLI / server | `host::cli` → `openhuman-core run\|serve` | 独立进程 | `OPENHUMAN_CORE_TOKEN` 或 `core.token` 文件；支持 `--jsonrpc-only`、`--headless-api`、`--mode saas` |
| MCP server | `openhuman-core mcp` | stdio | 对 Claude Desktop / Cursor / Zed 暴露同一套工具 |
| 库 / TUI | `RuntimeBuilder` / `host::tui` | 嵌入 | 无 HTTP，直接 `CoreRuntime::invoke` 或 `Agent::turn` |

所有宿主最终都走 `openhuman_rpc::host::{cli,desktop,tui}` 这三条构建路径；它们负责"连上 TinyHumans 层 + 构建 embed runtime + 起/不起 server"，宿主自己的 `main` 只剩几行。

SaaS 形态（`--mode saas`）是另一条路径：`saas_gateway.rs` 按 `X-OpenHuman-User` 选择 profile，做租约、归属、409 迁移语义，一个 core 进程服务多个租户。

### 3.5 模块关系与交互

静态分层（2.2）回答"谁能依赖谁"；下面这张图回答"运行时谁调用谁"：

```mermaid
flowchart TB
    subgraph FE["app/src"]
        UI["pages / components"]
        RC["coreRpcClient"]
        SK["socketService"]
        RDX["Redux store"]
    end
    subgraph RPC["openhuman-rpc"]
        HTTP["axum router<br/>/rpc /health /schema /events /v1"]
        IO["Socket.IO bridge"]
        HOSTB["host::desktop / cli / tui"]
    end
    INV["core::invoke_method"]
    REG["controller registry<br/>core/all.rs"]
    CTL["domain controllers<br/>agent / threads / memory / ..."]
    AG["agent/session_host"]
    TA["agent/tinyagents adapter"]
    TL["tools"]
    MEM["memory"]
    THR["threads"]
    SEC["security / approval"]
    ST["storage"]
    BUS["BUS"]
    TH["openhuman-tinyhumans"]
    MOD["TinyBus modules"]
    BE["TinyHumans 后端"]

    UI --> RDX
    UI --> RC
    RC -->|"HTTP JSON-RPC"| HTTP
    HTTP --> INV
    HOSTB --> HTTP
    HOSTB --> INV
    INV --> REG
    REG --> CTL
    CTL --> AG
    CTL --> THR
    CTL --> MEM
    AG --> TA
    AG --> TL
    AG --> MEM
    AG --> THR
    AG --> SEC
    AG --> BUS
    THR --> ST
    MEM --> ST
    SEC --> ST
    BUS --> IO
    IO -->|"chat / tool / approval 事件"| SK
    SK --> RDX
    TH -->|"注册 hosted provider 与 controller 扩展"| REG
    TH <-->|"HTTPS"| BE
    MOD <-->|"进程内 bus 调用"| AG
    MOD <--> TL
    TA -.->|"vendor"| VT["vendor/tinyagents"]
    MEM -.->|"vendor"| VM["vendor/tinymemory"]
    ST -.->|"vendor"| VS["vendor/tinystoragedrivers"]
```

读法：

- **实线是运行时调用，虚线是 crate 归属**。业务代码只依赖 `vendor` 的 port/契约，不直接依赖引擎实现。
- **`INV → REG → CTL → AG` 是主调用链**：`REG` 只做 method → controller 的查找，真正执行业务的是域 controller；agent 相关的 controller 再进 session host。
- **`AG → BUS → IO → SK` 是回流链**：turn 的进度、工具、审批、子 agent 事件都走这一条，RPC 只负责 ack。
- **`TH` 同时向上和向下**：它向 core 注册托管能力（工具源、provider、controller 扩展），同时持有出站 transport。core 本身没有后端地址。
- **`ST` 被多个域共享**：threads、memory 记账、审批、artifact 都在同一个 storage backend 上，只是 collection 不同。

### 3.6 核心业务流一览

| 流程 | 图 | 起点 | 关键代码 |
|---|---|---|---|
| 启动与就绪 | 3.3 | Tauri spawn core | `core_process.rs`、`serve.rs` |
| RPC 请求/响应 | 4.5 | renderer `callCoreRpc` | `rpc_handler.rs`、`invoke.rs`、`all_invoke.rs` |
| 一次聊天 turn | 6.1 | `channel.web_chat` | `start_chat.rs`、`run_task.rs`、`runtime_session_turn.rs` |
| 工具调用与审批 | 6.3 | 模型返回 tool call | `middleware/approval.rs`、`middleware/tool_policy.rs`、`security/approval/` |
| 会话恢复与压缩 | 6.6 | 同一 thread 再次进入 | `ensure.rs`、`context_wiring.rs` |
| 外部事件（新邮件） | 02 §3.1 | Composio / 通知 | `trigger_subscriber.rs`、`inbound/deliver.rs`、`triage/` |
| 子 agent 生命周期 | 02 §5.2 | `spawn_subagent` | `spawn_subagent_surface.rs`、`background_completions.rs` |

这张表是"从哪进、看哪张图、读哪几个文件"的索引；具体时序在对应章节。

---

## 4. 通信层：前端 ↔ core

### 4.1 三条通道，各管一段

| 通道 | 走什么 | 谁用 |
|---|---|---|
| HTTP JSON-RPC `POST /rpc` | 请求/响应型业务调用 | 前端全部业务操作、CLI `call`、外部客户端 |
| Socket.IO | 流式事件、通知、审批、子 agent 进度 | 桌面 renderer |
| SSE `/events`、`/events/domain`、`/events/webhooks` | 事件流（浏览器 EventSource 场景） | web 调试、观察者 |
| Tauri IPC | 窗口、token、文件对话框、更新、进程控制 | 桌面壳 |
| REST（`apiClient`） | 登录后的云端 REST（团队、公告等） | 前端少数场景 |

前端不直接访问模型、不执行业务逻辑、不读文件做决策。它只做"发意图 + 渲染事件"；文件对话框和打开路径是用户显式触发的壳体动作。

### 4.2 为什么业务走 HTTP 而不是 Tauri IPC

- Tauri IPC 是壳的私有通道，CLI/TUI/库没有；
- HTTP + JSON-RPC 是跨宿主统一协议，`/schema` 可以自描述，cURL 就能调；
- 用 socket 承载事件，天然支持流式与多客户端。

代价是必须处理 CORS、origin、bearer、mixed content。仓库的应对：
- `coreRpcClient` 直接 `fetch` loopback；只有非 loopback 的明文 `http://` runtime 才退回 Tauri `relay_http_rpc`（否则 webview 以 mixed content 拦截）；
- CORS 与 Socket.IO 各有一套 origin allowlist，Socket.IO 的检查更宽（任一 scheme 的 loopback / `tauri.localhost`）；
- `/dev/connect` 只允许 loopback `app` origin + loopback `Host`，并拒绝跨站导航。

### 4.3 请求在 core 里怎么落地

```mermaid
flowchart LR
    A["POST /rpc<br/>RpcRequest"] --> B["rpc_handler<br/>invoke_method"]
    B --> C{"schema_for_rpc_method<br/>命中？"}
    C -->|是| D["params_to_object<br/>validate_params"]
    D --> E{"DomainSet 允许？"}
    E -->|否| X["当作 unknown method"]
    E -->|是| F["handler<br/>在 CoreContext::scope 内执行"]
    F --> G["Outcome&lt;T&gt;<br/>apply_log_envelope"]
    G --> H["RpcSuccess / RpcFailure"]
    C -->|否| I["dispatch 兜底<br/>legacy alias → core.* → 再查 → unknown"]
    I --> H
    F -->|Err| J["StructuredRpcError 解码<br/>classify_failure"]
    J --> K["日志/ Sentry 分级"]
    K --> H
```

要点：

- **schema 是唯一事实源**。校验、`/schema` 发现、CLI help、工具注册表都从 `ControllerSchema` 派生；新增能力只改域和 `core/all.rs`，不动 server/CLI。
- **DomainSet 门禁在 dispatch 层**，不在 schema 层。被禁用的方法在 schema 查询和 dispatch 里都和"不存在"一样，连参数校验都不会触发，避免通过错误信息泄漏洞口。
- **错误分级在传输层**。`classify_failure` 把失败分成 `ExpectedUserState`、`ParamValidation`、`SessionExpired`、`TransientDownstream`、`UnknownMethod`、`Unexpected` 等；只有 `Unexpected` 上报 error 级 Sentry。
- **两种错误形态并存**：多数域返回 `Err(String)`；需要结构化错误时把 `StructuredRpcError` 编进字符串（sentinel 前缀），传输层解码。

### 4.4 实时事件怎么回到 UI

core 内部统一往 `BUS` 发 `DomainEvent`，`web_chat` 再把它投影成 `WebChannelEvent`（`chat_delta`、`tool_call`、`tool_result`、`turn_cost`、`chat_done`、`chat_error`、`chat_cancelled`、`subagent_*`、`approval_*` 等）。`openhuman_rpc::server::socketio` 的 `spawn_web_channel_bridge` 按来源起转发任务：

- chat 事件按 `client_id` 进发起者房间，并按 `thread:<id>` 进线程房间，不广播；
- 通知、session 过期、memory 同步、渠道健康等广播给所有客户端；
- 每个事件自带 `ts`，前端按服务端时间排序，不依赖到达时间。

这里的设计取舍是**事件与请求解耦**：`openhuman.channel_web_chat` 的 RPC 只返回 ack 里的 `request_id`，真正的回复通过 socket 增量推送。所以 UI 刷新、socket 重连、甚至关掉再开，都不影响 turn 的落盘 —— core 在发 `chat_done` 之前已经把回复写进 conversation store，前端只是重绘。

### 4.5 一条 RPC 的完整时序

```mermaid
sequenceDiagram
    autonumber
    participant UI as Renderer
    participant RC as coreRpcClient
    participant RH as rpc_handler
    participant INV as invoke_method
    participant CT as controller handler
    participant OPS as domain ops
    participant ST as storage
    participant BUS as BUS
    participant IO as Socket.IO bridge

    UI->>RC: callCoreRpc(method, params)
    RC->>RH: POST /rpc，Authorization: Bearer
    RH->>INV: invoke_method(DispatchCtx, method, params)
    INV->>INV: schema_for_rpc_method + validate_params
    INV->>INV: DomainSet 门禁 + CoreContext::scope
    INV->>CT: handler(DispatchCtx, params)
    CT->>OPS: 业务函数
    OPS->>ST: document/stream/kv 操作
    OPS-->>CT: Outcome<T>
    CT-->>INV: JSON value + logs
    INV-->>RH: Result<Value, String>
    RH-->>RC: RpcSuccess / RpcFailure
    RC-->>UI: Promise resolve
    opt 该操作产生领域事件
        OPS->>BUS: BUS.publish(DomainEvent)
        BUS->>IO: 订阅/投影
        IO-->>UI: Socket.IO event
    end
```

两个容易踩的点：

1. **RPC 的错误不是异常**。`RpcFailure` 里 `error.message` 可能是 `StructuredRpcError` 的 sentinel 编码；前端 `classifyRpcError` 把它分成 `auth_expired` / `core_auth` / `provider_auth` / `rate_limited` / `budget_exceeded` / `method_not_found` 等。guardrail 是另一条路：它出现在 `chat_error.error_type` 上，不在 RPC 错误里。
2. **事件可能先于 HTTP 响应到达**。turn 类 RPC 在 ack 前就 spawn 了任务，`chat_delta` 可能比 `Promise resolve` 更早进 renderer。前端按 `request_id` / `thread_id` 归并，不依赖顺序。

代码位置：[rpc_handler.rs:35](../../codes/openhuman/crates/openhuman-rpc/src/server/http/rpc_handler.rs#L35)、[invoke.rs:31](../../codes/openhuman/crates/openhuman-core/src/core/invoke.rs#L31)、[all_invoke.rs:27](../../codes/openhuman/crates/openhuman-core/src/core/all_invoke.rs#L27)、[outcome.rs:97](../../codes/openhuman/crates/openhuman-core/src/core/outcome.rs#L97)。

---

## 5. 内核：controller + registry + dispatch + bus

`crates/openhuman-core/src/core/` 是整个系统的"内核协议层"，不放业务逻辑。

### 5.1 领域模块的标准形状

```text
crates/openhuman-core/src/<domain>/
  mod.rs       模块声明、re-export、controller 聚合
  types.rs     serde 域类型
  store.rs     持久化
  ops.rs       业务操作，返回 Outcome<T>
  schemas.rs   ControllerSchema + 薄 handler
  tools.rs     该域拥有的 agent 工具
  bus.rs       事件订阅者
  *_tests.rs   兄弟测试文件
```

一个域想暴露能力，就实现 `all_<domain>_registered_controllers()`，在 `core/all.rs` 里注册。没有"在 server 里加一个 if"这条路。

### 5.2 注册表与分组

`core/all.rs` 的 `build_registered_controllers` 把每个域返回的 controller 批量打上 `DomainGroup`，同时维护三张表：

```text
domain/schemas.rs                 上层 crate
all_*_registered_controllers()    register_controller_extension()
         |                                  |
         v                                  v
  +--------------+   +----------------+   +------------+
  |  REGISTRY    |   | INTERNAL_REG   |   | EXTENSIONS |
  | (agent 可见) |   | (仅 RPC 可调)  |   |            |
  +--------------+   +----------------+   +------------+
          \                |                 /
           +--- 按 ambient DomainSet 过滤 ---+
                          |
              /schema、dispatch、agent tools
```

- **REGISTRY**：schema 可见、CLI 可发现、agent 工具清单可引用。
- **INTERNAL_REGISTRY**：可通过 RPC 调用，但不出现在 schema 和工具清单（desktop 控制、MCP 写审计、`modules` 命名空间）。
- **EXTENSIONS**：上层 crate 运行时注册。`openhuman-tinyhumans` 用它挂托管代理（`DomainGroup::Hosted`），`openhuman-rpc` 用它挂 `http_host` 静态文件服务。

注册时做一致性校验：重复 controller、重复方法名、空名、重复必填参数，在首次访问时 panic。这样错误在启动阶段暴露，而不是线上随机命中。

代码位置：[all.rs:286](../../codes/openhuman/crates/openhuman-core/src/core/all.rs#L286)（`build_registered_controllers`）、[all.rs:157](../../codes/openhuman/crates/openhuman-core/src/core/all.rs#L157)（`register_controller_extension`）、[all.rs:779](../../codes/openhuman/crates/openhuman-core/src/core/all.rs#L779)（`schema_for_rpc_method`）、[all.rs:851](../../codes/openhuman/crates/openhuman-core/src/core/all.rs#L851)（`validate_params`）。

当前规模：约 **44 个 controller 家族、63 个 namespace、600 多个 schema 定义**。主流 namespace 包括 `config`、`flows`、`memory`、`agent`、`threads`、`inference`、`mcp_clients`、`wallet`、`channel`、`skills`、`cron`。

### 5.3 Runtime 组装

```text
CoreBuilder
  ├─ HostKind           桌面壳 / CLI / Docker / Library，影响审批策略与日志标签
  ├─ DomainSet          哪些域家族可见（默认 full）
  ├─ ServiceSet         哪些后台服务启动（none / rpc_http / desktop / headless_api）
  ├─ ToolGroups         哪些工具可见（默认 full，可收窄到 advertised）
  ├─ config / workspace / storage / token / extensions
  └─ build() ──► CoreRuntime ──► invoke() / agent turns
                             └─► start_services() / serve()
```

`build()` 只做初始化：controller、master key、RPC bearer、workspace store、事件订阅者。**serve 是第二步**，由 `openhuman_rpc::server::serve` 或宿主显式调用。这条分界让"库模式"可以完全不起 HTTP。

### 5.4 事件总线

- `BUS: OnceBus<DomainEvent>`，进程级单例；实现来自 `vendor/tinybus`，core 只保留静态变量和事件目录。
- `BUS.publish` 用于广播；`BUS.native()` 用于携带 `Arc`、trait object、channel 的进程内请求/响应（这些不能过序列化边界）。
- `DomainEvent` 是 `#[non_exhaustive]` enum，`domain()` 决定路由 key，事件目录以 `EVENTS_INTERFACE` + `EVENTS_VERSION` 发布；新增变体要同步 bump 版本。
- 订阅者命名 `<domain>::<purpose>`，每个域自己拥有 `bus.rs`。

代码位置：[bus.rs:108](../../codes/openhuman/crates/openhuman-core/src/core/bus.rs#L108)（`BUS`）、[events.rs:38](../../codes/openhuman/crates/openhuman-core/src/core/events.rs#L38)（`DomainEvent`）、[bus.rs:105](../../codes/openhuman/crates/openhuman-core/src/core/bus.rs#L105)（`EVENTS_VERSION`，当前 `3.1.0`）。

---

## 6. Agent 执行：一次 turn 的完整链路

这是整个系统的核心。先看骨架：

```text
web_chat / channel / cron / flow / MCP / voice
                  │
                  ▼
      OpenHumanSessionHost（有状态，按 thread）
                  │  恢复 transcript、组装 prompt、注入 memory pack
                  ▼
      TurnSpec::run（适配层：模型、工具、中间件、进度、取消）
                  │
                  ▼
      TinyAgents AgentHarness（循环、方言、session、run queue）
                  │
                  ▼
      产品策略：定义、工具可见性、审批、预算、sandbox、compaction
```

TinyAgents 拥有**循环**，OpenHuman 拥有**策略**。这条边界写进了 `AGENTS.md`：host 侧不得复制 loop，也不得为引擎 bug 打本地补丁。

### 6.1 时序

```mermaid
sequenceDiagram
    autonumber
    participant UI as Renderer
    participant RPC as RPC server
    participant WC as web_chat
    participant H as SessionHost
    participant TA as TinyAgents loop
    participant T as Tool
    participant M as 模型 provider

    UI->>RPC: openhuman.channel_web_chat
    RPC->>WC: start_chat
    WC->>WC: 附件暂存 → prompt guard → 排队
    WC-->>RPC: request_id，立即返回
    RPC-->>UI: ack
    WC->>H: run_chat_task → checkout_session_agent
    H->>H: 恢复 transcript / 首次渲染系统提示词
    H->>H: recall memory pack，只进本轮请求
    H->>TA: TurnSpec::run，绑定取消与审批上下文
    loop 工具调用循环
        TA->>M: messages + tools
        M-->>TA: 文本 / tool calls
        TA->>T: 分发工具调用
        T-->>TA: 结果经截断 / TokenJuice / offload
        TA->>TA: 上下文守卫 / compaction / stop hook
        TA-->>WC: AgentProgress 事件
        WC-->>UI: Socket.IO WebChannelEvent
    end
    TA-->>H: final text
    H->>H: transcript 提交
    H-->>WC: final text
    WC->>WC: persist_reply，落盘 agent:<request_id>
    WC-->>UI: chat_done 含 usage 与 timing
    WC->>WC: 后台 post-turn hooks
```

几个关键点：

- **ack 与结果分离**。`start_chat` 只做校验与排队，turn 在 `tokio::spawn` 里跑，RPC 立刻返回 `request_id`。
- **一个 thread 一个 session，但可以并发多 turn**。默认 `Interrupt`（新消息打断旧 turn），也支持 `Steer` / `Followup` / `Collect` / `Parallel`；`Parallel` 会 fork 一个独立 agent，不碰共享的 `THREAD_SESSIONS` 缓存。
- **system prompt 只渲染一次**。续聊逐字节复用，目的是命中 provider 的前缀缓存；工具结果作为历史追加，memory 召回、goal/todo 这类动态状态走请求级注入，不落 transcript。
- **工具列表也属于缓存前缀**。每次 turn 只在其变化时往 transcript 写一条 `{"kind":"tools"}` 记录；resume 时按记录恢复。工具列表的字节稳定性由 `connected_set_hash` 排序后哈希保证。
- **落盘先于通知**。`chat_done` 发送前回复已经写入 conversation store，socket 断了只是少一次重绘。

代码位置：[start_chat.rs:141](../../codes/openhuman/crates/openhuman-core/src/web_chat/ops/start_chat.rs#L141)、[run_task.rs:27](../../codes/openhuman/crates/openhuman-core/src/web_chat/run_task.rs#L27)、[runtime_session_turn.rs:24](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_turn.rs#L24)、[presentation.rs:49](../../codes/openhuman/crates/openhuman-core/src/web_chat/presentation.rs#L49)（`deliver_response`，先 `persist_reply` 再 `announce_reply`）。

### 6.2 循环内部

```text
loop {
  1. context guard     历史过大 → microcompact / autocompact
  2. stop hooks        预算、迭代上限、自定义 kill switch
  3. provider call     流式返回
  4. parse             文本 vs tool calls（按 dialect）
  5. 无 tool call      返回最终文本
  6. execute tools     策略 → 审批 → sandbox → 执行
  7. 超大结果          summarizer / offload / 截断
  8. append results    进入 history，继续
}
```

- 迭代上限解析顺序：显式 `[agent] max_tool_iterations_override` > agent 定义 > 默认 10；orchestrator 是 200。到 50% / 80% 时会提示模型剩余预算。
- stop hook 是**策略**（预算、迭代数），interrupt 是**用户**（Ctrl+C / `/stop`），两者走同一套 pause/stop plumbing。
- 用户中断在安全点生效：每次工具执行前、每次子 agent spawn 前、每次 provider 调用前；in-flight 流被丢弃，但已缓冲的对话仍会落盘。

### 6.3 工具调用与策略

```mermaid
flowchart TB
    A["模型返回 tool call"] --> B["方言解析<br/>native / xml / pformat / code"]
    B --> C{"ToolRules<br/>deny / hide / approval"}
    C -->|deny| X["返回规则 id + 原因"]
    C -->|hide| Y["不可见，仍可按名调用"]
    C -->|放行| D{"外部副作用？"}
    D -->|是| P["ApprovalGate<br/>持久化 pending + 事件"]
    P --> Q{"用户决定"}
    Q -->|deny / 超时| X
    Q -->|approve_once / always| E
    D -->|否| E["Tool 内部：SecurityPolicy<br/>路径 / 命令检查"]
    E --> F{"需要 sandbox？"}
    F -->|否| G["宿主直接执行"]
    F -->|是| H["OS jail 或 Docker<br/>Landlock / Seatbelt / TinyBox"]
    G --> I["Tool 实现"]
    H --> I
    I --> J["结果处理<br/>字节上限 → TokenJuice → offload"]
    J --> K["写回 history"]
```

几层策略叠加：

1. **工具规则**（`[tool_rules]`、agent 定义、sub-agent 定义）：三层都要放行；层内 `deny` 优先。
2. **SecurityPolicy**：`[autonomy]` 默认关闭；关闭时命令分类、审批、allowlist、小时预算全部 inert，但 `is_always_forbidden`（`~/.ssh`、`~/.gnupg`、`~/.aws`、系统根、`..`、null byte）仍然生效。
3. **ApprovalGate**：只拦 `Tool::external_effect == true` 的工具，是包裹在工具边界上的 middleware。持久化 pending，事件通知 UI，park 在 oneshot 上，默认 10 分钟 TTL，所有非 approve 路径 fail closed。子 agent 内 park 的 TTL 缩短到 3 分钟，并可标记 `detached` 路由回父线程。路径/命令检查在工具内部（`live_policy`），需要工具自己的语义，harness 边界重建不出来。
4. **Sandbox**：`None` / `ReadOnly` / `Sandboxed` 三种模式；sandboxed 下按平台选 OS jail 或 Docker。core 进程本身永远在宿主上，只有被 spawn 的命令被限制。

代码位置：[middleware/approval.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/approval.rs)、[middleware/tool_policy.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/tool_policy.rs)、[middleware/tool_output.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/middleware/tool_output.rs)、[security/approval/gate.rs](../../codes/openhuman/crates/openhuman-core/src/security/approval/gate.rs)、[sandbox/](../../codes/openhuman/crates/openhuman-core/src/sandbox/)。

结果处理是多级漏斗，顺序很重要：

| 级别 | 机制 | 位置 |
|---|---|---|
| 1 | 单次工具结果字节上限（硬截断 + 说明标记） | `ToolOutputMiddleware` |
| 2 | TokenJuice 按内容类型压缩（JSON/代码/日志/搜索/diff/HTML/纯文本） | 编译后的 TinyJuice 模块 |
| 3 | 超阈值（默认 4000 token）语义摘要 | summarizer agent |
| 4 | 长任务结果落盘 `action_dir/outputs/`，只回指针 | artifact offload |
| 5 | 原文存 CCR，`juice_retrieve` 按需取回 | TinyJuice |

压缩是"可逆的"：每次有损压缩都把原文放进 CCR，用 `⟦tj:<hash>⟧` 标记，模型可以按需取回。

### 6.4 子 agent 与层级

- 主 agent 固定 id `orchestrator`，可派发 `task_manager_agent`、`vision_agent`、`image_agent`、`presentation_agent`、`workflow_builder` 等内置原型；用户可在 `$OPENHUMAN_WORKSPACE/agents/*.toml` 定义自定义原型，同 id 覆盖内置。
- 三层 tier：`chat` 只能派 `reasoning` / `worker`；`reasoning` 只能派 `worker`；`worker` 不能派。静态校验在加载期（`validate_tier_hierarchy`），动态兜底是 `MAX_SPAWN_DEPTH = 3`。
- 子 agent 默认**持久且异步**：`spawn_subagent` 先做兼容性匹配，复用运行中/空闲的 worker；结果通过 `tinyagents_tasks::CompletionRouter` 回到父线程，由宿主发起一轮 turn（实际发给模型时是 user 消息，`client_id` 为 `system`）；完成记录持久化在 storage 的 `tasks.completions`（旧注释仍写 `orchestration_completions`），未投递的记录重启后会重投。`wait_subagent` / `steer_subagent` 接受 durable `subagent_session_id` 或临时 `task_id`。
- 子 agent 的失败有明确分类：`Completed` / `AwaitingUser` / `Incomplete`；父 agent 拿到的是分类后的结果，而不是一段含糊的报错。

代码位置：[spawn_subagent_surface.rs:346](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/tools/spawn_subagent_surface.rs#L346)（`execute_with_live_parent_context`）、[orchestration/README.md](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/README.md)、[subagent_host/README.md](../../codes/openhuman/crates/openhuman-core/src/agent/subagent_host/README.md)、[background_completions.rs](../../codes/openhuman/crates/openhuman-core/src/agent/orchestration/background_completions.rs)。

### 6.5 外部触发：triage

cron tick、webhook、Composio 事件不是直接进 orchestrator，而是先过 `triage`：

```text
TriggerEnvelope → run_triage → TriageDecision → apply_decision
                                   ├─ drop（噪音）
                                   ├─ notify only
                                   ├─ spawn trigger_reactor
                                   └─ spawn orchestrator
```

评估器故意做得很便宜：本地小模型优先，解析失败再退到远端模型；相同 trigger 的决策会缓存。只有升级到 orchestrator 的才走完整 turn。这是"成本控制在前置分类"的典型做法。

代码位置：[triage/README.md](../../codes/openhuman/crates/openhuman-core/src/triage/README.md)、[evaluator/chain.rs](../../codes/openhuman/crates/openhuman-core/src/triage/evaluator/chain.rs)、[escalation.rs](../../codes/openhuman/crates/openhuman-core/src/triage/escalation.rs)、[inbound/deliver.rs](../../codes/openhuman/crates/openhuman-core/src/inbound/deliver.rs)。

### 6.6 会话恢复与压缩

会话的 durable 身份是 `SessionRef(thread_id, agent_id)`，它决定 transcript stem（不含时间戳）。恢复和压缩是两条最容易出错的路径，单独画：

```mermaid
flowchart TB
    A["turn 开始"] --> B["SessionRef(thread_id, agent_id)"]
    B --> C{"stem 已存在？"}
    C -->|否| D["首轮：渲染 system prompt<br/>记录工具声明"]
    C -->|是| E["读 transcript head<br/>恢复 system messages"]
    E --> F["恢复 recorded tools<br/>（只在其变化时写过记录）"]
    F --> G["载入最近 generation 的 history"]
    G --> H{"refresh_prompt_on_resume<br/>且 prompt 变了？"}
    H -->|是| I["封存当前 generation<br/>开新 generation"]
    H -->|否| J["直接续跑"]
    D --> K["模型调用 / 工具循环"]
    I --> K
    J --> K
    K --> L{"历史超限？"}
    L -->|否| M["正常结束，追加 history"]
    L -->|是| N["compaction：封 generation + 开新 generation"]
    N --> K
```

关键不变量：

- **恢复的是 head，不是全部**。`session_chain` 可以回放整条链，但模型只读最新 generation，避免一次 resume 把上下文打爆。
- **工具集也是恢复项**。`recorded_tools.rs` 按 transcript 里记录的声明重建工具；只有显式 `Turn::tools` 覆盖才权威。这是为什么"中途撤销一个工具"不会悄悄改变老线程的缓存前缀。
- **压缩是唯一改中段的操作**。microcompact 清旧工具结果正文，autocompact 总结中段；两者都会让前缀失效，所以只在超限时触发。
- **编辑/重生成走另一条路**。`threads.edit_message` / `threads.regenerate` 用 `TranscriptLocator::truncate_into_next_generation` 从切点 fork，已封存的 generation 不动。

代码位置：[runtime_session_turn.rs:24](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_turn.rs#L24)、[prompt_refresh.rs](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/prompt_refresh.rs)、[ensure.rs](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/ensure.rs)、[runtime_session_tool_surface.rs](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_tool_surface.rs)、[context_wiring.rs](../../codes/openhuman/crates/openhuman-core/src/agent/tinyagents/context_wiring.rs)、[threads edit 文档](../../codes/openhuman/crates/openhuman-core/src/threads/ops/edit.rs)。

---

## 7. 前端层

### 7.1 provider 链

`app/src/App.tsx` 的嵌套顺序就是启动顺序，且由 `pnpm docs:generate` 从源码 marker 生成文档、CI 校验不漂移：

```text
Sentry.ErrorBoundary
└─ Redux Provider
   └─ PersistGate
      └─ ThemeProvider
         └─ I18nProvider
            └─ BootCheckGate
               └─ CoreStateProvider
                  └─ SocketProvider（桌面）
                     └─ ChatRuntimeProvider
                        └─ Router (HashRouter)
                           └─ CommandProvider
                              └─ ServiceBlockingGate
```

为什么是这个顺序：Redux 最外层保证全局可用；PersistGate 等持久化 rehydrate；BootCheck/CoreState 先拿到 core 快照（登录、onboarding）；Socket/ChatRuntime 依赖这份状态；Router 最后提供导航。

### 7.2 状态

- Redux Toolkit + `redux-persist`，用 `userScopedStorage`（key 前缀 `${userId}:persist:`）避免换用户时串数据。
- 持久化的是**偏好与会话选择**：主题、locale、mascot、persona、通知、上次 thread id、artifact 快照。
- **不持久化**的是流式运行时状态：`chatRuntime` 只保留 `artifactsByThread`，`queue`、`threadTodos`、`threadGoal`、`runMode`、`userErrors` 都是内存态，重连后重新拉取。

这条边界很关键：把"可重建的实时状态"留在内存，把"用户选择"持久化，避免冷启动恢复出一个已经死掉的 turn。

### 7.3 服务层

| 文件 | 职责 |
|---|---|
| `services/coreRpcClient.ts` | 解析 RPC URL（Welcome 配置 > Tauri `core_rpc_url` > `VITE_...` > 默认），附 bearer，统一错误与 auth_expired 处理 |
| `services/socketService.ts` | 连 core 的 Socket.IO，握手带 bearer，管理房间与事件分发 |
| `services/apiClient.ts` | 云端 REST；地址由 `openhuman.config_resolve_api_url` 解析 |
| `services/rpcMethods.ts` | 与 core 的 `legacy_aliases.rs` 镜像的方法名常量 |
| `services/transport/` | iOS/远程的三种传输（LAN HTTP / Tunnel / Cloud HTTP），不属于桌面产品 |

前端没有 `dynamic import`（生产禁用），UI 组件统一走 `components/ui/` 的 shadcn primitive，用户可见文案统一 `useT()`。

代码位置：[App.tsx](../../codes/openhuman/app/src/App.tsx)（provider 链）、[AppRoutes.tsx](../../codes/openhuman/app/src/AppRoutes.tsx)、[store/index.ts](../../codes/openhuman/app/src/store/index.ts)、[CoreStateProvider.tsx](../../codes/openhuman/app/src/providers/CoreStateProvider.tsx)、[ChatRuntimeProvider.tsx](../../codes/openhuman/app/src/providers/ChatRuntimeProvider.tsx)、[SocketProvider.tsx](../../codes/openhuman/app/src/providers/SocketProvider.tsx)。

---

## 8. 数据与状态模型

### 8.1 scope 语法

所有持久化记录都在一个 scope 里，tenant 是隔离边界：

```text
local                         单用户操作者（桌面、CLI）
local/agent:<id>              某个 agent
u:<profile>                   SaaS 租户
u:<profile>/agent:<id>        租户下的 agent
<tenant>/module:<id>          模块自己的数据
cluster                       跨租户的注册表与租约
```

解析顺序（`storage::current_scope()`）：有 profile 用 profile → 否则用当前 agent → 否则 `local`。SaaS 模式下没有 profile 直接拒绝，绝不回落到 `local`。

代码位置：[storage/scope.rs](../../codes/openhuman/crates/openhuman-core/src/storage/scope.rs)、[storage/mod.rs:395](../../codes/openhuman/crates/openhuman-core/src/storage/mod.rs#L395)。

### 8.2 存储端口

一个 URL 决定整个进程的后端：

```text
OPENHUMAN_STORAGE_URL > [storage] url > sqlite:<workspace>/storage
```

| URL | 驱动 | feature |
|---|---|---|
| `memory` | 进程内，不持久 | 总是可用 |
| `sqlite:<path>` | SQLite，scope 是列 | `storage-sqlite` |
| `file:<dir>` | 每 scope 一个目录的 JSON/JSONL | `storage-file` |
| `mongodb://` | 共享库，scope 注入到每个查询 | `storage-mongodb` |

端口有六种：`DocumentStore`、`StreamStore`、`KvStore`、`BlobStore`、`QueueStore`、`SecretStore`。域代码只依赖端口，引擎（rusqlite、mongodb、s3、lapin……）只允许出现在 allowlist 里的组合根，`scripts/ci/check-storage-owner.mjs` 强制。

代码位置：[storage/mod.rs:364](../../codes/openhuman/crates/openhuman-core/src/storage/mod.rs#L364)（`install_for_url`）、[storage/mod.rs:395](../../codes/openhuman/crates/openhuman-core/src/storage/mod.rs#L395)（`current_scope`）、[storage/schema.rs](../../codes/openhuman/crates/openhuman-core/src/storage/schema.rs)（collection 声明）、[docs/storage-schema.md](../../codes/openhuman/docs/storage-schema.md)（自动生成的全量清单）。

### 8.3 一个 thread 的三份数据

```text
thread_id
 ├─ conversation store     用户可见的消息日志（列表、气泡、改名、搜索）
 ├─ turn-state store       进行中 turn 的快照（崩溃恢复/续跑）
 └─ session transcript     模型真正看到的内容（上下文、工具记录、generation）
```

三份数据不要混：消息日志是产品视图，transcript 是模型视图。编辑消息/重新生成会**同时**截断两边，并从 transcript 的切点 fork 出下一 generation，已封存的 generation 不动。

### 8.4 transcript 与 generation

- durable 身份是 `SessionRef(thread_id, agent_id)`，推导出的 transcript stem **不含时间戳**，所以同一段对话在任何进程、任何启动里都落到同一个文件。
- **compaction 不删除**：它封存当前 generation，开一个新的，新 generation 记录 parent。模型只读最新 generation，但整条链可以回放。
- resume 复用持久化的 system message 和 tool 声明，目的是保住前缀缓存；如果 agent 定义开启 `refresh_prompt_on_resume`，prompt 变了会封 generation 并在新 generation 继续。
- 每次 turn 记录工具声明（`{"kind":"tools"}`，只在其变化时写），resume 时恢复。

代码位置：[ensure.rs](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session/ensure.rs)、[runtime_session_tool_surface.rs](../../codes/openhuman/crates/openhuman-core/src/agent/session_host/runtime_session_tool_surface.rs)、[threads/store](../../codes/openhuman/crates/openhuman-core/src/threads/store/mod.rs)。

### 8.5 主要 collection

| 归属 | collection | 用途 |
|---|---|---|
| core | `threads.transcript_keys` | thread → transcript 的绑定（first writer wins） |
| core | `approvals.requests` / `approvals.flow_trust` | 审批 pending 与 flow 级信任 |
| core | `artifacts.records` / `artifacts.versions` / `artifacts.args` | 产物与版本 |
| core | `agents.registry` / `profiles.registry` | agent 注册与 profile |
| core | `devices.paired` | 设备配对（iOS） |
| core | `subagents.sessions` / `subagents.session_epochs` | durable 子 agent session 登记与 epoch |
| tinyagents-session | `history.messages` / `history.tool_calls` | 消息与工具调用 |
| tinyagents-session | `session.transcripts` / `session.transcript_entries` | transcript 与条目 |
| tinyagents-session | `session.turn_states` | turn 快照 |
| tinyagents-session | `ledger.agent_runs` / `ledger.tool_effects` | 运行账本与工具副作用 |
| tinyagents-session | `ledger.workflow_runs` / `ledger.teams` | 工作流与团队 |
| tinyagents-harness | `harness.run_status` / `harness.attachment_stash` | 运行状态、附件暂存 |
| tinyagents-tasks | `tasks.completions` | 子 agent 完成记录队列（按 `parent_key` 与状态索引） |

注意 `ledger.*` 仍在 TinyAgents 的 schema 里，说明"运行账本"已经部分上移到引擎；`workflow_runs` 的产品投影仍由 OpenHuman 控制。

---

## 9. 边界与扩展点

### 9.1 谁能改什么

| 想加的东西 | 该放哪 |
|---|---|
| 新的业务能力（RPC 可调） | `crates/openhuman-core/src/<domain>/schemas.rs` + 在 `core/all.rs` 注册 |
| 新的 agent 工具 | 域的 `tools.rs` 工厂 + `tools::ops` 组合 |
| 新的模型 provider | `inference::registry` + `tinyinference` 适配 |
| 新的 memory 引擎 | `memory::engine_registry` |
| 新的语音 provider | `voice::factory::registry` / `voice::live::registry` |
| 新的托管后端能力 | `openhuman-tinyhumans`（transport / hosted / provider） |
| 新的渠道实现 | `vendor/tinychannels` + host 侧适配 |
| 新的可加载能力 | 独立 TinyBus 模块 + `*-bus` 契约 + host adapter |

判断标准：**行为属于谁，就改谁的仓库**。host 里出现 vendor 行为的 workaround 是 stopgap，不是修复。

### 9.2 托管层怎么插进来

`openhuman-tinyhumans` 只依赖 `openhuman-embed`，向上提供四样东西：

```text
BackendTransport port ← SdkBackendTransport（唯一依赖 tinyhumans-sdk 的实现）
BackendClient          ← 统一鉴权、URL/header 策略、错误分类、恢复
hosted/                ← billing、team、referral、announcements、webhooks、oauth 等代理
session/               ← 登录 token 交换、GET /auth/me、当前用户缓存
```

它不通过 core 的"后端模块"接入（core 里没有这个模块），而是 `register_all` 把实现塞进 core 的泛型 registry：agent 工具源、语音 provider、推理 provider、渠道回调、memory 引擎、Composio 路由、钱包后端，以及 `DomainGroup::Hosted` 的 controller 扩展。代码见 [register.rs](../../codes/openhuman/crates/openhuman-tinyhumans/src/register.rs)、[transport/port.rs](../../codes/openhuman/crates/openhuman-tinyhumans/src/transport/port.rs)。

core 与它的唯一契约是"凭据"：core 从不获取、校验、交换或刷新凭据，只通过 `auth.set_credential` 接收一个 session JWT / API key / 本地离线 token，然后做它该做的事（用户目录激活、服务门禁、调度器门禁、Sentry、prompt 身份）。没有登录时，托管能力直接回 `BACKEND_UNAVAILABLE:` 哨兵，不发网络请求。

一个例外：托管 memory 由 TinyMemory 自己的 HTTP 客户端直接打后端 `/memory/*`，不经过 `SdkBackendTransport`，所以传输层的路由注册和错误映射不覆盖这条路径。它是"插件式引擎"而不是"托管代理"。

### 9.3 加载模块（TinyBus）

模块是独立的 `cdylib`，共享 core 的地址空间与 crash domain。core 的 `modules/` 域负责：

```text
下载（GitHub release）→ 校验 digest（编译进 core）→ tinybus 准入（ABI/manifest）
→ attach 到私有 in-process broker → 像普通 bus service 一样调用
```

模块来源三档：

- `release`：registry pin + digest 校验，CI 与正式包只用这个；
- `linked`：进程内 factory，本地开发；
- `source`：本地构建的 artifact，本地测试。

模块不是安全边界（`dlopen` 在检查前就执行了代码），只是**构建边界**：把文档生成、钱包、语音、MCP 等重依赖从 core 二进制里挪出去。

### 9.4 扩展点清单（core 侧的泛型 registry）

| 扩展 | 注册函数 |
|---|---|
| agent 工具源 | `tools::sources::register_tool_source` |
| STT / TTS / viseme | `voice::factory::registry` |
| live voice session | `voice::live::registry` |
| 模型 / embedding / catalog | `inference::registry` |
| 渠道回调 | `channels::callback_slot` |
| config enricher | `config::register_enricher` |
| memory 引擎 | `memory::engine_registry` |
| Composio route | `integrations::composio::client::register_composio_route_builder` |
| connector proxy | `modules::connectors::register_proxy_target` |
| 钱包后端 | `modules::wallet_backend` |
| 托管 RPC 代理 | `core::all::register_controller_extension` |

这些 registry 都不认识 TinyHumans，只认 slug/id；任何别的宿主也能填。

### 9.5 传输与模型的可替换性

- 宿主通过 `openhuman::core::server_launcher::ServerLauncher` 注入"怎么起 server"，core 本身不含 listener。
- 模型调用统一走 `Arc<dyn ChatModel<()>>`：托管、BYOK、本地、Claude SDK/Code、Codex 各自由 `inference::provider::factory::create_chat_model_in` 等构造函数产出。
- 路由是声明式的：`chat` / `reasoning` / `agentic` / `coding` / `burst` / `summarization` / `vision` 七个 workload role，按 `hint:*` 解析，fallback 链与能力门禁在 `agent/tinyagents/routes.rs`。

---

## 10. 关键取舍

| 取舍 | 选择 | 代价 |
|---|---|---|
| 进程模型 | 单进程多 agent，而不是每 agent 一进程 | 一个 agent panic 可能带走整个 core；靠 catch + 超时 + sandbox 兜 |
| 传输 | loopback HTTP + Socket.IO，而不是全 Tauri IPC | 要处理 CORS/origin/bearer/mixed content；换来跨宿主统一 |
| 缓存 | 冻结 prompt + 只追加 history | 改 prompt / 加 skill 对旧线程不生效，除非显式 refresh |
| 存储 | 一个 URL 决定整个进程后端 | 多后端不能混用；换来部署简单、迁移清晰 |
| 模块 | 进程内 `cdylib`，不是独立进程 | 不提供安全隔离；只换来构建解耦 |
| 前端 | 只做展示与编排 | UI 逻辑必须回 core 实现，不能"顺手在 TS 里补" |
| 事件 | 先落盘再通知 | 多一次写；换来断线/重载不丢回复 |

---

## 11. 参考资料

精选自仓库内文档，按阅读顺序：

- `docs/gitbooks/en/developing/architecture.md`：全景，含 socket、memory、security、iOS
- `docs/gitbooks/en/developing/architecture/agent-harness.md`：turn、subagent、triage、hooks、成本
- `docs/gitbooks/en/developing/architecture/frontend.md`：provider 链、state、services、路由
- `docs/gitbooks/en/developing/architecture/tauri-shell.md`：壳的职责、进程模型、IPC 清单
- `docs/gitbooks/en/developing/architecture/storage.md`：端口、scope、驱动、进程状态
- `docs/storage-schema.md`：自动生成的 collection 清单
- `crates/openhuman-core/src/core/README.md`：controller 契约、注册、dispatch、bus、CLI
- `crates/openhuman-rpc/src/server/README.md`：路由、中间件、SaaS 网关、Socket.IO
- 各域 README：`agent/`、`web_chat/`、`threads/`、`tools/`、`security/`、`modules/`、`channels/`、`flows/`

### TODO（后续可拆分的深挖方向）

- [ ] agent harness 单篇：middleware 栈、stop hook、compaction 梯子、成本累计
- [ ] TinyHumans 层单篇：transport port、SDK 错误分类、hosted proxy、login/session
- [ ] 存储单篇：scope 实现、迁移/导入、SaaS 租约与 fencing
- [ ] 前端单篇：ChatRuntimeProvider 的事件归并、乐观更新、断线恢复
- [ ] 安全单篇：审批 gate 的 park/resume、prompt injection 分级、日志脱敏
