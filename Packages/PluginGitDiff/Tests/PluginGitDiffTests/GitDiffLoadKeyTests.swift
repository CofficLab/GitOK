import Foundation
import KitGit
import XCTest
@testable import PluginGitDiff

final class GitDiffLoadKeyTests: XCTestCase {
    private let repository = URL(fileURLWithPath: "/tmp/repo")

    func testRevisionChangeInvalidatesSameFileKey() {
        let first = GitDiffLoadKey.make(
            projectURL: repository,
            commit: nil,
            path: "Sources/App.swift",
            revision: 1
        )
        let afterDataChange = GitDiffLoadKey.make(
            projectURL: repository,
            commit: nil,
            path: "Sources/App.swift",
            revision: 2
        )
        XCTAssertNotEqual(first, afterDataChange)
    }

    func testSameContextProducesStableKey() {
        let commit = GitCommit(
            hash: "abcdef1234567890",
            shortHash: "abcdef1",
            message: "msg",
            author: "a",
            date: Date(timeIntervalSince1970: 0)
        )
        let lhs = GitDiffLoadKey.make(
            projectURL: repository,
            commit: commit,
            path: "README.md",
            revision: 3
        )
        let rhs = GitDiffLoadKey.make(
            projectURL: repository,
            commit: commit,
            path: "README.md",
            revision: 3
        )
        XCTAssertEqual(lhs, rhs)
    }

    func testWorktreeAndCommitKeysDiffer() {
        let commit = GitCommit(
            hash: "abcdef1234567890",
            shortHash: "abcdef1",
            message: "msg",
            author: "a",
            date: Date(timeIntervalSince1970: 0)
        )
        let worktree = GitDiffLoadKey.make(
            projectURL: repository,
            commit: nil,
            path: "README.md",
            revision: 0
        )
        let commitKey = GitDiffLoadKey.make(
            projectURL: repository,
            commit: commit,
            path: "README.md",
            revision: 0
        )
        XCTAssertNotEqual(worktree, commitKey)
    }
}
