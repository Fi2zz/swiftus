import SwiftusCore

/// 按顺序尝试多个提供商，直到有一个成功（规格 S10 §11）。
///
/// 非流式与流式都支持回退；全部失败时抛出 LlmException，消息汇总所有提供商的错误。
/// 流式回退只在**尚未产出任何事件**时生效；一旦产出过增量，中途失败直接上抛。
@ContextTreeActor
public final class FallbackLlm: LlmProvider {
    public let providers: [any LlmProvider]
    /// 公开 `chatStream` 的缓冲上限；nil 表示无界（GAP-6）。
    public let bufferLimit: Int?

    public init(_ providers: [any LlmProvider], bufferLimit: Int? = nil) {
        self.providers = providers
        self.bufferLimit = bufferLimit
    }

    public var name: String {
        "fallback"
    }

    public func chat(_ request: LlmRequest) async throws -> LlmResult {
        var errors: [String] = []
        var rawErrors: [any Error] = []
        for provider in providers {
            do {
                return try await provider.chat(request)
            } catch {
                errors.append(describe(error, of: provider))
                rawErrors.append(error)
            }
        }
        throw aggregate(errors, rawErrors)
    }

    public func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        makeStream(request, bufferLimit: bufferLimit, lossless: false)
    }

    /// 无损流：`chat()` / `streamChatResult` 专用，向下游透传 lossless 路径。
    public func chatStreamLossless(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        makeStream(request, bufferLimit: nil, lossless: true)
    }

    private func makeStream(
        _ request: LlmRequest,
        bufferLimit: Int?,
        lossless: Bool
    ) -> AsyncThrowingStream<LlmStreamEvent, Error> {
        AsyncThrowingStream(bufferingPolicy: streamBufferingPolicy(limit: bufferLimit)) { continuation in
            let task = Task {
                await runFallback(request, continuation: continuation, lossless: lossless)
            }
            // 同 OpenAiCompatibleProvider：消费端终止时取消生产端，并级联取消下游流。
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    public func close() {
        providers.forEach { $0.close() }
    }

    private func runFallback(
        _ request: LlmRequest,
        continuation: AsyncThrowingStream<LlmStreamEvent, Error>.Continuation,
        lossless: Bool
    ) async {
        var errors: [String] = []
        var rawErrors: [any Error] = []
        for provider in providers {
            var emitted = false
            do {
                try Task.checkCancellation()
                let stream = lossless
                    ? provider.chatStreamLossless(request)
                    : provider.chatStream(request)
                for try await event in stream {
                    try Task.checkCancellation()
                    emitted = true
                    continuation.yield(event)
                }
                continuation.finish()
                return
            } catch {
                // 已取消：外层流已终止，不再尝试后续提供商。
                if Task.isCancelled { return }
                guard !emitted else {
                    continuation.finish(throwing: error)
                    return
                }
                errors.append(describe(error, of: provider))
                rawErrors.append(error)
            }
        }
        continuation.finish(throwing: aggregate(errors, rawErrors))
    }

    /// 聚合所有失败：保留最后一个 statusCode / Retry-After，并在全部子错误
    /// 都可重试时把聚合错误标记为可重试（GAP-5）。
    private func aggregate(_ messages: [String], _ errors: [any Error]) -> LlmException {
        let last = errors.compactMap { $0 as? LlmException }.last
        let allRetryable = !errors.isEmpty && errors.allSatisfy {
            ($0 as? LlmException)?.isRetryable == true
        }
        return LlmException(
            name,
            aggregatedMessage(messages),
            statusCode: last?.statusCode,
            retryAfter: last?.retryAfter,
            isRetryable: allRetryable
        )
    }

    private func aggregatedMessage(_ errors: [String]) -> String {
        "所有提供商均失败：\n\(errors.joined(separator: "\n"))"
    }

    private func describe(_ error: any Error, of provider: any LlmProvider) -> String {
        if let error = error as? LlmException {
            return "\(provider.name): \(error.message)"
        }
        return "\(provider.name): \(error)"
    }
}
