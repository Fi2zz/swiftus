import Foundation
import SwiftusCore
import SwiftusLLM
import Testing

/// GAP-4：wire 层原始响应聚合与响应头（与 OpenAiProviderTests 共享串行套件）。
extension OpenAiProviderTests {
    @Test("rawResponse 聚合未知顶层字段，后帧覆盖；响应头可读")
    func rawResponseAggregatesUnknownFields() async throws {
        MockURLProtocol.setHandler { _ in
            let response = HTTPURLResponse(
                url: URL(string: "https://mock.local")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "text/event-stream",
                    "X-Conversation-Id": "c9",
                ]
            )!
            return (response, sseBody([
                #"{"conversation_id":"c1","choices":[{"delta":{"content":"a"}}]}"#,
                #"{"conversation_id":"c2","quota":{"left":3},"choices":[{"delta":{"content":"b"},"finish_reason":"stop"}]}"#,
                "[DONE]",
            ]))
        }
        let provider = makeProvider()
        let result = try await provider.chat(LlmRequest(messages: [LlmMessage("user", "x")]))

        #expect(result.content == "ab")
        #expect(result.rawResponse?["conversation_id"] == .string("c2"))
        #expect(result.rawResponse?["quota"]?["left"] == .int(3))
        let conversationHeader = result.responseHeaders?.first { key, _ in
            key.lowercased() == "x-conversation-id"
        }
        #expect(conversationHeader?.value == "c9")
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
        let provider = makeProvider { config in
            config.streamBufferLimit = 1
        }

        let result = try await provider.chat(LlmRequest(messages: [LlmMessage("user", "x")]))

        #expect(result.content == "123")
    }

    @Test("chatStream 的 done 也携带 rawResponse / responseHeaders")
    func streamDoneCarriesRawResponse() async throws {
        MockURLProtocol.setHandler { _ in
            let response = HTTPURLResponse(
                url: URL(string: "https://mock.local")!,
                statusCode: 200,
                httpVersion: nil,
                headerFields: [
                    "Content-Type": "text/event-stream",
                    "X-Trace": "t1",
                ]
            )!
            return (response, sseBody([
                #"{"conversation_id":"c3","choices":[{"delta":{"content":"x"}}]}"#,
                "[DONE]",
            ]))
        }
        let provider = makeProvider()
        var done: LlmStreamDone?
        for try await event in provider.chatStream(LlmRequest(messages: [LlmMessage("user", "x")])) {
            if case let .done(terminal) = event { done = terminal }
        }

        let terminal = try #require(done)
        #expect(terminal.rawResponse?["conversation_id"] == .string("c3"))
        let trace = terminal.responseHeaders?.first { key, _ in key.lowercased() == "x-trace" }
        #expect(trace?.value == "t1")
    }
}
