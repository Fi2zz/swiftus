# GAP-1～6 修复设计（Swiftus v0.1.7 下游接入缺陷清单）

- 日期：2026-12-11
- 来源：`docs/2026-12-10-下游接入缺陷清单.md` §2
- 范围：只做 GAP-1～6；BUG-1～5 已在 `7a12eb9` / `e8c5a66` / `0dbac48` 修复，本设计不重复处理。

## 1. 意图与成功标准

下游（Feral）在 iOS 上接入 Swiftus 时，Agent 可配置性、子 Agent 可观测/可取消、Keychain 凭据、wire 原始出口、429 重试、流式背压六个能力缺口导致宿主必须复制框架代码或另写 HTTP 客户端。本次把六个缺口收敛为框架的公开能力，同时保持现有 API 与默认行为不变。

成功标准：

- 宿主不改 provider 包装层，就能把 `options` / `headers` 从 `AgentLoop` 传到模型请求；
- 宿主不复制 `SpawnAgentTool`，就能收到子 Agent 的 round / tool / text 事件并单独取消；
- 宿主只实现 `load` / `set` 两个方法（或直接用内置 Keychain 实现）即可接入凭据；
- 一次 `chat()` 同时拿到解析后的 `LlmResult`、原始响应聚合与响应头；
- 429 / 5xx / 瞬时网络错误可按策略重试，且宿主能从 `LlmException` 识别可重试性；
- 流式消费慢时内存有上限；
- `swift build` / `swift test` / `tool/ci/verify.sh` 全绿，release 零警告。

## 2. 非目标

- 不改变 `chat()` 恒走 SSE 的既定语义（缺陷清单 §3）。
- 不为非 SSE 的 200 响应增加 JSON 回退；仍按 BUG-3 的结论明确报错。
- 不把 `rawResponse` 扩展成完整帧数组；只保留帧顶层字段的浅合并。
- 不默认开启重试与背压；两者都是 opt-in，避免改变现有接入行为。
- 不扩展 `WritableCredentialStore` 的删除协议；Keychain 实现只做 `load` / `set`。
- 不把 `SecItem*` 直接放在协作线程池上执行。

## 3. 约束

- Swift 6 strict concurrency；禁止 `@unchecked Sendable` 蒙混。
- 平台 floor macOS 13 / iOS 16；Keychain 用系统 `Security` 框架，不新增外部依赖。
- 所有新测试用 swift-testing；时间相关等待用可注入缝或有界轮询。
- 规格以 `spec/S10` / `spec/S12` / `spec/S16` 为准，Swift 侧扩展写入对应「Swiftus 实现注记」。

## 4. 方案与取舍

### GAP-1：AgentLoop 按请求传 options / headers

**采用**：在 `AgentLoop.Config` 增加

```swift
public var requestOptions: [String: JSONValue]?
public var requestHeaders: [String: String]?
```

`callModel` 构造 `LlmRequest` 时原样带入；`SpawnAgentTool` / `SpawnAgentConfig` 也增加同名字段并传给子 `AgentLoop.Config`，保证子 Agent 复用同一网关头。

同属 AgentLoop 的辅助模型调用也携带这两个字段，避免 `x-opencode-session` 在主循环有、规划轮 / 压缩摘要却丢失：

- `PlanningPhaseInput` 增加 `requestOptions` / `requestHeaders`，`runPlanningPhase` 构造请求时带入；
- `summarizeEvents` / `compactSession` 增加可选 `options` / `headers`（默认 nil，现调用点不受影响），`AgentLoop.compactIfConfigured` 传入。

反思、技能命名、Prompt Evolver 有各自的 options 入口（`Reflector.options` / `llmSkillNamer(options:)` 等），不强行塞进 `AgentLoop.Config`。

`provideAgentLoop` 增加 `requestOptions` / `requestHeaders` / `onToolResult` 三个可选参数，保证推荐装配路径也能配置 GAP-1，而不必手搭 `AgentLoop` 丢掉 telemetry / Session Log 接线。

**放弃**：`requestDecorator` 闭包。现有两个字段已覆盖文档列出的 `reasoning_effort` / `thinking` / `x-opencode-session`；闭包会让 Config 更难复制与测试，且宿主仍可在外层 provider 做动态注入。

### GAP-2：SpawnAgentTool 暴露子 Agent 事件与取消

**采用**：

- 新增 `SubAgentEvent`（`Sendable, Equatable`）：

```swift
public enum SubAgentEvent: Sendable, Equatable {
    case started(id: String, task: String)
    case round(id: String, step: Int, toolCalls: Int, contentLength: Int)
    case textDelta(id: String, text: String)
    case reasoningDelta(id: String, text: String)
    case toolResult(id: String, name: String, failed: Bool, content: String)
    case finished(id: String, result: SubAgentResult)
    case failed(id: String, message: String)
    case cancelled(id: String)
}
```

- 新增 `SubAgentHooks`：`onEvent` 收 `SubAgentEvent`，`onStream` 收 `(id: String, event: LlmStreamEvent)`——多子 Agent 并发时，原始增量也能归属到具体子 Agent。
- `SpawnAgentTool` 与 `SpawnAgentConfig` 接受 `hooks`。
- 每次 `run` 生成 id（沿用 `subagent-<seq>-<微秒>`），登记 `AgentCancel`；`AgentLoop.run(task, cancel:)` 使用该取消句柄。
- 对外 `cancel(id:) -> Bool`、`cancelAll()`；`SubAgentResult` 增加 `id`（`jsonValue` 仍保持规格四键，不新增 `agent_id`，避免 fixture/下游解析漂移）。
- **取消语义**：被取消的 run 返回 `status: "failed"`、`output: "子 Agent 已取消"`，事件序列以 `.cancelled(id)` 收尾，不再发 `.finished`。保持 `success|failed` 两态，不引入第三种 status（status 会进入工具结果、对模型可见）。
- **父轮级联**：`run` 用 `withTaskCancellationHandler` 观察外层 `Task` 取消；父轮 barge-in / 会话切换取消工具调用时，级联 `AgentCancel.cancel()`，子 Agent 的模型请求随之收手。`cancel(id:)` / `cancelAll()` 仍是宿主的显式通道。
- 为让 tool 事件实时可见，`AgentLoop.Config` 增加 `onToolResult: (@ContextTreeActor (LlmToolCall, ToolResult) -> Void)?`，在工具结果回填时调用；这是通用观察口，不只服务子 Agent，并由 `provideAgentLoop` 透出。

**放弃**：只返回最终结果、让宿主复制工具（正是下游当前的绕法）；也放弃把子 Agent 的 Session 直接暴露出去（生命周期与释放语义复杂，钩子已覆盖观测与取消）。

### GAP-3：内置 Keychain 凭据来源

**采用**：新增 `KeychainCredentialStore: WritableCredentialStore`。

- 公开构造：`init(service: String = "swiftus.credentials", accessGroup: String? = nil)`。
- 存储模型：`kSecClassGenericPassword`，`kSecAttrService = service`，`kSecAttrAccount = key`，`kSecValueData` 为 JSON `{"value": "...", "expiresAt": "..."}`；`expiresAt` 缺失表示永不过期。
- `load()`：`SecItemCopyMatching` 取该 service 下全部条目；`errSecItemNotFound` 返回空表。
- `set(_:)`：先 `SecItemUpdate`，`errSecItemNotFound` 时 `SecItemAdd`。
- 阻塞面：所有 `SecItem*` 在专用串行 `DispatchQueue` 上执行，再 `await` 回调用方（AGENTS 坑 #10）。
- 可测性：内部 `KeychainBackend` 协议（`loadAll` / `set`），默认 `SecItemKeychainBackend`；测试注入内存 fake，不在 CI 机器上读写真实钥匙串。
- 错误：新增 `CredentialsException.Code.keychain`，message 带操作名与 `OSStatus`；载荷解码失败也归入该码并说明「Keychain 载荷不可解析」。
- **过期语义**：`StoreCredentials.update(key, value)` 在写介质前读取快照里的旧值，保留其 `expiresAt`；避免轮换 Key 时静默把过期时间清成「永不过期」。`InMemoryCredentials.update` 同样保留。`KeychainCredentialStore.set` 仍是整条替换（直接调用方可显式传 `expiresAt`）。

**放弃**：直接让宿主实现完整 `Credentials`（已有 `StoreCredentials` 端口，GAP-3 只缺一个内置实现）；也不把 Keychain 加进 `CredentialsSource` 枚举（规格 S12 §7.5 已明确它不是第六种内置来源）。

### GAP-4：wire 层暴露原始响应 / 响应头 / 未知字段

**采用**：

- `LlmResult` 与 `LlmStreamDone` 增加：

```swift
public var rawResponse: JSONValue?
public var responseHeaders: [String: String]?
```

- `StreamState` 在每帧解析前做顶层字段浅合并：`rawResponse` 始终是对象，同名键后帧覆盖前帧；`choices` / `usage` 等已知字段也会在聚合里出现，但不会累积所有增量。
- `driveStream` 从 `HTTPURLResponse.allHeaderFields` 生成 `responseHeaders`；`terminal()` 一并带回。
- `streamChatResult` 把两者复制到 `LlmResult`。
- 兼容性：两个字段默认 `nil`，现有构造与相等性不受影响。

**放弃**：`chatRaw(_:) -> (LlmResult, HTTPURLResponse, JSONValue)`。新增独立方法会复制一份请求路径；在 `LlmResult` 上带出原始面即可满足「一次请求同时拿到解析结果与原始面」。

### GAP-5：429 / 重试 / 退避

**采用**：

- `LlmException` 增加 `retryAfter: TimeInterval?` 与 `isRetryable`：
  - `isRetryable` 默认由 `statusCode` 推导（408 / 409 / 429 / 5xx），这样第三方 provider 抛出的 429 也能被宿主识别；init 增加可选 `isRetryable: Bool?` 覆盖，供传输层 / 聚合错误显式标注。
  - 现有调用 `LlmException("p1", "炸了")` 仍编译，推导为不可重试。
- 新增 `RetryPolicy`（`Sendable, Equatable`）：`maxAttempts`（默认 3）、`initialDelay`（1s）、`multiplier`（2）、`maxDelay`（30s）、`retryableStatusCodes`（408/409/429/500/502/503/504）、`respectRetryAfter`（true）。
- `OpenAiConfig.retryPolicy: RetryPolicy?` 默认 `nil`（opt-in）；`OpenAiConfig.retryClock: any LlmRetryClock = TaskLlmRetryClock()` 提供可注入等待缝。
- `OpenAiCompatibleProvider.driveStream` 在**尚未产出任何事件**时重试；一旦产出过增量，错误直接上抛（与 FallbackLlm 的流式回退语义一致）。
- 非 200 响应把 `Retry-After`（秒数或 HTTP 日期）解析进 `retryAfter`；`isRetryable` 由状态码推导。超时 / 网络错误显式标记为可重试。
- `FallbackLlm` 聚合错误时保留**最后一个** `statusCode` / `retryAfter`，并显式设置 `isRetryable = 所有子错误都可重试`，避免「两家都 429，聚合后却不可重试」。
- 退避时长：优先 `Retry-After`，否则 `initialDelay * multiplier^(attempt-1)`，统一受 `maxDelay` 截断；等待期间响应取消。

**放弃**：默认开启重试（会改变现有出错时序与测试期望）；在已产出增量后重试（会重复输出）。

### GAP-6：流式缓冲上限

**采用**：

- `OpenAiConfig.streamBufferLimit: Int?` 默认 `nil`；非空且 > 0 时用 `AsyncThrowingStream(bufferingPolicy: .bufferingNewest(n))`。
- **只作用于公开的原始流**：`LlmProvider` 增加带默认实现的 `chatStreamLossless(_:)`（默认回落 `chatStream`）。`OpenAiCompatibleProvider` / `FallbackLlm` 的 `chatStream` 应用缓冲策略，`chatStreamLossless` 走无界路径；`streamChatResult` 与 `chat()` 改走 `chatStreamLossless`，确保累积式调用永远不丢正文。这样 `streamBufferLimit` 只影响「宿主自己逐事件消费 UI」的路径，符合 opt-in 语义。
- `FallbackLlm` 增加 `bufferLimit: Int?` 构造参数（默认 nil），自身公开流应用策略，lossless 路径向下游透传 `chatStreamLossless`，避免 fallback 壳把背压或丢字问题抵消。
- 默认 `nil` 保持现有无界行为；宿主按 UI 消费能力显式开启。

**放弃**：设置一个全局默认上限（可能丢弃用户可见增量，属于行为变更）；也放弃让 `chat()` / Agent 累积路径共用有界流（会静默缺字）。

## 5. 测试计划

- GAP-1：`AgentLoopTests` 用捕获完整 `LlmRequest` 的脚本 provider，断言 `options` / `headers` 到达模型；再断言 `provideAgentLoop` 装配路径同样生效，规划轮 / 压缩摘要请求也携带。
- GAP-2：新增 `SubAgentTests`：钩子收到带 id 的 started / round / text / toolResult / finished；`cancel(id:)` 后运行在有限时间内结束且子 provider 观察到取消；`cancelAll()` 覆盖多子 Agent；父任务取消级联到子 Agent；取消结果 `status == "failed"` 且事件以 `.cancelled` 收尾。
- GAP-3：`KeychainStoreTests` 用内存 backend：`StoreCredentials` 经 Keychain store 完成 refresh / update / 覆盖；`expiresAt` 往返，`update` 保留旧过期时间；非法载荷抛 `.keychain`。
- GAP-4：`OpenAiProviderTests` 断言 `rawResponse` 含未知顶层字段（如 `conversation_id` / `quota`）且后帧覆盖；`responseHeaders` 含自定义头。
- GAP-5：`OpenAiRetryTests` 用 `MockURLProtocol` 依次返回 429 + `Retry-After: 0`、200 SSE，断言请求次数与最终内容；已产出增量后 500 不重试；`LlmException.isRetryable` 对 429 / 5xx / 传输错误 / 普通错误分类正确；`FallbackLlm` 聚合保留可重试性。
- GAP-6：用同步 yield 多个事件再消费的 provider，断言公开 `chatStream` 在 `bufferingNewest(1)` 下只收到最新事件；同一 provider 的 `chatStreamLossless` / `streamChatResult` 仍收全；`FallbackLlm` 同样。
- 回归：现有 350 例全跑；release 双跑与 Demo 冒烟走 `tool/ci/verify.sh`。

## 6. 规格同步

- `spec/S10-llm-协议.md`「Swiftus 实现注记」：补 GAP-4 / 5 / 6 的字段与语义。
- `spec/S12-凭据.md` §7.5 与实现注记：补内置 `KeychainCredentialStore`、`keychain` 错误码与队列纪律。
- `spec/S16-agent-loop-产品化.md`「Swiftus 实现注记」：补 GAP-1 / GAP-2 的字段、钩子、取消与 `onToolResult`。

## 7. Builder check 后的裁决

- 取消的子 Agent 保持 `status: "failed"`（输出「子 Agent 已取消」），事件以 `.cancelled` 收尾，不发 `.finished`。
- `onStream` 带子 Agent id。
- 父任务取消经 `withTaskCancellationHandler` 级联到子 Agent。
- GAP-1 覆盖主循环、规划轮、压缩摘要，并透出 `provideAgentLoop`。
- `LlmException.isRetryable` 改为推导 + 可选覆盖；`FallbackLlm` 保留聚合可重试性。
- Keychain 更新保留旧 `expiresAt`。
- GAP-6 只对公开原始流生效，`chat()` / `streamChatResult` 走 lossless 路径。

## 8. 留给实现者的决定

- 具体文件拆分（如 `RetryPolicy` 是否单独成文件、Keychain 后端放同文件还是新文件）。
- 测试夹具的具体脚本顺序与断言细节。
- `Retry-After` HTTP 日期解析用哪个格式化器（只要覆盖 RFC 7231 的 GMT 形态即可）。
