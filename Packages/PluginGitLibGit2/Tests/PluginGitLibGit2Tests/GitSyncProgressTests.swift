import Foundation
import KitGit
import LibGit2Swift
import Testing
@testable import PluginGitLibGit2

@Suite("Git 同步传输进度")
struct GitSyncProgressTests {
    /// file:// 远程走完整同步链路：fetch 报告 Downloading / 整合，push 报告
    /// Writing objects，最终 behind/ahead 归零。
    @Test("synchronize 汇报 fetch 与 push 阶段进度")
    func synchronizeReportsStages() throws {
        try #require(GitProcessRunner.isAvailable)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitSyncProgressTests-\(UUID().uuidString)")
        let remote = root.appendingPathComponent("remote.git")
        let working = root.appendingPathComponent("working")
        let downstream = root.appendingPathComponent("downstream")
        defer { try? FileManager.default.removeItem(at: root) }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try runGit(["init", "--bare", "-q", remote.path], in: root)
        try runGit(["init", "-q", working.path], in: root)
        try runGit(["config", "user.email", "test@example.com"], in: working)
        try runGit(["config", "user.name", "Test"], in: working)
        try runGit(["remote", "add", "origin", remote.path], in: working)
        try Data("first\n".utf8).write(to: working.appendingPathComponent("file.txt"))
        try runGit(["add", "."], in: working)
        try runGit(["commit", "-qm", "first"], in: working)
        try runGit(["push", "-q", "-u", "origin", "HEAD"], in: working)

        _ = try LibGit2.clone(url: remote.path, to: downstream.path)

        // origin 领先：下游应处于 behind，同步阶段出现 fetching。
        try Data("second\n".utf8).write(to: working.appendingPathComponent("file.txt"))
        try runGit(["add", "."], in: working)
        try runGit(["commit", "-qm", "second"], in: working)
        try runGit(["push", "-q", "origin", "HEAD"], in: working)

        // 下游本地领先一个提交：同步阶段同时出现 pushing。
        try Data("local\n".utf8).write(to: downstream.appendingPathComponent("local.txt"))
        try runGit(["add", "."], in: downstream)
        try runGit(["commit", "-qm", "local"], in: downstream)

        let backend = GitLibGit2Backend()
        let collector = StageCollector()
        let status = try backend.synchronize(in: downstream, onProgress: { progress in
            collector.append(progress.stage)
        })

        let stages = collector.stages
        #expect(stages.contains(.fetching))
        #expect(stages.contains(.pushing))
        #expect(status.behind == 0)
        #expect(status.ahead == 0)
    }

    private final class StageCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [GitSyncProgress.Stage] = []

        func append(_ stage: GitSyncProgress.Stage) {
            lock.lock()
            values.append(stage)
            lock.unlock()
        }

        var stages: [GitSyncProgress.Stage] {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    @discardableResult
    private func runGit(_ arguments: [String], in directory: URL) throws -> String {
        try GitProcessRunner.run(arguments, in: directory)
    }
}
