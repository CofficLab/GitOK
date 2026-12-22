import Foundation
import KernelCore
import ProviderGitRepositoryWatch
import ProviderProjects
import XCTest
@testable import PluginGitRepositoryWatch

@MainActor
final class PluginGitRepositoryWatchTests: XCTestCase {

    // MARK: - Plugin metadata

    func testPluginMetadata() {
        let plugin = GitRepositoryWatchPlugin()
        XCTAssertEqual(plugin.id, "com.coffic.gitok.plugin.git-repository-watch")
        XCTAssertEqual(plugin.order, 5)
        XCTAssertEqual(plugin.metadata.category, .project)
    }

    // MARK: - Provider initial state

    func testProviderInitialState() {
        let provider = GitRepositoryWatchProvider()
        XCTAssertNil(provider.watchingRepositoryURL)
        XCTAssertFalse(provider.isWatcherActive)
        XCTAssertNil(provider.watchedGitDirectoryPath)
    }

    // MARK: - startWatching on non-git directory

    /// 非 git 仓库目录：后台解析失败，状态保持未监听。
    func testStartWatchingOnNonGitDirectoryStaysClean() async {
        let provider = GitRepositoryWatchProvider()
        var received: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { received.append($0) }
        defer { handle.cancel() }

        // 临时目录不是 git 仓库。
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("PluginGitRepositoryWatchTests-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        provider.startWatching(repositoryURL: tempURL)
        let finished = await waitUntil { !provider.isPreparingWatcher }
        XCTAssertTrue(finished)

        // 解析失败 → 状态回到未监听，不广播任何事件。
        XCTAssertNil(provider.watchingRepositoryURL)
        XCTAssertFalse(provider.isWatcherActive)
        XCTAssertTrue(received.isEmpty)
    }

    // MARK: - startWatching on real git repository

    /// 真实 git 仓库：startWatching 同步返回，后台完成 .git 解析与监听启动。
    func testStartWatchingOnRealGitRepository() async throws {
        // 用本仓库（GitOK）作为真实 git 仓库样本。
        let repoURL = try XCTSkipUnlessReturn(findNearestGitRepository())

        let provider = GitRepositoryWatchProvider()
        var received: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { received.append($0) }
        defer { handle.cancel() }

        provider.startWatching(repositoryURL: repoURL)

        // 主线程调用不得等待磁盘读取 / FSEventStream 启动。
        XCTAssertTrue(provider.isPreparingWatcher)
        XCTAssertNil(provider.watchingRepositoryURL)
        XCTAssertFalse(provider.isWatcherActive)
        XCTAssertTrue(received.isEmpty)

        let installed = await waitUntil {
            provider.isWatcherActive
                && provider.watchingRepositoryURL == repoURL.standardizedFileURL
        }
        XCTAssertTrue(installed)
        XCTAssertFalse(provider.isPreparingWatcher)
        XCTAssertNotNil(provider.watchedGitDirectoryPath)
        XCTAssertEqual(received.count, 1)
        if case .started(let url) = received.first {
            XCTAssertEqual(url, repoURL.standardizedFileURL)
        } else {
            XCTFail("expected .started, got \(received.first.debugDescription)")
        }
    }

    // MARK: - stopWatching

    func testStopWatchingAfterStart() async throws {
        let repoURL = try XCTSkipUnlessReturn(findNearestGitRepository())
        let provider = GitRepositoryWatchProvider()
        var received: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { received.append($0) }
        defer { handle.cancel() }

        provider.startWatching(repositoryURL: repoURL)
        let started = await waitUntil { provider.isWatcherActive }
        XCTAssertTrue(started)

        provider.stopWatching()

        XCTAssertNil(provider.watchingRepositoryURL)
        XCTAssertFalse(provider.isWatcherActive)
        XCTAssertEqual(received.count, 2)
        if case .started = received.first {
            // ok
        } else {
            XCTFail("expected .started first")
        }
        if case .stopped = received.last {
            // ok
        } else {
            XCTFail("expected .stopped as last event")
        }
    }

    func testStopWatchingWhilePreparationIsPendingBroadcastsNothing() async throws {
        let repoURL = try XCTSkipUnlessReturn(findNearestGitRepository())
        let provider = GitRepositoryWatchProvider()
        var received: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { received.append($0) }
        defer { handle.cancel() }

        provider.startWatching(repositoryURL: repoURL)
        provider.stopWatching()

        let finished = await waitUntil { !provider.isPreparingWatcher }
        XCTAssertTrue(finished)
        XCTAssertNil(provider.watchingRepositoryURL)
        XCTAssertFalse(provider.isWatcherActive)
        XCTAssertTrue(received.isEmpty)
    }

    func testRapidSwitchingOnlyInstallsFinalRepository() async throws {
        let first = try makeSyntheticGitRepository()
        let second = try makeSyntheticGitRepository()
        let third = try makeSyntheticGitRepository()
        defer {
            try? FileManager.default.removeItem(at: first)
            try? FileManager.default.removeItem(at: second)
            try? FileManager.default.removeItem(at: third)
        }
        let provider = GitRepositoryWatchProvider()
        var received: [GitRepositoryWatchingEvent] = []
        let handle = provider.addObserver { received.append($0) }
        defer { handle.cancel() }

        provider.startWatching(repositoryURL: first)
        provider.startWatching(repositoryURL: second)
        provider.startWatching(repositoryURL: third)

        let installed = await waitUntil {
            provider.isWatcherActive
                && provider.watchingRepositoryURL == third.standardizedFileURL
                && !provider.isPreparingWatcher
        }
        XCTAssertTrue(installed)
        try? await Task.sleep(nanoseconds: 150_000_000)

        XCTAssertEqual(provider.watchingRepositoryURL, third.standardizedFileURL)
        XCTAssertEqual(provider.watchedGitDirectoryPath, third.appendingPathComponent(".git").path)
        let started = received.compactMap { event -> URL? in
            if case .started(let url) = event { return url }
            return nil
        }
        XCTAssertEqual(started, [third.standardizedFileURL])
    }

    func testStopWatchingWhenNotWatchingIsNoop() {
        let provider = GitRepositoryWatchProvider()
        var count = 0
        let handle = provider.addObserver { _ in count += 1 }
        defer { handle.cancel() }

        provider.stopWatching()
        XCTAssertEqual(count, 0)
    }

    // MARK: - Observer handle

    func testCancelHandleStopsCallbacks() async {
        let provider = GitRepositoryWatchProvider()
        var count = 0
        let handle = provider.addObserver { _ in count += 1 }
        handle.cancel()

        // 即使 start 失败，observer 列表已清空，不会再收到后续事件。
        provider.startWatching(repositoryURL: URL(fileURLWithPath: "/non-existent"))
        let finished = await waitUntil { !provider.isPreparingWatcher }
        XCTAssertTrue(finished)
        XCTAssertEqual(count, 0)
    }

    // MARK: - Snapshot / Resolver

    /// 对真实仓库：解析出的 .git 目录必须存在，HEAD 指纹非空。
    func testResolverOnRealRepository() throws {
        let repoURL = try XCTSkipUnlessReturn(findNearestGitRepository())

        let gitDirectory = try GitDirectoryResolver.resolveGitDirectory(for: repoURL)
        var isDir: ObjCBool = false
        XCTAssertTrue(FileManager.default.fileExists(atPath: gitDirectory.path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)

        let snapshot = GitDirectoryResolver.readSnapshot(gitDirectory: gitDirectory)
        XCTAssertNotNil(snapshot.head, "HEAD 应有内容")
    }

    /// 文件指纹对同文件应稳定；对不存在文件应返回 nil。
    func testFileContentFingerprintIsStable() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("fingerprint-test-\(UUID().uuidString).txt")
        try? "hello world".write(to: tempURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tempURL) }

        let a = GitDirectoryResolver.fileContentFingerprint(tempURL)
        let b = GitDirectoryResolver.fileContentFingerprint(tempURL)
        XCTAssertNotNil(a)
        XCTAssertEqual(a, b)

        let missing = GitDirectoryResolver.fileContentFingerprint(
            URL(fileURLWithPath: "/non-existent-\(UUID().uuidString)")
        )
        XCTAssertNil(missing)
    }

    // MARK: - Resolver edge cases

    func testResolveGitDirectoryMissingThrows() {
        let missing = URL(fileURLWithPath: "/tmp/gitok-missing-\(UUID().uuidString)")
        do {
            _ = try GitDirectoryResolver.resolveGitDirectory(for: missing)
            XCTFail("expected throw")
        } catch GitDirectoryResolver.ResolverError.gitDirectoryNotFound {
            // expected
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testResolveGitDirectoryWorktreeFile() throws {
        let projectRoot = URL(fileURLWithPath: "/tmp/gitok-wt-\(UUID().uuidString)")
        let gitDir = projectRoot.appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: projectRoot) }

        // Worktree: .git is a file pointing elsewhere.
        try FileManager.default.removeItem(at: gitDir)
        let externalGitDir = URL(fileURLWithPath: "/tmp/gitok-external-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: externalGitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: externalGitDir) }
        try "gitdir: \(externalGitDir.path)\n".write(to: gitDir, atomically: true, encoding: .utf8)

        let resolved = try GitDirectoryResolver.resolveGitDirectory(for: projectRoot)
        XCTAssertEqual(resolved.standardizedFileURL.path, externalGitDir.standardizedFileURL.path)
    }

    func testReadHeadRefDetachedReturnsNil() throws {
        let gitDir = URL(fileURLWithPath: "/tmp/gitok-head-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: gitDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gitDir) }
        try "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef".write(
            to: gitDir.appendingPathComponent("HEAD"),
            atomically: true, encoding: .utf8
        )
        XCTAssertNil(GitDirectoryResolver.readHeadRef(gitDirectory: gitDir))
        XCTAssertEqual(
            GitDirectoryResolver.readHeadHash(gitDirectory: gitDir),
            "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef"
        )
    }

    func testReadHeadHashResolvesRefPointer() throws {
        let gitDir = URL(fileURLWithPath: "/tmp/gitok-ref-\(UUID().uuidString)")
        let heads = gitDir.appendingPathComponent("refs/heads")
        try FileManager.default.createDirectory(at: heads, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: gitDir) }
        try "ref: refs/heads/main\n".write(
            to: gitDir.appendingPathComponent("HEAD"),
            atomically: true, encoding: .utf8
        )
        try "abc1234abc1234abc1234abc1234abc1234abc1234".write(
            to: heads.appendingPathComponent("main"),
            atomically: true, encoding: .utf8
        )
        XCTAssertEqual(GitDirectoryResolver.readHeadRef(gitDirectory: gitDir), "refs/heads/main")
        XCTAssertEqual(GitDirectoryResolver.readHeadHash(gitDirectory: gitDir), "abc1234abc1234abc1234abc1234abc1234abc1234")
    }

    // MARK: - Working tree path filtering

    func testWorkingTreeWatcherExcludesInternalGeneratedDirectories() {
        let repositoryURL = URL(fileURLWithPath: "/tmp/GitOK-filter-test")
        let excluded = WorkingTreeWatcher.excludedPaths(for: repositoryURL)

        XCTAssertEqual(
            excluded,
            [
                "/tmp/GitOK-filter-test/.git",
                "/tmp/GitOK-filter-test/.build",
                "/tmp/GitOK-filter-test/DerivedData",
                "/tmp/GitOK-filter-test/node_modules",
                "/tmp/GitOK-filter-test/dist",
                "/tmp/GitOK-filter-test/.astro",
                "/tmp/GitOK-filter-test/.edgeone",
                "/tmp/GitOK-filter-test/.cache",
                "/tmp/GitOK-filter-test/coverage",
            ]
        )
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: TimeInterval = 5,
        _ condition: @escaping @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return condition()
    }

    private func makeSyntheticGitRepository() throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitok-watch-switch-\(UUID().uuidString)")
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

    /// 向上查找最近的 git 仓库（用于测试环境定位 GitOK 仓库）。
    private func findNearestGitRepository() -> URL? {
        var url = URL(fileURLWithPath: #file)
        for _ in 0..<20 {
            let dotGit = url.appendingPathComponent(".git")
            if FileManager.default.fileExists(atPath: dotGit.path) {
                return url
            }
            url = url.deletingLastPathComponent()
            if url.path == "/" { return nil }
        }
        return nil
    }
}

// MARK: - XCTSkipUnless helper

private func XCTSkipUnlessReturn<T>(_ expression: @autoclosure () -> T?) throws -> T {
    guard let value = expression() else {
        throw XCTSkip("required value was nil")
    }
    return value
}

private func XCTSkipUnless(_ expression: @autoclosure () -> Bool?, _ message: String = "") throws {
    guard expression() == true else {
        throw XCTSkip(message.isEmpty ? "condition not met" : message)
    }
}
