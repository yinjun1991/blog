# Temporal 如何调度、执行和恢复 Workflow

本文以 `codes/temporal` 的服务端源码为基础，使用一个订单例子说明 Workflow 和 Activity 如何运行，以及失败后如何恢复。源码版本为 `873017418`；Worker 和 Go SDK 的完整实现不在这个仓库中。文中的数据库表以 PostgreSQL schema 为例。

## 1. 先理解问题：如何让流程在故障后继续？

假设下单后要扣款，再安排发货：

```text
创建订单 → 扣款 → 安排发货 → 完成
```

如果这是一个普通程序：

```text
调用扣款接口
等待结果
调用发货接口
```

扣款成功后，如果进程突然退出，内存里的执行位置就丢了。进程重启时，它需要回答：扣款是否已经成功？下一步应该做什么？

Temporal 的做法是：**把流程中已经确认的事件、当前状态和待办任务保存到持久化存储。需要继续执行时，Worker 根据这些记录恢复流程。**

例如，系统已经保存“扣款成功”，进程重启后就可以恢复 Workflow，继续安排发货。

但还有一个无法仅靠流程记录解决的情况：支付服务已经扣款，Worker 却在向 Temporal 上报结果前崩溃。Temporal 此时不知道扣款已经成功，可能再次执行扣款 Activity。因此，支付接口仍需要业务幂等键，确保同一订单不会被重复扣款。

## 2. 认识 Workflow、Activity 和 Worker

### 2.1 Workflow：定义流程

Workflow 是描述业务流程的代码。对于订单例子，它决定：先扣款，扣款成功后再安排发货，失败时执行什么逻辑。

Workflow 负责**做决定**，例如“下一步调用哪个 Activity”；它需要遵守 SDK 的确定性约束，以便后面根据历史记录重放。

### 2.2 Activity：执行具体操作

Activity 是流程中的具体操作，例如：

- 调用支付服务扣款；
- 调用仓储服务安排发货；
- 查询数据库或调用第三方 API。

这些操作可能失败、超时，或者产生外部副作用。Temporal 可以按策略重试 Activity，但业务仍要处理重复执行。

### 2.3 Worker：运行代码的进程

Worker 是由使用 Temporal 的业务方运行的进程。它包含 Workflow 和 Activity 的代码，通过 Temporal SDK 与 Server 通信。

Worker 会不断向 Server 请求任务：

- 拿到 **Workflow Task**：执行或恢复 Workflow 代码，决定下一步要做什么。
- 拿到 **Activity Task**：执行一次 Activity，例如调用支付 API。

一个 Worker 进程可以同时处理这两类任务，也可以拆成不同的进程。Temporal Server 管理任务和状态，**用户的 Workflow 和 Activity 代码在 Worker 中执行**。

## 3. 认识 Server：谁管状态，谁分发任务？

先认识处理一条 Workflow 主流程所需的组件：

| 组件 | 职责 |
| --- | --- |
| Frontend Service | 接收应用和 Worker 的请求，并转发给相应的内部服务 |
| History Service | 管理每次 Workflow 运行的事件和当前状态；判断何时需要创建任务 |
| Matching Service | 管理 Worker 拉取任务的 Task Queue，把任务匹配给合适的 Worker |
| 持久化存储 | 保存 Workflow 的事件、状态和需要持久化的任务 |

**Task Queue** 是 Worker 获取任务的入口。创建 Workflow 或 Activity 时可以指定队列，Worker 轮询相应队列。它承载的是任务，不是 Workflow 代码本身。

### 3.1 总体架构：代码在哪里执行，状态在哪里管理？

图中实线表示调用或任务交付，虚线表示对持久化存储的读写；方框嵌套表示逻辑归属，不代表每个方框都需要独立部署。

```mermaid
flowchart TB
    subgraph USER[业务方运行]
        App[业务应用<br/>启动和查询 Workflow]
        Worker[Worker + SDK<br/>执行 Workflow 与 Activity 代码]
        External[外部服务<br/>支付 API 等]
        Worker -->|Activity 调用| External
    end

    subgraph SERVER[Temporal Server]
        FE[Frontend Service<br/>frontend.WorkflowHandler]
        subgraph HIST[History Service：按 Workflow 管理状态]
            H[historyEngineImpl<br/>处理事件和状态变更]
            TQ[queues.Queue：Transfer<br/>待交付 Matching 的任务]
            TM[queues.Queue：Timer<br/>超时、重试、Workflow Timer]
            TP[queues.Reader + Executor<br/>读取待办并执行]
            H -->|产生派发待办| TQ
            H -->|产生定时待办| TM
            TQ --> TP
            TM --> TP
            TP -->|超时和定时器触发| H
        end
        subgraph MATCH[Matching Service：按队列分发]
            MQ[matchingEngineImpl<br/>管理 Task Queue 分区和任务交付]
        end
        FE -->|启动、上报结果等| H
        FE -->|转发 Worker 轮询| MQ
        TP -->|交付 Workflow / Activity Task| MQ
    end

    subgraph STORE[持久化存储：以 PostgreSQL 为例]
        State[(Workflow 状态和事件)]
        HTasks[(History 内部任务和 Shard 进度)]
        MTasks[(Matching 排队任务和队列信息)]
    end

    App -->|请求| FE
    Worker -->|轮询、上报| FE
    MQ -->|返回匹配的任务| FE
    H -.->|读写| State
    H -.->|写入内部任务| HTasks
    TP -.->|读取任务和保存进度| HTasks
    MQ -.->|需要排队时读写| MTasks
```

例如，History 发现一个 Activity 需要执行后，先保存内部待办；队列处理器随后调用 Matching，Worker 通过 Frontend 轮询并获取 Activity Task。Worker 执行结束后再通过 Frontend 上报，History 更新状态。

图中只展开本文关注的主流程；Temporal Server 还有内部 Worker 等组件。持久化存储不是一个 Server 进程，实际部署可以使用不同数据库；虚线不表示所有读写属于同一个事务。

History Service 为了处理大量 Workflow，还会把 Workflow 分到多个 **History Shard**。Shard 是一组 Workflow 的管理单元：一个 History Service 实例可以负责多个 Shard，每个 Shard 有自己的内部队列处理进度。Shard 不是执行业务代码的 Worker。[History Shard 源码文档](../../codes/temporal/docs/architecture/history-service.md)

### 3.2 为什么要有 Matching？

History 和 Matching 分别从不同角度管理任务：

| | History | Matching |
| --- | --- | --- |
| 关注的问题 | 一个 Workflow 现在是什么状态？什么时候需要产生任务？ | 指定队列里有哪些任务？哪些 Worker 能接收？ |
| 主要管理对象 | Workflow Execution，按 History Shard 管理 | Task Queue，按队列及其分区管理 |
| 主要工作 | 保存事件和状态、处理超时与重试 | 匹配 Worker、管理排队任务、控制任务交付 |

例如，许多订单 Workflow 分布在不同的 History Shard 上，它们的扣款 Activity 都由轮询 `payment` 队列的 Worker 处理：

```text
History Shard 1 ─┐
History Shard 2 ─┼─→ Matching：payment 队列 ─→ Payment Worker A
History Shard 3 ─┘                          └─→ Payment Worker B
```

History 按 Workflow 管理状态；Matching 汇集发往同一队列的任务，并交给轮询该队列的 Worker。Worker 不需要逐个询问 History Shard 是否有自己能执行的任务。

Matching 的职责不只是转发请求。任务到达时，如果合适的 Worker 正在等待，可以直接匹配；否则任务可以持久化排队，等待 Worker 拉取。繁忙的 Task Queue 还可以拆成多个分区，分摊任务和轮询请求；Matching 也负责队列限流、版本路由等任务交付规则，具体行为取决于配置。详见 [Matching Service 架构](../../codes/temporal/docs/architecture/matching-service.md)。

**为什么不能让 Worker 直接向 History 拉任务？** 可以这样设计，但系统仍需要解决“任务分散在不同 Workflow 和 Shard 中，如何按队列找到任务、等待 Worker、排队和分发”。这些逻辑可以放在 History 内部的一个模块，也可以像 Temporal 一样由独立服务承担。

因此，**Matching 不是分布式 Workflow 的理论必需组件；它是 Temporal 为任务分发选择的架构边界。** 拆开后，状态管理和任务交付可以分别扩展；代价是增加服务间通信与故障恢复的复杂度。例如，History 保存状态后、调用 Matching 前如果崩溃，任务不能就此丢失。Temporal 为此持久化内部待办，再由后台处理器交付给 Matching。

如何判断职责边界、何时从模块拆成服务，见 [组件边界划分](../../architecture-boundaries.md)。

## 4. 沿一次订单流程看任务如何调度

假设订单 Workflow 只有两步：执行扣款 Activity，成功后结束。下面先看成功路径，后面再看失败和重试。

理解这个过程需要区分两种信息：**Command（指令）**是 Workflow Worker 请求 Server 做什么；**Event（事件）**是 Server 对 Workflow 运行过程中已确认事项的记录。业务代码通常只需定义 Workflow 和 Activity，不需要手动创建这些 Event。

### 4.1 启动 Workflow

业务应用提交 `StartWorkflowExecution` 请求，并提供 Workflow 类型、业务 ID 和 Task Queue 等信息。

History Service 创建这次运行的记录，写入 `WorkflowExecutionStarted` 事件，并安排第一个 Workflow Task。一次运行通过以下信息区分：

- `namespace`：隔离 Workflow 的命名空间；
- `workflow_id`：业务指定的 Workflow 身份，例如 `order-123`；
- `run_id`：本次运行的身份；同一个 `workflow_id` 在不同次运行中可以有不同的 `run_id`。

History 将 Workflow Task 交给 Matching。Workflow Worker 正在轮询这个 Task Queue，拿到任务后开始执行 Workflow 代码。

### 4.2 Workflow 决定调用扣款 Activity

Workflow Worker 执行代码，运行到“调用扣款 Activity”：

```text
订单 Workflow：
  第一步：调用 ChargePayment
  第二步：等待扣款结果
  第三步：完成订单流程
```

这时 Workflow Worker **不直接调用支付服务**。它向 Server 返回一条 Command，表示“请安排 `ChargePayment` Activity”。

History Service 接收指令后，写入 `ActivityTaskScheduled` 事件，记录 Activity 已被安排，并创建 Activity Task；Matching 再将任务分发给轮询对应队列的 Activity Worker。Command 是请求，Event 是 Server 确认后的记录。

### 4.3 Activity Worker 扣款并上报结果

Activity Worker 拿到任务后执行 `ChargePayment`，由业务代码调用支付服务：

```text
Activity Worker → 支付服务 API → 返回扣款结果
```

扣款成功后，Worker 将结果上报 Temporal。History Service 写入包含结果的 `ActivityTaskCompleted` 事件，并安排一个新的 Workflow Task，让 Workflow 知道扣款已经完成。

之前的 Workflow Task 已在返回“安排 Activity”的指令后结束；整个 Workflow 则仍在运行，只是在等待扣款结果。新的 Workflow Task 是下一次推进 Workflow 的机会，可以由同一个 Worker 或另一个 Worker 处理。

### 4.4 Workflow 继续并结束

Workflow Worker 拿到新的 Workflow Task，使用扣款结果继续执行。例子中没有其他步骤，于是向 Server 返回“完成 Workflow”的指令，History Service 写入 `WorkflowExecutionCompleted` 事件，将该次运行标记为完成。

把四步串起来：

```mermaid
sequenceDiagram
    participant App as 业务应用
    participant H as History Service
    participant M as Matching Service
    participant WW as Workflow Worker
    participant AW as Activity Worker
    participant Pay as 支付服务

    App->>H: 启动订单 Workflow
    Note over H: 记录 WorkflowExecutionStarted
    H->>M: 提交 Workflow Task
    WW->>M: 轮询并获取 Workflow Task
    WW->>H: Command：安排扣款 Activity
    Note over H: 记录 ActivityTaskScheduled
    H->>M: 提交 Activity Task
    AW->>M: 轮询并获取 Activity Task
    AW->>Pay: 调用扣款 API
    Pay-->>AW: 扣款结果
    AW->>H: 上报 Activity 完成和结果
    Note over H: 记录 ActivityTaskCompleted
    H->>M: 提交新的 Workflow Task
    WW->>M: 轮询并获取 Workflow Task
    WW->>H: Command：完成 Workflow
    Note over H: 记录 WorkflowExecutionCompleted
```

图中的箭头是逻辑上的交互；实际请求会经过 Frontend，History 向 Matching 交付任务也有内部队列。后文会解释内部队列为什么存在。

**等待 Activity 期间，Workflow 不需要占用一个 Worker 的 goroutine 一直等待。** Temporal 保存进度；Activity 有结果后，再安排 Workflow Task。

### 4.5 Event 从哪里来？

上面的事件由 History Service 根据请求、Workflow 指令和 Worker 上报的结果生成。它们按 Workflow Run 组成 **Event History（事件历史）**，例如：

```text
WorkflowExecutionStarted    Workflow 已启动
ActivityTaskScheduled       已安排扣款 Activity
ActivityTaskCompleted       扣款 Activity 已完成，包含结果
WorkflowExecutionCompleted  Workflow 已完成
```

这是简化后的历史；实际还包含 Workflow Task 等事件。Event 也可能由其他输入触发：例如 Workflow 的定时器到期会产生 `TimerFired`，外部向 Workflow 发送 Signal 会产生 `WorkflowExecutionSignaled`。

Event 记录的是 Temporal 已确认的过程，不是用户为每次函数调用手写的日志。History Service 将它们保存到持久化存储；以 PostgreSQL 为例，事件数据存放在 `history_node` 表。Workflow 可以根据这些事件恢复执行位置。

### 4.6 History 源码分层：从请求到状态与任务

下面展开 3.1 中的 History Service。图中的名称来自本地 Go 源码；`Impl` 后缀通常表示接口的一种实现。这里的连线表示主要依赖或数据流，不保证每条线都是一次直接函数调用。

```mermaid
flowchart TB
    FE[frontend.WorkflowHandler<br/>外部请求入口]
    HH[history.Handler<br/>History 内部 RPC 入口]
    SC[shard.ControllerImpl<br/>管理本机负责的 Shard]

    subgraph ONE[一个 History Shard 的运行上下文]
        SH[shard.ContextImpl<br/>Shard 元信息和持久化访问]
        ENG[historyEngineImpl<br/>处理请求并管理内部队列]
        CACHE[workflow/cache.Cache<br/>缓存 Workflow 上下文]
        CTX[workflow.ContextImpl<br/>一个 Workflow Run 的上下文和锁]
        MS[workflow.MutableStateImpl<br/>当前状态与变更]
        HB[historybuilder.HistoryBuilder<br/>构造 History Event]
        TG[workflow.TaskGeneratorImpl<br/>生成内部任务]
        Q[queues.Queue 接口<br/>Transfer 和 Timer 等队列]
        SH --- ENG
        ENG --> CACHE --> CTX --> MS
        MS --> HB
        MS --> TG
        ENG --> Q
    end

    EM[persistence.ExecutionManager 接口<br/>Workflow、History、内部任务]
    SM[persistence.ShardManager 接口<br/>Shard 状态]
    DB[(持久化数据库)]
    MATCH[Matching Service]

    FE -->|historyClient RPC| HH
    HH -->|定位负责的 Shard| SC
    SC -->|持有 / 管理| SH
    HH -->|获取 Shard 对应 Engine| ENG
    CTX -->|提交状态变更| EM
    SH -->|读写 Shard 信息| SM
    Q -->|读取内部任务| EM
    Q -->|Transfer 或 Activity 重试派发| MATCH
    EM --> DB
    SM --> DB
```

从上到下看：

1. `frontend.WorkflowHandler` 接收 SDK 请求。启动 Workflow 时，它调用 History 的 `StartWorkflowExecution`；Worker 上报结果也经过 Frontend。[Frontend 入口](../../codes/temporal/service/frontend/workflow_handler.go)
2. `history.Handler` 通过 `shard.ControllerImpl` 找到负责的 Shard；`shard.ContextImpl` 和 `historyEngineImpl` 承载该 Shard 的处理上下文和内部队列。[History Handler](../../codes/temporal/service/history/handler.go) · [Shard Controller](../../codes/temporal/service/history/shard/controller_impl.go) · [History Engine](../../codes/temporal/service/history/history_engine.go)
3. 处理某个 Workflow 时，`workflow/cache.Cache` 可复用 `workflow.ContextImpl`；后者包含该 Workflow 的锁与 `MutableState`。`MutableStateImpl` 维护 Activity、Timer 等当前信息，通过 `HistoryBuilder` 构造事件，通过 `TaskGeneratorImpl` 生成后续待办。[Workflow Context](../../codes/temporal/service/history/workflow/context.go) · [MutableStateImpl](../../codes/temporal/service/history/workflow/mutable_state_impl.go) · [TaskGenerator](../../codes/temporal/service/history/workflow/task_generator.go)
4. `persistence.ExecutionManager` 和 `persistence.ShardManager` 是持久化接口，不是独立服务：前者管理 Workflow、History 和内部任务，后者管理 Shard 信息。它们的实现再调用数据库。[持久化接口](../../codes/temporal/common/persistence/data_interfaces.go)

一个 History Service 进程可以负责多个 Shard；图中的 Workflow Context 和 Mutable State 则对应某一个 Workflow Run。缓存对象可以被释放，可靠数据保存在持久化存储中。

### 4.7 Matching 源码分层：从队列到等待中的 Worker

Matching 将同一个 Task Queue 拆成分区。下面展开其中一个分区的任务匹配和排队路径：

```mermaid
flowchart TB
    ADD[History 调用 AddActivityTask<br/>或 AddWorkflowTask]
    POLL[Worker 经 Frontend<br/>调用 PollActivityTaskQueue 等]
    MH[matching.Handler<br/>Matching RPC 入口]
    ME[matchingEngineImpl<br/>定位和管理分区]
    PM[taskQueuePartitionManagerImpl<br/>管理一个 Task Queue 分区]
    PQ[physicalTaskQueueManagerImpl<br/>管理分区内的一组物理队列]
    MATCHER[priTaskMatcher<br/>将任务匹配给等待中的 poller]
    BACKLOG[backlogManager 接口<br/>管理无法直接匹配的积压任务]
    TM[persistence.TaskManager<br/>Matching 队列和任务持久化接口]
    DB[(tasks / task_queues 等表)]
    HIST[History Service<br/>RecordActivityTaskStarted 等]

    ADD --> MH
    POLL --> MH
    MH --> ME --> PM --> PQ
    PQ -->|尝试直接匹配| MATCHER
    PQ -->|不能直接匹配时排队| BACKLOG
    BACKLOG -->|读写普通积压队列| TM --> DB
    ME -->|记录任务开始| HIST
    MATCHER -->|匹配后返回任务| POLL
```

`taskQueuePartitionManagerImpl` 持有默认队列及可能存在的版本队列；`physicalTaskQueueManagerImpl` 内含 `priTaskMatcher` 和 `backlogManager`。匹配成功时可以直接交给等待中的 Worker；需要排队时，积压管理器将任务写入持久化存储，之后再读取并参与匹配。公平调度模式还可能使用 `persistence.FairTaskManager`，图中只画普通接口。[Matching Engine](../../codes/temporal/service/matching/matching_engine.go) · [分区管理器](../../codes/temporal/service/matching/task_queue_partition_manager.go) · [物理队列管理器](../../codes/temporal/service/matching/physical_task_queue_manager.go) · [backlogManager](../../codes/temporal/service/matching/backlog_manager.go)

`RecordActivityTaskStarted` 是匹配过程与 History 状态管理的交点：Matching 向 History 记录任务开始，再向 Worker 返回任务。它不表示 Activity 的业务函数在 Matching 里运行。[记录 Activity 开始](../../codes/temporal/service/matching/matching_engine.go)

### 4.8 一次 Activity 调度在源码中经过哪些对象？

将前两张图连起来，观察 Workflow 决定调用 Activity 后，Server 如何创建和交付任务：

```mermaid
sequenceDiagram
    participant WW as Workflow Worker / SDK
    participant F as frontend.WorkflowHandler
    participant H as history.Handler / historyEngineImpl
    participant CMD as workflowTaskCompletedHandler
    participant MS as workflow.MutableStateImpl
    participant DB as ExecutionManager / DB
    participant X as transferQueueActiveTaskExecutor
    participant M as matchingEngineImpl
    participant AW as Activity Worker / SDK

    WW->>F: RespondWorkflowTaskCompleted：ScheduleActivityTask
    F->>H: 转发完成请求
    H->>CMD: 处理 Workflow Task 的 Commands
    CMD->>MS: AddActivityTaskScheduledEvent
    Note over MS: HistoryBuilder 构造事件；TaskGeneratorImpl 生成 Activity 内部任务
    H->>DB: 追加事件，提交 Mutable State 和内部任务
    Note over X: History 队列读取待办并调度执行
    X->>MS: 检查 Activity 当前状态
    X->>M: AddActivityTask
    AW->>F: PollActivityTaskQueue
    F->>M: 转发轮询请求
    M->>H: RecordActivityTaskStarted
    M-->>F: 返回 Activity Task
    F-->>AW: 返回 Activity Task
    AW->>AW: 执行 Activity 业务函数
    AW->>F: RespondActivityTaskCompleted 或 Failed
    F->>H: 转发执行结果
```

图中将缓存、锁、重试和 Matching 排队等细节折叠了；持久化的具体一致性边界见 7.6。源码入口：[处理 ScheduleActivityTask](../../codes/temporal/service/history/api/respondworkflowtaskcompleted/workflow_task_completed_handler.go) · [生成 Activity 内部任务](../../codes/temporal/service/history/workflow/task_generator.go) · [Transfer 任务执行](../../codes/temporal/service/history/transfer_queue_active_task_executor.go) · [Matching 接收任务](../../codes/temporal/service/matching/matching_engine.go)。

## 5. Workflow 是如何恢复执行位置的？

Temporal 保存的是事件和状态，不是 Go goroutine 的内存快照。

例如订单流程已经有这些事件：

```text
Workflow 已启动
已安排扣款 Activity
扣款 Activity 已完成，结果为成功
```

当另一个 Worker 需要恢复这个 Workflow 时，SDK 根据事件历史重放 Workflow 代码：

1. 从 Workflow 入口重新执行代码。
2. 代码运行到“调用扣款 Activity”时，SDK 从历史中识别出这个 Activity 已经完成，并使用历史中记录的结果。
3. Workflow 根据该结果继续往后执行，产生新的指令。

因此，**重放已经完成的 Activity 不等于再次调用支付服务**。SDK 利用历史结果恢复 Workflow 的逻辑执行过程；Activity 是否再次实际执行，要看它的结果是否已被 Server 确认，以及重试状态。

Workflow Worker 有有效缓存时，可以继续使用缓存的执行上下文；缓存失效或任务转给其他 Worker 时，才需要通过历史恢复。Workflow 代码必须遵守确定性约束：相同历史应能产生与历史一致的指令序列。网络请求等有副作用的操作应放在 Activity 中。

这里的“已保存进度”指 Server 保存了**足以恢复执行的信息**，不是序列化了用户代码中的调用栈。Temporal 对事件历史与重放的设计说明见 [架构概览](../../codes/temporal/docs/architecture/README.md)。

## 6. 失败后怎么重试？

先区分三个对象。它们名字相似，但重试的范围不同：

| 失败对象 | 例子 | 重试范围 |
| --- | --- | --- |
| Activity | 支付 API 返回可重试错误，或 Activity 执行超时 | 再执行一次该 Activity；仍属于原来的 Workflow Run |
| Workflow Task | Workflow Worker 处理任务时崩溃，或任务超时 | 重新安排一次 Workflow Task；仍属于原来的 Workflow Run |
| Workflow Execution | Workflow 整体失败，并配置了适用的 Workflow Retry Policy | 创建新的 Workflow Run，使用新的 `run_id`，从 Workflow 入口开始 |

### 6.1 如何知道 Activity 失败了？

Activity Worker 执行完后，如果业务函数返回错误，Worker 会将失败上报 Server。但 Worker 崩溃或网络中断时，它可能来不及上报；Server 无法仅凭没有收到消息确定发生了什么，只能根据超时判断这次任务没有按时完成。

Activity 有几种不同的时间限制：

| 超时 | 从哪里开始计算 | 限制什么 |
| --- | --- | --- |
| Schedule-to-Start | Activity Task 被安排后 | 等待 Worker 开始执行的时间 |
| Start-to-Close | 某次 Activity 开始执行后 | 单次执行时间 |
| Schedule-to-Close | Activity 最初被安排后 | 包括多次尝试和退避在内的总时间 |
| Heartbeat | 本次 Activity 开始或上次收到心跳后 | Server 等待下一次 Activity 心跳的时间 |

例如，一个 Activity 最长可能运行一小时，只设置一小时的 Start-to-Close Timeout，Worker 在第 5 分钟崩溃后，Server 可能要等很久才发现任务超时。Heartbeat 可以为长任务提供更短的失联检测时间。

### 6.2 Heartbeat：谁发送，解决什么问题？

**Activity 代码主动记录心跳，运行它的 Worker 通过 SDK 将心跳发送给 Temporal Server。** 心跳针对的是某次 Activity 执行，不是一个自动替所有 Activity 报告健康状况的 Worker 心跳。

例如，一个 Activity 分批导入数据。业务代码每完成一批，调用 Go SDK 的 `activity.RecordHeartbeat(ctx, completedBatch)`，附带已完成的批次：

```text
Activity 代码完成一批
  → 调用 RecordHeartbeat，传入进度
  → Worker 中的 SDK 将心跳发送给 Temporal Server
  → Server 更新该 Activity 的心跳信息
```

需要同时设置 Activity 的 `HeartbeatTimeout`，并选择合适的心跳时机。如果 Server 在该时间内没有收到心跳，就会判定这次 Activity 心跳超时，再根据重试策略处理。**只设置超时不会让业务代码自动报告进度；只调用 RecordHeartbeat 也不等于已经设置了心跳超时。** 首次心跳在 Activity 开始后计时，后续从最近一次收到的心跳计时。

如果心跳携带了进度，重试时 Activity 可以用 `activity.GetHeartbeatDetails` 读取 Server 保存的最近一次进度，再由业务代码决定从哪里继续。例如上次报告已完成第 5 批，就从第 6 批处理。Temporal 不会自动跳过已处理的数据；心跳也可能被 SDK 限流或因故障未及时送达，因此重试可能从较早的进度恢复，已经执行的操作仍需能安全重复。

心跳超时只说明 Server 没有按时收到心跳，不能证明原 Worker 已停止：网络中断时，旧 Activity 可能仍在运行，而新的尝试已经开始。对扣款、文件写入等副作用，仍需幂等或其他并发控制。

Go SDK 的心跳 API 见 [Activity 官方文档](https://pkg.go.dev/go.temporal.io/sdk/activity#RecordHeartbeat)；Server 接收心跳的代码见 [RecordActivityTaskHeartbeat](../../codes/temporal/service/history/api/recordactivitytaskheartbeat/api.go)。异步 Activity 完成等特殊场景也可以由外部客户端发送心跳，此处讨论普通 Worker 执行的 Activity。

### 6.3 Activity 失败后如何重试？

假设扣款 API 返回临时错误，Activity Worker 向 Temporal 上报失败。

History Service 不会盲目立即重试，而是先根据 Activity 的重试策略判断：

- 错误是否允许重试；
- 是否已经达到最大执行次数；
- 下一次重试是否会超过允许的总期限；
- Activity 是否已经被取消。

如果还可以重试，History 更新 Activity 的当前状态，记录最近一次失败、下一次尝试的时间和尝试次数，然后保存一条**定时任务**。到时间后，History 再把 Activity Task 交给 Matching，由 Worker 拉取并执行。

```text
Worker 上报失败
  → History 判断重试策略
  → 保存下一次尝试的时间
  → 定时任务到期
  → Matching 分发 Activity Task
  → Worker 再次执行
```

通常使用指数退避，避免失败后不停地立即请求下游。例如初始等待 1 秒、系数为 2、上限足够大时，连续失败后的等待时间依次为 1、2、4 秒。`maximum_attempts` 包含第一次执行：设为 3 表示总共最多执行 3 次。

如果达到上限或遇到不可重试错误，Activity 结束为失败，History 安排 Workflow Task；Workflow 代码可以决定如何处理这个最终失败。

**不是每一次中间失败都一定追加一条完整的 Activity 失败事件到 Event History。** 当 Activity 仍将重试时，Server 会在当前状态中维护尝试次数和最近失败等信息；最终不再重试时再记录最终失败并推进 Workflow。

源码入口：[Activity 失败处理](../../codes/temporal/service/history/api/respondactivitytaskfailed/api.go)、[重试判断](../../codes/temporal/service/history/workflow/mutable_state_impl.go)、[退避计算](../../codes/temporal/service/history/workflow/retry.go)、[重试定时任务](../../codes/temporal/service/history/timer_queue_active_task_executor.go)。

### 6.4 Workflow Task 重试和 Workflow 整体重试

如果 Workflow Worker 在处理 Workflow Task 时崩溃，Server 可以再次安排 Workflow Task。Worker 根据已有 History 恢复；这还是**同一个 Run**。

如果 Workflow 代码最终使整个 Workflow 失败，且配置的 Workflow Retry Policy 允许重试，Server 关闭当前 Run，创建新的 Run。新 Run 使用同一个 `workflow_id` 和新的 `run_id`，从入口执行。前一个 Run 已经调用过的 Activity 在新 Run 中可能再次调用，因此外部操作的幂等性仍由业务保证。

Workflow 整体失败的处理见 [Workflow Command Handler](../../codes/temporal/service/history/api/respondworkflowtaskcompleted/workflow_task_completed_handler.go)。

## 7. 数据到底保存在哪里？

前面的流程反复提到“保存事件、状态和任务”。它们分别回答三个问题：

| 数据 | 回答的问题 | 订单例子 |
| --- | --- | --- |
| Event History | 已确认发生过什么？ | 已安排扣款、扣款已完成、结果是什么 |
| Mutable State | 现在是什么状态？ | Workflow 是否运行中、Activity 是否待处理、当前是第几次尝试 |
| Task | 接下来需要做什么？ | 把 Activity 交给 Worker，或在 2 秒后检查重试 |

下面将这些数据与 PostgreSQL 表对应起来。实线表示逻辑归属或关联，虚线表示主要存储位置；它不是数据库外键图，一个方框也不一定对应一条记录。

```mermaid
flowchart TB
    WID[Workflow 身份<br/>namespace + workflow_id]
    RUN[一次 Workflow Execution<br/>再加 run_id]
    SHARD[History Shard<br/>负责一组 Workflow 的管理]
    EVENTS[HistoryEvent<br/>已确认发生的事件]
    STATE[WorkflowMutableState<br/>当前执行状态摘要]
    AI[ActivityInfo<br/>待处理 Activity 的状态和心跳]
    TI[TimerInfo<br/>未完成的 Workflow Timer]
    HT[tasks.Task<br/>ActivityTask、ActivityTimeoutTask 等]
    MT[TaskInfo<br/>Matching 中等待 Worker 的任务]

    WID -->|包含多次运行| RUN
    SHARD -->|管理| RUN
    RUN -->|对应| EVENTS
    RUN -->|对应| STATE
    STATE -->|包含| AI
    STATE -->|包含| TI
    RUN -->|状态变更时生成| HT
    HT -->|部分任务经处理后交付| MT

    EX[(executions<br/>current_executions)]
    HI[(history_node<br/>history_tree)]
    AM[(activity_info_maps)]
    TIM[(timer_info_maps)]
    HDB[(transfer_tasks<br/>timer_tasks)]
    MDB[(tasks / tasks_v2<br/>task_queues / task_queues_v2)]
    SDB[(shards)]

    STATE -.->|执行信息与状态| EX
    EVENTS -.->|事件数据与分支| HI
    AI -.->|当前信息| AM
    TI -.->|当前信息| TIM
    HT -.->|任务记录| HDB
    MT -.->|需要排队时| MDB
    SHARD -.->|元信息与队列进度| SDB
```

这里的 `TimerInfo` 是 Workflow 自己等待的定时器的当前状态；History 内部的 Timer Task 是 Server 为检查超时、触发重试或触发 Workflow Timer 而创建的待办。两者有关联，但不是同一个对象。只有需要排队的 Matching 任务才会写入 Matching 的任务表。

`WorkflowMutableState`、`ActivityInfo`、`TimerInfo` 和 `TaskInfo` 是持久化用的 protobuf 数据类型；History 运行时通过 `MutableStateImpl` 等 Go 对象处理它们。图中的 History 内部 `tasks.Task` 是 Go 接口，不是 `timer_tasks` 表中的某个固定 protobuf 类型。[持久化数据定义](../../codes/temporal/proto/internal/temporal/server/api/persistence/v1/workflow_mutable_state.proto) · [内部任务接口](../../codes/temporal/service/history/tasks/task.go) · [Matching TaskInfo](../../codes/temporal/proto/internal/temporal/server/api/persistence/v1/tasks.proto)

### 7.1 Event History：用于恢复 Workflow

每次 Workflow Run 都有自己的事件历史。例如：

```text
WorkflowExecutionStarted
WorkflowTaskScheduled
WorkflowTaskStarted
WorkflowTaskCompleted
ActivityTaskScheduled
ActivityTaskStarted
ActivityTaskCompleted
WorkflowTaskScheduled
...
WorkflowExecutionCompleted
```

事件可以携带数据，例如 Activity 的输入或结果。普通情况下历史是一条事件序列；Reset 等操作可能形成分支。

在 PostgreSQL schema 中，`history_node` 保存事件数据，`history_tree` 保存分支元数据。见 [History 表结构](../../codes/temporal/schema/postgresql/v12/temporal/schema.sql)。

### 7.2 Mutable State：供 Server 读取的当前状态摘要

如果每处理一次请求都从头扫描整个 History，成本会很高。History Service 因此维护并持久化一份 **Mutable State（可变状态）**，概括 Workflow 当前情况：

```text
一个 Workflow Run 的 Mutable State
├── Workflow 类型、Task Queue、运行状态
├── 当前 Workflow Task 的信息
├── 尚未完成的 Activity 信息
├── 尚未完成的 Timer 信息
└── 尚未完成的子 Workflow 等信息
```

例如 `ActivityInfo` 包含 Activity ID、类型、任务队列、当前尝试次数、超时、重试策略、最近一次失败和 heartbeat 进度。它描述的是 Server 当前需要管理的状态，不是 Activity 函数的内存快照。

逻辑结构见 [WorkflowMutableState](../../codes/temporal/proto/internal/temporal/server/api/persistence/v1/workflow_mutable_state.proto) 和 [ActivityInfo](../../codes/temporal/proto/internal/temporal/server/api/persistence/v1/executions.proto)。

### 7.3 PostgreSQL 中的主要表

这些是持久化实现的物理表，不是要求业务方直接操作的业务表：

| 表 | 作用 | 关键定位字段 |
| --- | --- | --- |
| `executions` | 保存每个 Workflow Run 的主要执行信息和状态 | `shard_id`、`namespace_id`、`workflow_id`、`run_id` |
| `current_executions` | 通过 Workflow ID 找当前 Run | `shard_id`、`namespace_id`、`workflow_id` |
| `activity_info_maps` | 保存 Workflow 中需要管理的 Activity 当前信息 | Workflow Run 标识、`schedule_id` |
| `timer_info_maps` | 保存 Workflow 中需要管理的 Timer 信息 | Workflow Run 标识、`timer_id` |
| `history_node` / `history_tree` | 保存事件数据和历史分支元数据 | `shard_id`、`tree_id`、`branch_id` 等 |

表中的许多具体内容通过 `data` 等二进制字段保存，而不是每个字段都对应一个 SQL 列；编码由相应的 encoding 字段标识。完整定义见 [PostgreSQL schema](../../codes/temporal/schema/postgresql/v12/temporal/schema.sql)。

### 7.4 两套任务队列：History 内部队列与 Matching 队列

这两套队列服务于不同目的：

1. **History 内部任务队列**：History Service 用来执行 Server 自己的待办。例如：把 Activity Task 交给 Matching，或者在重试时间到期时再次派发。
2. **Matching Task Queue**：Workflow Worker 和 Activity Worker 轮询的队列，用于把业务任务分发给 Worker。

以 PostgreSQL 为例：

| 表 | 用途 |
| --- | --- |
| `transfer_tasks` | History 内部需要尽快处理的派发等任务 |
| `timer_tasks` | History 内部带到期时间的任务，例如超时和 Activity 重试 |
| `history_immediate_tasks` / `history_scheduled_tasks` | 其他即时或定时的 History 任务类别 |
| `tasks` / `tasks_v2` | Matching 中需要持久化排队的 Workflow 或 Activity Task |
| `task_queues` / `task_queues_v2` | Matching 队列的持久化元信息 |

Matching 能直接将任务交给正在等待的 Worker 时，可以进行 **sync match（直接匹配）**，不一定先把该任务写入 Matching 的任务表；不能直接匹配时才可能持久化排队。实现见 [Task Queue 分区管理](../../codes/temporal/service/matching/task_queue_partition_manager.go)。

### 7.5 History 如何管理定时任务？

以 Activity 心跳超时为例：History 需要在指定时间检查 Activity 是否仍未发送心跳。**定时任务**是数据库里记录的待办；**内存定时器**是 History 进程里用于唤醒队列处理器的工具。它们各司其职：任务负责在重启后保留待办，定时器负责决定何时醒来检查。

```mermaid
flowchart TB
    MS[workflow.MutableStateImpl<br/>更新 Activity 状态]
    TG[workflow.TaskGeneratorImpl<br/>生成 ActivityTimeoutTask 等]
    EM[persistence.ExecutionManager<br/>提交和读取内部任务]
    DB[(timer_tasks<br/>任务及可处理时间)]
    ENG[historyEngineImpl.NotifyNewTasks]
    Q[queues.scheduledQueue<br/>事件循环、向前查询、通知]
    GATE[timer.LocalGateImpl<br/>封装 time.Timer]
    READER[queues.ReaderImpl<br/>分批读取可处理范围]
    SCHED[queues.Scheduler<br/>调度内部任务]
    EX[timerQueueActiveTaskExecutor<br/>按任务类型处理]
    SH[(shards<br/>持久化队列处理进度)]

    MS --> TG -->|待办加入状态变更| EM --> DB
    ENG -->|NotifyNewTasks| Q
    Q -->|查询最近任务| EM
    Q -->|设置唤醒时间| GATE
    GATE -->|到期信号| Q
    Q -->|开放可读取范围| READER
    READER -->|GetHistoryTasks| EM
    READER -->|提交任务| SCHED --> EX
    EX -->|检查最新 Activity 状态| MS
    Q -.->|检查点 / 恢复进度| SH
```

图中 `scheduledQueue` 通过 `queueBase` 管理读取范围和检查点，`ReaderImpl` 将读取到的任务交给 `Scheduler`；`timerQueueActiveTaskExecutor` 再按任务类型执行，例如检查 Activity 超时，或将到期的 Activity 重试交给 Matching。图中省略了队列执行器封装、限流和错误重试。[队列读取器](../../codes/temporal/service/history/queues/reader.go) · [定时队列执行器](../../codes/temporal/service/history/timer_queue_active_task_executor.go)

事件循环等待新任务通知、内存定时器到期等事件；它会查询数据库，但不是不断紧密循环查询。查询窗口在内存中计算：找到最近任务就等待其到期；窗口内没有任务就等待到窗口末尾，或由更早的新任务通知提前唤醒。

内存定时器和 channel 会随进程重启消失；已持久化的任务和 Shard 的队列进度用于重建处理。定时器到期不意味着 Activity 一定超时：处理器还要检查最新心跳、尝试次数和 Workflow 状态，防止用过期待办作出错误决定。定时任务可能延迟处理，不能当作精确的实时闹钟。

源码入口：[定时队列事件循环与查询](../../codes/temporal/service/history/queues/queue_scheduled.go)、[内存定时器](../../codes/temporal/common/timer/local_gate.go)、[Activity 超时处理](../../codes/temporal/service/history/timer_queue_active_task_executor.go)。

### 7.6 为什么要先保存内部任务，再发给 Matching？

以安排 Activity 为例，History 需要完成两件事：

1. 更新 Workflow 状态，记录 Activity 已被安排。
2. 确保 Activity Task 最终被交给 Matching。

如果先更新数据库，再直接调用 Matching，中间崩溃就可能出现“状态说 Activity 已安排，但任务没有发出去”。

Temporal 在更新 Mutable State 时，同时持久化一条待派发的 Transfer Task。之后 History 的后台处理器读取 Transfer Task，调用 Matching 的 `AddActivityTask`；处理器或服务暂时失败后可以继续处理。这个设计类似 **Transactional Outbox**：先可靠记录待办，再异步完成跨服务调用。

具体一致性边界是：Mutable State 与 History 内部任务通过数据库事务保持一致；History Event 与 Mutable State 的一致性通过记录事件位置等机制维护。**不能把它简化成所有事件、状态和 Matching 任务都在同一个数据库事务里提交。** 见 [History Service 一致性说明](../../codes/temporal/docs/architecture/history-service.md)。

## 8. 回到最初的四个问题

1. **怎么调度 Workflow？** 启动、Activity 完成、Timer 到期等事件使 History 安排 Workflow Task；Matching 将任务分发给轮询的 Workflow Worker。
2. **怎么执行 Activity？** Workflow Worker 返回安排 Activity 的指令；History 创建 Activity Task；Matching 分发；Activity Worker 执行业务代码并上报结果。
3. **怎么重试？** Activity 失败后由 History 根据重试策略保存定时任务，到期后再次派发；Workflow Task 和整个 Workflow Run 的重试范围不同。
4. **状态怎么存？** Event History 保存已确认事件；Mutable State 保存当前状态摘要；内部任务和 Matching 任务记录后续待办。Workflow 恢复依靠 History 重放，而不是恢复进程调用栈。

## 参考源码

- [Temporal Server 架构概览](../../codes/temporal/docs/architecture/README.md)
- [History Service 架构与一致性](../../codes/temporal/docs/architecture/history-service.md)
- [Workflow 生命周期](../../codes/temporal/docs/architecture/workflow-lifecycle.md)
- [Workflow Task 类型](../../codes/temporal/docs/architecture/speculative-workflow-task.md)
- [PostgreSQL 核心表结构](../../codes/temporal/schema/postgresql/v12/temporal/schema.sql)

本文覆盖普通 Workflow Task 和由 Server 调度的普通 Activity；Local Activity、跨集群复制和 Worker 版本路由不在本文展开。
