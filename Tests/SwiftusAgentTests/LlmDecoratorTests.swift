import SwiftusAgent
import SwiftusCore
import SwiftusFoundation
import SwiftusLLM
import Testing

/// GAP-6 回归：`composeLlm` 链上的每个装饰器都必须转发 lossless，
/// 否则开启 `streamBufferLimit` 后 Agent 回复会被截断。
@ContextTreeActor
@Suite("LLM 装饰器 lossless 转发")
struct LlmDecoratorTests {
    @Test("composeLlm 链保留 lossless；公开流仍按背压丢旧事件")
    func decoratorsForwardLossless() async throws {
        let composed = composeLlm(
            BoundedProbeProvider(),
            telemetry: try InMemoryTelemetry(),
            cache: ContextCache(),
            recorder: SessionLogRecorder(log: InMemorySessionLog())
        )
        let request = LlmRequest(messages: [LlmMessage("user", "x")])

        let result = try await streamChatResult(composed, request)
        #expect(result.content == "123")

        var bounded = ""
        for try await event in composed.chatStream(request) {
            if case let .textDelta(text) = event { bounded += text }
        }
        #expect(bounded == "3")
    }
}

/// 有界流只给最后一条、lossless 流给全部三条的探针。
@ContextTreeActor
private final class BoundedProbeProvider: LlmProvider {
    let name = "probe"

    func chat(_ request: LlmRequest) async throws -> LlmResult {
        LlmResult(content: "123", provider: name, model: "m")
    }

    func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        makeStream(["3"])
    }

    func chatStreamLossless(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        makeStream(["1", "2", "3"])
    }

    private func makeStream(_ parts: [String]) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            for part in parts {
                continuation.yield(.textDelta(part))
            }
            var done = LlmStreamDone()
            done.provider = name
            done.model = "m"
            continuation.yield(.done(done))
            continuation.finish()
        }
    }
}
