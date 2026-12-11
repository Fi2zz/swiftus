import Foundation
import SwiftusCore
import SwiftusLLM
import Testing

/// GAP-5：429 / 5xx / 传输错误的重试与退避（与 OpenAiProviderTests 共享串行套件）。
extension OpenAiProviderTests {
    private func retryProvider(
        policy: RetryPolicy?,
        clock: any LlmRetryClock
    ) -> OpenAiCompatibleProvider {
        var config = OpenAiConfig(name: "mock", baseUrl: "https://mock.local/v1", model: "m1")
        config.apiKey = "sk-test"
        config.retryPolicy = policy
        config.retryClock = clock
        return OpenAiCompatibleProvider(config: config, session: mockSession())
    }

    @Test("429 + Retry-After 按策略重试后成功")
    func retries429ThenSucceeds() async throws {
        let counter = AttemptCounter()
        MockURLProtocol.setHandler { _ in
            if counter.next() == 1 {
                let response = HTTPURLResponse(
                    url: URL(string: "https://mock.local")!,
                    statusCode: 429,
                    httpVersion: nil,
                    headerFields: ["Retry-After": "1"]
                )!
                return (response, Data("rate limited".utf8))
            }
            return (httpOk(), sseBody([
                #"{"choices":[{"delta":{"content":"ok"}}]}"#,
                "[DONE]",
            ]))
        }
        let clock = RecordingRetryClock()
        let provider = retryProvider(policy: RetryPolicy(maxAttempts: 2), clock: clock)

        let result = try await provider.chat(LlmRequest(messages: [LlmMessage("user", "x")]))

        #expect(result.content == "ok")
        #expect(MockURLProtocol.requests.count == 2)
        #expect(await clock.sleeps() == [1])
    }

    @Test("401 不可重试：只请求一次")
    func doesNotRetryNonRetryableStatus() async throws {
        let counter = AttemptCounter()
        MockURLProtocol.setHandler { _ in
            _ = counter.next()
            let response = HTTPURLResponse(
                url: URL(string: "https://mock.local")!,
                statusCode: 401,
                httpVersion: nil,
                headerFields: nil
            )!
            return (response, Data("nope".utf8))
        }
        let clock = RecordingRetryClock()
        let provider = retryProvider(policy: RetryPolicy(maxAttempts: 3), clock: clock)

        do {
            _ = try await provider.chat(LlmRequest(messages: [LlmMessage("user", "x")]))
            Issue.record("应当抛出 401")
        } catch let error as LlmException {
            #expect(error.statusCode == 401)
            #expect(!error.isRetryable)
        }
        #expect(MockURLProtocol.requests.count == 1)
        #expect(await clock.sleeps().isEmpty)
    }

    @Test("已产出增量后不重试")
    func noRetryAfterDelta() async throws {
        FailAfterDeltaURLProtocol.reset()
        var config = OpenAiConfig(name: "mock", baseUrl: "https://mock.local/v1", model: "m1")
        config.apiKey = "sk-test"
        config.retryPolicy = RetryPolicy(maxAttempts: 3, initialDelay: 0, maxDelay: 0)
        let session = URLSession(configuration: {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [FailAfterDeltaURLProtocol.self]
            return configuration
        }())
        let provider = OpenAiCompatibleProvider(config: config, session: session)

        var sawDelta = false
        do {
            for try await event in provider.chatStream(
                LlmRequest(messages: [LlmMessage("user", "x")])
            ) {
                if case .textDelta = event {
                    sawDelta = true
                    // 消费端已经看到增量；此时才让 mock 注入传输错误。
                    FailAfterDeltaURLProtocol.failNow()
                }
            }
            Issue.record("应当抛出中途网络错误")
        } catch {
            // 预期：增量已产出，错误直接上抛。
        }
        #expect(sawDelta)
        #expect(FailAfterDeltaURLProtocol.requestCount == 1)
    }

    @Test("FallbackLlm 聚合保留可重试性与最后一个 Retry-After")
    func fallbackAggregateRetryable() async throws {
        let first = ScriptedProvider(name: "a")
        first.chatHandler = { _ in
            throw LlmException("a", "429", statusCode: 429, retryAfter: 1)
        }
        let second = ScriptedProvider(name: "b")
        second.chatHandler = { _ in
            throw LlmException("b", "429", statusCode: 429, retryAfter: 2)
        }
        let fallback = FallbackLlm([first, second])

        do {
            _ = try await fallback.chat(LlmRequest(messages: [LlmMessage("user", "x")]))
            Issue.record("应当抛出聚合错误")
        } catch let error as LlmException {
            #expect(error.isRetryable)
            #expect(error.statusCode == 429)
            #expect(error.retryAfter == 2)
        }
    }
}

/// 让 mock 请求成功的线程安全计数器（测试专用）。
private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

/// 受控退避时钟：记录每次等待秒数，不真正睡眠。
private actor RecordingRetryClock: LlmRetryClock {
    private var recorded: [TimeInterval] = []

    func sleep(seconds: TimeInterval) async throws {
        recorded.append(seconds)
    }

    func sleeps() -> [TimeInterval] {
        recorded
    }
}

/// 先发一个 SSE 增量，再以网络错误中断；用于验证「已产出增量不重试」。
private final class FailAfterDeltaURLProtocol: URLProtocol {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var count = 0
    nonisolated(unsafe) private static var gate = DispatchSemaphore(value: 0)
    private static let signalQueue = DispatchQueue(label: "test.fail-after-delta")

    static var requestCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    static func reset() {
        lock.lock()
        defer { lock.unlock() }
        count = 0
        gate = DispatchSemaphore(value: 0)
    }

    /// 由测试在消费端看到增量后调用，之后才注入传输错误。
    static func failNow() {
        lock.lock()
        let gate = gate
        lock.unlock()
        gate.signal()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let gate: DispatchSemaphore = {
            Self.lock.lock()
            defer { Self.lock.unlock() }
            Self.count += 1
            return Self.gate
        }()
        guard let url = request.url else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: 200,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "text/event-stream"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(
            self,
            didLoad: Data(#"data: {"choices":[{"delta":{"content":"x"}}]}"#.utf8) + Data("\n\n".utf8)
        )
        // 专用队列阻塞等待测试信号；不占协作线程池。
        Self.signalQueue.async { [weak self] in
            gate.wait()
            guard let self else { return }
            self.client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
        }
    }

    override func stopLoading() {}
}
