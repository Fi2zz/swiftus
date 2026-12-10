import Foundation
import os
import SwiftusCore
import SwiftusLLM
import Testing

/// 取消传播测试用的异步布尔旗标（避免跨线程裸变量）。
actor AsyncFlag {
    private(set) var isSet = false

    func set() {
        isSet = true
    }

    func value() -> Bool {
        isSet
    }
}

/// 有界轮询直到条件成立（坑 #8：不固定 sleep）。
func waitUntil(
    timeout: Duration = .seconds(2),
    _ condition: @Sendable () async -> Bool
) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// 先发一帧 SSE 增量，然后保持连接不结束；记录 stopLoading 是否被调用。
final class HangingSseURLProtocol: URLProtocol {
    private struct State {
        var stopped = 0
    }

    nonisolated(unsafe) private static let state = OSAllocatedUnfairLock(initialState: State())

    static func reset() {
        state.withLock { $0 = State() }
    }

    static var stoppedCount: Int {
        state.withLock { $0.stopped }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        true
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"],
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let frame = #"data: {"choices":[{"delta":{"content":"x"}}]}"# + "\n\n"
        client?.urlProtocol(self, didLoad: Data(frame.utf8))
        // 挂住：不调用 urlProtocolDidFinishLoading，模拟服务端仍在生成。
    }

    override func stopLoading() {
        Self.state.withLock { $0.stopped += 1 }
    }
}

/// 只承载取消传播断言：OpenAiCompatibleProvider 与 FallbackLlm 的消费端取消
/// 必须一路传到生产端，而不是只停住 UI。
@ContextTreeActor
@Suite("chatStream 取消传播", .serialized)
struct LlmCancellationTests {
    private func hangingProvider() -> OpenAiCompatibleProvider {
        var config = OpenAiConfig(name: "mock", baseUrl: "https://mock.local/v1", model: "m1")
        config.apiKey = "sk-test"
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HangingSseURLProtocol.self]
        return OpenAiCompatibleProvider(config: config, session: URLSession(configuration: configuration))
    }

    @Test("取消消费端后，生产端结束且底层连接被关闭")
    func providerCancellationClosesWire() async throws {
        HangingSseURLProtocol.reset()
        let provider = hangingProvider()
        let gotDelta = AsyncFlag()
        let consumer = Task {
            do {
                for try await event in provider.chatStream(
                    LlmRequest(messages: [LlmMessage("user", "hi")])
                ) {
                    if case .textDelta = event { await gotDelta.set() }
                }
            } catch {}
        }

        #expect(await waitUntil { await gotDelta.value() })
        consumer.cancel()

        #expect(await waitUntil { HangingSseURLProtocol.stoppedCount > 0 })
    }

    @Test("FallbackLlm 取消会向下游 provider 传播")
    func fallbackCancellationReachesProvider() async throws {
        let probe = HangingStreamProvider()
        let fallback = FallbackLlm([probe])
        let gotDelta = AsyncFlag()
        let consumer = Task {
            do {
                for try await event in fallback.chatStream(
                    LlmRequest(messages: [LlmMessage("user", "hi")])
                ) {
                    if case .textDelta = event { await gotDelta.set() }
                }
            } catch {}
        }

        #expect(await waitUntil { await gotDelta.value() })
        consumer.cancel()

        #expect(await waitUntil { await probe.terminated.value() })
    }
}

/// 收到取消后立刻结束的流式替身。
@ContextTreeActor
final class HangingStreamProvider: LlmProvider {
    let name = "hang"
    let terminated = AsyncFlag()

    func chat(_ request: LlmRequest) async throws -> LlmResult {
        LlmResult(content: "", provider: name, model: "m")
    }

    func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                continuation.yield(.textDelta("x"))
                // 挂住，直到 onTermination 取消本任务。
                try? await Task.sleep(for: .seconds(30))
                await terminated.set()
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
