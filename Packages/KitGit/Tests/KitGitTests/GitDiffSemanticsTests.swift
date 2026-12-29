import Foundation
import Testing
@testable import KitGit

@Suite("GitDiffLoader 提交语义与分页一致性")
struct GitDiffSemanticsTests {
    private final class TempRepo {
        let url: URL

        init() throws {
            url = FileManager.default.temporaryDirectory
                .appendingPathComponent("gitok-diff-semantics-\(UUID().uuidString)", isDirectory: true)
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

        func remove(_ relativePath: String) throws {
            try FileManager.default.removeItem(at: url.appendingPathComponent(relativePath))
        }

        @discardableResult
        func commit(_ message: String) throws -> String {
            _ = try run(["add", "-A"])
            _ = try run(["commit", "-q", "--allow-empty", "-m", message])
            return try revParse("HEAD")
        }

        func revParse(_ rev: String) throws -> String {
            try run(["rev-parse", rev]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @Test("根提交在 log.showRoot=false 与 quotepath/noprefix 干扰下仍完整可读")
    func rootCommitWorksDespiteConfigOverrides() throws {
        let fixture = try TempRepo()
        try fixture.write("one\ntwo\n", to: "a.txt")
        try fixture.write("你好\n", to: "dir/中文.txt")
        let rootHash = try fixture.commit("root")

        try fixture.run(["config", "log.showRoot", "false"])
        try fixture.run(["config", "diff.renames", "false"])
        try fixture.run(["config", "core.quotepath", "true"])
        try fixture.run(["config", "diff.noprefix", "true"])

        #expect(try GitDiffLoader.countChanges(commit: rootHash, in: fixture.url) == 2)

        let changes = try GitDiffLoader.loadChanges(commit: rootHash, in: fixture.url)
        #expect(changes.count == 2)
        #expect(changes.map(\.path).sorted() == ["a.txt", "dir/中文.txt"])
        #expect(changes.allSatisfy { $0.status == .added })
        let byPath = Dictionary(uniqueKeysWithValues: changes.map { ($0.path, $0) })
        #expect(byPath["a.txt"]?.addedLines == 2)
        #expect(byPath["dir/中文.txt"]?.addedLines == 1)

        let page1 = try GitDiffLoader.loadChangesPage(commit: rootHash, limit: 1, offset: 0, in: fixture.url)
        let page2 = try GitDiffLoader.loadChangesPage(commit: rootHash, limit: 1, offset: 1, in: fixture.url)
        let page3 = try GitDiffLoader.loadChangesPage(commit: rootHash, limit: 1, offset: 2, in: fixture.url)
        #expect(page1.changes.count == 1 && page1.hasMore)
        #expect(page2.changes.count == 1 && !page2.hasMore)
        #expect(page3.changes.isEmpty && !page3.hasMore)

        let diff = try GitDiffLoader.loadDiff(commit: rootHash, filePath: "dir/中文.txt", in: fixture.url)
        #expect(diff.contains("@@"))
        #expect(diff.contains("+你好"))
        #expect(diff.contains("diff --git a/dir/中文.txt b/dir/中文.txt"))
    }

    @Test("merge 提交取第一父差异而非空结果或多父拼接")
    func mergeCommitUsesFirstParentDiff() throws {
        let fixture = try TempRepo()
        try fixture.write("base\n", to: "base.txt")
        try fixture.commit("root")

        try fixture.run(["checkout", "-q", "-b", "feature"])
        try fixture.write("f1\nf2\n", to: "feature-only.txt")
        try fixture.commit("feature work")

        try fixture.run(["checkout", "-q", "main"])
        try fixture.write("m\n", to: "main-only.txt")
        try fixture.commit("main work")

        try fixture.run(["merge", "--no-ff", "-q", "-m", "merge feature", "feature"])
        let mergeHash = try fixture.revParse("HEAD")

        #expect(try GitDiffLoader.countChanges(commit: mergeHash, in: fixture.url) == 1)
        let page = try GitDiffLoader.loadChangesPage(commit: mergeHash, limit: 100, offset: 0, in: fixture.url)
        #expect(page.changes.map(\.path) == ["feature-only.txt"])
        #expect(page.changes.first?.status == .added)
        #expect(page.changes.first?.addedLines == 2)
        #expect(!page.hasMore)

        let diff = try GitDiffLoader.loadDiff(commit: mergeHash, filePath: "feature-only.txt", in: fixture.url)
        #expect(diff.contains("+f1") && diff.contains("+f2"))
        #expect(!diff.contains("main-only.txt"))
    }

    @Test("重命名文件 diff 同时传新旧路径，不退化成整文件新增")
    func renameDiffIsRenameAware() throws {
        let fixture = try TempRepo()
        let baseText = (0..<20).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try fixture.write(baseText, to: "old.txt")
        try fixture.commit("root")

        try fixture.run(["mv", "old.txt", "new-name.txt"])
        let pureRenameHash = try fixture.commit("pure rename")

        let pureDiff = try GitDiffLoader.loadDiff(commit: pureRenameHash, filePath: "new-name.txt", in: fixture.url)
        #expect(pureDiff.contains("rename from old.txt"))
        #expect(pureDiff.contains("rename to new-name.txt"))
        #expect(!pureDiff.contains("new file mode"))
        #expect(!pureDiff.contains("+line 0"))

        var edited = baseText.replacingOccurrences(of: "line 19", with: "line nineteen updated")
        try fixture.run(["mv", "new-name.txt", "第三版.txt"])
        edited = edited.replacingOccurrences(of: "line 18", with: "line eighteen updated")
        try fixture.write(edited, to: "第三版.txt")
        let renameEditHash = try fixture.commit("rename with small edit")

        let changes = try GitDiffLoader.loadChanges(commit: renameEditHash, in: fixture.url)
        #expect(changes.count == 1)
        #expect(changes.first?.status == .renamed)
        #expect(changes.first?.oldPath == "new-name.txt")
        #expect(changes.first?.path == "第三版.txt")

        for requestedPath in ["第三版.txt", "new-name.txt"] {
            let diff = try GitDiffLoader.loadDiff(commit: renameEditHash, filePath: requestedPath, in: fixture.url)
            #expect(diff.contains("@@"), "expected hunk for \(requestedPath)")
            #expect(diff.contains("+line nineteen updated"))
            #expect(!diff.contains("new file mode"), "must not fake a brand-new file for \(requestedPath)")
            #expect(!diff.contains("+line 0"), "must not contain all lines as additions for \(requestedPath)")
        }
    }

    @Test("大提交分页拼接与总数/全量/增删行完全一致（含二进制）")
    func largeCommitPaginationMatchesEagerAndStats() throws {
        let fixture = try TempRepo()
        for index in 0..<150 {
            let content = (0..<5).map { "file \(index) line \($0)" }.joined(separator: "\n") + "\n"
            try fixture.write(content, to: "files/f\(index).txt")
        }
        try fixture.commit("base 150")

        for index in 0..<60 {
            let content = (0..<5).map { "file \(index) line \($0)" }.joined(separator: "\n") + "\nextra1\nextra2\n"
            try fixture.write(content, to: "files/f\(index).txt")
        }
        for index in 110..<150 {
            try fixture.remove("files/f\(index).txt")
        }
        for index in 0..<140 {
            try fixture.write("new \(index)\nline b\nline c\n", to: "added/a\(index).txt")
        }
        try fixture.writeData(Data([0x00, 0x01, 0x02, 0x00, 0xFF, 0xFE]), to: "added/blob.bin")
        let hash = try fixture.commit("mixed changes")

        let total = try GitDiffLoader.countChanges(commit: hash, in: fixture.url)
        #expect(total == 241)

        var paged: [GitFileChange] = []
        var offset = 0
        var pageCount = 0
        while true {
            let page = try GitDiffLoader.loadChangesPage(commit: hash, limit: 50, offset: offset, in: fixture.url)
            pageCount += 1
            paged.append(contentsOf: page.changes)
            offset += page.changes.count
            if !page.hasMore {
                #expect(page.changes.count == 50 || offset == total)
                break
            }
            #expect(pageCount < 20)
        }
        #expect(pageCount == 5)
        #expect(paged.count == total)
        #expect(Set(paged.map(\.id)).count == total)

        let eager = try GitDiffLoader.loadChanges(commit: hash, in: fixture.url)
        #expect(eager.count == total)
        #expect(Dictionary(uniqueKeysWithValues: eager.map { ($0.id, $0) }) == Dictionary(uniqueKeysWithValues: paged.map { ($0.id, $0) }))

        let byPath = Dictionary(uniqueKeysWithValues: paged.map { ($0.path, $0) })
        #expect(byPath["files/f0.txt"]?.status == .modified)
        #expect(byPath["files/f0.txt"]?.addedLines == 2)
        #expect(byPath["files/f0.txt"]?.deletedLines == 0)
        #expect(byPath["files/f120.txt"]?.status == .deleted)
        #expect(byPath["files/f120.txt"]?.addedLines == 0)
        #expect(byPath["files/f120.txt"]?.deletedLines == 5)
        #expect(byPath["added/a10.txt"]?.addedLines == 3)
        #expect(byPath["added/blob.bin"]?.addedLines == 0)
        #expect(byPath["added/blob.bin"]?.deletedLines == 0)
    }

    @Test("取消令牌预取消时所有 diff 读取立即抛 CancellationError")
    func cancellationIsHonored() throws {
        let cancellation = GitProcessCancellation()
        cancellation.cancel()
        let url = URL(fileURLWithPath: NSTemporaryDirectory())

        #expect(throws: CancellationError.self) {
            try GitDiffLoader.loadChanges(commit: "HEAD", in: url, cancellation: cancellation)
        }
        #expect(throws: CancellationError.self) {
            try GitDiffLoader.loadChangesPage(commit: "HEAD", limit: 10, offset: 0, in: url, cancellation: cancellation)
        }
        #expect(throws: CancellationError.self) {
            try GitDiffLoader.loadWorktreeDiff(filePath: "a.txt", in: url, cancellation: cancellation)
        }
    }
}
