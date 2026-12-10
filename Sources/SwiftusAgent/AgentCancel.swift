import Foundation
import SwiftusCore

/// 轮次级取消：打断在飞轮次（barge-in / 退出），让 AgentLoop.run 尽快收手。
///
/// 取消既**立刻结束等待**，也**取消在途工作任务**：模型请求与工具执行收到
/// 协作式取消信号，能停的底层调用（如 URLSession 流）会真正收手，不再空耗。
@ContextTreeActor
public final class AgentCancel {
    /// 是否已取消。
    public private(set) var cancelled = false

    private var handlers: [UUID: @ContextTreeActor () -> Void] = [:]
    /// 在途工作任务：取消时一并 cancel，让协作式操作看到取消信号。
    private var workTasks: [UUID: Task<Void, Never>] = [:]

    public init() {}

    /// 发出取消信号（幂等）。
    public func cancel() {
        guard !cancelled else { return }
        cancelled = true
        let pending = handlers
        handlers.removeAll()
        for handler in pending.values {
            handler()
        }
    }

    /// 与取消信号竞速：取消后以 AgentCancelled 结束，迟到结果被完成守卫丢弃。
    public func race<T: Sendable>(
        _ operation: @escaping @ContextTreeActor () async throws -> T
    ) async throws -> T {
        guard !cancelled else { throw AgentCancelled() }
        var complete: (@ContextTreeActor (Result<T, any Error>) -> Void)!
        let token = UUID()
        handlers[token] = { [weak self] in
            self?.workTasks.removeValue(forKey: token)?.cancel()
            self?.handlers.removeValue(forKey: token)
            complete(.failure(AgentCancelled()))
        }
        return try await withCheckedThrowingContinuation { continuation in
            var finished = false
            complete = { [weak self] (outcome: Result<T, any Error>) in
                guard !finished else { return }
                finished = true
                self?.handlers.removeValue(forKey: token)
                self?.workTasks.removeValue(forKey: token)
                continuation.resume(with: outcome)
            }
            let task = Task {
                do {
                    complete(.success(try await operation()))
                } catch {
                    complete(.failure(error))
                }
            }
            workTasks[token] = task
        }
    }
}
