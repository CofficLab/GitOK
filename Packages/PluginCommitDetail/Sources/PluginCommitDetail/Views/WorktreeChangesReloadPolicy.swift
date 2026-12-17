import Foundation
import ProviderGit

/// 工作区变更列表重载决策。
enum WorktreeChangesReloadDecision: Equatable {
    /// 已有可信快照或正在读取，无需发起新读取。
    case skip
    /// 当前读取尚未结束：等它完成后追加一次强制刷新。
    case coalesceForce
    /// 立即发起读取；`force` 表示跳过新鲜度窗口强制重扫。
    case reload(force: Bool)
}

/// 把「是否需要重读、直接重读还是合并为强制刷新」抽成纯规则。
///
/// 关键约束：共享归属说工作区有变更（或尚无结论），而本地条目为空时，
/// 内容会解析成加载占位；如果这里直接跳过读取，视图会永久停在骨架屏。
enum WorktreeChangesReloadPolicy {
    static func decide(
        hasLoadedSnapshot: Bool,
        entriesCount: Int,
        owner: WorktreeContentOwner,
        isProjectSwitch: Bool,
        force: Bool,
        isReading: Bool
    ) -> WorktreeChangesReloadDecision {
        if isProjectSwitch {
            return .reload(force: force)
        }
        if isReading {
            return force ? .coalesceForce : .skip
        }
        if force {
            return .reload(force: true)
        }
        // 空条目只有在归属明确为干净时才可信；否则内容会解析成加载占位，
        // 必须重新读取以修复本地与共享归属之间的脱节。
        let hasUsableSnapshot = hasLoadedSnapshot && (entriesCount > 0 || owner == .clean)
        return hasUsableSnapshot ? .skip : .reload(force: false)
    }

    /// 共享归属发布后，本地是否需要主动对账重读。
    ///
    /// 归属由 Provider 统一广播（状态条 / 预热插件的扫描也会发布）。当它报告
    /// 有变更或尚无结论，而本视图既没有本地条目又没有在途读取时，说明两边已经
    /// 脱节（例如重读结果被丢弃、拿到过期空快照，或变更事件丢失），必须强制重读。
    static func shouldReconcile(
        owner: WorktreeContentOwner,
        entriesCount: Int,
        isReading: Bool,
        isCurrentProject: Bool
    ) -> Bool {
        guard isCurrentProject, !isReading else { return false }
        guard owner != .clean else { return false }
        return entriesCount == 0
    }
}
