import KitGit
import Testing
@testable import PluginCommitDetail

@Suite("WorktreeListWindowPolicy & WorktreeBatchSummary")
struct WorktreeListWindowPolicyTests {
    @Test("渐进窗口按批次推进并在总数处收敛")
    func windowProgressesInBatchesAndClamps() {
        let total = 12_345
        var limit = WorktreeListWindowPolicy.initialVisibleLimit
        var renderedEnd = 0
        var visited: [Int] = []
        let allIDs = Array(0..<total)

        while true {
            let slice = allIDs.prefix(limit)
            visited.append(contentsOf: allIDs[renderedEnd..<slice.count])
            renderedEnd = slice.count
            if slice.count >= total { break }
            let next = WorktreeListWindowPolicy.nextLimit(current: limit, total: total)
            #expect(next > limit)
            limit = next
        }

        #expect(visited.count == total)
        #expect(visited.elementsEqual(allIDs))
        #expect(WorktreeListWindowPolicy.nextLimit(current: limit, total: total) == total)
        #expect(WorktreeListWindowPolicy.nextLimit(current: 100, total: 0) == 0)
        #expect(WorktreeListWindowPolicy.nextLimit(current: 0, total: 50) == 50)
    }

    @Test("批量汇总与原多趟 filter 结果完全一致（含过期选中路径）")
    func batchSummaryMatchesLegacyFilters() {
        let entries = [
            GitStatusEntry(path: "staged-m.swift", stagedStatus: "M", worktreeStatus: " "),
            GitStatusEntry(path: "both-m.swift", stagedStatus: "M", worktreeStatus: "M"),
            GitStatusEntry(path: "worktree-m.swift", stagedStatus: " ", worktreeStatus: "M"),
            GitStatusEntry(path: "untracked.swift", stagedStatus: "?", worktreeStatus: "?"),
            GitStatusEntry(path: "staged-a.swift", stagedStatus: "A", worktreeStatus: " "),
            GitStatusEntry(path: "worktree-d.swift", stagedStatus: " ", worktreeStatus: "D"),
            GitStatusEntry(path: "staged-d.swift", stagedStatus: "D", worktreeStatus: " "),
        ]
        let selectedPaths: Set<String> = [
            "staged-m.swift", "both-m.swift", "worktree-m.swift", "untracked.swift",
            "staged-d.swift", "already-deleted.swift",
        ]

        let summary = WorktreeBatchSummary(entries: entries, selectedPaths: selectedPaths)
        let expectedSelected = entries.filter { selectedPaths.contains($0.path) }
        let expectedStageable = expectedSelected
            .filter { !$0.isStaged && ($0.isUntracked || $0.isWorktreeModified) }
            .map(\.path)
        let expectedUnstageable = expectedSelected
            .filter(\.isStaged)
            .map(\.path)

        #expect(summary.selectedEntries == expectedSelected)
        #expect(summary.stageablePaths == expectedStageable)
        #expect(summary.unstageablePaths == expectedUnstageable)
        #expect(summary.stageablePaths == ["worktree-m.swift", "untracked.swift"])
        #expect(summary.unstageablePaths == ["staged-m.swift", "both-m.swift", "staged-d.swift"])
    }

    @Test("空选择时三类列表为空，全选基于完整 entries 而非可见前缀")
    func emptyAndSelectAllSummaries() {
        let allEntries = (0..<5_000).map { index -> GitStatusEntry in
            if index.isMultiple(of: 3) {
                return GitStatusEntry(path: "s\(index)", stagedStatus: "M", worktreeStatus: " ")
            }
            return GitStatusEntry(path: "u\(index)", stagedStatus: "?", worktreeStatus: "?")
        }

        let empty = WorktreeBatchSummary(entries: allEntries, selectedPaths: [])
        #expect(empty.selectedEntries.isEmpty)
        #expect(empty.stageablePaths.isEmpty)
        #expect(empty.unstageablePaths.isEmpty)

        // 全选用完整 entries 构造 selectedPaths，即使当前只渲染前 1000 条也不漏后面的文件。
        let fullSelection = Set(allEntries.map(\.path))
        let summary = WorktreeBatchSummary(entries: allEntries, selectedPaths: fullSelection)
        #expect(summary.selectedEntries.count == 5_000)
        #expect(summary.unstageablePaths.count + summary.stageablePaths.count == 5_000)
        #expect(Set(summary.stageablePaths).isDisjoint(with: Set(summary.unstageablePaths)))
        #expect(summary.stageablePaths.contains("u4999"))
        #expect(allEntries.prefix(WorktreeListWindowPolicy.initialVisibleLimit).count == 1_000)
    }
}
