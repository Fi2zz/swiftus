import SwiftusCore

/// 以流式方式调用 provider，把增量累积成一次 LlmResult（规格 S10 §5）。
///
/// 正文、思考与工具调用都从流式事件累积——实际 API 请求始终走流式端点，
/// 思考过程不会丢失。onEvent 把每个流式事件透传给宿主（实时渲染），可为空。
@ContextTreeActor
public func streamChatResult(
    _ provider: any LlmProvider,
    _ request: LlmRequest,
    onEvent: (@ContextTreeActor (LlmStreamEvent) -> Void)? = nil
) async throws -> LlmResult {
    var text = ""
    var reasoning = ""
    var done = LlmStreamDone()
    var sawEvent = false
    for try await event in provider.chatStreamLossless(request) {
        sawEvent = true
        onEvent?(event)
        switch event {
        case let .textDelta(delta):
            text += delta
        case let .reasoningDelta(delta):
            reasoning += delta
        case let .done(terminal):
            done = terminal
        }
    }
    // 消费端取消时 AsyncThrowingStream 会正常结束迭代，而不是抛错；这里必须
    // 显式检查，否则「首个事件前取消」会被当成空流去回退 chat()（OpenAI
    // provider 的 chat 又走 streamChatResult，会无限递归）。
    try Task.checkCancellation()
    // provider 的 chatStream 是空实现（如只实现 chat 的测试替身）：回退非流式调用。
    guard sawEvent else {
        return try await provider.chat(request)
    }
    var result = LlmResult(content: text, provider: provider.name, model: done.model)
    result.usage = done.usage
    result.toolCalls = done.toolCalls
    result.reasoning = reasoning
    result.finishReason = done.finishReason
    result.rawResponse = done.rawResponse
    result.responseHeaders = done.responseHeaders
    return result
}
