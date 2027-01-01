# Product architecture

> Skills migration: current production uses the installed Skills ContextProvider and canonical generic context reads; see [installed Skills context](skill-routing.md). Older test timings and legacy type names below are historical evidence, not validation of this replacement.

Axyndra 只有一份真实产品实现。产品不再以任何外部项目或隐式 sibling checkout 作为
兼容基准，本仓库的类型、协议、持久化 schema 和门禁才是行为依据。

## Canonical execution paths

```text
TUI / CLI / JSONL RPC                    embedded / headless host
          │                                      │
          ▼                                      ▼
  ApplicationSession                       agent_embed
          │                               (AgentBuilder)
          ▼                                      │
      AgentClient                                │
          └──────────────────┬───────────────────┘
                             ▼
                    Thread Runtime Registry
                             │
                    ThreadCoordinator
                  (single semantic owner)
                             │
                         AgentCore
                 (the only model/tool loop)
                    ┌────────┼────────────┐
                    ▼        ▼            ▼
                ModelPort  ContextProjector  ToolPipeline
                    │                         │
            model_adapters            plan → policy → approval
             native HTTP              → execution → receipt
                             │
                  SQLite WAL + artifact blobs
```

`agent_product` 是可执行产品的 composition root；内部 `agent_embed` 通过
`AgentBuilder` 为自行提供端口的宿主组装既有 `AgentCore` 与 `ToolPipeline`。
`agent_sdk` 是独立版本化的 extension author contract，不是 AgentBuilder 的宿主包，
也不授予 Agent 执行、审批或持久化权限。TUI、CLI、RPC 与 executable adapter 通过
client、domain、product 边界工作，不另建 Agent loop。

## Package planes

```text
dependent → dependency

plugins/mcp     → mcp4cj → jsonrpc4cj
agent_extensions→ tool_runtime
agent_ports     → agent_domain
tool_runtime    → agent_ports + agent_domain
agent_core      → tool_runtime + agent_ports + agent_domain
agent_sdk       → oros.json + json_support
agent_runtime   → agent_domain + agent_skills
agent_store     → agent_runtime + agent_domain
run_control     → agent_core + agent_ports + agent_domain
agent_client    → run_control + agent_core + agent_domain
agent_embed     → agent_core + agent_runtime + agent_ports + agent_domain
agent_product   → runtime packages above
agent_rpc       → agent_core + agent_product + agent_cli + agent_domain
agent_app       → agent_core + agent_product + agent_rpc + agent_tui
agent_tui       → agent_cli + vendored cjtui packages
```

图只展示主要方向；完整 workspace 图由 `scripts/architecture_gate.sh` 从每个
`cjpm.toml` 解析并检查。门禁拒绝本地依赖环、Runtime/SDK/Product 对 UI 的反向依赖，
门禁将 `agent_cli`、`agent_tui` 限定为 Core-free，并禁止 `agent_app`、`agent_cli`、
`agent_rpc`、`agent_tui` 直接依赖或 import `agent_store`。`agent_app` 保留既有
Core 边供入口层 Model Attempt/history 映射和内部 reviewer dry-run；`agent_rpc`
保留既有 Core 边映射 `QueueDeliveryMode` 与 `RunInterruptMode`。本次不新增这些边。

TUI 共用 `agent_sdk` 的 View 数据校验，不复制 schema 或放弃输入检查。
SDK 使用 `oros.json.JsonNode`；`json_support` 通过 `oros_json_algorithms` 校验 Schema。
架构门禁检查这两个数据契约包的完整本地依赖闭包；它们引入 Core、Store、
Runtime 或其他本地执行包时仍然失败。共享数据校验不授予执行或审批权限。

完整依赖 pin、native/link 和 stdx 传递闭包见 [依赖与 stdx 审计](dependencies.md)；候选切换合同见
[stdx 迁移执行规格](stdx-migration.md)。

## Runtime boundaries

- `agent_domain` 使用 `oros.json`/`json_support` 表示 `AgentValue` 和 JSON 协议值，
  并通过 `process4cj` 类型参与取消适配；它不拥有文件、网络、RPC 或终端 I/O。
- Snapshot DATA 测量使用原 owner bank：数值文本按实际 UTF-8 长度及原复制、
  canonical framing 系数计费，不把文本上限当作每份小数值的实际占用。格式化预付额
  依据冻结 SDK 的 512-byte 数值格式化 buffer；原始 number literal 由 accessor 借用。
  SDK 升级须重新证明该内部 extent；这不修改文本、codec、Native aggregate 或超时上限。
- Registry 的 immutable generation 继续持有并支付完整 snapshot/path/watch/FD 图。
  每个实际 lock-row 私有 helper 用同一 custody 的派生 loan 支付其完整 tree-path、
  digest 与 DOM 工作；helper 真正返回后，先支付所有仍可达 records/history/errors
  的 typed DATA，才清除并关闭 working loan。pin/state 不再把已返回 inspection
  work 的累计账单重复保留为 DATA；原 4MiB validation/loading 预付、复制系数、
  Native physical high-water、16MiB floor 与 aggregate 上限均不变。
- 普通 Tool 的 descriptor/executor、回调和 Pi hook 由实际 Catalog 的独立 DATA share
  持有，不因未选择配置 loader 而永久保留生产者。仅原 HTTP、read-view、delegation
  和 document loader 保留各自既有的 legacy 标记；标记仍先于原校验与错误分支。
  公开 Raw 导出、动态注册错误和未知 callback/异常继续保留真实债务。只有全部生产与
  消费 helper 返回且实际容器清除后，Catalog 才能归还自己的 share；这不归还另一个
  Host generation 的 Raw graph，也不把物理进程退出当作 DATA ACK。
- `ModelPort.execute` 是唯一模型执行原语，只有 `agent_core` 可以调用。Provider
  的 profile/model 解析、typed API adapter、协议编码和网络错误分类属于
  `model_adapters`。协议只能由显式 `model.apiId` 选择；同协议厂商差异使用该 API
  专属 typed dialect，消息模型、流状态机、工具生命周期或 terminal/continuation
  发生结构变化时必须新增 `LlmApiAdapter`，禁止用厂商名、模型名或 URL 猜测协议。
  完整分层与判定规则见 [LLM Provider Runtime](llm-provider-runtime.md)。
- Model generation 与 Operation execution 使用独立的 durable state machine；
  provider terminal、validated Decision、atomic canonical projection 与 execution
  handoff 的边界见 [Model Attempt Runtime](model-attempt-runtime.md)。
- `NativeProviderTransport` 是生产默认传输：使用 `stdx.net.http`，逐行发送 SSE，
  每请求独立 client，按 request ID 取消（包括凭据解析阶段），并限制响应体。它不依赖
  shell 或 curl。Profile/model header 使用类型化、分层覆盖的配置，认证头始终由凭据
  边界单独拥有。
- Prompt 由 `PromptBuilder` 按稳定性、类型、信任来源、source/version 确定性排序。
  Tool Output 和 External 内容作为转义后的不可信数据块，不会被提升成系统指令。
- Thread、Context 与 Memory 是三个边界。不可变的 Turn/Item 是语义事实；Context
  是由 checkpoint、近期高保真 Items、动态状态和冻结的 ModelLane 派生的可丢弃
  projection；Memory 是跨 Thread 的显式保留、纠正、删除、冲突与检索。
- CLI 控制命令是类型化输入，不能穿透为自然语言 prompt。TUI 只消费结构化事件，
  后台任务把输入/渲染与 Provider、Tool 延迟解耦。

## Tool, MCP, and security boundaries

- Tool 执行固定经过 descriptor/catalog、参数验证、capability policy、approval、
  prepared operation、executor、receipt 和 audit。预处理与执行之间再次校验调用和
  capability 绑定，不能用 Prompt 绕过。
- 并行 Tool Call 由 Core 按 `maxConcurrentTools`、声明的并发语义和冲突关系分 wave；
  结果恢复原调用顺序，取消和部分失败仍走类型化结果。
- MCP 协议由独立插件和协议库实现。宿主仅提供有来源、审批与 Receipt 的通用服务；操作者配置与凭据授权使用通用配置，包声明不授予权限。旧配置字节与历史保留，迁移验收见 `docs/mcp-plugin-migration.md`。

- Approval 只是逻辑授权，不是操作系统隔离。`agent_product` 通过
  `sandbox4cj` 负责 workspace mount、进程/网络 namespace、资源上限、最小环境
  和 secret 脱敏；若 Linux、bubblewrap 或所需 namespace 不可用，返回
  Unsupported，绝不退回裸执行。workspace 外的 `sandbox_runtime` 是独立实验包。
- Workspace 路径在宿主侧规范化并限制于批准的根；环境变量默认拒绝，只允许显式
  allowlist。Secret 同时在环境投影和输出/事件边界脱敏。
- Prompt 中的 trust 标签用于组织模型输入，不是安全边界。最终权限始终由宿主的
  capability policy、approval、sandbox 和 executor 强制执行。

## E0-01 state ownership

本节是基于候选基线 `6eb992ad51c21a5205cabee007306b523217a214` 的状态归属审计，
不是新的运行时契约。切分依据是语义 owner、持久化事务和副作用 handoff，而不是
文件大小或 package 数量；`→` 表示当前源码中的主要调用关系。

Program 行是后续 #43 的历史补充，链接固定在 `4d88fa6072f7176a6d236a1cb39b33529d5b609d`；
这些 Program 文件不在 E0-01 原始提交中。当前入口是
[独立 Program 插件](../plugins/program/src/main.cj)，不再是 Product 内建 worker。

| 边界 | Owner 与源码入口 | 调用关系与事务范围 | Split risk | 回归锚点 | 本次验证状态 |
| --- | --- | --- | --- | --- | --- |
| Model request / Attempt / retry | `agent_core/src/core.cj` 的 `continueRun`、`buildBoundedModelRequest`、`executeCanonicalModelTurn`、`executeModelWithTurnRetry`、`persistModelAttemptBeforeRequest`、`claimModelAttemptBeforeRequest`；`persistence_runtime/src/sqlite_run_repository.cj`；`agent_core/src/model_control.cj` 的 `ControlledModelPort.execute` | `continueRun → executeCanonicalModelTurn → executeModelWithTurnRetry → Attempt policy/claim → ControlledModelPort.execute`。Attempt policy 和 restart boundary 各自在 Run repository 的 SQLite transaction 内完成；provider adapter 只执行一次 wire call。 | 把 retry/Attempt owner 放进 provider 会重复计费、破坏 replay identity，或让未接受的 reply 进入 transcript。 | `deadlineRetryExactReplayContract`、`modelResumeCrashWindowMatrixContract`、`failedAttemptDoesNotPolluteTranscriptContract`、`partialToolCallNeverEscapesContract` | **已有且本次验证**：`vnext-contracts` 通过。 |
| Canonical semantics / Decision projection | `agent_core/src/core.cj` 的 `commitCanonicalModelDecision`；`agent_runtime/src/thread_runtime.cj` 的 `AgentThreadRuntime`；`agent_runtime/src/thread_coordinator.cj` 的 `ThreadCoordinator`；`agent_store/src/thread_commit_sink.cj`；`agent_runtime/src/model_decision_port.cj` | 已验证的 `ModelDecision` 先由 `ThreadCoordinator.commitBatch` 投影为 canonical Items，再由 `ModelDecisionRuntimePort.recordCanonicalProjection` 记录绑定；Thread sink、Decision store 各有明确 SQLite transaction，不能假设跨 repository 原子。 | 让 worker、provider 或 projection 直接持有 Thread store 会制造第二语义 owner、半个 Decision batch 或过期 run/epoch 结果。 | `canonicalCommitContract`、`modelResultBatchContract`、`schedulerPermutationContract`、`settlementReentryContract`、`rejectedSettlementContract` | **已有且本次验证**：`thread_runtime_contract`、`thread_runtime_integration_contract`、`product_thread_runtime_contract` 通过。 |
| Execution / approval / tool batch | `agent_core/src/tool_batch.cj` 的 `CoreToolBatchCoordinator`；`tool_runtime/src/tools.cj` 的 `prepareCommitted`、`authorize`、`executePrepared`；`agent_store/src/operation_runtime_store.cj` | `CommittedToolCallRef → prepareCommitted → authorize/decide → executePrepared`。批协调器在第一个 approval barrier 停止后续准备；Operation 的 prepare、approval、executing、handoff 是分段事务，executor 不能在 prepared 或 approval 阶段被调用。 | 用 raw `ToolCall` 或 UI 状态代替 canonical ref/normalized plan 会允许未提交调用、旧 capability 或漂移 descriptor 进入副作用。 | `approvalBatchBarrierContract`、`toolContextApprovalResumeContract`、`partialToolWaveFailureContract`、`partialWaveHandoffFailureContract` | **已有且本次验证**：`agent_core_contract`、`tool_runtime_contract` 通过。 |
| Budgets / Run control | `agent_core/src/runtime_control.cj` 的 `CoreRunControl`；`agent_domain/src/v3_control.cj` 的 `ResourceBudget`、`ResourceLedger`、`ExecutionUsage`、`RunState`、`BudgetMode`、`SuspensionReason` | 一个 Run 只有一个实时权威 `ResourceLedger`；`ExecutionUsage` 是不可变投影。普通交互式 Run 默认不设工作总量上限（无默认 `maxTurns=32`，无预算驱动 Drain）；显式预算耗尽直接干净挂起为 `RunState.Suspended`（`SuspensionReason.BudgetExceeded`），不额外调用模型，且允许在同一 `RunId` 上显式扩展预算后恢复。 | 重建局部 counter、把已删除的 Drain 当收尾手段、或让 child 预算绕过父 ledger 会导致超额执行或重复记账。 | `unboundedDefaultWorkBudgetExceeds1000TurnsContract`、`finiteWorkTurnBudgetSuspendsWithoutDrainContract`、`explicitSuspendResumeSameRunPreservesUsageContract`、`resourceLedgerInvariantsContract`、`childBudgetPoolSettlesUsageContract` | **已重构并通过静态/聚焦验证**。 |
| Completion / cancel / join / quarantine | `agent_runtime/src/run_lifecycle.cj` 的 `RunScope` / `RunStateMachine`、`agent_runtime/src/thread_runtime.cj` 的 `ExecutionSlot` / `ActiveRun` / settling path | `ActiveRun` 直接持有 `RunStateMachine`、`RunScope` 与 `ResourceLedger`（已删除过渡包装 `RunLifecycle`）；`ExecutionSlot` 用 `Idle \| Active \| Settling` 替代分散布尔状态；终态发布前先解锁等待 join，再在统一 SQLite 事务中原子提交终态与最终 Run Journal。 | 把 cancellation 当即时终态、在 join 前发布 terminal，或让 late result/旧 epoch 重新打开 Thread 会留下 dangling child 和不可解释的 receipt。 | `structuredCancellationContract`、`quarantineContract`、`settlementReentryContract`、`rejectedSettlementContract`、`concurrencyBarrierContract` | **已重构并通过聚焦验证**。 |
| Persistence transaction boundaries | `persistence_runtime/src/sqlite_run_repository.cj`；`agent_store/src/thread_commit_sink.cj`；`agent_store/src/commit_helpers.cj`；`agent_store/src/operation_runtime_store.cj` | 已删除独立 `AgentStore`（原 `operation_commit.cj`）与 `SemanticStore`/`SqliteSemanticStore`；所有持久化事实使用共享事务内辅助函数（`allocateCommitSequence`、`persistContinuation`、`removeContinuation`、`updateOperationState`、`insertOperationReceipt`、`persistRunTransition`、`recordModelUsageSampleInTransaction`）。`SqliteThreadCommitSink` 在单一 SQLite 事务内原子提交 Run 启动+初始 Journal、Operation Receipt+状态+ToolResult+Thread revision、或终态+最终 Journal。model call、外部副作用与 SQLite 事务分离。 | 把“一个 SQLite transaction”误写成“整个 product operation 原子”会掩盖 handoff 后崩溃与外部副作用恢复窗口。 | `operationCommitContract`、`semanticStoreContract`、`continuationFaultInjectionContract`、`crashRecovery16WindowsContract`、`repeatedCrashRecoveryContract` | **已重构并通过聚焦验证**。 |
| Product composition / Skills / process / eval / extensions | `agent_product/src/product.cj` 的 `ProductRuntime`；`plugins/skills/src/discovery.cj` 的 `ProductSkillRuntime`；`agent_product/src/local_infrastructure.cj` 的 `LocalProcessPort`；`agent_extension_runtime/src/runtime.cj` / `safe_lifecycle.cj` | Composition root 组装唯一 AgentCore、Thread registry、ToolPipeline、stores 与 process port；Skill snapshot 在 admission 时冻结；process/eval 属于 product resource owner；compiled extension runtime 负责 discovery/validation/activation lifecycle，不拥有 Thread semantics。 | 把 skill discovery、process/eval kernel 或 extension lifecycle 直接变成 semantic commit owner，会绕过 Run/Operation/approval boundary；动态 package/JS host 仍不应从当前 lifecycle 代码推断为已交付。 | `product_prompt_contract`、`product_contract`、`skill_runtime_vnext_contract`、`extensions_contract` | **已有且本次验证**。 |
| Durable handoff / external effect / result replay | `tool_runtime/src/tools.cj` 的 `executePrepared`；`agent_store/src/operation_runtime_store.cj` 的 `markExecuting` / `markExecutionHandoff`；`agent_store/src/commit_helpers.cj`；`agent_store/src/runtime_recovery.cj` | `loadPlan/loadCommittedToolResult → current descriptor/capability recheck → markExecuting → markExecutionHandoff → afterHandoff → executor → ThreadCommitSink.commitOperationResult`。Operation 状态仅存于 `operations.state`/`operations.revision`（已删除镜像表 `operation_state_registers`）；`OperationResolutionOutcome` 强制传播提交失败；`SqliteThreadRuntimeRecovery.reconcileDeterministicActions` 闭环执行 `FinalizeFromReceipt` / `AdvanceRunWithoutDuplicate`。 | 在 handoff 前后重新 resolve raw invocation，或把 Unknown 当可安全 retry，会重复外部 effect；吞掉规范提交失败会丢失账本一致性。 | `operation_domain_vnext_contract`、`agent_store_contract`、`chaos_contract`、`tool_runtime_contract`、`crashRecovery16WindowsContract` | **已重构并通过聚焦验证**。 |
| Programmatic tool calling | [agent_product/src/program_runtime.cj (historical #43)](https://github.com/lIlIIlIll/Axyndra/blob/4d88fa6072f7176a6d236a1cb39b33529d5b609d/agent_product/src/program_runtime.cj) (`ProductToolProgramProcessRuntime`, `ToolProgramSubcallHost`); `agent_store/src/operation_runtime_store.cj` (`prepareDerivedOperation`, `settleDerivedOperation`) | AgentCore enters an independent bounded Program worker only from a validated, committed `run_program` root. The host admits fixed read-only calls as derived Operations and persists child Receipts without Thread Items. For each child, Core releases the parent slot, charges the child against the same Run tool-call and active-tool budget, and transfers the slot back after child settlement; trusted SDK/CLI/MCP calls use a separate canonical-control root path. `maxParallelCalls=1`. | Treating Program calls as raw authority can bypass the root capability ceiling; claiming parallel execution beyond the one-slot limit can violate ordering and starvation assumptions. | `product_thread_runtime_contract`, `tool_runtime_contract`, `agent_store_contract` | E3-03/E3-04 verified: pinned-SDK Product, AgentCore, and Tool Runtime contracts passed, including one-slot child handoff, shared budget charging, and budget-exhaustion rejection. Later E3 acceptance remains separate. |
| Managed async job / final message settlement | `agent_product/src/task_product.cj` 的 `ProductAsyncJobState` / `startBashJob`；`agent_product/src/task_persistence.cj`；`agent_product/src/product.cj` 的 `appendExternalMessageOnce` | worker 捕获 `PreparedToolInvocation` 和 `operationId`，不重新 resolve raw call；task snapshot、process outcome、external message、receipt/ack 是不同持久化步骤，最终消息使用 once-only delivery identity。 | 把 async worker 当第二 executor/semantic owner，或声称 task snapshot、外部 effect、Thread message 同一 transaction，会掩盖 process crash、late settlement 和 duplicate delivery 窗口。 | `task_persistence_contract`、`product_contract`、`rpc` frontend regression | **已有但未验证**：当前源码有 handoff/settlement path，但 E3/E4 的 crash/replay/PTY matrix 尚未运行。 |
| Program approval / Budget exhaustion settlement | [agent_product/src/program_runtime.cj (historical #43)](https://github.com/lIlIIlIll/Axyndra/blob/4d88fa6072f7176a6d236a1cb39b33529d5b609d/agent_product/src/program_runtime.cj), [agent_product/src/program_worker.cj (historical #43)](https://github.com/lIlIIlIll/Axyndra/blob/4d88fa6072f7176a6d236a1cb39b33529d5b609d/agent_product/src/program_worker.cj), `tool_runtime/src/context.cj`, `agent_store/src/operation_runtime_store.cj` | An approval-required child is admitted then settled as `Rejected`; the worker returns denial and fails the Program. The interpreter stack is not persisted. A live `BudgetMode.Exhausted` check rejects nested work before the scheduler or child action (budget-driven `Draining` has been removed). Re-execution uses a new Run ID or explicit `Suspended` resumption. | Program calls cannot add capability or network authority; the fixed read-only allowlist does not naturally enter the approval-needed branch. | `product_thread_runtime_contract`, `tool_runtime_contract` | Focused contracts pass: Product verifies a fresh Run ID; Tool Runtime verifies `BudgetMode.Exhausted` prevents scheduler and action invocation. Approval settlement is source-inspected, not naturally triggered by the allowlist. |
| Program root/child result evidence | [agent_product/src/program_runtime.cj (historical #43)](https://github.com/lIlIIlIll/Axyndra/blob/4d88fa6072f7176a6d236a1cb39b33529d5b609d/agent_product/src/program_runtime.cj); `agent_store/src/thread_codec.cj`; `agent_store/src/operation_runtime_store.cj` | Product persists canonical root ToolResult and linked child Receipts without child Items; the source artifact is hash-verified before launch. Parent cancellation after child #1 retains its Receipt, commits no completed root ToolResult, settles the Run as cancelled, and cleans the worker directory. Reuse requires matching descriptor/plan identity and a durable child Receipt. | Never reconstruct interpreter state from call sequence; missing/unknown child Receipt returns RecoveryRequired instead of replay. Unexpected process/IPC failures are source-inspected, not separately fault-injected. | `product_thread_runtime_contract`; `tool_runtime_contract`; `agent_store_contract` | Product cancellation/cleanup, Tool Runtime revocation stale-result, and Agent Store plan-identity contracts pass. |
### E0-01 responsibility seams

候选责任 seam 只在上表所列的 invariant 交界处成立：

- **Model semantic owner**：`AgentCore` 编排 request/Attempt/retry；`SqliteRunRepository`
  与 `SqliteModelDecisionStore` 负责对应 durable evidence；provider adapter 只负责
  一次 wire execution 和 terminal evidence。
- **Thread semantic owner**：`AgentThreadRuntime` 对外拥有 live Thread，
  `ThreadCoordinator` 串行化 semantic transition，`SqliteThreadCommitSink` 负责 durable
  commit。worker 只能返回带 enclosure 的结果 envelope。
- **Execution owner**：`ToolPipeline` 只接受 canonical committed call 进入 production
  path；`DurableOperationStore` 与 `SqliteThreadCommitSink` 持有单一权威 `operations.(state,revision)`、handoff 与 receipt（历史 `AgentStore` 与 `operation_state_registers` 已删除）。
- **Run/budget owner**：`ActiveRun` 直接持有 `RunStateMachine`、`RunScope` 与唯一实时 `ResourceLedger`（历史 `RunLifecycle` 包装与 `BudgetCounter` 已删除）；`CoreRunControl` 仅作为无状态薄适配接口，不持有独立 RunState 或独立记账。
- **Product composition owner**：`ProductRuntime` 组装依赖；Skill、process/eval、
  extension lifecycle 是资源/生命周期边界，不得成为 Thread semantic owner。

这些 seam 是 E0-01 的审计基线。E0-02 至 E0-05 已为模型 attempt、Run 预算与收尾、
批次审批和 continuation 补充执行轨迹；E0-06 维持 Product 作为装配 owner，并把
前端对 Core/Store 的直接依赖收紧到既有 client/product 边界。SQLite sink transaction
只联合提交其明确持有的一组事实，不覆盖 model provider、内存 ledger、外部 process effect、
async task snapshot 或其他 repository 调用。

## State, recovery, and reliability

- 每个 Thread 的 mutable semantic state 只由一个 `ThreadCoordinator` 拥有。所有
  Model、Tool、compactor 和 child Run 结果携带 thread/turn/run/epoch/sequence，只有
  coordinator 可以把匹配的结果提交成 Item；late result 只能进入 trace。
- `ExecutionBudget`、累计 `ExecutionUsage`、deadline 与父子 `CancellationToken`
  属于 Run 控制面。Run 只有一套状态机；终态发布前必须 join 或 quarantine 所有
  owned work，取消后的外部 receipt 仍可持久化但不能越过 semantic commit fence。
- SQLite WAL 中的 Thread/Turn/Item 是 canonical transcript；Run journal 有界，
  Operation/Receipt/Approval/Audit 是独立的副作用证据。各 repository/sink 在自己的
  SQLite transaction 内维护这些记录；特定的 operation-result projection 可以在一个
  sink transaction 中联合写 receipt、Operation、ToolResult、Run 和 Thread revision，
  但 model call、内存预算、外部 process effect、async task snapshot 和跨 repository
  调用不共享一个全局原子事务。artifact body 进入 content-addressed blob store。
- `ContextReady` continuation 的 `stepOrdinal` 必须在同一事务中从 manifest 绑定的
  canonical Step 读取并校验 Thread/Lane/Turn/Run enclosure，不能由调用者复制或回退
  为零。Lane Inbox identity 包含 Thread/Lane enclosure，claim 同时校验 Run 的 durable
  Lane binding。
- execution Lane 是 `AgentRunRequest` 的显式语义 enclosure，并独立于描述模型、工具
  与能力快照的 `ModelLane`。Turn admission 在同一事务中绑定 Run、初始 Item、Step 和
  ContextManifest；crash recovery 从 `run_lane_bindings` 恢复该 Lane，禁止回退到
  `main`。
- `run_continuations` 是当前活动恢复点的外键指针寄存器（`FOREIGN KEY(run_id, revision) REFERENCES run_continuation_facts(run_id, revision)`），指向不可变历史表 `run_continuation_facts` 中的最新规范 `RunContinuation`（`schema_version = 3`），并通过 `(run_id, request_snapshot_digest)` 外键关联 `run_request_snapshots` 实现 `S + R × P` 存储规范化。不存在任何历史兼容迁移桥、旧 `runs.continuation` 列或旧 `legacy-continuation-v4` / `run-request-snapshot-v1` 嵌套投影。
- 领域模型只保留唯一 `RunContinuation`，使用强类型 14 分支 `RunExecutionPhase`（含 `Suspended(SuspensionReason)`）、不可变冻结 `RunRequestSnapshot`、无资源计数字段的精简 `ModelCheckpoint` 与真实 `ApprovalCheckpoint`；所有恢复入口统一通过 `interpretRunContinuation` 分发，不再存在两套 Continuation 模型或虚构占位审批。
- `run_continuations.active_attempt_id` 保存 nullable、带复合外键 `FOREIGN KEY(run_id, active_attempt_id) REFERENCES model_attempts(run_id, id)` 的当前 Model Attempt 索引，由统一事务内辅助函数 `persistContinuation` / `removeContinuation` 维护，并在读取时与解码后的 `RunContinuation.activeAttemptId()` 强校验一致；删除操作写入 `tombstone` 事实行以确保同一 Run 的 revision 单调递增。
- AppEvent 的 journal sequence 标识 canonical 事件；mailbox drain 另行分配连接内连续的
  delivery sequence。合并只影响 delivery projection，客户端 cursor 不会把合法合并误判
  为 journal 丢失。
- ContextCheckpoint 绑定 `coversThroughItemOrdinal`、source digest、projector version
  与 lane compatibility；compaction 从不修改 canonical Items，失效 checkpoint 可由
  完整 Thread 重建。
- Operation 在执行前冻结 normalized plan、能力和资源范围；Approval 绑定 exact
  digest。执行结果区分 Completed/Rejected/Cancelled/TimedOut/Failed/Unknown，Unknown
  且不可安全重试的外部效果必须进入 RecoveryRequired，而不是猜测或盲目重试。
- Schema v31 作为干净的开发态基线（`PRAGMA user_version = 31`），不支持的旧/未来版本数据库在可写打开时直接 fail-closed 且不修改原文件字节，不保留旧文件仓储的双读或 runtime 双写路径。
- Memory v3 使用追加事件保留历史，支持 scope/kind/expiry、纠正/删除、冲突解决、
  lexical 检索和可选 semantic rerank；embedding 失败时显式回退 lexical。
- `axyndra_agent_testkit` 3 提供只依赖 Native SDK 的纯数据 handler contract、确定性时钟/ID/取消；
  `agent_testkit` 仅在内部提供 scripted Provider/Tool/policy、仓储故障注入与
  P50/P95/P99 聚合。它是测试能力，不等于真实 Provider、PTY 或发布环境证明。

## JSONL RPC child snapshots

```json
{"id":"child-inspection","type":"get_subagents","includeTerminal":true}
```

| Field | Type | Required | Default | Meaning |
| --- | --- | --- | --- | --- |
| `id` | string | No | `""` | Request correlation ID. |
| `type` | string | Yes | — | `get_subagents`. |
| `includeTerminal` | boolean | No | `false` | Include all canonical child snapshots for the active parent session. |

With `includeTerminal` absent or `false`, `data.subagents` contains only
`running` and `blocked` children, preserving the active-only query contract.
With `true`, it also exposes retained completed, failed, cancelled, or
recovery-required states through the existing `ApplicationSession.allSubagents()`
query. It does not wait for, acknowledge, settle, or relabel any child. Other
JSON types, including `null` and the string `"true"`, fail with
`includeTerminal must be a boolean`. Parent-session isolation, canonical owner
custody, and the existing RPC frame/chunk output limits are unchanged.

## Native Workflow Task input forms

The installed Workflow `task` declaration is an object with two closed,
mutually exclusive `oneOf` forms: one `task` string with optional `agent`
(default `task`), `name`, `context`, `effort`, `outputSchema`, `schemaMode`,
and `network`; or required shared `context` plus `tasks` containing one to
eight existing typed task items, with optional batch `network`. Mixing the
single-task fields into the batch form is rejected before effects. This
declaration describes the existing Native parser; it does not select Host
primitives, grant capabilities, or change execution, transport, or timeout
bounds. Task/Yield callers must still explicitly select their installed
primitive profiles and `prepare_child` provider before preparation.

Native Task 的 section-label 投影按原 section/label 顺序执行 `put`：重复 label
覆盖先前值，不向拒绝重复 key 的 object constructor 传入重复字段。错误、terminal、
last-turn、sections 与最后文本解码的原优先级，以及所有原输入、输出和超时上限不变。
非空 `sections` 若没有任何 label，仍投影为空 object，不回退到解析最后文本。

## Run inspection and controlled application

`ProductRunInspectionQuery` reads canonical Run, Step, Attempt, Operation,
approval, Receipt, child-call, usage, and artifact evidence and returns one
typed projection. CLI, RPC, and TUI consume that projection; none reconstructs
execution state in a frontend. `/inspect [run-id] [before-operation-cursor]`
selects the current Thread's latest Run when `run-id` is omitted. It is a local
query, does not call the model, and paginates Operations by a stable cursor.
The projection identifies root and derived calls, frozen implementation/schema
identity, approval reasons, effect handoff, terminal state, partial outcomes,
usage provenance, and the recovery action supported by current evidence.
The complete Run projection and its Thread revision use one SQLite read
transaction. App Protocol metadata uses that captured revision rather than a
later Thread read.

The implemented file-application path keeps three separate authorities:

1. a read-only `run_program` root may propose an `application_plan` and cause
   the host to persist immutable plan and patch artifacts;
2. a separate canonical `apply_file_plan` ToolCall names only the frozen
   `plan_ref` and `plan_digest` and records application intent;
3. the normal ToolPipeline revalidates target preconditions, capability ceiling,
   tool identity, and approval before handoff.

The TUI/RPC approval surface renders the bounded preview and complete target
summary. Denial produces no write. A changed target fails as a conflict before
the first write when possible. Staging, publication, and cleanup retain a
validated directory handle beneath the workspace root; replacing the parent
pathname cannot redirect a plan write. A multi-file result can be `partial` or
`unknown`, and `/inspect` is the recovery entrypoint. Reissue or compensation
is always a new canonical operation. Writable nested PTC and external Agent
execution remain unsupported; neither is an alternate application path.
If a conditional exchange cannot verify the displaced file after publication,
the result is `unknown`, not a no-effect conflict. The host retains the
staging file for recovery and reports its path. It does not attempt a
pathname-based rollback that could overwrite a newer edit.

## Schema v31 baseline and rollback boundary

The current SQLite schema is **schema v31**. Schema v31 is a clean
development-stage baseline with no automatic in-place migration from pre-v31
databases (`PRAGMA user_version` must be `0` for a fresh database or `31`;
opening any older or newer schema version in writable mode fails closed without
mutating user data):

- Removes `operation_state_registers`, `legacy_run_continuation_imports`,
  `app_event_outbox`, and `runs.continuation`, making `operations.state` and
  `operations.revision` the sole mutable Operation state columns;
- Normalizes immutable `RunRequestSnapshot` bytes into `run_request_snapshots`
  (`PRIMARY KEY(run_id, snapshot_digest)` with `BEFORE UPDATE` immutability
  trigger) so continuation storage scales as `S + R × P` rather than `R × (S + P)`,
  with `run_continuations` as an Option B foreign-key pointer register
  (`FOREIGN KEY(run_id, revision) REFERENCES run_continuation_facts(run_id, revision)`
  plus composite `FOREIGN KEY(run_id, active_attempt_id) REFERENCES model_attempts(run_id, id)`)
  storing unified `RunContinuation` (`schema_version = 3`), typed
  `RunExecutionPhase` (including `Suspended`), frozen `RunRequestSnapshot`, lean
  `ModelCheckpoint` (zero budget counters), and typed `ApprovalCheckpoint`, and
  tombstoning the live register row on terminal Run settlement;
- Pairs `run_model_usage` sample facts (with `attempt_id` partial unique index
  for crash-safe idempotency) with constant-SQL, zero-table-scan (`O(log N + log R)`
  B-tree) incremental `runs.usage` aggregation inside
  `recordModelUsageSampleInTransaction`, atomic Run start/settlement+journal
  commits, and a single live `ResourceLedger` with unbounded default
  `ResourceBudget` (no budget-driven Drain);
- Enforces composite cross-Run/cross-Thread ownership foreign keys on
  `run_continuation_facts`, `run_continuations`, and `approval_decisions`, drops
  duplicate indexes, adds hot-path indexes, and retains immutable `model_attempts`
  transcript snapshots, `derived_operation_admissions` constraints,
  `operation_effect_records`, `operation_receipts`, `approvals`, `run_journal`,
  `thread_commit_heads`, `audit_events`, and `plugin_documents`.

Startup initializes fresh databases (`user_version = 0`) atomically under
`BEGIN IMMEDIATE` before `user_version` advances to `31`. Operators must stop
other writers and create a complete backup before replacing an existing state
root. The supported backup unit is the SQLite online backup plus every
content-addressed artifact blob referenced by its `artifacts` rows. Restoring
only the database or only the blob tree is invalid. `agent_store_contract`
verifies live-WAL backup readability for Thread, Run, Operation, approval,
Receipt, and artifact metadata; `product_contract` verifies that
`/reset <label>` snapshots both the database and referenced blobs before
clearing live state.

Schema baselines are forward-only. Code rollback does not imply schema rollback:
use the matching complete database-and-blob backup with the older binary.
Database restore does not select plugin code; plugin rollback activates an
existing, integrity-checked generation through the plugin lifecycle. Derived
admission rows follow their canonical Operations by foreign-key cascade, while
Operation, Receipt, Thread, and artifact retention continues to use the existing
canonical GC policy. A missing pinned implementation, capability, or blob
preserves history but blocks continuation with an explicit recovery diagnostic;
the runtime never substitutes another backend.

## Verification boundary

`scripts/architecture_gate.sh` 是快速静态门禁：它验证 workspace 依赖无环、无 UI
反向依赖、唯一 ModelPort caller、cjtui 边界、已删除过渡包与历史持久化/生命周期类型（如 `BudgetCounter`、`RunLifecycle`、`RunState.Draining`、`SemanticStore`、`AgentStore`、`operation_state_registers`、`LegacyContinuationBridge`、`DurableRunContinuationV1` 等）。各
`support_tests/*_contract` 是聚焦的可执行行为证据。

这些证据不能替代完整 `scripts/release_gate.sh`。聚焦 contract 通过，不代表真实
Provider、打包产物、入口黑盒、真实 PTY、长时间性能/内存或目标平台已验证。详细
能力矩阵见 [runtime-capabilities.md](runtime-capabilities.md)。

Approved plan contracts are documented in [Execute an approved plan](plan-execution.md).
