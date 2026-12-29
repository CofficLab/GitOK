import Foundation
import KitGit
import XCTest
@testable import PluginCommitList

@MainActor
final class CommitListWindowPolicyTests: XCTestCase {
    private func commit(_ index: Int, parents: [String] = ["parent"], tags: [String] = []) -> GitCommit {
        GitCommit(
            hash: "hash-\(index)",
            shortHash: "h\(index)",
            message: "commit \(index)",
            author: "Tester",
            date: Date(timeIntervalSince1970: TimeInterval(index)),
            parentHashes: parents,
            tags: tags
        )
    }

    private func makeLog(_ count: Int) -> [GitCommit] {
        // 索引 0 是最新提交（HEAD）。
        (0..<count).map { index in
            commit(index, parents: index == count - 1 ? [] : ["hash-\(index + 1)"])
        }
    }

    private func assertInvariant(_ state: CommitWindowState, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertGreaterThanOrEqual(state.topOffset, 0, file: file, line: line)
        XCTAssertEqual(state.nextOffset - state.topOffset, state.commits.count, file: file, line: line)
        XCTAssertLessThanOrEqual(state.commits.count, CommitListWindowPolicy.maxResidentCommits, file: file, line: line)
    }

    func testAppendOlderPagesBoundResidentCountAndAdvanceOffsets() {
        let fullLog = makeLog(5_000)
        var state = CommitWindowState(commits: Array(fullLog[0..<50]), topOffset: 0, hasMore: true)
        var anchorHashes: [String] = []

        while state.hasMore {
            let offset = state.nextOffset
            let end = min(offset + CommitListWindowPolicy.pageSize, fullLog.count)
            let page = Array(fullLog[offset..<end])
            let previousLastID = state.commits.last?.id
            let outcome = CommitListWindowPolicy.appendingOlderPage(
                page,
                hasMore: page.count == CommitListWindowPolicy.pageSize,
                to: state
            )
            state = outcome.state
            assertInvariant(state)

            if outcome.droppedFromTop > 0 {
                // 头部裁剪后底部锚点必须仍保留，供非动画 scrollTo 恢复。
                XCTAssertNotNil(previousLastID)
                XCTAssertTrue(state.commits.contains { $0.id == previousLastID })
                anchorHashes.append(previousLastID ?? "")
            }

            XCTAssertEqual(state.commits, Array(fullLog[state.topOffset..<state.nextOffset]))
        }

        XCTAssertFalse(state.hasMore)
        XCTAssertEqual(state.nextOffset, 5_000)
        XCTAssertLessThanOrEqual(state.commits.count, CommitListWindowPolicy.maxResidentCommits)
        XCTAssertEqual(state.topOffset, 5_000 - state.commits.count)
        XCTAssertEqual(state.commits, Array(fullLog[state.topOffset..<state.nextOffset]))
        XCTAssertFalse(anchorHashes.isEmpty)
    }

    func testJumpedOldestWindowPagesTowardsLatestAndTrimsTail() {
        let fullLog = makeLog(10_000)
        let startTop = fullLog.count - CommitListWindowPolicy.pageSize
        var state = CommitWindowState(
            commits: Array(fullLog[startTop..<fullLog.count]),
            topOffset: startTop,
            hasMore: false
        )
        assertInvariant(state)

        while let request = CommitListWindowPolicy.towardsLatestPageRequest(for: state) {
            let firstIDBefore = state.commits.first?.id
            let page = Array(fullLog[request.offset..<(request.offset + request.limit)])
            let outcome = CommitListWindowPolicy.prependingNewerPage(page, to: state)
            state = outcome.state
            assertInvariant(state)

            XCTAssertEqual(state.topOffset, request.offset)
            XCTAssertEqual(state.commits, Array(fullLog[state.topOffset..<state.nextOffset]))
            if outcome.droppedFromBottom > 0 {
                // 尾部裁剪绝不能移除前插锚点（原首行）。
                XCTAssertTrue(state.commits.contains { $0.id == firstIDBefore })
                XCTAssertEqual(state.hasMore, true)
            }
        }

        XCTAssertEqual(state.topOffset, 0)
        XCTAssertEqual(state.commits.first?.hash, fullLog[0].hash)
        XCTAssertEqual(state.commits, Array(fullLog[0..<state.nextOffset]))
        // 继续向上加载请求返回 nil，不会无限 prepend。
        XCTAssertNil(CommitListWindowPolicy.towardsLatestPageRequest(for: state))
    }

    func testPrependClampsToZeroOffsetWithoutBreakingContiguity() {
        var state = CommitWindowState(commits: Array(makeLog(30)[0..<10]), topOffset: 10, hasMore: true)
        let page = Array(makeLog(100)[0..<50]) // 调用方多传了超出 topOffset 的页
        let outcome = CommitListWindowPolicy.prependingNewerPage(page, to: state)
        state = outcome.state
        assertInvariant(state)
        XCTAssertEqual(state.topOffset, 0)
    }

    func testRefreshingWindowPreservesOffsetsAndUpdatesHasMore() {
        let refreshed = Array(makeLog(200)[100..<150])
        let state = CommitListWindowPolicy.refreshingWindow(
            refreshed,
            topOffset: 100,
            requestedLimit: 50,
            previousHasMore: true
        )
        assertInvariant(state)
        XCTAssertEqual(state.topOffset, 100)
        XCTAssertEqual(state.nextOffset, 150)
        XCTAssertTrue(state.hasMore)

        let lastSlice = Array(makeLog(200)[180..<200])
        let bottom = CommitListWindowPolicy.refreshingWindow(
            lastSlice,
            topOffset: 180,
            requestedLimit: 50,
            previousHasMore: false
        )
        assertInvariant(bottom)
        XCTAssertFalse(bottom.hasMore)
    }

    func testUndoAndSquashUseRealHeadNotTrimmedFirstElement() {
        let fullLog = makeLog(600)
        let head = fullLog[0]
        // 模拟用户滚动到很远后头部被裁剪，窗口首元素不再是 HEAD。
        let trimmedWindow = CommitWindowState(
            commits: Array(fullLog[150..<500]),
            topOffset: 150,
            hasMore: true
        )
        let unpushed: Set<String> = ["hash-0", "hash-1", "hash-2", "hash-150", "hash-151"]

        XCTAssertFalse(CommitListWindowPolicy.canUndo(
            commit: trimmedWindow.commits[0],
            headHash: head.hash,
            unpushedHashes: unpushed
        ), "窗口首行不是真实 HEAD 时不能 Undo")
        XCTAssertFalse(CommitListWindowPolicy.canSquash(
            in: trimmedWindow,
            commit: fullLog[151],
            headHash: head.hash,
            unpushedHashes: unpushed
        ), "窗口不含完整 HEAD 前缀时不能 Squash")
        XCTAssertNil(CommitListWindowPolicy.squashCommitCount(in: trimmedWindow, commitHash: fullLog[151].hash))

        // 包含 HEAD 的窗口：canUndo 对真正 HEAD 生效。
        let headWindow = CommitWindowState(commits: Array(fullLog[0..<50]), topOffset: 0, hasMore: true)
        XCTAssertTrue(CommitListWindowPolicy.canUndo(
            commit: head,
            headHash: head.hash,
            unpushedHashes: unpushed
        ))
        XCTAssertTrue(CommitListWindowPolicy.canSquash(
            in: headWindow,
            commit: fullLog[2],
            headHash: head.hash,
            unpushedHashes: unpushed
        ))
        XCTAssertEqual(CommitListWindowPolicy.squashCommitCount(in: headWindow, commitHash: fullLog[2].hash), 3)

        // 区间里含已推送提交则不允许 squash。
        XCTAssertFalse(CommitListWindowPolicy.canSquash(
            in: headWindow,
            commit: fullLog[3],
            headHash: head.hash,
            unpushedHashes: unpushed
        ))

        // 即使窗口首行匹配，若 headHash 不同（外部已切 HEAD）也不能 squash / undo。
        XCTAssertFalse(CommitListWindowPolicy.canSquash(
            in: headWindow,
            commit: fullLog[2],
            headHash: "other-head",
            unpushedHashes: unpushed
        ))
        XCTAssertFalse(CommitListWindowPolicy.canUndo(
            commit: head,
            headHash: "other-head",
            unpushedHashes: unpushed
        ))
    }

    func testCachedFormattersProduceStableOutput() {
        let date = Date(timeIntervalSince1970: 1_788_000_000)
        let first = CommitRailView.fullDate(date)
        let second = CommitRailView.fullDate(date)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.count, 16)
        XCTAssertEqual(first.filter { $0 == "-" }.count, 2)
        XCTAssertEqual(first.filter { $0 == ":" }.count, 1)
        XCTAssertFalse(CommitRailView.relativeTime(date).isEmpty)
    }
}
