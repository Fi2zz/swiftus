import Foundation
import SwiftusAgent
import SwiftusCore
import SwiftusFoundation
import SwiftusLLM
import Testing

/// GAP-2：子 Agent 事件、钩子与取消。
@ContextTreeActor
@Suite("SpawnAgentTool 钩子与取消")
struct SubAgentTests {
    @Test("钩子收到带 id 的 started / round / toolResult / finished")
    func hooksReceiveEventsWithId() async throws {
        let ctx = Context.root()
        defer { ctx.dispose() }
        let provider = ScriptedProvider([scriptedCall("c1", "get_time"), scriptedText("12:00")])
        let registry = ToolRegistry()
        _ = try registry.register(GetTimeTool())
        var events: [SubAgentEvent] = []
        let spawner = SpawnAgentTool(
            host: ctx,
            llm: provider,
            tools: registry,
            defaultTools: ["get_time"],
            hooks: SubAgentHooks(onEvent: { events.append($0) })
        )

        let result = try await spawner.run(task: "现在几点", allowed: ["get_time"], maxRounds: 3)

        #expect(result.status == "success")
        #expect(result.output == "12:00")
        let id = try #require(events.compactMap(\.startedID).first)
        #expect(result.id == id)
        #expect(events.allSatisfy { $0.id == id })
        #expect(events.contains { event in
            if case .round = event { return true }
            return false
        })
        #expect(events.contains { event in
            if case let .toolResult(eventID, name, failed, content) = event {
                return eventID == id && name == "get_time" && !failed && content == "12:00"
            }
            return false
        })
        #expect(events.contains { event in
            if case let .finished(eventID, finished) = event {
                return eventID == id && finished == result
            }
            return false
        })
    }

    @Test("流式增量带子 Agent id")
    func streamDeltasCarryChildId() async throws {
        let ctx = Context.root()
        defer { ctx.dispose() }
        var deltas: [(String, String)] = []
        let spawner = SpawnAgentTool(
            host: ctx,
            llm: DeltaProvider(),
            tools: ToolRegistry(),
            hooks: SubAgentHooks(onStream: { id, event in
                if case let .textDelta(text) = event { deltas.append((id, text)) }
            })
        )

        let result = try await spawner.run(task: "说一个字", allowed: [], maxRounds: 1)

        #expect(result.output == "子")
        #expect(deltas.count == 1)
        #expect(deltas.first?.0 == result.id)
        #expect(deltas.first?.1 == "子")
    }

    @Test("并发子 Agent 的流式增量按 id 归属")
    func concurrentStreamDeltasAreAttributed() async throws {
        let ctx = Context.root()
        defer { ctx.dispose() }
        var started: [String: String] = [:]
        var deltas: [(String, String)] = []
        let spawner = SpawnAgentTool(
            host: ctx,
            llm: EchoTaskProvider(),
            tools: ToolRegistry(),
            hooks: SubAgentHooks(
                onEvent: { event in
                    if case let .started(id, task) = event { started[id] = task }
                },
                onStream: { id, event in
                    if case let .textDelta(text) = event { deltas.append((id, text)) }
                }
            )
        )
        let first = Task { try? await spawner.run(task: "甲", allowed: [], maxRounds: 1) }
        let second = Task { try? await spawner.run(task: "乙", allowed: [], maxRounds: 1) }
        _ = try #require(await first.value)
        _ = try #require(await second.value)

        #expect(started.count == 2)
        #expect(Set(started.values) == ["甲", "乙"])
        #expect(deltas.count == 2)
        for (id, text) in deltas {
            #expect(started[id] == text)
        }
    }

    @Test("cancel(id:) 停止子 Agent 的模型请求")
    func cancelByIdStopsChild() async throws {
        let ctx = Context.root()
        defer { ctx.dispose() }
        let provider = ScriptedProvider([scriptedText("不该到达")])
        provider.hang = true
        var events: [SubAgentEvent] = []
        let spawner = SpawnAgentTool(
            host: ctx,
            llm: provider,
            tools: ToolRegistry(),
            hooks: SubAgentHooks(onEvent: { events.append($0) })
        )
        let running = Task { try? await spawner.run(task: "等", allowed: [], maxRounds: 2) }

        // 等模型请求真正开始再取消：只等 .started 会撞上 AgentLoop 建立
        // cancel race 之前的窗口，取消落空后 chatCancelled 永远不置位。
        try await waitFor { provider.chatStarted }
        let id = try #require(events.compactMap(\.startedID).first)
        #expect(spawner.cancel(id: id))
        let result = try #require(await running.value)

        #expect(result.status == "failed")
        #expect(result.output.contains("取消"))
        try await waitFor { provider.chatCancelled }
        #expect(events.last == .cancelled(id: id))
        #expect(!events.contains { event in
            if case .finished = event { return true }
            return false
        })
    }

    @Test("父任务取消级联到子 Agent")
    func parentCancellationCascades() async throws {
        let ctx = Context.root()
        defer { ctx.dispose() }
        let provider = ScriptedProvider([scriptedText("不该到达")])
        provider.hang = true
        let spawner = SpawnAgentTool(host: ctx, llm: provider, tools: ToolRegistry())
        let running = Task { try? await spawner.run(task: "等", allowed: [], maxRounds: 2) }

        try await waitFor { provider.chatStarted }
        running.cancel()
        try await waitFor { provider.chatCancelled }
        let result = try #require(await running.value)

        #expect(result.status == "failed")
    }

    @Test("cancelAll 停止全部在途子 Agent")
    func cancelAllStopsAll() async throws {
        let ctx = Context.root()
        defer { ctx.dispose() }
        let provider = ScriptedProvider([scriptedText("不该到达")])
        provider.hang = true
        let spawner = SpawnAgentTool(host: ctx, llm: provider, tools: ToolRegistry())
        let first = Task { try? await spawner.run(task: "甲", allowed: [], maxRounds: 2) }
        let second = Task { try? await spawner.run(task: "乙", allowed: [], maxRounds: 2) }

        try await waitFor { provider.chatStarts >= 2 }
        spawner.cancelAll()
        let firstResult = try #require(await first.value)
        let secondResult = try #require(await second.value)

        #expect(firstResult.status == "failed")
        #expect(secondResult.status == "failed")
        try await waitFor { provider.chatCancels >= 2 }
    }

    /// 有界等待，避免用固定 sleep 猜时序。
    private func waitFor(timeout: Duration = .seconds(3), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SubAgentWaitTimeout()
    }
}

/// 先发一个正文增量再正常结束的流式替身。
@ContextTreeActor
private final class DeltaProvider: LlmProvider {
    let name = "delta"

    func chat(_ request: LlmRequest) async throws -> LlmResult {
        LlmResult(content: "unused", provider: name, model: "m")
    }

    func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        AsyncThrowingStream { continuation in
            var done = LlmStreamDone()
            done.provider = name
            done.model = "m"
            continuation.yield(.textDelta("子"))
            continuation.yield(.done(done))
            continuation.finish()
        }
    }
}

/// 把请求里的用户任务原样作为正文增量返回，用于并发归属断言。
@ContextTreeActor
private final class EchoTaskProvider: LlmProvider {
    let name = "echo"

    func chat(_ request: LlmRequest) async throws -> LlmResult {
        LlmResult(content: "", provider: name, model: "m")
    }

    func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        let task = request.messages.last { $0.role == "user" }?.content ?? ""
        return AsyncThrowingStream { continuation in
            continuation.yield(.textDelta(task))
            var done = LlmStreamDone()
            done.provider = name
            done.model = "m"
            continuation.yield(.done(done))
            continuation.finish()
        }
    }
}

private struct SubAgentWaitTimeout: Error {}
