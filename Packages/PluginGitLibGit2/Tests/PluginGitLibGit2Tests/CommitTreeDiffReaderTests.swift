import Foundation
import KitGit
import Testing
@testable import PluginGitLibGit2

@Suite("原生 commit tree diff 读取与后端降级链")
struct CommitTreeDiffReaderTests {
    private final class TempRepo {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("gitok-native-diff-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            let hooks = url.appendingPathComponent(".test-hooks", isDirectory: true)
            try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
            _ = try GitProcessRunner.run(["init", "-q", "-b", "main"], in: url)
            _ = try GitProcessRunner.run(["config", "user.email", "test@example.com"], in: url)
            _ = try GitProcessRunner.run(["config", "user.name", "GitOK Test"], in: url)
            _ = try GitProcessRunner.run(["config", "commit.gpgsign", "false"], in: url)
            _ = try GitProcessRunner.run(["config", "core.hooksPath", hooks.path], in: url)
        }

        deinit {
            try? FileManager.default.removeItem(at: url)
        }

        @discardableResult
        func run(_ args: [String]) throws -> String {
            try GitProcessRunner.run(args, in: url, timeout: 30)
        }

        func write(_ content: String, to relativePath: String) throws {
            let fileURL = url.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data(content.utf8).write(to: fileURL)
        }

        func writeData(_ data: Data, to relativePath: String) throws {
            let fileURL = url.appendingPathComponent(relativePath)
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try data.write(to: fileURL)
        }

        @discardableResult
        func commit(_ message: String) throws -> String {
            _ = try run(["add", "-A"])
            _ = try run(["commit", "-q", "--allow-empty", "-m", message])
            return try run(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @Test("原生读取器在根提交、merge、重命名上与 CLI 口径一致且支持短哈希")
    func nativeReaderMatchesCLI() throws {
        let fixture = try TempRepo()
        try fixture.write((0..<20).map { "line \($0)" }.joined(separator: "\n") + "\n", to: "a.txt")
        try fixture.write("你好\n", to: "中文/文件.txt")
        try fixture.writeData(Data([0x00, 0xFF, 0x01]), to: "blob.bin")
        let rootHash = try fixture.commit("root")
        try fixture.run(["config", "log.showRoot", "false"])

        // 根提交（log.showRoot=false）
        #expect(try CommitTreeDiffReader.countChanges(commit: rootHash, in: fixture.url) == 3)
        #expect(try CommitTreeDiffReader.countChanges(commit: String(rootHash.prefix(8)), in: fixture.url) == 3)
        let cliRoot = try GitDiffLoader.loadChanges(commit: rootHash, in: fixture.url)
        let nativeRoot = try CommitTreeDiffReader.loadChangesPage(commit: rootHash, limit: 100, offset: 0, in: fixture.url)
        #expect(nativeRoot.changes.count == 3)
        #expect(!nativeRoot.hasMore)
        #expect(Dictionary(uniqueKeysWithValues: nativeRoot.changes.map { ($0.id, $0) }) == Dictionary(uniqueKeysWithValues: cliRoot.map { ($0.id, $0) }))
        let nativeRootDiff = try CommitTreeDiffReader.fileDiff(commit: String(rootHash.prefix(8)), filePath: "中文/文件.txt", in: fixture.url)
        #expect(nativeRootDiff.contains("@@") && nativeRootDiff.contains("+你好"))

        // merge 提交
        try fixture.run(["checkout", "-q", "-b", "feature"])
        try fixture.write("from feature\n", to: "feature.txt")
        try fixture.commit("feature")
        try fixture.run(["checkout", "-q", "main"])
        try fixture.write("from main\n", to: "main.txt")
        try fixture.commit("main")
        try fixture.run(["merge", "--no-ff", "-q", "-m", "merge", "feature"])
        let mergeHash = try fixture.run(["rev-parse", "HEAD"]).trimmingCharacters(in: .whitespacesAndNewlines)

        #expect(try CommitTreeDiffReader.countChanges(commit: mergeHash, in: fixture.url) == 1)
        let nativeMerge = try CommitTreeDiffReader.loadChangesPage(commit: mergeHash, limit: 100, offset: 0, in: fixture.url)
        let cliMerge = try GitDiffLoader.loadChanges(commit: mergeHash, in: fixture.url)
        #expect(nativeMerge.changes == cliMerge)
        #expect(nativeMerge.changes.first?.path == "feature.txt")

        // 带修改的重命名
        try fixture.run(["mv", "a.txt", "重命名后.txt"])
        let text = (0..<20).map { $0 == 19 ? "line 19 updated" : "line \($0)" }.joined(separator: "\n") + "\n"
        try fixture.write(text, to: "重命名后.txt")
        let renameHash = try fixture.commit("rename with edit")

        let nativeRename = try CommitTreeDiffReader.loadChangesPage(commit: renameHash, limit: 100, offset: 0, in: fixture.url)
        let cliRename = try GitDiffLoader.loadChanges(commit: renameHash, in: fixture.url)
        #expect(nativeRename.changes.count == 1)
        #expect(nativeRename.changes == cliRename)
        #expect(nativeRename.changes.first?.status == .renamed)
        #expect(nativeRename.changes.first?.oldPath == "a.txt")
        #expect(nativeRename.changes.first?.addedLines == 1)
        #expect(nativeRename.changes.first?.deletedLines == 1)

        for path in ["重命名后.txt", "a.txt"] {
            let patch = try CommitTreeDiffReader.fileDiff(commit: renameHash, filePath: path, in: fixture.url)
            #expect(patch.contains("@@") && patch.contains("+line 19 updated"), "native patch missing hunk for \(path)")
        }
    }

    @Test("原生分页遍历大提交不漏不重，取消立即生效")
    func nativePaginationAndCancellation() throws {
        let fixture = try TempRepo()
        for index in 0..<120 {
            try fixture.write("line \(index)\n", to: "dir/f\(index).txt")
        }
        let rootHash = try fixture.commit("large root")
        _ = rootHash

        for index in 0..<80 {
            try fixture.write("line \(index)\nsecond line\n", to: "dir/f\(index).txt")
        }
        let hash = try fixture.commit("modify 80")

        #expect(try CommitTreeDiffReader.countChanges(commit: hash, in: fixture.url) == 80)
        var collected: [GitFileChange] = []
        var offset = 0
        while true {
            let page = try CommitTreeDiffReader.loadChangesPage(commit: hash, limit: 30, offset: offset, in: fixture.url)
            collected.append(contentsOf: page.changes)
            offset += page.changes.count
            if !page.hasMore { break }
        }
        #expect(collected.count == 80)
        #expect(Set(collected.map(\.id)).count == 80)
        #expect(collected.allSatisfy { $0.addedLines == 1 && $0.deletedLines == 0 })
        #expect(try CommitTreeDiffReader.loadChangesPage(commit: hash, limit: 30, offset: 80, in: fixture.url).changes.isEmpty)

        let cancellation = GitProcessCancellation()
        cancellation.cancel()
        #expect(throws: CancellationError.self) {
            try CommitTreeDiffReader.countChanges(commit: hash, in: fixture.url, cancellation: cancellation)
        }
        #expect(throws: CancellationError.self) {
            try CommitTreeDiffReader.loadChangesPage(commit: hash, limit: 10, offset: 0, in: fixture.url, cancellation: cancellation)
        }
        #expect(throws: CancellationError.self) {
            try CommitTreeDiffReader.fileDiff(commit: hash, filePath: "dir/f0.txt", in: fixture.url, cancellation: cancellation)
        }

        let backend = GitLibGit2Backend()
        #expect(throws: CancellationError.self) {
            try backend.loadCommitChangesPage(commit: hash, limit: 10, offset: 0, in: fixture.url, cancellation: cancellation)
        }
        #expect(throws: CancellationError.self) {
            try backend.loadDiff(commit: hash, filePath: "dir/f0.txt", in: fixture.url, cancellation: cancellation)
        }
    }

    @Test("后端工作区 diff 同时覆盖未暂存+已暂存合并视图与未跟踪文件")
    func backendWorktreeDiffCoversUntrackedAndCombinedChanges() throws {
        let fixture = try TempRepo()
        try fixture.write("a\nb\n", to: "tracked.txt")
        try fixture.commit("root")

        try fixture.write("a\nb\nc\n", to: "tracked.txt")
        try fixture.run(["add", "tracked.txt"])
        try fixture.write("a\nb\nc\nd\n", to: "tracked.txt")
        try fixture.write("u1\nu2\n", to: "未跟踪.txt")

        let backend = GitLibGit2Backend()
        for diff in [
            try backend.loadWorktreeDiff(filePath: "tracked.txt", in: fixture.url),
            try backend.loadWorktreeDiff(filePath: "tracked.txt", in: fixture.url, cancellation: nil),
        ] {
            #expect(diff.contains("+c") && diff.contains("+d"))
            #expect(diff.components(separatedBy: "diff --git").count - 1 == 1)
        }
        for diff in [
            try backend.loadWorktreeDiff(filePath: "未跟踪.txt", in: fixture.url),
            try backend.loadWorktreeDiff(filePath: "未跟踪.txt", in: fixture.url, cancellation: nil),
        ] {
            #expect(diff.contains("+u1") && diff.contains("+u2"))
        }
        #expect(try backend.loadWorktreeDiff(filePath: "blob-missing.txt", in: fixture.url).isEmpty)
    }
}
