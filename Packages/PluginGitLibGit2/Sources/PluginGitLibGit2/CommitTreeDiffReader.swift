import Clibgit2
import Foundation
import KitGit
import LibGit2Swift

enum CommitTreeDiffError: Error, Equatable {
    case repositoryNotFound(String)
    case commitNotFound(String)
    case commitTreeUnavailable(String)
    case diffCreationFailed(Int32)
    case renameDetectionFailed(Int32)
}

/// 基于 libgit2 C API 的原生 commit tree diff 读取器。
///
/// 第一性原理：分页接口只需要「总数」「当前页的元数据与增删行」，不需要为全部
/// delta 生成 unified diff 文本，更不能读取工作区磁盘文件。这里：
/// - `git_diff_tree_to_tree` 直接比较 commit tree（跳过未变化的子树，绝不读工作区）；
/// - 全量只执行一次 delta 元数据整理与 `git_diff_find_similar`（保证 count 与 page
///   的 delta 集合、重命名配对完全一致）；
/// - 行数统计只对 `[offset, min(offset+limit, total))` 内的 delta 调用
///   `git_patch_from_diff` + `git_patch_line_stats`，不生成 diff 字符串；
/// - 所有句柄均在单次调用的局部作用域内释放，并通过每仓库串行队列隔离。
enum CommitTreeDiffReader {
    private static let cLayerInitialized: Void = {
        git_libgit2_init()
    }()

    private final class QueueRegistry: @unchecked Sendable {
        let lock = NSLock()
        var queues: [String: DispatchQueue] = [:]
    }

    private static let registry = QueueRegistry()

    private static func queue(for repositoryPath: String) -> DispatchQueue {
        registry.lock.lock()
        defer { registry.lock.unlock() }
        if let existing = registry.queues[repositoryPath] {
            return existing
        }
        let created = DispatchQueue(label: "com.coffic.gitok.tree-diff.\(repositoryPath.hashValue)")
        registry.queues[repositoryPath] = created
        return created
    }

    private final class DiffContext {
        var repo: OpaquePointer?
        var commit: OpaquePointer?
        var parentCommit: OpaquePointer?
        var commitTree: OpaquePointer?
        var parentTree: OpaquePointer?
        var diff: OpaquePointer?

        deinit {
            if let diff { git_diff_free(diff) }
            if let parentTree { git_tree_free(parentTree) }
            if let commitTree { git_tree_free(commitTree) }
            if let parentCommit { git_commit_free(parentCommit) }
            if let commit { git_commit_free(commit) }
            if let repo { git_repository_free(repo) }
        }
    }

    static func countChanges(
        commit hash: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> Int {
        try checkCancellation(cancellation)
        _ = cLayerInitialized
        let path = repository.path
        return try queue(for: path).sync {
            try checkCancellation(cancellation)
            let context = try makeContext(commit: hash, at: path, cancellation: cancellation)
            guard let diff = context.diff else { return 0 }
            try checkCancellation(cancellation)
            return Int(git_diff_num_deltas(diff))
        }
    }

    static func loadChangesPage(
        commit hash: String,
        limit requestedLimit: Int,
        offset requestedOffset: Int,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> GitFileChangePage {
        let limit = max(requestedLimit, 0)
        let offset = max(requestedOffset, 0)
        try checkCancellation(cancellation)
        _ = cLayerInitialized
        let path = repository.path
        return try queue(for: path).sync {
            let context = try makeContext(commit: hash, at: path, cancellation: cancellation)
            guard let diff = context.diff else {
                return GitFileChangePage(offset: offset, changes: [], hasMore: false)
            }
            let total = Int(git_diff_num_deltas(diff))
            guard limit > 0, offset < total else {
                return GitFileChangePage(offset: offset, changes: [], hasMore: false)
            }

            let end = min(offset + limit, total)
            var changes: [GitFileChange] = []
            changes.reserveCapacity(end - offset)
            for index in offset..<end {
                try checkCancellation(cancellation)
                guard let delta = git_diff_get_delta(diff, Int(index)) else { continue }
                let deltaValue = delta.pointee
                let status = mapStatus(deltaValue.status)

                let oldPathString = deltaValue.old_file.path.map { String(cString: $0) }
                let newPathString = deltaValue.new_file.path.map { String(cString: $0) }
                let path: String
                if status == .deleted {
                    path = oldPathString ?? newPathString ?? ""
                } else {
                    path = newPathString ?? oldPathString ?? ""
                }
                guard !path.isEmpty else { continue }

                let oldPath: String?
                if status == .renamed || status == .copied {
                    oldPath = oldPathString
                } else {
                    oldPath = nil
                }

                var added = 0
                var deleted = 0
                var patch: OpaquePointer?
                if git_patch_from_diff(&patch, diff, Int(index)) == 0, let patch {
                    var contextLines = 0
                    var additions = 0
                    var deletions = 0
                    if git_patch_line_stats(&contextLines, &additions, &deletions, patch) == 0 {
                        added = Int(additions)
                        deleted = Int(deletions)
                    }
                    git_patch_free(patch)
                }

                changes.append(
                    GitFileChange(
                        path: path,
                        status: status,
                        addedLines: added,
                        deletedLines: deleted,
                        oldPath: oldPath
                    )
                )
            }
            try checkCancellation(cancellation)
            return GitFileChangePage(offset: offset, changes: changes, hasMore: end < total)
        }
    }

    /// 从 commit tree 与 blob 生成指定文件的补丁文本（支持短哈希、重命名配对，不读工作区）。
    static func fileDiff(
        commit hash: String,
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> String {
        try checkCancellation(cancellation)
        _ = cLayerInitialized
        let path = repository.path
        return try queue(for: path).sync {
            let context = try makeContext(commit: hash, at: path, cancellation: cancellation)
            guard let diff = context.diff else { return "" }
            let total = Int(git_diff_num_deltas(diff))
            for index in 0..<total {
                if index % 16 == 0 {
                    try checkCancellation(cancellation)
                }
                guard let delta = git_diff_get_delta(diff, Int(index)) else { continue }
                let oldPath = delta.pointee.old_file.path.map { String(cString: $0) }
                let newPath = delta.pointee.new_file.path.map { String(cString: $0) }
                guard oldPath == filePath || newPath == filePath else { continue }

                var patch: OpaquePointer?
                guard git_patch_from_diff(&patch, diff, Int(index)) == 0, let patch else {
                    return ""
                }
                defer { git_patch_free(patch) }

                var buffer = git_buf()
                defer { git_buf_dispose(&buffer) }
                guard git_patch_to_buf(&buffer, patch) == 0, buffer.size > 0, let ptr = buffer.ptr else {
                    return ""
                }
                let data = Data(bytes: ptr, count: Int(buffer.size))
                return String(decoding: data, as: UTF8.self)
            }
            try checkCancellation(cancellation)
            return ""
        }
    }

    private static func makeContext(
        commit hash: String,
        at path: String,
        cancellation: GitProcessCancellation?
    ) throws -> DiffContext {
        try checkCancellation(cancellation)
        let context = DiffContext()

        var repo: OpaquePointer?
        guard git_repository_open_ext(&repo, path, 0, nil) == 0, let openedRepo = repo else {
            throw CommitTreeDiffError.repositoryNotFound(path)
        }
        context.repo = openedRepo

        var object: OpaquePointer?
        guard git_revparse_single(&object, openedRepo, hash) == 0, let resolvedObject = object else {
            throw CommitTreeDiffError.commitNotFound(hash)
        }
        defer { git_object_free(resolvedObject) }

        var peeled: OpaquePointer?
        guard git_object_peel(&peeled, resolvedObject, GIT_OBJECT_COMMIT) == 0, let commitObject = peeled else {
            throw CommitTreeDiffError.commitNotFound(hash)
        }
        defer { git_object_free(commitObject) }

        guard let commitOID = git_object_id(commitObject) else {
            throw CommitTreeDiffError.commitNotFound(hash)
        }
        var commit: OpaquePointer?
        guard git_commit_lookup(&commit, openedRepo, commitOID) == 0, let commitPtr = commit else {
            throw CommitTreeDiffError.commitNotFound(hash)
        }
        context.commit = commitPtr

        var commitTree: OpaquePointer?
        guard git_commit_tree(&commitTree, commitPtr) == 0, let commitTreePtr = commitTree else {
            throw CommitTreeDiffError.commitTreeUnavailable(hash)
        }
        context.commitTree = commitTreePtr

        if git_commit_parentcount(commitPtr) > 0 {
            guard let parentOID = git_commit_parent_id(commitPtr, 0) else {
                throw CommitTreeDiffError.commitTreeUnavailable(hash)
            }
            var parentCommit: OpaquePointer?
            guard git_commit_lookup(&parentCommit, openedRepo, parentOID) == 0,
                  let parentCommitPtr = parentCommit else {
                throw CommitTreeDiffError.commitTreeUnavailable(hash)
            }
            context.parentCommit = parentCommitPtr

            var parentTree: OpaquePointer?
            guard git_commit_tree(&parentTree, parentCommitPtr) == 0, let parentTreePtr = parentTree else {
                throw CommitTreeDiffError.commitTreeUnavailable(hash)
            }
            context.parentTree = parentTreePtr
        }

        try checkCancellation(cancellation)
        var diffOptions = git_diff_options()
        git_diff_init_options(&diffOptions, UInt32(GIT_DIFF_OPTIONS_VERSION))
        diffOptions.flags |= GIT_DIFF_INCLUDE_TYPECHANGE.rawValue

        var diff: OpaquePointer?
        let diffStatus = git_diff_tree_to_tree(
            &diff,
            openedRepo,
            context.parentTree,
            commitTreePtr,
            &diffOptions
        )
        guard diffStatus == 0, let diffPtr = diff else {
            if let diff { git_diff_free(diff) }
            throw CommitTreeDiffError.diffCreationFailed(diffStatus)
        }
        context.diff = diffPtr

        var findOptions = git_diff_find_options()
        git_diff_find_options_init(&findOptions, UInt32(GIT_DIFF_FIND_OPTIONS_VERSION))
        findOptions.flags = GIT_DIFF_FIND_RENAMES.rawValue
        findOptions.rename_limit = max(findOptions.rename_limit, 10_000)

        try checkCancellation(cancellation)
        let findStatus = git_diff_find_similar(diffPtr, &findOptions)
        guard findStatus == 0 else {
            throw CommitTreeDiffError.renameDetectionFailed(findStatus)
        }
        return context
    }

    private static func mapStatus(_ status: git_delta_t) -> GitFileChange.Status {
        switch status {
        case GIT_DELTA_ADDED:
            return .added
        case GIT_DELTA_DELETED:
            return .deleted
        case GIT_DELTA_MODIFIED:
            return .modified
        case GIT_DELTA_RENAMED:
            return .renamed
        case GIT_DELTA_COPIED:
            return .copied
        case GIT_DELTA_CONFLICTED:
            return .unmerged
        default:
            return .unknown
        }
    }

    private static func checkCancellation(_ cancellation: GitProcessCancellation?) throws {
        if cancellation?.isCancelled == true { throw CancellationError() }
    }
}
