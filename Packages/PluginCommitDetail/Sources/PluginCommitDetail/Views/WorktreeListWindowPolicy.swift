import Foundation
import KitGit

/// 工作区变更列表的渐进展示窗口策略。
///
/// 只控制「本轮渲染多少行」：`entries` 始终保留完整快照，因此总数、全选与
/// 批量 stage/unstage/discard 不受渲染窗口影响。
enum WorktreeListWindowPolicy {
    static let initialVisibleLimit = 1_000
    static let batchSize = 1_000

    static func nextLimit(current: Int, total: Int) -> Int {
        guard total > 0 else { return 0 }
        return min(total, max(0, current) + batchSize)
    }
}

/// 一次遍历算出的批量操作输入，替代原先 `selectedEntries` → stageable/unstageable
/// 的多趟重复 filter，供批量操作栏在每次 body 求值时只计算一次。
struct WorktreeBatchSummary: Equatable, Sendable {
    let selectedEntries: [GitStatusEntry]
    let stageablePaths: [String]
    let unstageablePaths: [String]

    init(entries: [GitStatusEntry], selectedPaths: Set<String>) {
        guard !selectedPaths.isEmpty else {
            selectedEntries = []
            stageablePaths = []
            unstageablePaths = []
            return
        }

        var selected: [GitStatusEntry] = []
        var stageable: [String] = []
        var unstageable: [String] = []
        selected.reserveCapacity(min(entries.count, selectedPaths.count))

        for entry in entries where selectedPaths.contains(entry.path) {
            selected.append(entry)
            if entry.isStaged {
                unstageable.append(entry.path)
            } else if entry.isUntracked || entry.isWorktreeModified {
                stageable.append(entry.path)
            }
        }

        selectedEntries = selected
        stageablePaths = stageable
        unstageablePaths = unstageable
    }
}
