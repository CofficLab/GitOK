import Foundation
import ProviderGitRepositoryWatch
import XCTest
@testable import PluginGitRepositoryWatch

/// `GitRepositoryWatchProvider` 的事件广播覆盖。
///
/// 通过 `FakeRepositoryWatchSources` 注入监听源，测试主动触发 `.git` / 工作区
/// 变化事件，验证 debounce、快照维度对比、节流补发与仓库切换语义。
@MainActor
final class GitRepositoryWatchProviderEventsTests: XCTestCase {

    // MARK: - Helpers

    private func makeProvider(
        sources: FakeRepositoryWatchSources,
        gitDebounce: TimeInterval = 0.02,
        workingTreeDebounce: TimeInterval = 0.02,
        throttleInterval: TimeInterval = 0.4
    ) -> GitRepositoryWatchProvider {
        GitRepositoryWatchProvider(
            configuration: .init(
                gitChangeDebounce: gitDebounce,
                workingTreeDebounce: workingTreeDebounce,
                workingTreeThrottleInterval: throttleInterval
            ),
            sourceFactory: sources.factory
        )
    }

    /// 构造一个只含最小 `.git` 结构的临时仓库。
    private func makeSyntheticRepository() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitok-watch-repo-\(UUID().uuidString)")
        let gitDir = root.appendingPathComponent(".git")
        try FileManager.default.createDirectory(
            at: gitDir.appendingPathComponent("refs/heads"),
            withIntermediateDirectories: true
        )
        try "ref: refs/heads/main\n".write(
            to: gitDir.appendingPathComponent("HEAD"),
            atomically: true,
            encoding: .utf8
        )
        try "head-hash\n".write(
            to: gitDir.appendingPathComponent("refs/heads/main"),
            atomically: true,
            encoding: .utf8
        )
        return root
    }

    private func removeRepository(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// 等待条件成立；返回是否在超时前成立。
    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    private func startWatchingAndWait(
        _ provider: GitRepositoryWatchProvider,
        repository: URL
    ) async {
        provider.startWatching(repositoryURL: repository)
        let ready = await waitUntil {
            provider.isWatcherActive
                && provider.watchingRepositoryURL == repository.standardizedFileURL
        }
        XCTAssertTrue(ready, "监听应完成安装：\(repository.path)")
    }

    // MARK: - .git 目录维度

    func testHeadChangeBroadcastsHeadChanged() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        XCTAssertTrue(provider.isWatcherActive)

        try "ref: refs/heads/feature\n".write(
            to: repo.appendingPathComponent(".git/HEAD"),
            atomically: true,
            encoding: .utf8
        )
        try "feature-hash\n".write(
            to: repo.appendingPathComponent(".git/refs/heads/feature"),
            atomically: true,
            encoding: .utf8
        )
        sources.fireGitChange()

        let matched = await waitUntil {
            events.contains { if case .headChanged = $0 { return true } else { return false } }
        }
        XCTAssertTrue(matched, "应广播 .headChanged，实际事件：\(events)")

        guard case let .headChanged(previousHead, head) = events.first(where: {
            if case .headChanged = $0 { return true } else { return false }
        }) else {
            XCTFail("未找到 .headChanged 事件")
            return
        }
        XCTAssertEqual(previousHead, "head-hash")
        XCTAssertEqual(head, "feature-hash")
    }

    func testIndexChangeBroadcastsIndexChanged() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        try "index-content\n".write(
            to: repo.appendingPathComponent(".git/index"),
            atomically: true,
            encoding: .utf8
        )
        sources.fireGitChange()

        let matched = await waitUntil {
            events.contains { if case .indexChanged = $0 { return true } else { return false } }
        }
        XCTAssertTrue(matched, "应广播 .indexChanged，实际事件：\(events)")
    }

    func testStashChangeBroadcastsStashChanged() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        try "stash-hash\n".write(
            to: repo.appendingPathComponent(".git/refs/stash"),
            atomically: true,
            encoding: .utf8
        )
        sources.fireGitChange()

        let matched = await waitUntil {
            events.contains { if case .stashChanged = $0 { return true } else { return false } }
        }
        XCTAssertTrue(matched, "应广播 .stashChanged，实际事件：\(events)")
    }

    func testRefsChangeBroadcastsRefsChanged() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        try "other-hash\n".write(
            to: repo.appendingPathComponent(".git/refs/heads/other"),
            atomically: true,
            encoding: .utf8
        )
        sources.fireGitChange()

        let matched = await waitUntil {
            events.contains { if case .refsChanged = $0 { return true } else { return false } }
        }
        XCTAssertTrue(matched, "应广播 .refsChanged，实际事件：\(events)")
    }

    func testUnchangedGitDirectoryDoesNotBroadcastDimensionEvents() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        // 写入一个不属于四个维度的文件（例如 `.git/config`）。
        try "config\n".write(
            to: repo.appendingPathComponent(".git/config"),
            atomically: true,
            encoding: .utf8
        )
        sources.fireGitChange()

        // 留出 debounce 与后台快照读取时间窗，确认没有维度事件被广播。
        try? await Task.sleep(nanoseconds: 200_000_000)

        let dimensionEvents = events.filter {
            switch $0 {
            case .headChanged, .indexChanged, .stashChanged, .refsChanged: return true
            default: return false
            }
        }
        XCTAssertTrue(dimensionEvents.isEmpty, "不应广播维度事件：\(dimensionEvents)")
    }

    // MARK: - 工作区

    func testWorkingTreeChangeBroadcastsWorkingTreeChanged() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        sources.fireWorkingTreeChange()

        let matched = await waitUntil {
            events.contains { if case .workingTreeChanged = $0 { return true } else { return false } }
        }
        XCTAssertTrue(matched, "应广播 .workingTreeChanged，实际事件：\(events)")
    }

    func testWorkingTreeChangeIsThrottledWithinWindow() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources, throttleInterval: 0.4)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }
        func workingTreeCount() -> Int {
            events.filter { if case .workingTreeChanged = $0 { return true } else { return false } }.count
        }

        await startWatchingAndWait(provider, repository: repo)
        sources.fireWorkingTreeChange()

        let firstSeen = await waitUntil { workingTreeCount() == 1 }
        XCTAssertTrue(firstSeen, "首次工作区变化应广播事件，实际事件：\(events)")

        // 节流窗口内的第二次变化不会立即广播（合并到窗口末尾补发）。
        sources.fireWorkingTreeChange()
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(workingTreeCount(), 1, "节流窗口内不应重复广播，实际事件：\(events)")

        // 补发之后窗口重新计时；等窗口过期后第三次变化应立即广播。
        let trailingSeen = await waitUntil { workingTreeCount() == 2 }
        XCTAssertTrue(trailingSeen, "窗口末尾应补发一次，实际事件：\(events)")
        try? await Task.sleep(nanoseconds: 450_000_000)
        sources.fireWorkingTreeChange()
        let thirdSeen = await waitUntil { workingTreeCount() == 3 }
        XCTAssertTrue(thirdSeen, "超出节流窗口后应再次广播，实际事件：\(events)")
    }

    /// issue #29：节流窗口内的最后一次变化不能被直接丢弃，否则突发事件结束时
    /// 消费方拿到的仍是中间态快照，而且再也没有事件来触发刷新。
    func testWorkingTreeChangeWithinThrottleIsBroadcastTrailing() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources, throttleInterval: 0.3)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }
        func workingTreeCount() -> Int {
            events.filter { if case .workingTreeChanged = $0 { return true } else { return false } }.count
        }

        await startWatchingAndWait(provider, repository: repo)
        sources.fireWorkingTreeChange()

        let firstSeen = await waitUntil { workingTreeCount() == 1 }
        XCTAssertTrue(firstSeen, "首次工作区变化应广播事件，实际事件：\(events)")

        // 节流窗口内的变化在窗口结束时补发。
        sources.fireWorkingTreeChange()
        let trailingSeen = await waitUntil { workingTreeCount() == 2 }
        XCTAssertTrue(trailingSeen, "节流窗口内的最后一次变化必须末尾补发，实际事件：\(events)")

        // 补发之后窗口重新计时，后续变化仍会通过补发送达。
        sources.fireWorkingTreeChange()
        let thirdSeen = await waitUntil { workingTreeCount() == 3 }
        XCTAssertTrue(thirdSeen, "补发之后的新变化仍应送达，实际事件：\(events)")
    }

    // MARK: - 切换仓库

    func testSwitchingRepositoryStopsPreviousWatcherAndBroadcastsStarted() async throws {
        let first = try makeSyntheticRepository()
        let second = try makeSyntheticRepository()
        defer {
            removeRepository(first)
            removeRepository(second)
        }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: first)
        XCTAssertEqual(provider.watchingRepositoryURL, first.standardizedFileURL)

        await startWatchingAndWait(provider, repository: second)

        XCTAssertEqual(provider.watchingRepositoryURL, second.standardizedFileURL)
        XCTAssertTrue(provider.isWatcherActive)
        let stoppedFirst = await waitUntil {
            sources.gitEntries.first?.handle.isStopped == true
                && sources.workingTreeEntries.first?.handle.isStopped == true
        }
        XCTAssertTrue(stoppedFirst, "切换仓库应停止前一个仓库的监听源")

        let started = events.filter { if case .started = $0 { return true } else { return false } }
        XCTAssertEqual(started.count, 2, "切换仓库应各自广播一次 .started，实际事件：\(events)")
        // 切换仓库不广播 .stopped（内部 teardown 显式关闭了事件）。
        let stopped = events.filter { if case .stopped = $0 { return true } else { return false } }
        XCTAssertTrue(stopped.isEmpty, "切换仓库不应广播 .stopped，实际事件：\(events)")
    }

    func testStaleWatcherCallbackAfterSwitchIsIgnored() async throws {
        let first = try makeSyntheticRepository()
        let second = try makeSyntheticRepository()
        defer {
            removeRepository(first)
            removeRepository(second)
        }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: first)
        let staleGitCallback = try XCTUnwrap(sources.gitEntries.first?.onChange)
        let staleWorkingTreeCallback = try XCTUnwrap(sources.workingTreeEntries.first?.onChange)

        await startWatchingAndWait(provider, repository: second)
        events.removeAll()

        // 旧监听源在切换后仍可能投递迟到回调，不能影响当前仓库状态。
        staleGitCallback()
        staleWorkingTreeCallback()
        try? await Task.sleep(nanoseconds: 200_000_000)

        XCTAssertTrue(
            events.isEmpty,
            "切换后旧监听源的回调应被代数守卫忽略，实际事件：\(events)"
        )
    }

    func testStartingSameRepositoryTwiceIsIdempotent() async throws {
        let repo = try makeSyntheticRepository()
        defer { removeRepository(repo) }
        let sources = FakeRepositoryWatchSources()
        let provider = makeProvider(sources: sources)
        var events: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { events.append($0) }
        defer { handle.cancel() }

        await startWatchingAndWait(provider, repository: repo)
        provider.startWatching(repositoryURL: repo)
        let settled = await waitUntil { !provider.isPreparingWatcher }
        XCTAssertTrue(settled)

        XCTAssertEqual(sources.gitEntries.count, 1, "重复监听同一仓库不应重建监听源")
        XCTAssertEqual(sources.workingTreeEntries.count, 1)
        let started = events.filter { if case .started = $0 { return true } else { return false } }
        XCTAssertEqual(started.count, 1, "重复监听同一仓库应保持幂等，实际事件：\(events)")
    }
}
