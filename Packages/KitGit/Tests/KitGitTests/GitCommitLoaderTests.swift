import Foundation
import XCTest
@testable import KitGit

final class GitCommitLoaderTests: XCTestCase {
    func testParseOutput() throws {
        let output = """
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\u{1f}aaaaaaa\u{1f}fix: initial commit\u{1f}Alice\u{1f}2026-09-01T10:00:00+08:00
        bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\u{1f}bbbbbbb\u{1f}feat: add feature\u{1f}Bob\u{1f}2026-09-02T08:30:00Z
        """
        let commits = GitCommitLoader.parse(output)
        XCTAssertEqual(commits.count, 2)

        XCTAssertEqual(commits[0].hash, String(repeating: "a", count: 40))
        XCTAssertEqual(commits[0].shortHash, "aaaaaaa")
        XCTAssertEqual(commits[0].message, "fix: initial commit")
        XCTAssertEqual(commits[0].author, "Alice")
        XCTAssertEqual(commits[0].authorEmail, "")

        // ISO 8601 时间（含时区）解析。
        let calendar = Calendar(identifier: .gregorian)
        let components = calendar.dateComponents(in: TimeZone(secondsFromGMT: 8 * 3600)!, from: commits[0].date)
        XCTAssertEqual(components.year, 2026)
        XCTAssertEqual(components.month, 9)
        XCTAssertEqual(components.day, 1)
    }

    func testParseSkipsMalformedLines() {
        let output = "goodline\n" // 字段不足，应被跳过
        let commits = GitCommitLoader.parse(output)
        XCTAssertTrue(commits.isEmpty)
    }

    func testParseParentsAndTags() {
        let output = """
        aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\u{1f}aaaaaaa\u{1f}fix: initial commit\u{1f}Alice\u{1f}2026-09-01T10:00:00+08:00\u{1f}\u{1f}HEAD -> main, tag: v1.0.0
        bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\u{1f}bbbbbbb\u{1f}feat: add feature\u{1f}Bob\u{1f}2026-09-02T08:30:00Z\u{1f}aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\u{1f}tag: release^{}, origin/main
        """
        let commits = GitCommitLoader.parse(output)

        XCTAssertEqual(commits[0].parentHashes, [])
        XCTAssertEqual(commits[0].tags, ["v1.0.0"])

        XCTAssertEqual(commits[1].parentHashes, [String(repeating: "a", count: 40)])
        XCTAssertEqual(commits[1].tags, ["release"])
    }

    func testParseAuthorEmail() {
        let output = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\u{1f}aaaaaaa\u{1f}fix: avatar\u{1f}Alice\u{1f}alice@example.com\u{1f}2026-09-01T10:00:00+08:00\u{1f}\u{1f}"
        let commits = GitCommitLoader.parse(output)

        XCTAssertEqual(commits.count, 1)
        XCTAssertEqual(commits[0].authorEmail, "alice@example.com")
    }

    func testParseEmptyOutput() {
        XCTAssertTrue(GitCommitLoader.parse("").isEmpty)
    }

    func testLoadCommitsInRealRepository() throws {
        // 需要系统 git；不可用时跳过集成测试。
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("git not available")
        }

        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCommitLoaderTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        try run(["git", "-C", repo.path, "init", "-q", "-b", "main"])
        try run(
            [
                "git", "-C", repo.path,
                "-c", "user.name=Test User", "-c", "user.email=test@example.com",
                "commit", "-q", "--allow-empty", "-m", "second commit",
            ],
            env: ["GIT_AUTHOR_DATE": "2026-09-02T09:00:00+08:00", "GIT_COMMITTER_DATE": "2026-09-02T09:00:00+08:00"]
        )
        try run(
            [
                "git", "-C", repo.path,
                "-c", "user.name=Test User", "-c", "user.email=test@example.com",
                "commit", "-q", "--allow-empty", "-m", "first commit",
            ],
            env: ["GIT_AUTHOR_DATE": "2026-09-01T09:00:00+08:00", "GIT_COMMITTER_DATE": "2026-09-01T09:00:00+08:00"]
        )

        let commits = try GitCommitLoader.loadCommits(in: repo, limit: 10)
        XCTAssertEqual(try GitCommitLoader.countCommits(in: repo), 2)
        XCTAssertEqual(commits.count, 2)
        XCTAssertEqual(commits.map(\.message), ["first commit", "second commit"], "子提交应始终排在父提交之前（git log 拓扑顺序），即使作者日期更旧")
        XCTAssertEqual(commits[0].author, "Test User")
        XCTAssertEqual(commits[0].authorEmail, "test@example.com")
        XCTAssertEqual(commits[0].hash.count, 40)
        XCTAssertFalse(commits[0].shortHash.isEmpty)
    }

    func testSkewedDatesDoNotReorderWithinOrAcrossPages() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("git not available")
        }

        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCommitLoaderTopoTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        try run(["git", "-C", repo.path, "init", "-q", "-b", "main"])
        let dates = [
            "2026-09-05T09:00:00+08:00",
            "2026-09-01T09:00:00+08:00",
            "2026-09-04T09:00:00+08:00",
            "2026-09-02T09:00:00+08:00",
            "2026-09-03T09:00:00+08:00",
        ]
        for (index, date) in dates.enumerated() {
            try run(
                [
                    "git", "-C", repo.path,
                    "-c", "user.name=Test User", "-c", "user.email=test@example.com",
                    "commit", "-q", "--allow-empty", "-m", "commit \(index)",
                ],
                env: ["GIT_AUTHOR_DATE": date, "GIT_COMMITTER_DATE": date]
            )
        }

        var paged: [GitCommit] = []
        for offset in stride(from: 0, to: dates.count, by: 2) {
            paged.append(contentsOf: try GitCommitLoader.loadCommits(in: repo, limit: 2, offset: offset))
        }
        let full = try GitCommitLoader.loadCommits(in: repo, limit: 10)

        XCTAssertEqual(paged.map(\.hash), full.map(\.hash))
        XCTAssertEqual(paged.map(\.message), ["commit 4", "commit 3", "commit 2", "commit 1", "commit 0"])
        XCTAssertEqual(Set(paged.map(\.hash)).count, dates.count)
    }

    func testCancellableReadMethodsHonorPreCancelledRequest() {
        let cancellation = GitProcessCancellation()
        cancellation.cancel()
        let repository = URL(fileURLWithPath: "/path/that/does/not/exist")

        XCTAssertThrowsError(
            try GitCommitLoader.loadCommits(in: repository, cancellation: cancellation)
        ) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(
            try GitCommitLoader.countCommits(in: repository, cancellation: cancellation)
        ) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertThrowsError(
            try GitCommitLoader.unpushedCommitHashes(in: repository, cancellation: cancellation)
        ) { XCTAssertTrue($0 is CancellationError) }
    }

    func testLoadCommitsSupportsOffsetPagination() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("git not available")
        }

        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCommitLoaderPaginationTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        try run(["git", "-C", repo.path, "init", "-q", "-b", "main"])
        for index in 1...3 {
            try run(
                [
                    "git", "-C", repo.path,
                    "-c", "user.name=Test User", "-c", "user.email=test@example.com",
                    "commit", "-q", "--allow-empty", "-m", "commit \(index)",
                ],
                env: [
                    "GIT_AUTHOR_DATE": "2026-09-0\(index)T09:00:00+08:00",
                    "GIT_COMMITTER_DATE": "2026-09-0\(index)T09:00:00+08:00",
                ]
            )
        }

        let firstPage = try GitCommitLoader.loadCommits(in: repo, limit: 2, offset: 0)
        let secondPage = try GitCommitLoader.loadCommits(in: repo, limit: 2, offset: 2)

        XCTAssertEqual(firstPage.map(\.message), ["commit 3", "commit 2"])
        XCTAssertEqual(secondPage.map(\.message), ["commit 1"])
        XCTAssertTrue(Set(firstPage.map(\.hash)).isDisjoint(with: secondPage.map(\.hash)))
    }

    func testLoadCommitsDrainsLargeOutputBeforeWaiting() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("git not available")
        }

        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCommitLoaderLargeOutputTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        try run(["git", "-C", repo.path, "init", "-q", "-b", "main"])
        let longMessage = String(repeating: "large-output-", count: 180)
        for index in 0..<100 {
            try run([
                "git", "-C", repo.path,
                "-c", "user.name=Test User", "-c", "user.email=test@example.com",
                "commit", "-q", "--allow-empty", "-m", "\(index)-\(longMessage)",
            ])
        }

        let commits = try GitCommitLoader.loadCommits(in: repo, limit: 100)

        XCTAssertEqual(commits.count, 100)
        XCTAssertTrue(commits.allSatisfy { $0.message.contains("large-output-") })
    }

    func testLoadCommitsCanIncludeAllRefs() throws {
        guard FileManager.default.isExecutableFile(atPath: "/usr/bin/git") else {
            throw XCTSkip("git not available")
        }

        let repo = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitCommitLoaderAllRefsTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: repo) }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)

        try run(["git", "-C", repo.path, "init", "-q", "-b", "main"])
        try run([
            "git", "-C", repo.path,
            "-c", "user.name=Test User", "-c", "user.email=test@example.com",
            "commit", "-q", "--allow-empty", "-m", "main commit",
        ])
        try run(["git", "-C", repo.path, "checkout", "-q", "-b", "feature"])
        try run([
            "git", "-C", repo.path,
            "-c", "user.name=Test User", "-c", "user.email=test@example.com",
            "commit", "-q", "--allow-empty", "-m", "feature commit",
        ])
        try run(["git", "-C", repo.path, "checkout", "-q", "main"])

        let currentBranchCommits = try GitCommitLoader.loadCommits(in: repo, limit: 10)
        let allRefsCommits = try GitCommitLoader.loadCommits(in: repo, limit: 10, allRefs: true)

        XCTAssertEqual(currentBranchCommits.map(\.message), ["main commit"])
        XCTAssertEqual(Set(allRefsCommits.map(\.message)), ["main commit", "feature commit"])
    }

    func testLoadCommitsInNonRepositoryThrows() {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("NotARepo-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        XCTAssertThrowsError(try GitCommitLoader.loadCommits(in: dir)) { error in
            guard case GitCommitLoaderError.notARepository = error else {
                return XCTFail("expected notARepository, got \(error)")
            }
        }
    }

    // MARK: - Helpers

    @discardableResult
    private func run(_ command: [String], env: [String: String]? = nil) throws -> String {
        // 测试用 git 命令解析为绝对路径，避免相对路径解析到当前目录。
        var resolved = command
        if resolved[0] == "git" { resolved[0] = "/usr/bin/git" }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: resolved[0])
        process.arguments = Array(resolved.dropFirst())
        if let env {
            var environment = ProcessInfo.processInfo.environment
            for (key, value) in env { environment[key] = value }
            process.environment = environment
        }
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            XCTFail("command failed: \(resolved) \(out)")
            throw NSError(domain: "test", code: 1)
        }
        return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    }
}
