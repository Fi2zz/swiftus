import Foundation
import SwiftusCore

/// OpenAI 兼容端点的请求形态（规格 S10 §1）。
public enum LlmApiStyle: String, Sendable {
    case chat
    case responses
}

/// 模型请求的一次工具调用。
public struct LlmToolCall: Sendable, Equatable {
    /// 调用标识（与工具结果消息的 toolCallId 配对）。
    public let id: String

    /// 工具名。
    public let name: String

    /// 原始 JSON 参数串（未解析）。
    public let arguments: String

    public init(id: String, name: String, arguments: String = "{}") {
        self.id = id
        self.name = name
        self.arguments = arguments
    }

    /// 编译为 Chat Completions 的 tool_call 项。
    public var chatItem: JSONValue {
        .object([
            "id": .string(id),
            "type": .string("function"),
            "function": .object(["name": .string(name), "arguments": .string(arguments)]),
        ])
    }
}

/// 聊天消息携带的图片（多模态输入）。
public struct LlmImage: Sendable, Equatable {
    public let mimeType: String
    public let base64Data: String

    public init(mimeType: String, base64Data: String) {
        self.mimeType = mimeType
        self.base64Data = base64Data
    }

    /// data URL 形式，chat 的 image_url 与 responses 的 input_image 共用。
    public var dataUrl: String {
        "data:\(mimeType);base64,\(base64Data)"
    }
}

/// 聊天消息（规格 S10 §2）。
///
/// 普通消息 `LlmMessage("user", "你好")`；工具调用与工具结果用
/// `toolCallRequest` / `toolResult` 工厂构造。
public struct LlmMessage: Sendable, Equatable {
    public var role: String // system / user / assistant / tool
    public var content: String

    /// 助手消息请求的工具调用。
    public var toolCalls: [LlmToolCall] = []

    /// 工具结果消息对应的调用 id（role 为 tool 时必填）。
    public var toolCallId: String?

    /// 可缓存稳定前缀的纯本地标记，**不会**写入请求体。
    public var cacheable = false

    /// 消息携带的图片；为空时退化为纯文本。
    public var images: [LlmImage] = []

    public init(_ role: String, _ content: String) {
        self.role = role
        self.content = content
    }

    /// 助手工具调用消息。
    public static func toolCallRequest(_ calls: [LlmToolCall], content: String = "") -> LlmMessage {
        var message = LlmMessage("assistant", content)
        message.toolCalls = calls
        return message
    }

    /// 工具结果消息。
    public static func toolResult(_ callId: String, _ content: String) -> LlmMessage {
        var message = LlmMessage("tool", content)
        message.toolCallId = callId
        return message
    }

    /// 编译为 Chat Completions 的 message 项。
    public var chatItem: JSONValue {
        var fields: [String: JSONValue] = ["role": .string(role)]
        fields["content"] = images.isEmpty ? .string(content) : multimodalContent()
        if let toolCallId { fields["tool_call_id"] = .string(toolCallId) }
        if !toolCalls.isEmpty { fields["tool_calls"] = .array(toolCalls.map(\.chatItem)) }
        return .object(fields)
    }

    private func multimodalContent() -> JSONValue {
        .array([.object(["type": .string("text"), "text": .string(content)])] + images.map {
            .object([
                "type": .string("image_url"),
                "image_url": .object(["url": .string($0.dataUrl)]),
            ])
        })
    }
}

/// 聊天补全结果。
public struct LlmResult: Sendable, Equatable {
    public var content: String
    public var provider: String
    public var model: String
    public var usage: [String: JSONValue] = [:]

    /// 模型请求的工具调用；无工具调用时为空。
    public var toolCalls: [LlmToolCall] = []

    /// 模型的思考过程（如 reasoning_content）；未输出时为空串。
    public var reasoning = ""

    /// 流终态给出的结束原因（如 `stop` / `length` / `content_filter`）。
    /// `chat()` 从流终态还原；`chatStream` 消费者直接读 `.done.finishReason`。
    public var finishReason: String?

    /// 原始响应聚合：各 SSE 帧顶层字段的浅合并（同名后帧覆盖）。
    /// 供兼容层读取 `conversation_id` / `suggestions` / `quota` 等业务字段。
    public var rawResponse: JSONValue?

    /// 本次响应的 HTTP 头（键保留服务端大小写）。
    public var responseHeaders: [String: String]?

    public init(content: String, provider: String, model: String) {
        self.content = content
        self.provider = provider
        self.model = model
    }
}

/// 流结束终态：携带累计用量、结束原因与工具调用（规格 S10 §5）。
/// 由 chatStream 在流末尾产出一次；流中途失败则不产出。
public struct LlmStreamDone: Sendable, Equatable {
    public var usage: [String: JSONValue] = [:]
    public var finishReason: String?

    /// 流式累积完成的工具调用；工具参数以 JSON 分片到达，终态一次性给出。
    public var toolCalls: [LlmToolCall] = []

    /// 产出该流的提供商名（供 streamChatResult 还原 LlmResult）。
    public var provider = ""

    /// 产出该流的模型名；未知时为空串。
    public var model = ""

    /// 原始响应聚合（帧顶层字段浅合并）。
    public var rawResponse: JSONValue?

    /// 本次响应的 HTTP 头。
    public var responseHeaders: [String: String]?

    public init() {}
}

/// 流式事件三类（规格 S10 §5）。
public enum LlmStreamEvent: Sendable, Equatable {
    /// 正文增量。
    case textDelta(String)
    /// 思考增量。
    case reasoningDelta(String)
    /// 流结束终态。
    case done(LlmStreamDone)
}

/// 提供商调用失败时抛出（规格 S10 §10）。
public struct LlmException: Error, Equatable, Sendable {
    public let provider: String
    public let message: String
    public let statusCode: Int?

    /// 服务端要求的下一次重试等待秒数（来自 `Retry-After`；GAP-5）。
    public let retryAfter: TimeInterval?

    /// 显式可重试覆盖：传输层 / 聚合错误据此标注；nil 时由 statusCode 推导。
    private let retryableOverride: Bool?

    public init(
        _ provider: String,
        _ message: String,
        statusCode: Int? = nil,
        retryAfter: TimeInterval? = nil,
        isRetryable: Bool? = nil
    ) {
        self.provider = provider
        self.message = message
        self.statusCode = statusCode
        self.retryAfter = retryAfter
        retryableOverride = isRetryable
    }

    /// 是否可重试：408 / 409 / 429 / 5xx 自动识别（第三方 provider 同样适用），
    /// 传输层错误与聚合错误可用 `isRetryable` 显式覆盖。
    public var isRetryable: Bool {
        if let retryableOverride { return retryableOverride }
        guard let statusCode else { return false }
        return statusCode == 408 || statusCode == 409 || statusCode == 429
            || (500...599).contains(statusCode)
    }
}

/// 可选重试策略（GAP-5）；`OpenAiConfig.retryPolicy` 为 nil 时不重试。
public struct RetryPolicy: Sendable, Equatable {
    /// 含首次请求在内的最大尝试次数（至少 1）。
    public var maxAttempts: Int
    /// 首次退避秒数。
    public var initialDelay: TimeInterval
    /// 每次失败后的退避倍数。
    public var multiplier: Double
    /// 单次等待上限秒数。
    public var maxDelay: TimeInterval
    /// 允许重试的状态码。
    public var retryableStatusCodes: Set<Int>
    /// 是否优先使用服务端的 `Retry-After`。
    public var respectRetryAfter: Bool

    public init(
        maxAttempts: Int = 3,
        initialDelay: TimeInterval = 1,
        multiplier: Double = 2,
        maxDelay: TimeInterval = 30,
        retryableStatusCodes: Set<Int> = [408, 409, 429, 500, 502, 503, 504],
        respectRetryAfter: Bool = true
    ) {
        self.maxAttempts = maxAttempts
        self.initialDelay = initialDelay
        self.multiplier = multiplier
        self.maxDelay = maxDelay
        self.retryableStatusCodes = retryableStatusCodes
        self.respectRetryAfter = respectRetryAfter
    }

    /// 该错误是否在本策略下可重试。
    public func allows(_ error: any Error) -> Bool {
        guard let exception = error as? LlmException, exception.isRetryable else { return false }
        guard let statusCode = exception.statusCode else { return true }
        return retryableStatusCodes.contains(statusCode)
    }

    /// 第 `attempt` 次失败后的等待秒数（attempt 从 1 开始）。
    public func delay(forAttempt attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        let base: TimeInterval
        if respectRetryAfter, let retryAfter {
            base = retryAfter
        } else {
            base = initialDelay * pow(multiplier, Double(max(0, attempt - 1)))
        }
        return min(max(base, 0), maxDelay)
    }
}

/// 重试退避的等待缝（测试注入受控时钟，不依赖真实墙钟）。
public protocol LlmRetryClock: Sendable {
    func sleep(seconds: TimeInterval) async throws
}

/// 生产用等待器：Task.sleep。
public struct TaskLlmRetryClock: LlmRetryClock {
    public init() {}

    public func sleep(seconds: TimeInterval) async throws {
        guard seconds > 0 else {
            try Task.checkCancellation()
            return
        }
        try await Task.sleep(for: .seconds(seconds))
    }
}

extension LlmException: CustomStringConvertible {
    public var description: String {
        "LlmException(\(provider), \(statusCode.map(String.init) ?? "nil")): \(message)"
    }
}

extension LlmException: LocalizedError {
    /// 宿主通用错误展示层（`localizedDescription`）直接拿到可读原因。
    public var errorDescription: String? {
        message
    }
}

/// 一次聊天补全的请求参数。
public struct LlmRequest: Sendable {
    public var messages: [LlmMessage]

    /// 并入并覆盖请求体顶层字段的选项（如 temperature）。
    public var options: [String: JSONValue]?

    /// 工具 schema 列表（`{name, description, parameters}` 白名单三键）。
    public var tools: [JSONValue]?

    /// 额外的 HTTP 请求头；同名时覆盖 provider 的默认头。
    public var headers: [String: String]?

    public init(
        messages: [LlmMessage],
        options: [String: JSONValue]? = nil,
        tools: [JSONValue]? = nil,
        headers: [String: String]? = nil
    ) {
        self.messages = messages
        self.options = options
        self.tools = tools
        self.headers = headers
    }
}
