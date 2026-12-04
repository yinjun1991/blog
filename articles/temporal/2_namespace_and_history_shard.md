# Temporal 的 Namespace 和 History Shard

Temporal Server 要同时管理大量 Workflow。不同业务可能使用相同的 Workflow ID，一台机器也未必能处理所有 Workflow 的状态更新。

Temporal 用两个不同的概念解决这些问题：

- **Namespace** 是逻辑隔离空间：区分不同业务的 Workflow、Task Queue 和配置。
- **History Shard** 是 History Service 的工作划分单位：将 Workflow 分成多组，交给不同的 History Service 实例管理。

本文从分布式和分片的基础概念讲起，再沿着一个 Workflow 的请求看 Temporal 如何路由、存储和恢复。源码基于 `codes/temporal` 的 `873017418`，数据库表以 PostgreSQL 为例。关于 Workflow 和 Worker 的基础概念，见 [Temporal 如何调度、执行和恢复 Workflow](1_workflow_execution_and_persistence.md)。

## 1. 先认识分布式和分片

### 1.1 为什么需要多台机器？

假设一台机器上的程序负责处理所有订单：

```text
订单请求 → 服务实例 A → 数据库
```

随着请求增多，实例 A 的 CPU、内存或网络可能成为瓶颈。可以增加实例，让多个实例分担处理：

```text
                    ┌→ 服务实例 A ─┐
订单请求 → 请求入口 ├→ 服务实例 B ─┼→ 数据库
                    └→ 服务实例 C ─┘
```

这就是一种分布式系统：多个进程通过网络协作完成工作。它可以分担负载，也让系统有机会在某个实例故障后由其他实例继续服务。但多台机器还要解决新问题：**一个请求交给谁？多个实例同时修改同一份数据怎么办？**

### 1.2 什么是分片？

分片（Sharding）是把一个大集合拆成多个较小的部分。例如把订单分成 4 组：

```text
所有订单
├── 第 1 组：部分订单
├── 第 2 组：部分订单
├── 第 3 组：部分订单
└── 第 4 组：部分订单
```

系统可以按订单 ID 计算它属于哪一组，再把每组交给某个服务实例管理。这样无需为每笔订单单独安排负责人，只需管理“组到实例”的关系。

**分片不必然意味着分库分表。**

| 概念 | 拆分的是什么 | 例子 |
| --- | --- | --- |
| 逻辑分片 | 工作或数据的归属 | 订单分成 4 组，每组有一个编号 |
| 分表 | 数据库中的表 | 订单分别存入 `orders_1`、`orders_2` |
| 分库 | 数据库 | 订单分别存入多个数据库 |
| 服务扩容 | 处理请求的实例 | 增加订单服务进程 |

这些方式可以组合，但一个系统也可以有逻辑分片，数据仍在同一个数据库的同一张表里，只用 `shard_id` 字段区分。

## 2. Temporal 的整体结构

先看一个简化部署：两个业务共用一个 Temporal Cluster，History Service 有两个实例，底层使用同一个 PostgreSQL 数据库。

```mermaid
flowchart TB
    A[订单业务] --> F[Frontend Service]
    B[支付业务] --> F

    F --> H1[History 实例 A]
    F --> H2[History 实例 B]

    subgraph logical[History Shard：逻辑工作分组]
        S1[Shard 1]
        S2[Shard 2]
        S3[Shard 3]
        S4[Shard 4]
    end

    H1 -. 管理 .-> S1
    H1 -. 管理 .-> S2
    H2 -. 管理 .-> S3
    H2 -. 管理 .-> S4

    S1 --> DB[(PostgreSQL)]
    S2 --> DB
    S3 --> DB
    S4 --> DB
```

这是示意图，省略了 Matching Service、Worker 和其他内部组件。图里的 Shard 不是独立进程，也不是一张单独的数据库表；它是一组 Workflow 及其管理工作。数据库中不同 Shard 的记录可以共用同一张物理表。

| 组件或概念 | 职责 |
| --- | --- |
| Temporal Cluster | 一组协作提供服务的 Temporal Server 实例及其配置 |
| Frontend Service | 接收客户端请求，转发给内部服务 |
| Namespace | 区分业务的标识和配置 |
| History Shard | 划分 Workflow 状态管理工作 |
| History Service 实例 | 接收并处理其负责的 Shard 中的请求和内部任务 |
| 持久化数据库 | 保存 Workflow 状态、事件、任务和 Shard 元数据 |

## 3. Namespace：划分逻辑空间

### 3.1 为什么需要 Namespace？

订单团队和支付团队都可能用 `order-123` 作为 Workflow ID。如果两个团队共用一个 Temporal Cluster，需要区分这两个 Workflow。

```text
Namespace = orders，  Workflow ID = order-123
Namespace = payments，Workflow ID = order-123
```

两者属于不同 Namespace，是两个不同的 Workflow。Task Queue 的名称也有 Namespace 边界：不同 Namespace 可以各有一个同名队列。

Namespace 还保存一些配置，例如已结束 Workflow 的保留期。保留期到达后，Temporal 会安排清理这些已结束执行的数据；运行中的 Workflow 不按结束后的保留期清理。

### 3.2 Namespace 如何保存和使用？

创建 Namespace 时，Frontend 处理注册请求，生成并保存 Namespace 的元数据。PostgreSQL 的 `namespaces` 表中有这些字段：

| 字段 | 作用 |
| --- | --- |
| `id` | Namespace 的内部标识 |
| `name` | 用户使用的名称，如 `orders` |
| `data` / `data_encoding` | 序列化后的配置等元数据及其编码 |
| `notification_version` | Namespace 元数据变更相关的版本 |
| `is_global` | 是否为 Global Namespace |

客户端通常指定 Namespace **名称**；Server 在处理请求时通过 Namespace Registry 查找其内部 **ID** 和配置。服务会缓存 Namespace 元数据，因此不应理解为每个请求都必然查询 `namespaces` 表。[注册入口](../../codes/temporal/service/frontend/namespace_handler.go) · [Frontend 请求处理](../../codes/temporal/service/frontend/workflow_handler.go) · [Namespace Registry](../../codes/temporal/common/namespace/nsregistry/registry.go)

### 3.3 隔离到什么程度？

Namespace 提供名称、配置等逻辑边界，**不代表自动创建独立数据库、独立机器或独立的 History Service 实例**。在共享部署中，不同 Namespace 可以共用服务实例和数据库，因此仍需结合部署、权限和限流配置考虑资源与安全隔离。不同产品形态的隔离能力也可能不同。

## 4. History Shard：划分状态管理工作

### 4.1 一个 Shard 管什么？

一个 History Shard 负责一组 Workflow 的服务端管理工作，包括：

- 处理这些 Workflow 的状态变更请求；
- 管理与它们相关的内部任务，例如派发 Workflow Task、检查 Timer；
- 维护内部任务队列的处理进度。

Shard 负责的是 **Temporal Server 的状态管理**。业务 Workflow 和 Activity 代码仍由业务方运行的 Worker 执行。

一个 Shard 可以包含多个 Namespace 的 Workflow；一个 Namespace 的 Workflow 也可以分散到多个 Shard。两者是不同维度：

```mermaid
flowchart LR
    O1[orders / order-123] --> S1[Shard 1]
    O2[orders / order-456] --> S2[Shard 2]
    P1[payments / payment-1] --> S1
    P2[payments / payment-2] --> S2
```

图中的分配仅为示意，不代表这些 ID 实际计算出的 Shard。

### 4.2 Workflow 如何找到自己的 Shard？

这份源码用 Namespace ID 和 Workflow ID 计算：

```text
输入 = namespace_id + "_" + workflow_id
hash = FarmHash Fingerprint32(输入)
shard_id = hash % numHistoryShards + 1
```

`%` 是取余；`+ 1` 使 Shard ID 从 1 开始。例如 Shard 总数为 4，结果范围就是 1～4。**哈希的作用是把不同输入映射到固定范围内的编号**，不需要保存“每个 Workflow 属于哪个 Shard”的单独映射表。[计算源码](../../codes/temporal/common/util.go)

由此可以推导出：

- 相同 Namespace ID、Workflow ID 和 Shard 总数，会得到相同 Shard。
- Run ID 不参与计算。因此，同一 Namespace 中同一 Workflow ID 的多个 Run 会映射到同一 Shard。
- 不同 Namespace 的同名 Workflow 会分别计算，但结果仍可能相同：哈希映射允许多个 Workflow 落在同一 Shard。
- Shard 数量固定时，增加 History 实例不会改变 Workflow 到 Shard 的映射。

哈希有助于分散不同 Workflow，但不能保证请求量均匀：一个 Workflow 的请求量很大时，它仍会集中在自己的 Shard 上。

### 4.3 为什么不能随便修改 Shard 数量？

计算公式依赖 `numHistoryShards`。假设某个输入的哈希值为 10：

```text
Shard 数量为 4：10 % 4 + 1 = 3
Shard 数量为 8：10 % 8 + 1 = 3
```

这个输入碰巧没有变化，但其他哈希值可能变化。例如哈希值为 5 时，结果会从 2 变为 6。直接改配置后，系统可能按新编号查找，而已有状态仍按旧编号存储；只改配置并不能完成数据迁移。

因此，常规部署应在首次启动前设置 `persistence.numHistoryShards`，不能把它当作运行时扩容开关。扩容 History Service 实例与修改 Shard 数量是两件事。[官方配置说明](https://docs.temporal.io/references/service-configuration#numhistoryshards)

## 5. Shard 如何分配给 History 实例？

### 5.1 两次映射

一次 Workflow 请求要经过两层定位：

```text
Namespace ID + Workflow ID
        │
        │ 哈希和取余
        ▼
    Shard ID
        │
        │ 根据 History 服务成员信息查找
        ▼
History Service 实例
```

第一层回答“这个 Workflow 属于哪个 Shard”；第二层回答“现在哪个实例负责这个 Shard”。

第二层需要回答两个问题：现在有哪些 History 实例？给定这些实例，Shard 应该交给谁？Temporal 分别用**成员发现**和**一致性哈希环**解决。这里的负责人是算出来的，并非为每个 Shard 单独发起一次选举。

### 5.2 哪些组件负责分配？

| 组件 | 职责 |
| --- | --- |
| Membership Monitor | 帮助实例加入成员网络，并维护实例的数据库心跳 |
| Service Resolver | 获取对应服务的成员，根据 Shard ID 在哈希环上查找负责人 |
| Shard Controller | 每个 History 实例都有一个；检查自己应负责哪些 Shard，并加载或卸载它们 |
| History 客户端 | 根据 Shard ID 查找实例地址，并向该实例发送请求 |
| 持久化数据库 | 保存启动成员发现所需的实例记录，以及 Shard 的所有权代数和队列进度 |

这些组件没有一张需要由中央调度器逐条维护的 `shard_id → 实例` 映射表。各实例根据自己看到的成员集合和相同算法计算归属；但成员信息传播需要时间，**“算出应该负责”不等于已经安全接管**。接管还需要数据库配合，防止旧负责人继续写入。

### 5.3 实例如何发现彼此？

这份源码默认使用 **Ringpop** 做成员管理，不需要部署 ZooKeeper。Ringpop 是 Temporal 引入的 Go 库，运行在 Temporal Server 进程内；Temporal 自己的代码负责调用它，并将成员发现与持久化、服务路由连接起来。源码也支持配置静态服务地址，改用静态成员解析器。[依赖](../../codes/temporal/go.mod) · [成员模块选择](../../codes/temporal/temporal/fx.go)

一个新 History 实例 C 启动时，首先要找到已经运行的 Temporal 实例。默认实现借助持久化数据库中的 `cluster_membership` 表：

```mermaid
sequenceDiagram
    participant C as 新实例 C
    participant DB as Temporal 持久化数据库
    participant A as 已有实例 A
    participant B as 已有实例 B

    C->>DB: 写入自己的地址、角色和心跳
    C->>DB: 查询近期有心跳的成员地址
    DB-->>C: 返回启动时可联系的地址
    C->>A: 通过 Ringpop 加入成员网络
    A-->>C: 交换成员信息
    A-->>B: 传播成员变化
    Note over A,C: 各实例根据成员视图刷新本地哈希环
```

`cluster_membership` 是一个寻找初始节点的入口，不是保存 Shard 到实例映射的表。实例运行时继续向数据库更新心跳，方便后续加入的实例发现它。

这里有三种容易混淆的实例标识。以一个 History 实例为例：

| 信息 | 示例 | 用途 |
| --- | --- | --- |
| 服务地址 | `10.0.0.11:7234` | 接收 History gRPC 请求，也是当前实现中哈希环使用的实例身份 |
| 成员通信地址 | `10.0.0.11:6934` | Ringpop 节点之间交换成员信息 |
| `host_id` | 一次启动生成的 UUID | 标识数据库中的成员记录 |

端口只是示例，实际可以配置。源码中的 Service Resolver 将成员通信地址转换成服务地址，`hostInfo.Identity()` 返回该服务地址；它不使用 `cluster_membership.host_id` 计算哈希环位置。[地址转换](../../codes/temporal/common/membership/ringpop/service_resolver.go) · [实例身份](../../codes/temporal/common/membership/ringpop/hostinfo.go) · [成员记录](../../codes/temporal/common/membership/ringpop/monitor.go)

加入之后，Ringpop 使用 **SWIM / Gossip** 交换成员信息和探测节点状态：实例之间通过网络互相通信，逐步传播成员加入、离开等信息。Service Resolver 根据 Ringpop 提供的可达成员视图构建本地哈希环；每次路由请求不需要查询 `cluster_membership` 表。

由于成员视图存在传播延迟，不同实例短时间内可能算出不同负责人。Temporal 还需要防止旧负责人继续写入，这部分在接管流程中说明。[注册与 Bootstrap](../../codes/temporal/common/membership/ringpop/monitor.go) · [成员变化处理](../../codes/temporal/common/membership/ringpop/service_resolver.go)

### 5.4 哈希环如何选择负责人？

先用简化例子理解：把哈希值排列成一个首尾相连的圆环，将实例映射到环上。给定 Shard ID 时，也计算它在环上的位置，再沿环查找负责人。

```text
                  环上的位置

             A ─────── Shard 3
            ↑               │
            └──── C ←──── B ←┘

按箭头方向查找：Shard 3 → 实例 B
```

图中假设沿箭头找到的第一个实例是 B，因此 B 是 Shard 3 的负责人。真实实现会给每个实例创建多个**虚拟节点**，即在环上占据多个位置，以改善分布；当前源码中每个实例默认使用 100 个虚拟节点。即便如此，各实例负责的 Shard 数量和实际负载也不保证完全相等。

Temporal 的 Service Resolver 创建环、放入对应服务的成员，然后通过 `Lookup` 查找。环的数据结构和查找算法由 Ringpop 的 [hashring 包](https://github.com/temporalio/ringpop-go/blob/v0.1.3/hashring/hashring.go)实现。[建环与查找](../../codes/temporal/common/membership/ringpop/service_resolver.go) · [虚拟节点配置](../../codes/temporal/common/dynamicconfig/constants.go)

同一次 `Lookup(shard_id)` 有两个主要用途：History 客户端用它找到请求目标；History 实例中的 Shard Controller 用它判断自己是否应该接管该 Shard。Controller 还在本进程内存中记录自己加载的 Shard 上下文，供后续请求和内部任务处理使用；这份本地记录不是整个集群的映射表。[请求路由](../../codes/temporal/client/history/redirector.go) · [所有权检查](../../codes/temporal/service/history/shard/ownership.go) · [本地 Shard 上下文](../../codes/temporal/service/history/shard/controller_impl.go)

### 5.5 实例增加或故障时

假设原来两个实例负责 4 个 Shard：

```text
实例 A：Shard 1、Shard 2
实例 B：Shard 3、Shard 4
```

新增实例 C 后，成员集合发生变化，部分 Shard 可以交给 C：

```text
实例 A：Shard 1
实例 B：Shard 3、Shard 4
实例 C：Shard 2
```

这只是示意，实际分配由成员信息和哈希环决定。成员变化后，Service Resolver 刷新本地哈希环，并通知 Shard Controller；Controller 检查归属，将新分配给自己的 Shard 加载起来，并关闭或卸载不再负责的 Shard。Controller 也会周期性检查归属。[成员变化监听](../../codes/temporal/service/history/shard/ownership.go) · [Shard 检查与接管](../../codes/temporal/service/history/shard/controller_impl.go)

一致性哈希使成员增减时通常只需调整一部分 Shard 的负责人。实例 A 故障时，其负责的 Shard 也需要由其他实例接手。

**变化的是“哪个实例负责 Shard”，不是“Workflow 换了哪个 Shard”。** 数据仍在持久化存储中，新负责人加载所需状态并继续处理。实例变动和故障切换期间可能出现短暂的重试或不可用。

重新部署也是成员变化的一种情况。假设旧实例 A 的服务地址为 `10.0.0.11:7234`，新实例 C 获得 `10.0.0.21:7234`：

1. C 启动并加入成员网络；A 正常停止时主动退出，若突然故障则由其他节点的故障检测发现。
2. 各进程收到成员变化后刷新本地哈希环。旧地址 A 离开、新地址 C 加入，部分 Shard 的查找结果随之变化；两者的先后顺序取决于部署过程。
3. Shard Controller 根据新结果加载或卸载 Shard。History 客户端也根据本地新结果发送请求；遇到携带新负责人地址的所有权错误时，可以重定向。[退出成员网络](../../codes/temporal/common/membership/ringpop/monitor.go) · [请求重定向](../../codes/temporal/client/history/redirector.go)

如果新进程复用了旧服务地址，稳定后的哈希身份和位置可以相同；但它不会继承旧进程的内存状态，仍需加入成员网络并接管 Shard。旧实例在数据库中的成员记录也不一定立即删除：启动发现会按近期心跳筛选，表里有旧记录不代表它仍在运行时哈希环中。

### 5.6 如何防止新旧负责人同时写入？

网络故障时，实例 A 可能只是与其他实例暂时失联，自己却不知道；实例 B 可能已经准备接手。此时不能只靠双方“认为自己是负责人”。

Temporal 为 Shard 保存一个递增的 `range_id`，可把它理解为**所有权代数**：

```mermaid
sequenceDiagram
    participant A as 旧负责人 A
    participant DB as 持久化数据库
    participant B as 新负责人 B

    Note over A,DB: A 持有 range_id = 10
    B->>DB: 获取 Shard，将 range_id 更新为 11
    DB-->>B: 更新成功
    A->>DB: 尝试写入，携带旧 range_id = 10
    DB-->>A: 版本不匹配，拒绝受保护的写入
    B->>DB: 写入，携带 range_id = 11
    DB-->>B: 检查通过，继续处理
```

在 PostgreSQL 的执行状态更新路径中，事务会读取并锁定 `shards` 对应行，检查请求携带的 `range_id` 与数据库记录是否一致；不一致则返回所有权丢失错误。[Shard 获取与代数更新](../../codes/temporal/service/history/shard/context_impl.go) · [SQL 检查](../../codes/temporal/common/persistence/sql/shard.go) · [执行状态事务](../../codes/temporal/common/persistence/sql/execution.go)

这里的 `range_id` 与上一篇讨论的 `last_write_version`、`db_record_version` 职责不同：它保护的是 **Shard 负责人的代数**。History Event 的写入还有单独的一致性处理，不能概括成所有数据库写入都只靠 `range_id` 保护。

## 6. 从启动 Workflow 到数据库写入

假设订单服务请求启动 `orders / order-123`。以下省略权限、冲突策略检查和部分内部细节：

```mermaid
sequenceDiagram
    participant App as 订单服务
    participant F as Frontend Service
    participant N as Namespace Registry
    participant R as History 客户端与成员解析器
    participant H as 负责的 History 实例
    participant DB as PostgreSQL

    App->>F: StartWorkflow(namespace=orders, workflow_id=order-123)
    F->>N: 查找 orders 的 Namespace ID
    N-->>F: 返回 Namespace ID 和配置
    F->>R: 转发启动请求
    Note over R: 根据 Namespace ID 和 Workflow ID 计算 Shard ID
    Note over R: 根据 Shard ID 查找负责的 History 实例
    R->>H: 发送请求
    H->>DB: 持久化 History 事件
    H->>DB: 保存执行状态、当前 Run 和内部任务
    H-->>F: 返回启动结果
    F-->>App: 返回 Run ID
```

实际写入不是把图中所有数据放在同一个数据库事务中。PostgreSQL 实现中，History 事件先写入；执行状态和相关内部任务等再通过事务提交，并使用其他机制维护一致性。完整执行过程见[上一篇文章](1_workflow_execution_and_persistence.md)。

## 7. 数据库里如何体现？

下面是简化后的数据，只展示用于理解归属的字段，值均为示意。真实 PostgreSQL schema 中的部分 ID 是二进制字段。

**`namespaces`：Namespace 元数据**

| id | name |
| --- | --- |
| ns-1 | orders |
| ns-2 | payments |

**`shards`：Shard 元数据**

| shard_id | range_id | data |
| --- | --- | --- |
| 1 | 10 | 序列化的 Shard 元数据 |
| 2 | 7 | 序列化的 Shard 元数据 |

**`cluster_membership`：实例的成员记录**

| host_id | role | rpc_address | last_heartbeat |
| --- | --- | --- | --- |
| host-A | history | 10.0.0.1 | 最近心跳时间 |
| host-B | history | 10.0.0.2 | 最近心跳时间 |

实际表中还有端口、会话开始时间和记录过期时间等字段。该表提供成员启动发现所需的信息；Shard 负责人由第 5 节介绍的哈希环计算。

**`executions`：Workflow Run 状态**

| shard_id | namespace_id | workflow_id | run_id |
| --- | --- | --- | --- |
| 1 | ns-1 | order-123 | run-A |
| 2 | ns-1 | order-456 | run-B |
| 1 | ns-2 | payment-1 | run-C |

这几张表分别回答不同问题：

- `namespaces`：`orders` 是哪个 Namespace，有什么配置？
- `shards`：Shard 1 当前使用哪个所有权代数，队列处理进度等元数据是什么？
- `cluster_membership`：有哪些实例记录可以供新节点启动时发现？
- `executions`：某个 Namespace 下、某次 Run 的状态是什么？

`executions` 的主键包含 `(shard_id, namespace_id, workflow_id, run_id)`。在这份 PostgreSQL schema 中，它是同一张表，并没有因为有 1、2 两个 Shard 就自动变成两张物理表。[PostgreSQL schema](../../codes/temporal/schema/postgresql/v12/temporal/schema.sql)

底层数据库如何存放这些数据取决于后端。例如，源码架构文档说明 Cassandra 的 `executions` 表按 Shard 对应数据库分区。**History Shard 是 Temporal 的逻辑概念，具体是否映射到数据库分区、物理机器或独立数据库，需要看存储实现和部署。**[History Service 架构](../../codes/temporal/docs/architecture/history-service.md)

## 8. 常见疑问

### 一个 Namespace 对应一个 Shard 吗？

不对应。Namespace 是逻辑隔离维度；Shard 按 Namespace ID 和 Workflow ID 计算。同一 Namespace 可以分散到多个 Shard，不同 Namespace 也可以落到同一 Shard。

### Shard 就是一台机器吗？

不是。一个 History 实例可以负责多个 Shard；实例加入或退出时，Shard 的负责人可以变化。

### Shard 越多，吞吐量一定越高吗？

不一定。更多 Shard 提供更细的工作划分，但也有管理开销；实际吞吐量还受数据库、实例资源、Workflow 负载分布等因素影响。单个高负载 Workflow 也不会因为 Shard 数增多而自动拆到多个 Shard。

### Namespace 能保证一个业务不会影响另一个业务吗？

不能仅凭 Namespace 得出这个结论。若业务共享 History 实例和数据库，资源仍可能互相竞争；需要结合服务限流、资源配置和部署方式评估。

### 增加 History 实例会移动数据库里的记录吗？

通常变化的是 Shard 的服务端负责人，Workflow 到 Shard 的计算不变。数据库如何放置数据是另一层问题，取决于数据库和部署，不应把两者等同。

## 参考资料

- [Temporal Server：History Service 与 Shard](https://docs.temporal.io/temporal-service/temporal-server)
- [Temporal Namespace](https://docs.temporal.io/namespaces)
- [Temporal 持久化配置](https://docs.temporal.io/references/service-configuration#persistence)
- [History Service 源码架构文档](../../codes/temporal/docs/architecture/history-service.md)
- [Workflow 到 Shard 的计算](../../codes/temporal/common/util.go)
- [PostgreSQL 持久化表结构](../../codes/temporal/schema/postgresql/v12/temporal/schema.sql)
