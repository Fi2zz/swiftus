import Foundation
import SwiftusCore
import SwiftusLLM
import Testing
@testable import SwiftusLLM

/// GAP-6：公开流可限容，累积路径必须无损。
@ContextTreeActor
@Suite("流式缓冲与 lossless 路径", .serialized)
struct StreamBufferingTests {
    @Test("bufferingNewest 只保留最新增量")
    func bufferingNewestKeepsNewest() async throws {
        let stream = AsyncThrowingStream<LlmStreamEvent, Error>(
            bufferingPolicy: streamBufferingPolicy(limit: 1)
        ) { continuation in
            continuation.yield(.textDelta("1"))
            continuation.yield(.textDelta("2"))
            continuation.yield(.textDelta("3"))
            continuation.finish()
        }

        var texts: [String] = []
        for try await event in stream {
            if case let .textDelta(text) = event { texts.append(text) }
        }
        #expect(texts == ["3"])
    }

    @Test("chat() 在设置缓冲上限时仍收全增量")
    func chatResultLosslessWhenLimitSet() async throws {
        MockURLProtocol.setHandler { _ in
            (httpOk(), sseBody([
                #"{"choices":[{"delta":{"content":"1"}}]}"#,
                #"{"choices":[{"delta":{"content":"2"}}]}"#,
                #"{"choices":[{"delta":{"content":"3"}}]}"#,
                "[DONE]",
            ]))
        }
        var config = OpenAiConfig(name: "mock", baseUrl: "https://mock.local/v1", model: "m1")
        config.apiKey = "sk-test"
        config.streamBufferLimit = 1
        let provider = OpenAiCompatibleProvider(config: config, session: mockSession())

        let result = try await provider.chat(LlmRequest(messages: [LlmMessage("user", "x")]))

        #expect(result.content == "123")
    }

    @Test("FallbackLlm 公开流按 bufferLimit 保留最新")
    func fallbackBufferLimitApplies() async throws {
        let downstream = BurstProvider()
        let fallback = FallbackLlm([downstream], bufferLimit: 1)
        let stream = fallback.chatStream(LlmRequest(messages: [LlmMessage("user", "x")]))
        #expect(await waitUntil { await downstream.finished.value() })
        for _ in 0..<10 { await Task.yield() }

        var texts: [String] = []
        for try await event in stream {
            if case let .textDelta(text) = event { texts.append(text) }
        }
        #expect(texts == ["3"])
    }

    @Test("FallbackLlm lossless 路径收全增量")
    func fallbackLosslessKeepsAll() async throws {
        let downstream = BurstProvider()
        let fallback = FallbackLlm([downstream], bufferLimit: 1)
        let stream = fallback.chatStreamLossless(LlmRequest(messages: [LlmMessage("user", "x")]))
        #expect(await waitUntil { await downstream.finished.value() })
        for _ in 0..<10 { await Task.yield() }

        var texts: [String] = []
        for try await event in stream {
            if case let .textDelta(text) = event { texts.append(text) }
        }
        #expect(texts == ["1", "2", "3"])
    }
}

/// 同步产出三条增量后结束的下游 provider。
@ContextTreeActor
private final class BurstProvider: LlmProvider {
    let name = "burst"
    let finished = AsyncFlag()

    func chat(_ request: LlmRequest) async throws -> LlmResult {
        LlmResult(content: "", provider: name, model: "m")
    }

    func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            continuation.yield(.textDelta("1"))
            continuation.yield(.textDelta("2"))
            continuation.yield(.textDelta("3"))
            continuation.finish()
            Task { await finished.set() }
        }
    }
}
