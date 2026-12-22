import Foundation
import KitGit
import XCTest
@testable import PluginGitDiff

/// 删除文件的 diff 展示回归测试。
///
/// 覆盖三类「文件被删除」的场景：
/// 1. 空文件被删除 —— git 不产生 `@@` hunk，视图不能渲染成空白面板；
/// 2. 二进制文件（图片）被删除 —— 当前 commit 无 blob，应回退到父提交；
/// 3. PDF 被删除 —— 应能展示删除前的版本，而不是「PDF Preview Unavailable」。
final class GitDiffDeletedFileTests: XCTestCase {
    private let repository = URL(fileURLWithPath: "/tmp/gitok-deleted-file-repo")

    private func makeLoader(
        _ capability: ScriptedDiffContentCapability
    ) -> GitDiffContentLoader {
        GitDiffContentLoader(capability: capability)
    }

    // MARK: - Bug 1: 空文件被删除

    /// git 对 0 字节文件的删除只输出 `deleted file mode`，没有 `@@` hunk。
    ///
    /// `MagicDiffView` 的解析器要求文本含 `@@`，否则产出空 diffItems；
    /// 若加载器仍返回 `.text`，面板会渲染成一块什么都没有的空白区域，
    /// 而不是明确的「No Text Diff」空状态。
    func testDeletedEmptyTextFileYieldsNoTextDiffInsteadOfBlankPanel() throws {
        let capability = ScriptedDiffContentCapability()
        capability.diffs["commit1:empty.txt"] = """
        diff --git a/empty.txt b/empty.txt
        deleted file mode 100644
        index e69de29..0000000
        """

        let content = try makeLoader(capability).load(
            path: "empty.txt",
            commit: DiffTestFixtures.commit(hash: "commit1"),
            repository: repository,
            cancellation: nil
        )

        XCTAssertEqual(
            content,
            .noTextDiff,
            "a deleted empty file has no hunk and should show the No Text Diff state"
        )
    }

    /// 对照组：非空文本文件被删除时有 `@@` hunk，应正常返回文本 diff。
    func testDeletedNonEmptyTextFileYieldsTextDiff() throws {
        let capability = ScriptedDiffContentCapability()
        capability.diffs["commit1:notes.txt"] = """
        diff --git a/notes.txt b/notes.txt
        deleted file mode 100644
        index 1234567..0000000
        --- a/notes.txt
        +++ /dev/null
        @@ -1,3 +0,0 @@
        -alpha
        -beta
        -gamma
        """

        let content = try makeLoader(capability).load(
            path: "notes.txt",
            commit: DiffTestFixtures.commit(hash: "commit1"),
            repository: repository,
            cancellation: nil
        )

        guard case let .text(diffText) = content else {
            return XCTFail("a deleted non-empty text file should yield a text diff, got \(content)")
        }
        XCTAssertTrue(diffText.contains("@@ -1,3 +0,0 @@"))
        XCTAssertTrue(diffText.contains("-alpha"))
    }

    // MARK: - 图片被删除 / 修改

    /// 被删除的图片在当前 commit 里没有 blob（`git cat-file blob` 退出码 128）。
    ///
    /// 对比加载应把父提交的版本作为 `previous` 带上，当前版本为 nil，
    /// 视图才能展示删除前的图片。
    func testDeletedBinaryFileFallsBackToParentCommitBlob() throws {
        let capability = ScriptedDiffContentCapability()
        // 当前 commit 无该文件；父提交有。
        capability.blobs["parent1:assets/logo.png"] = Data([0x89, 0x50, 0x4E, 0x47])

        let content = try makeLoader(capability).load(
            path: "assets/logo.png",
            commit: DiffTestFixtures.commit(hash: "commit1", parents: ["parent1"]),
            repository: repository,
            cancellation: nil
        )

        guard case let .imageComparison(current, previous) = content else {
            return XCTFail("a deleted image should use the comparison preview, got \(content)")
        }
        XCTAssertNil(current, "a deleted image has no content in the current commit")
        XCTAssertEqual(previous, Data([0x89, 0x50, 0x4E, 0x47]))
    }

    /// 修改图片：当前 commit 与父提交分别提供新旧两个版本。
    func testModifiedImageCarriesCurrentAndParentVersions() throws {
        let capability = ScriptedDiffContentCapability()
        let currentData = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let previousData = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        capability.blobs["commit1:assets/logo.png"] = currentData
        capability.blobs["parent1:assets/logo.png"] = previousData

        let content = try makeLoader(capability).load(
            path: "assets/logo.png",
            commit: DiffTestFixtures.commit(hash: "commit1", parents: ["parent1"]),
            repository: repository,
            cancellation: nil
        )

        guard case let .imageComparison(current, previous) = content else {
            return XCTFail("a modified image should use the comparison preview, got \(content)")
        }
        XCTAssertEqual(current, currentData)
        XCTAssertEqual(previous, previousData)
    }

    /// 新增图片：当前 commit 有、父提交没有，上一版本为 nil。
    func testAddedImageHasOnlyCurrentVersion() throws {
        let capability = ScriptedDiffContentCapability()
        let currentData = Data([0x89, 0x50, 0x4E, 0x47])
        capability.blobs["commit1:assets/new.png"] = currentData

        let content = try makeLoader(capability).load(
            path: "assets/new.png",
            commit: DiffTestFixtures.commit(hash: "commit1", parents: ["parent1"]),
            repository: repository,
            cancellation: nil
        )

        guard case let .imageComparison(current, previous) = content else {
            return XCTFail("an added image should use the comparison preview, got \(content)")
        }
        XCTAssertEqual(current, currentData)
        XCTAssertNil(previous)
    }

    /// 未被修改的图片仍应读当前 commit 的 blob，且父提交缺失时 previous 为 nil。
    func testExistingImageStillReadsCurrentCommitBlob() throws {
        let capability = ScriptedDiffContentCapability()
        capability.blobs["commit1:assets/logo.png"] = Data([0x01, 0x02])

        let content = try makeLoader(capability).load(
            path: "assets/logo.png",
            commit: DiffTestFixtures.commit(hash: "commit1", parents: ["parent1"]),
            repository: repository,
            cancellation: nil
        )

        guard case let .imageComparison(current, previous) = content else {
            return XCTFail("got \(content)")
        }
        XCTAssertEqual(current, Data([0x01, 0x02]))
        XCTAssertNil(previous)
    }

    /// 工作区修改图片：当前版本读磁盘，上一版本读 `HEAD`。
    func testModifiedImageInWorktreeComparesWorktreeWithHEAD() throws {
        let capability = ScriptedDiffContentCapability()
        let currentData = Data([0x89, 0x50, 0x4E, 0x47, 0x02])
        let previousData = Data([0x89, 0x50, 0x4E, 0x47, 0x01])
        capability.blobs["worktree:assets/logo.png"] = currentData
        capability.blobs["HEAD:assets/logo.png"] = previousData

        let content = try makeLoader(capability).load(
            path: "assets/logo.png",
            commit: nil,
            repository: repository,
            cancellation: nil
        )

        guard case let .imageComparison(current, previous) = content else {
            return XCTFail("a worktree image should be compared with HEAD, got \(content)")
        }
        XCTAssertEqual(current, currentData)
        XCTAssertEqual(previous, previousData)
    }

    /// 非图片二进制（音频）仍走单版本内联预览，不受图片对比影响。
    func testAudioFileStillUsesSingleBinaryPreview() throws {
        let capability = ScriptedDiffContentCapability()
        capability.blobs["worktree:assets/theme.mp3"] = Data([0x49, 0x44, 0x33])

        let content = try makeLoader(capability).load(
            path: "assets/theme.mp3",
            commit: nil,
            repository: repository,
            cancellation: nil
        )

        guard case let .binary(kind, data) = content else {
            return XCTFail("an audio file should stay on the binary preview, got \(content)")
        }
        XCTAssertEqual(kind, .audio)
        XCTAssertEqual(data, Data([0x49, 0x44, 0x33]))
    }

    // MARK: - Bug 3: PDF 被删除

    /// 被删除的 PDF：当前 commit 无 blob，父提交有。
    ///
    /// 加载结果必须带上父提交数据，视图才能展示删除前的版本。
    func testDeletedPDFCarriesPreviousVersionData() throws {
        let capability = ScriptedDiffContentCapability()
        let pdfData = Data("%PDF-1.7\n%parent\n".utf8)
        capability.blobs["parent1:docs/spec.pdf"] = pdfData

        let content = try makeLoader(capability).load(
            path: "docs/spec.pdf",
            commit: DiffTestFixtures.commit(hash: "commit1", parents: ["parent1"]),
            repository: repository,
            cancellation: nil
        )

        guard case let .pdfComparison(current, previous) = content else {
            return XCTFail("a deleted PDF should use the comparison preview, got \(content)")
        }
        XCTAssertNil(current, "a deleted PDF has no content in the current commit")
        XCTAssertEqual(previous, pdfData, "the parent version must be carried for display")
    }

    /// 只有「删除前」一个版本时，PDF 预览的默认展示版本必须是它。
    ///
    /// 旧实现里 `showingPrevious` 默认 false，且版本切换 Picker 只在
    /// 「两个版本都存在」时渲染，导致删除场景永远显示
    /// 「PDF Preview Unavailable」且用户无法切换到旧版本。
    func testPDFComparisonWithOnlyPreviousVersionShowsPreviousByDefault() {
        let state = GitPDFComparisonState(current: nil, previous: Data([0x01]))

        XCTAssertTrue(
            state.showsPreviousByDefault,
            "with only the parent version, that version should be shown by default"
        )
        XCTAssertTrue(
            state.showsVersionSwitcher,
            "the switcher should be available even with a single version"
        )
    }

    // MARK: - 工作区（未提交）上下文

    /// 工作区删除二进制文件时磁盘上已没有该文件；应回退读 `HEAD:path`，
    /// 与 commit 上下文的父提交回退保持对称。
    func testDeletedBinaryFileInWorktreeFallsBackToHEADBlob() throws {
        let capability = ScriptedDiffContentCapability()
        capability.blobs["HEAD:assets/logo.png"] = Data([0x89, 0x50, 0x4E, 0x47])

        let content = try makeLoader(capability).load(
            path: "assets/logo.png",
            commit: nil,
            repository: repository,
            cancellation: nil
        )

        guard case let .imageComparison(current, previous) = content else {
            return XCTFail("a deleted image in the worktree should use the comparison preview, got \(content)")
        }
        XCTAssertNil(current, "the worktree file no longer exists")
        XCTAssertEqual(previous, Data([0x89, 0x50, 0x4E, 0x47]))
    }

    /// 工作区删除 PDF：工作区版本为 nil，`HEAD:path` 提供删除前版本。
    func testDeletedPDFInWorktreeShowsHEADVersion() throws {
        let capability = ScriptedDiffContentCapability()
        let pdfData = Data("%PDF-1.7\n%head\n".utf8)
        capability.blobs["HEAD:docs/spec.pdf"] = pdfData

        let content = try makeLoader(capability).load(
            path: "docs/spec.pdf",
            commit: nil,
            repository: repository,
            cancellation: nil
        )

        guard case let .pdfComparison(current, previous) = content else {
            return XCTFail("a deleted PDF in the worktree should use the comparison preview, got \(content)")
        }
        XCTAssertNil(current, "the worktree file no longer exists")
        XCTAssertEqual(previous, pdfData, "the HEAD version must be carried for display")
    }

    /// 工作区 PDF 仍存在时：当前版本读磁盘，上一版读 `HEAD`。
    func testExistingPDFInWorktreeComparesWorktreeWithHEAD() throws {
        let capability = ScriptedDiffContentCapability()
        let currentData = Data("%PDF-1.7\n%worktree\n".utf8)
        let previousData = Data("%PDF-1.7\n%head\n".utf8)
        capability.blobs["worktree:docs/spec.pdf"] = currentData
        capability.blobs["HEAD:docs/spec.pdf"] = previousData

        let content = try makeLoader(capability).load(
            path: "docs/spec.pdf",
            commit: nil,
            repository: repository,
            cancellation: nil
        )

        guard case let .pdfComparison(current, previous) = content else {
            return XCTFail("a worktree PDF should be compared with HEAD, got \(content)")
        }
        XCTAssertEqual(current, currentData)
        XCTAssertEqual(previous, previousData)
    }

    /// 只有「文件确实不存在」才回退；其它读取错误必须继续抛出。
    func testWorktreeReadErrorIsRethrownWhenFileExists() throws {
        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("gitok-worktree-error-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(
            at: repo.appendingPathComponent("assets", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data([0x89]).write(to: repo.appendingPathComponent("assets/logo.png"))

        let capability = ScriptedDiffContentCapability()
        capability.errors["worktree:assets/logo.png"] = GitDiffLoaderError.invalidFilePath("disk failure")

        XCTAssertThrowsError(
            try makeLoader(capability).load(
                path: "assets/logo.png",
                commit: nil,
                repository: repo,
                cancellation: nil
            )
        )
    }
}
