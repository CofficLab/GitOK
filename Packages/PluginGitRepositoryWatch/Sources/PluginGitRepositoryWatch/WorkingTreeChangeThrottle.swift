import Foundation

/// 工作区变化广播的节流决策。
///
/// 节流窗口内到达的变化不能直接丢弃：突发事件结束时最后一次变化往往才是最终
/// 状态，丢弃后消费方（变更列表 / 状态条）会一直停留在旧快照上（issue #29）。
/// 窗口内的变化合并为一次「窗口末尾补发」；补发后窗口重新计时。
struct WorkingTreeChangeThrottle: Equatable {
    enum Action: Equatable {
        /// 窗口空闲：立即广播并重新开始计时。
        case broadcastNow
        /// 窗口内首次变化：在 `after` 秒后补发一次。
        case scheduleTrailing(after: TimeInterval)
        /// 窗口内已有待补发任务：本次变化被合并，无需重复调度。
        case coalesceIntoScheduledTrailing
    }

    let interval: TimeInterval
    private(set) var lastBroadcastAt: Date?
    private(set) var hasPendingTrailingBroadcast = false

    init(interval: TimeInterval) {
        self.interval = max(0, interval)
    }

    mutating func registerChange(at now: Date) -> Action {
        if let last = lastBroadcastAt {
            let elapsed = now.timeIntervalSince(last)
            if elapsed < interval {
                if hasPendingTrailingBroadcast {
                    return .coalesceIntoScheduledTrailing
                }
                hasPendingTrailingBroadcast = true
                return .scheduleTrailing(after: interval - elapsed)
            }
        }
        lastBroadcastAt = now
        hasPendingTrailingBroadcast = false
        return .broadcastNow
    }

    mutating func trailingBroadcastFired(at now: Date) {
        hasPendingTrailingBroadcast = false
        lastBroadcastAt = now
    }

    mutating func reset() {
        lastBroadcastAt = nil
        hasPendingTrailingBroadcast = false
    }
}
