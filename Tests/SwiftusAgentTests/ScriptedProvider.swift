import Foundation
import SwiftusCore
import SwiftusLLM

/// 脚本化模型（对齐 Dart agent_loop_test 的 _ScriptedProvider）：
/// 按调用次数顺序返回预设结果；脚本耗尽后重复最后一条。
@ContextTreeActor
final class ScriptedProvider: LlmProvider {
    let script: [LlmResult]
    private(set) var calls: [[LlmMessage]] = []
    private(set) var lastTools: [JSONValue]?
    /// 最近一次完整请求（GAP-1：断言 options / headers 到达模型）。
    private(set) var lastRequest: LlmRequest?

    /// chat 挂起标记（取消竞速测试用）。
    var hang = false
    /// 挂起请求是否已开始，供取消用例做有界等待。
    private(set) var chatStarted = false
    /// 挂起请求开始次数（多子 Agent 并发用例）。
    private(set) var chatStarts = 0
    /// 挂起请求是否收到取消；只有取消真正传到 provider 才为 true。
    private(set) var chatCancelled = false
    /// 挂起请求收到取消的次数（多子 Agent 并发用例）。
    private(set) var chatCancels = 0

    init(_ script: [LlmResult]) {
        self.script = script
    }

    var name: String {
        "scripted"
    }

    func chat(_ request: LlmRequest) async throws -> LlmResult {
        if hang {
            chatStarted = true
            chatStarts += 1
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                chatCancelled = true
                chatCancels += 1
                throw error
            }
        }
        calls.append(request.messages)
        lastTools = request.tools
        lastRequest = request
        let index = min(calls.count - 1, script.count - 1)
        return script[index]
    }

    func chatStream(_ request: LlmRequest) -> AsyncThrowingStream<LlmStreamEvent, any Error> {
        AsyncThrowingStream { $0.finish() }
    }
}

/// 纯文本响应。
func scriptedText(_ content: String) -> LlmResult {
    LlmResult(content: content, provider: "scripted", model: "m")
}

/// 工具调用响应。
func scriptedCall(_ id: String, _ name: String, args: String = "{}") -> LlmResult {
    var result = scriptedText("")
    result.toolCalls = [LlmToolCall(id: id, name: name, arguments: args)]
    return result
}
