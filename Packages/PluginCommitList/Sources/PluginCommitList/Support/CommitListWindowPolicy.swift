import Foundation
import KitGit

/// 提交历史常驻窗口：始终对应 HEAD 日志中 `[topOffset, nextOffset)` 的连续切片。
///
/// 不变量（由 `CommitListWindowPolicy` 的全部操作维护）：
/// - `topOffset >= 0`
/// - `nextOffset - topOffset == commits.count`
/// - `hasMore == true` 表示 `nextOffset` 之后（更早的历史方向）仍有提交。
struct CommitWindowState: Equatable, Sendable {
    var commits: [GitCommit]
    var topOffset: Int
    var nextOffset: Int
    var hasMore: Bool

    init(commits: [GitCommit] = [], topOffset: Int = 0, hasMore: Bool = true) {
        let normalizedTop = max(0, topOffset)
        self.commits = commits
        self.topOffset = normalizedTop
        self.nextOffset = normalizedTop + commits.count
        self.hasMore = hasMore
    }
}

/// 提交历史列表的滑动窗口与历史操作纯策略。
///
/// 大仓库下不无限追加 `commits`：向下翻页裁剪顶部、向上翻页裁剪底部，
/// 并始终保留不超过 `maxResidentCommits` 条的常驻数组；`topOffset` / `nextOffset`
/// 是相对于 `git log --topo-order`（HEAD）流的全局游标，不随裁剪失真。
enum CommitListWindowPolicy {
    static let pageSize = 50
    static let maxResidentCommits = 400
    static let trimTargetCount = 300

    /// 底部追加一页更老的提交，超限时从头部裁剪（用户正在底部查看）。
    /// 返回裁剪条数供视图用非动画 `scrollTo` 锚定底部行。
    static func appendingOlderPage(
        _ page: [GitCommit],
        hasMore: Bool,
        to state: CommitWindowState
    ) -> (state: CommitWindowState, droppedFromTop: Int) {
        var next = state
        next.commits.append(contentsOf: page)
        next.nextOffset += page.count
        if !page.isEmpty {
            next.hasMore = hasMore
        } else if !hasMore {
            next.hasMore = false
        }

        var dropped = 0
        if next.commits.count > maxResidentCommits {
            dropped = next.commits.count - trimTargetCount
            next.commits.removeFirst(dropped)
            next.topOffset += dropped
        }
        return (next, dropped)
    }

    /// 顶部前插一页更近的提交，超限时从尾部裁剪（用户正在顶部查看）。
    /// 前插只移除尾部项，首行（调用方的锚点）必然保留。
    static func prependingNewerPage(
        _ page: [GitCommit],
        to state: CommitWindowState
    ) -> (state: CommitWindowState, droppedFromBottom: Int) {
        guard !page.isEmpty else { return (state, 0) }
        let accepted = Array(page.suffix(min(page.count, state.topOffset)))
        guard !accepted.isEmpty else { return (state, 0) }

        var next = state
        next.commits.insert(contentsOf: accepted, at: 0)
        next.topOffset -= accepted.count

        var dropped = 0
        if next.commits.count > maxResidentCommits {
            dropped = next.commits.count - trimTargetCount
            next.commits.removeLast(dropped)
            next.nextOffset -= dropped
            next.hasMore = true
        }
        return (next, dropped)
    }

    /// 向上（向 HEAD 方向）加载上一页所需的 offset/limit。
    static func towardsLatestPageRequest(for state: CommitWindowState) -> (offset: Int, limit: Int)? {
        guard state.topOffset > 0 else { return nil }
        let offset = max(0, state.topOffset - pageSize)
        return (offset, state.topOffset - offset)
    }

    /// 同项目刷新时保留当前窗口游标，仅替换加载到的切片并更新 hasMore。
    static func refreshingWindow(
        _ loaded: [GitCommit],
        topOffset: Int,
        requestedLimit: Int,
        previousHasMore: Bool
    ) -> CommitWindowState {
        let hasMore = loaded.count < requestedLimit ? false : previousHasMore
        return CommitWindowState(commits: loaded, topOffset: topOffset, hasMore: hasMore)
    }

    static func canUndo(
        commit: GitCommit,
        headHash: String?,
        unpushedHashes: Set<String>
    ) -> Bool {
        headHash == commit.hash
            && unpushedHashes.contains(commit.hash)
            && commit.tags.isEmpty
            && !commit.parentHashes.isEmpty
    }

    /// Squash 会把 `commit` 的父提交到真实 HEAD 之间全部压成一个提交。
    /// 只有窗口从 HEAD 连续覆盖到目标行（`topOffset == 0`）时，前缀条数与未推送检查才完整；
    /// 窗口裁剪掉 HEAD 后不再凭残缺前缀放行。
    static func squashCommitCount(
        in state: CommitWindowState,
        commitHash: String
    ) -> Int? {
        guard state.topOffset == 0,
              let index = state.commits.firstIndex(where: { $0.hash == commitHash }),
              index >= 1 else { return nil }
        return index + 1
    }

    static func canSquash(
        in state: CommitWindowState,
        commit: GitCommit,
        headHash: String?,
        unpushedHashes: Set<String>
    ) -> Bool {
        guard let headHash,
              state.commits.first?.hash == headHash,
              !commit.parentHashes.isEmpty,
              let count = squashCommitCount(in: state, commitHash: commit.hash) else { return false }
        return state.commits.prefix(count).allSatisfy { unpushedHashes.contains($0.hash) }
    }
}
