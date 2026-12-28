# Axyndra

一个可嵌入、可验证的独立仓颉 Agent 产品。产品行为由本仓库的
类型化协议、可执行契约和门禁定义，不再以某个外部项目或固定 commit 作为
兼容目标。

`agent_core` 是唯一 Agent 循环，模型、工具、持久化、运行控制和客户端都通过
明确边界组合。仓库只维护产品实现、公共扩展接口、运行时文档和验证资产。

## 架构概览

![Axyndra 运行时架构：入口共享 AgentCore；线程历史投影为本轮上下文，记忆按范围召回，运行在子任务收束后结束。](docs/runtime-overview.svg)

### 上下文管理与压缩

![线程历史与本轮输入对照：检查点覆盖旧前缀，近期条目保留；自动压缩默认在输入预算的 88% 触发，以 60% 为目标。](docs/context-compaction.svg)

`ContextProjector` 复用检查点前会核对线程、覆盖范围、投影器版本、模型协议和源条目摘要。版本、协议或源摘要不匹配时，从完整历史重新投影；检查点属于其他线程或覆盖越界时则报错，不把错误的历史发给模型。

压缩默认生成结构化事实摘要。可选的 `hybrid` 模式只让模型补充语义概览，不让模型决定切点或改写事实；概览超时、失败或超预算时仍使用结构化摘要。若必须保留的活动分支本身就放不下，压缩会报错，而不是拆掉工具调用与结果来凑足预算。

### 模型调用与决策提交

![Core 记录 Attempt，适配器发送请求并解析响应流。确认协议终止后，先校验并持久化完整的 ModelDecision，再将决策原子提交为线程条目；此后工具调用才可进入执行管线。](docs/model-call.svg)

同一厂商可以提供多种协议。例如，Chat Completions 与 Responses 使用不同适配器，由模型配置的 `apiId` 选择，不按厂商名或 URL 猜测。详见[协议与方言选择](docs/llm-provider-runtime.md)和[模型尝试、重试与恢复](docs/model-attempt-runtime.md)。

### 插件接入与工具执行

![插件包按组件接入 Skill、MCP 或沙箱 JS 运行时；插件提供的工具与其他工具一样，必须经过宿主的计划、授权、执行与回执流程。](docs/plugin-tool-execution.svg)

包依赖与持久化边界见[架构说明](docs/architecture.md)，插件包与宿主的职责划分见[插件边界决策](docs/adr/0001-plugin-package-and-extension-boundary.md)，独立原生进程插件的边界与协议见[插件外迁进度](docs/plugin-first-migration.md)和[原生插件进程协议](docs/plugin-process-protocol.md)。

### 权限审批与沙箱隔离

![宿主先按能力策略拒绝、放行或请求审批；对需要隔离的子进程，沙箱再限制挂载、网络、环境和资源。批准不能扩大沙箱范围。](docs/approval-sandbox.svg)

审批等待期间，宿主会保存规范化的操作计划。收到决定后，它重新解析当前工具调用并与原计划对照；参数或权限范围改变导致计划不再匹配时，旧批准不能放行。可选的 [AI Reviewer](#独立-ai-权限审批) 只能对单次操作给出决定，失败时转人工或拒绝，不能覆盖禁止规则。

对要求 `WorkspaceSandbox` 的进程，逻辑授权通过也不保证能启动：Linux 上还需要可用的 bubblewrap 和相应命名空间。缺少隔离能力时返回 `Unsupported`，不会为了完成已批准的操作而直接在宿主上执行。

### 子 Agent 与任务调度

![父 Run 通过 task 委派子任务。内联调用等待子任务结果，后台调用返回 jobId；两条路径都在父预算内启动独立子 Run。](docs/subagent-scheduling.svg)

`jobId` 表示后台作业已启动，不代表子 Agent 已完成。受计划监督的 Run 不走后台捷径：父调用必须等子任务结算，才能把结果写入回执。批次可以同时包含内联结果和后台作业编号。调度逻辑见 [`ProductTaskRuntime`](agent_product/src/task_product.cj)。

### 会话持久化与恢复

![会话从 SQLite 读取已提交的线程历史；中断的 Run 按决策、工具交接与回执恢复，而不是重放对话或重新执行所有工具。](docs/session-recovery.svg)

重开已有会话会恢复该会话的模型和对话记录。若还要继续未完成的 Run，运行时从 `run_continuations` 读取恢复阶段，校验请求快照，并从 `run_lane_bindings` 找回原执行通道，而不是默认切回 `main`。

**数据库提交与外部操作不是同一笔事务。** 进程可能在工具已经产生效果、但回执尚未写入时退出。此时缺少回执不代表工具没执行；若无法核实结果，也不能安全重试，运行会进入 `RecoveryRequired`。数据库升级后若需回退，应配合旧版本程序恢复升级前的数据库与配套制品，而不是仅替换可执行文件。

## 快速开始

源码构建默认要求 CJC `1.3.0-alpha.20261202001009`、CJPM
`1.3.0-alpha.12` 或更新版本，以及匹配的 stdx。CI 固定版本和校验和见
[`scripts/ci_toolchain.env`](scripts/ci_toolchain.env)。从旧 SDK 升级后，重新构建
宿主和独立插件包，避免混用不同 SDK 的产物。当前官方 SDK 仍有未解决的 GC
崩溃，验证范围见[验收台账](docs/implementation/plan-execution-reliability.md)。

准备符合上述要求的仓颉环境后：

```sh
scripts/pinned_cangjie cjpm build -m agent_app -o agent_app
candidate=$(scripts/package_candidate.sh)
"$candidate"
"$candidate" --print "hello"
"$candidate" --mode json "hello"
"$candidate" --mode rpc
```

默认绝不使用 fixture。首次运行可执行交互式配置：

```sh
"$candidate" setup
```

向导会直接列出 Provider 和常用模型。OpenAI 与 Anthropic 的协议和密钥环境变量
会自动选择，Endpoint 可在官方地址与自定义代理/网关之间选择；只有
OpenAI-compatible 自定义端点才需要选择底层协议。每个 Endpoint 会保存成独立
Provider Profile，API Key 可以隐藏输入并以 `0600` 权限保存，也可以从环境变量
读取或稍后配置。
完成后按向导给出的 `export ...='your-api-key'` 设置密钥。

向导会创建 `~/.axyndra/config.yml`；也可手工编辑：

```yaml
default_model: openai-official/gpt-5
async:
  enabled: true
compaction:
  enabled: true
  max_input_tokens: 100000
  request_max_messages: 24       # 单次请求的异常消息数兜底，不是持久化压缩阈值
  trigger_percent: 88            # 高水位：达到后触发自动压缩
  target_percent: 60             # 低水位：一次压缩释放到这里，形成滞回
  emergency_max_messages: 512    # 只处理异常的超长消息序列
  keep_recent_tokens: 50000
  keep_recent_messages: 12       # 手动 /compact 的消息数兜底
  oversized_tool_result_tokens: 12000
  summary_strategy: structured   # structured（默认）或显式启用 hybrid
  summary_model: ""              # hybrid 留空时复用当前会话模型
  summary_timeout_ms: 5000
  summary_max_output_tokens: 800
  summary_failure_policy: fallback_structured
  models:                        # 可选：按完整模型 ID 覆盖水位线
    openai-official/gpt-5:
      max_input_tokens: 272000
      trigger_percent: 90
      target_percent: 60
```

`config.yml` 负责产品级默认模型、异步任务策略和上下文资源预算，不接受 Provider、协议、Endpoint 或凭据
字段。`AXYNDRA_MODEL` 可临时覆盖默认模型，`AXYNDRA_HOME` 可重定位整个配置与
会话目录。密钥只从 Provider Profile 指定的环境变量或权限为 `0600` 的凭据
文件读取，不写入命令行、会话或持久化请求内容。测试必须显式传 `--fixture`。

自动 compaction 主要由估算 input tokens 相对 `max_input_tokens` 的占用触发；消息数只在
`emergency_max_messages` 作为兜底。`trigger_percent` 是开始压缩的高水位，
`target_percent` 是压缩后的目标低水位。`request_max_messages` 只裁剪本次模型请求，
不会永久删除 session 历史。`models` 下使用 `/model` 显示的完整、区分大小写的模型 ID；
每个模型可以单独覆盖 `max_input_tokens`、`trigger_percent` 和 `target_percent`，未配置字段继承
全局值。模型覆盖同时用于本次 request budget 和该模型会话的自动 compaction；切换或恢复会话模型后，
下一次请求即按对应水位计算。

`summary_strategy: hybrid` 会先生成与 `structured` 完全相同的确定性事实摘要，再用
`summary_model`（留空则为当前会话模型）生成一段标记为 non-authoritative 的语义概览。模型既不参与
压缩切点选择，也不能替换目标、todo、文件、命令、工具结果和诊断等结构化事实；请求关闭工具与流式输出，
并受 `summary_timeout_ms` 和 `summary_max_output_tokens` 限制。超时、模型错误、非法输出或加入概览后超过
目标 token 水位时，压缩无条件回退到结构化摘要。为另一个 Provider 配置 `summary_model` 会把这份确定性
摘要发送给该 Provider，并产生相应费用和延迟。

多个 Provider 或代理可以同时存在。Agent loop 使用 DeepSeek 时，选择 Chat
Completions 或 Responses 方言。Responses 示例：

```yaml
# ~/.axyndra/providers.yml
providers:
  - id: "deepseek-agent"
    provider: "deepseek"
    protocol: "responses"
    dialect: "deepseek_responses"
    base_url: "https://api.deepseek.com"
    api_key_env: "DEEPSEEK_API_KEY"
```

```yaml
# ~/.axyndra/models.yml
models:
  - id: "deepseek-v4-flash"
    provider: "deepseek-agent"
    api: "openai_responses"
    dialect: "deepseek_responses"
    thinking:
      mode: "effort"
      levels: [minimal, low, medium, high, xhigh, max]
```

Messages 兼容端点仍可单独配置。DeepSeek 官方说明该端点支持 tools，但会忽略
`tool_result.is_error`；独立 `llm4cj` 的 DeepSeek Messages dialect 会在失败结果
内容前加上明确的 `[tool_error]` 标记，同时保留 canonical transcript 中的
`isError`。这是兼容性降级，不等同于原生错误字段语义；对必须无损表达工具失败的
agent loop，仍建议使用 `deepseek_chat` 或 `deepseek_responses`。

例如 Anthropic 官方服务和兼容 Anthropic Messages 的 DeepSeek 网关会分别写入：

```yaml
# ~/.axyndra/providers.yml
providers:
  - id: "anthropic-official"
    provider: "anthropic"
    protocol: "messages"
    base_url: "https://api.anthropic.com"
    api_key_env: "ANTHROPIC_API_KEY"
  - id: "deepseek-anthropic"
    provider: "anthropic"
    protocol: "messages"
    base_url: "https://api.deepseek.com/anthropic"
    api_key_env: "DEEPSEEK_API_KEY"
```

如果远程 Provider 只能提供明文 HTTP，可以对单个 Profile 显式允许该连接：

```yaml
# ~/.axyndra/providers.yml
providers:
  - id: "legacy-http"
    provider: "legacy"
    protocol: "completions"
    dialect: "generic_chat"
    base_url: "http://10.0.0.5:8080"
    api_key_env: "LEGACY_API_KEY"
    allow_insecure_http: true
```

`allow_insecure_http` 默认是 `false`。启用后，API Key、prompt 和工具参数会以明文经过网络，
启动时会显示警告。`base_url` 仍填写服务根地址，程序会自动追加协议路径；不要重复写 `/v1`。

模型通过 `profile/model` 唯一定位 Provider：

```yaml
# ~/.axyndra/models.yml
models:
  - id: "claude-sonnet-4-20250514"
    provider: "anthropic-official"
    context_window: 200000
    max_output_tokens: 8192
    reasoning: true
    structured_output: true
    prompt_cache: true
    input_modalities: [text, image]
    output_modalities: [text]
  - id: "deepseek-v4-flash"
    provider: "deepseek-anthropic"
```

`structured_output`、`prompt_cache` 和 `input_modalities` 是真实 capability，配置后会在
网络请求前校验。结构化输出与图像能力不会按模型名字猜测；缓存只有 OpenAI 官方
Responses/Chat Completions、Anthropic 官方 Messages 或显式 `prompt_cache` 声明才会启用。
兼容端点应按其实际协议支持情况明确填写，避免把“能接受同一种 JSON”误当成能力等价。

凭据分别保存在
`credentials/anthropic-official.key` 和
`credentials/deepseek-anthropic.key`。也可以使用
`/login <profile>`、`/logout <profile>` 单独导入或删除某个 Profile 的凭据。

`/model profile/model` 只修改当前会话，并写入会话元数据。`/session` 切回
已有会话时会恢复该会话的模型，`/fork` 继承源会话模型，`/new` 则使用
`config.yml` 中的全局默认模型。旧会话首次打开时会自动补写默认模型。

常用运行参数：

```sh
"$candidate" --model openai-official/gpt-5 --cwd /path/to/workspace
"$candidate" --approval-mode always-ask
"$candidate" --auto-approve
"$candidate" --yolo
```

### 独立 AI 权限审批

默认仍为人工审批。只有显式配置 `approval.mode: ai` 或传入
`--approval-mode ai` 时，原本需要确认的单次工具调用才会交给独立 Reviewer。
Reviewer 使用独立模型请求、没有任何工具，并且只能返回严格 JSON 决策；sandbox、
capability policy、永久禁止规则和持久化 operation 始终拥有最终决定权。

```yaml
# ~/.axyndra/config.yml
default_model: local-gpt/gpt-5.6-luna
model_roles:
  approval: local-gpt/gpt-5.6-luna
approval:
  mode: ai                 # manual | ai | never | trusted
  failure_policy: ask_user # ask_user | deny，永远不会失败后自动批准
  timeout_ms: 30000
  log_decisions: true
  reviewer:
    model: local-gpt/gpt-5.6-luna
    reasoning_effort: medium
  policy:
    allow_workspace_writes: true
    ask_on_network: true
    ask_on_outside_workspace_write: true
    ask_on_destructive_commands: true
```

模型选择顺序为 `model_roles.approval`、`approval.reviewer.model`、默认模型。
`ask_user` 会回到现有 Allow once / Deny 终端卡片；AI 批准只对参数 hash 对应的
单次 operation 生效，不会创建永久或 session 白名单。Reviewer 的 system prompt
位于 `agent_product/src/approval_reviewer.cj`。

开发树中的可执行文件必须通过 `scripts/pinned_cangjie` 启动；该 wrapper 同时准备
`process4cj` 的平台后端并设置本次进程所需的动态库搜索路径。正式候选包由
`scripts/package_candidate.sh` 生成，二进制使用 `$ORIGIN/../lib` 相对 RPATH，包内
动态库使用 `$ORIGIN`，因此不得依赖全局 `LD_LIBRARY_PATH` 或主机绝对路径。

## 产品包

| 包 | 职责 |
| --- | --- |
| `agent_domain` | 协议无关领域值、`Result<T>`、预算、事件和审批 |
| `agent_protocol` | 与传输无关的 JSON-RPC 2.0 值、编解码和关联状态 |
| `agent_ports` | 模型、仓储、工作区、进程、审计等端口 |
| `model_adapters` | Agent `ModelRequest`/`ModelReply` 与独立仓库 `llm4cj` wire DTO 的语义映射及产品重试策略；依赖使用来自 `main` 的经审阅 commit pin，更新时显式刷新 `commitId`、lock 和兼容性合同 |
| `tool_runtime` | catalog → validation → policy → approval → receipt |
| `agent_core` | 唯一模型/工具循环 |
| `persistence_runtime` | 仓储实现、bounded events、schema 生命周期 |
| `run_control` | run 应用服务 |
| `task_runtime` | 独立 task 生命周期 |
| `agent_client` | CLI、CI、RPC、未来 cjtui 的稳定边界 |
| `agent_cli` | 类型化控制命令与自然 prompt 分流 |
| `agent_extensions` | `agent_sdk` 到 ToolPipeline 的产品 authority adapter，以及内部 trusted integration |
| `agent_embed` | 复用同一 AgentCore 的内部 `AgentBuilder`、Headless 与 JSONL 事件投影 |
| `agent_sdk` | 第三方协作式 Extension 的最小 metadata/schema/intent/output 公共契约 |
| `agent_extension_runtime` | 内部 manifest 校验、兼容性与 Extension 生命周期控制面 |
| `extensions/*` | 仍静态装配的 workspace search/write 协作式扩展，；MCP 协议由独立安装的插件负责；迁移进度见下方 |
| `plugins/ast`、`plugins/web_search` | 独立构建、安装和启停的原生进程插件；分别拥有 AST 查询/编辑与网页搜索业务实现 |
| `axyndra_agent_testkit` | Native SDK 3 的纯数据 handler contract、确定性时钟/ID/取消与实验性 fault plan |
| `agent_testkit` | omp 内部 Agent/ToolPipeline/recovery doubles 与 benchmark 聚合 |
| `agent_product` | composition root、本地安全工具和磁盘基础设施 |
| `agent_rpc` | JSONL RPC server 与进程隔离 transport |
| `agent_tui` | 只依赖窄前端端口的 cjtui 界面 |
| `agent_app` | REPL、单次运行、恢复、RPC 与 TUI 可执行入口 |

完整依赖方向和约束见 [docs/architecture.md](docs/architecture.md)，依赖审计见
[docs/dependencies.md](docs/dependencies.md)。
插件分批外迁状态见 [docs/plugin-first-migration.md](docs/plugin-first-migration.md)；
原生端点契约见 [docs/plugin-process-protocol.md](docs/plugin-process-protocol.md)，
网页搜索的受控 HTTP 与显式配置见 [docs/plugin-http-services.md](docs/plugin-http-services.md)。
stdx 候选迁移的适配职责和验收门槛见 [docs/stdx-migration.md](docs/stdx-migration.md)；
能力状态、安全边界和验证口径见 [docs/runtime-capabilities.md](docs/runtime-capabilities.md)。

## Workspace 外的目录

下面的目录不属于根 `cjpm.toml` 的 `members`、`build-members` 或
`test-members`，也不进入根产品构建：

| 目录 | 状态 |
| --- | --- |
| `sandbox_runtime` | 独立实验包，包含自己的 manifest 和实现；需要单独构建和验证 |
| `subagent_runtime` | 说明和迁移占位目录，不是当前可构建的 workspace 包 |

## cjtui 与本地命令

无参数运行发行包中的 `bin/axyndra` 即进入 cjtui。普通会话使用主屏而不进入
alternate screen；消息写入终端原生 scrollback，滚轮等终端自身的回看操作不经过
应用内 transcript 滚动器。计划审阅、Todo 编辑、Ask 编辑和 Agent Hub 打开独立的
全屏 surface，并在其边界内处理方向键、PageUp/PageDown 或鼠标命中。

界面通过 `ApplicationSession` 调用产品，模型与工具在后台执行；流式文本、reasoning、
工具、审批和 token 用量增量刷新。运行中继续输入会进入 steer 队列；运行中按
`Ctrl+Enter` 发送 follow-up，`Ctrl+Q` 发送 follow-up，普通 `Enter` 发送 steer，
`Alt+Up` 撤回最近的排队输入。`Esc` 先关闭补全，再中断运行中的请求；
`Ctrl+C` 第一次清空编辑器、第二次退出，空编辑器也可用 `Ctrl+D` 退出。
`Tab` 第一次打开命令、子命令或路径候选，第二次 `Tab` 或 `Enter` 接受当前项，
`Esc` 取消候选。候选超过五项时会围绕当前项滚动，`Alt+L` 重置显示，`Ctrl+Z` 挂起进程，
`Ctrl+O` 与 `Ctrl+T` 分别切换工具输出和 thinking 的可见性；
编辑器为空时，`Alt+A` 打开 Agent Hub。普通聊天不使用应用内逐卡焦点、折叠或复制快捷键，
终端原生滚动和选区负责主屏回看与复制。

普通输入支持相对路径、绝对路径和 `~/` 补全；slash 命令中仅 `/import`、
`/export`、`/todo import` 和 `/todo export` 的路径参数启用路径补全。含空格路径会自动使用双引号：
文件补全闭合引号，目录保留开放引号以便继续下钻。dotfile 只有在当前文件名前缀以 `.` 开头时显示。
未闭合双引号的 slash 命令会以 `cli.unterminated_quote` 留在本地编辑器中，不会执行或发送给模型。

当前补全只包含可执行命令：`/help`、`/setup`、`/providers`、`/model`、
`/switch`、`/login`、`/logout`、`/new`、`/clear`、`/session`、`/branch`、
`/fork`、`/compact`、`/handoff`、`/export`、`/dump`、`/todo`、`/rename`、
`/import`、`/reset`、
`/settings`、`/theme`、`/tools`、`/cancel`、`/agents`、`/jobs`、`/usage`、
`/stats`、`/exit`、`/quit`。`/login` 从配置指定的环境变量导入权限为 `0600`
的 provider 凭据；
审批可用
`/approve`、`/approve-session` 或 `/reject <reason>`。未知斜杠命令在本地报错，
不会发送给模型。

`/plan [request]` 进入只读 Plan Mode，结构化计划可通过 `/plan-review` 审阅。
Coding/Full 默认绑定实际安装的 Workflow `plan_tool: "plan_write"` 贡献，公开工具名为
`plugin.axyndra:workflow.plan_write`；宿主没有静态 `plan_write` 执行器。独立安装需在
`plugins/policies.json` 的 `workflow` 绑定中设置 `namespace`、`provider`、当前
`package_digest` 和 `plan_tool`。贡献必须声明 `execution_profile: "data_only"`，
只使用 WorkspaceRead，并由原 canonical pipeline 持久化 ToolCall、ToolResult 和 Receipt。
缺失或变更的安装/绑定在启用模式或批准前失败；旧计划仅供历史查看，不恢复执行或审批权威。

`/plan-review` 使用已安装 Workflow 的 `plan_review` View。View 中的计划决策需经过
宿主单独确认，默认选择 **No**；暂存编辑不提交 Command，计划批准也不批准任何 Tool。
可选择新会话、压缩上下文或保留上下文后执行，也可仅保存、请求修改、继续规划或拒绝。
非交互输出需要用户操作时返回 `input_required` 和退出码 3，不自动提交动作。
具体契约见 [Workflow 计划审阅](plugins/workflow/README.md#first-party-plan-review)。

在存在最新已完成的当前 native 计划时，也可用独立短句直接批准并开始新的执行运行：
`执行吧`、`开始执行`、`执行计划`、`按计划执行`、`批准并执行`、`继续执行`，
以及 `execute`、`execute it`、`execute the plan`、`start execution`、
`approve and execute`、`proceed with execution`。仅匹配完整短句（允许一个句末感叹号或句号）；
否定、疑问和带附加条件的长句仍交给规划模型，不会隐式授权工具。

`/dump` 输出会话 transcript，并在临时目录写入标记为
`reconstructed_current_request` 的当前请求重建 JSON。它包含当前有效的 system prompt、thinking level、
work mode 和 capability 过滤后的工具，但不是历史 provider wire request 的原始抓包。

`/theme` 会打开主题选择器，也可用 `/theme <name>` 直接切换。内置主题和
`$AXYNDRA_HOME/themes/*.json` 中的自定义主题使用同一个注册表；
配置格式见 [主题说明](docs/themes.md)。

完整产品门禁：

```sh
bash scripts/release_gate.sh
```
