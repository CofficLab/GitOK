import Foundation
import KitGit
import LibGit2Swift
import ProviderGit

private final class LibGit2CloneProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTimestamp = Date()
    private var lastBytes = 0
    private var bytesPerSecond = 0.0

    func progress(for value: LibGit2CloneProgress) -> GitCloneProgress {
        let now = Date()
        lock.lock()
        let elapsed = now.timeIntervalSince(lastTimestamp)
        let byteDelta = max(0, value.receivedBytes - lastBytes)
        if elapsed >= 0.1, byteDelta > 0 {
            let instantaneousRate = Double(byteDelta) / elapsed
            bytesPerSecond = bytesPerSecond == 0
                ? instantaneousRate
                : bytesPerSecond * 0.7 + instantaneousRate * 0.3
            lastTimestamp = now
            lastBytes = value.receivedBytes
        }
        let rate = bytesPerSecond
        lock.unlock()

        if value.totalObjects > 0, value.receivedObjects < value.totalObjects {
            let stageFraction = value.fractionCompleted
            let overallFraction = stageFraction.map { 0.05 + $0 * 0.65 }
            let percent = Int((stageFraction ?? 0) * 100)
            return GitCloneProgress(
                phase: .receivingObjects,
                fractionCompleted: overallFraction,
                detail: "Receiving objects: \(percent)% (\(value.receivedObjects)/\(value.totalObjects)), \(formatBytes(Double(value.receivedBytes))) | \(formatBytes(rate))/s"
            )
        }

        if value.totalDeltas > 0, value.indexedDeltas < value.totalDeltas {
            let stageFraction = min(max(Double(value.indexedDeltas) / Double(value.totalDeltas), 0), 1)
            return GitCloneProgress(
                phase: .resolvingDeltas,
                fractionCompleted: 0.70 + stageFraction * 0.20,
                detail: "Resolving deltas: \(Int(stageFraction * 100))% (\(value.indexedDeltas)/\(value.totalDeltas))"
            )
        }

        let stageFraction = value.fractionCompleted
        let overallFraction = stageFraction.map { 0.05 + $0 * 0.65 }
        let percent = Int((stageFraction ?? 0) * 100)
        return GitCloneProgress(
            phase: .receivingObjects,
            fractionCompleted: overallFraction,
            detail: "Receiving objects: \(percent)% (\(value.receivedObjects)/\(value.totalObjects)), \(formatBytes(Double(value.receivedBytes))) | \(formatBytes(rate))/s"
        )
    }

    private func formatBytes(_ bytes: Double) -> String {
        let units = ["B", "KiB", "MiB", "GiB"]
        var value = max(bytes, 0)
        var unitIndex = 0
        while value >= 1024, unitIndex < units.count - 1 {
            value /= 1024
            unitIndex += 1
        }
        return String(
            format: "%.2f %@",
            locale: Locale(identifier: "en_US_POSIX"),
            value,
            units[unitIndex]
        )
    }
}

/// 把 fetch/push 传输进度折算成 `GitSyncProgress`；速率估计与 clone tracker
/// 保持同一套 EMA 平滑逻辑，避免两个界面出现不一致的速率跳动。
private final class LibGit2SyncProgressTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var lastTimestamp = Date()
    private var lastBytes = 0
    private var bytesPerSecond = 0.0

    /// fetch：Receiving objects → Resolving deltas；Delta 阶段不再有字节传输，
    /// 速率置空以免展示过期读数。
    func fetchProgress(for value: LibGit2CloneProgress) -> GitSyncProgress {
        if value.totalDeltas > 0, value.indexedDeltas < value.totalDeltas {
            let fraction = min(max(Double(value.indexedDeltas) / Double(value.totalDeltas), 0), 1)
            return GitSyncProgress(
                stage: .fetching,
                fractionCompleted: fraction,
                transferredBytes: value.receivedBytes,
                bytesPerSecond: nil
            )
        }
        return GitSyncProgress(
            stage: .fetching,
            fractionCompleted: value.fractionCompleted,
            transferredBytes: value.receivedBytes,
            bytesPerSecond: smoothedRate(bytes: value.receivedBytes)
        )
    }

    /// push：Writing objects。
    func pushProgress(for value: LibGit2PushProgress) -> GitSyncProgress {
        GitSyncProgress(
            stage: .pushing,
            fractionCompleted: value.fractionCompleted,
            transferredBytes: value.writtenBytes,
            bytesPerSecond: smoothedRate(bytes: value.writtenBytes)
        )
    }

    private func smoothedRate(bytes: Int) -> Double? {
        lock.lock()
        defer { lock.unlock() }
        let now = Date()
        let elapsed = now.timeIntervalSince(lastTimestamp)
        let byteDelta = max(0, bytes - lastBytes)
        if elapsed >= 0.1, byteDelta > 0 {
            let instantaneousRate = Double(byteDelta) / elapsed
            bytesPerSecond = bytesPerSecond == 0
                ? instantaneousRate
                : bytesPerSecond * 0.7 + instantaneousRate * 0.3
            lastTimestamp = now
            lastBytes = bytes
        }
        return bytesPerSecond == 0 ? nil : bytesPerSecond
    }
}

/// 使用 LibGit2Swift 实现 Git Provider 的后端。
final class GitLibGit2Backend: @unchecked Sendable, GitBackendProviding {
    let descriptor = GitBackendCatalog.libGit2

    func loadCommits(in repository: URL, limit: Int, offset: Int) throws -> [KitGit.GitCommit] {
        if GitProcessRunner.isAvailable,
           let commits = try? GitCommitLoader.loadCommits(
               in: repository,
               limit: limit,
               offset: offset
           ) {
            return commits
        }
        return try Self.mapLibGit2Commits(
            LibGit2.getCommitList(at: repository.path, limit: limit, skip: offset)
        )
    }

    func loadCommits(
        in repository: URL,
        limit: Int,
        offset: Int,
        cancellation: GitProcessCancellation?
    ) throws -> [KitGit.GitCommit] {
        try checkCancellation(cancellation)
        do {
            if let commits = try runCLI(cancellation, {
                try GitCommitLoader.loadCommits(
                    in: repository,
                    limit: limit,
                    offset: offset,
                    cancellation: cancellation
                )
            }) {
                return commits
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }
        let commits = try LibGit2.getCommitList(at: repository.path, limit: limit, skip: offset)
        try checkCancellation(cancellation)
        return commits.map(Self.mapCommit)
    }

    func loadAllCommits(in repository: URL, limit: Int, offset: Int) throws -> [KitGit.GitCommit] {
        if GitProcessRunner.isAvailable,
           let commits = try? GitCommitLoader.loadCommits(
               in: repository,
               limit: limit,
               offset: offset,
               allRefs: true
           ) {
            return commits
        }
        return try Self.mapLibGit2Commits(
            LibGit2.getCommitGraphList(at: repository.path, limit: limit, skip: offset)
        )
    }

    func loadAllCommits(
        in repository: URL,
        limit: Int,
        offset: Int,
        cancellation: GitProcessCancellation?
    ) throws -> [KitGit.GitCommit] {
        try checkCancellation(cancellation)
        do {
            if let commits = try runCLI(cancellation, {
                try GitCommitLoader.loadCommits(
                    in: repository,
                    limit: limit,
                    offset: offset,
                    allRefs: true,
                    cancellation: cancellation
                )
            }) {
                return commits
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }
        let commits = try LibGit2.getCommitGraphList(at: repository.path, limit: limit, skip: offset)
        try checkCancellation(cancellation)
        return commits.map(Self.mapCommit)
    }

    func countCommits(in repository: URL) throws -> Int {
        if GitProcessRunner.isAvailable,
           let count = try? GitCommitLoader.countCommits(in: repository) {
            return count
        }
        return try LibGit2.getCommitCount(at: repository.path)
    }

    func countCommits(in repository: URL, cancellation: GitProcessCancellation?) throws -> Int {
        try checkCancellation(cancellation)
        do {
            if let count = try runCLI(cancellation, {
                try GitCommitLoader.countCommits(in: repository, cancellation: cancellation)
            }) {
                return count
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }
        let count = try LibGit2.getCommitCount(at: repository.path, cancellation: nil)
        try checkCancellation(cancellation)
        return count
    }

    func unpushedCommitHashes(in repository: URL) throws -> Set<String> {
        if GitProcessRunner.isAvailable,
           let hashes = try? GitCommitLoader.unpushedCommitHashes(in: repository) {
            return hashes
        }
        return try Set(LibGit2.getUnPushedCommits(at: repository.path, verbose: false).map(\.hash))
    }

    func unpushedCommitHashes(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> Set<String> {
        try checkCancellation(cancellation)
        do {
            if let hashes = try runCLI(cancellation, {
                try GitCommitLoader.unpushedCommitHashes(in: repository, cancellation: cancellation)
            }) {
                return hashes
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }
        let hashes = try LibGit2.getUnPushedCommits(at: repository.path, verbose: false).map(\.hash)
        try checkCancellation(cancellation)
        return Set(hashes)
    }

    func loadStatus(in repository: URL) throws -> GitWorktreeStatus {
        // 基于**已修正**的条目派生摘要：直接调用 `getRepositoryStatus` 会绕过
        // 大小写冲突修正，导致摘要的变更条数与文件列表不一致。
        let entries = try loadEntries(in: repository)
        return GitWorktreeStatus(
            isClean: entries.isEmpty,
            changeCount: entries.count,
            branch: branchName(for: repository)
        )
    }

    func loadWorktreeSnapshot(in repository: URL) throws -> GitWorktreeSnapshot {
        let entries = try loadEntries(in: repository)
        return GitWorktreeSnapshot(
            entries: entries,
            branch: branchName(for: repository)
        )
    }

    func loadWorktreeSnapshot(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> GitWorktreeSnapshot {
        try checkCancellation(cancellation)
        let entries = try loadEntries(in: repository, cancellation: cancellation)
        try checkCancellation(cancellation)
        return GitWorktreeSnapshot(
            entries: entries,
            branch: branchName(for: repository, cancellation: cancellation)
        )
    }

    private func branchName(for repository: URL) -> String? {
        if let branch = currentBranch(in: repository) {
            return branch
        }
        return (try? LibGit2.isHEADDetached(at: repository.path)) == true ? "HEAD" : nil
    }

    private func branchName(
        for repository: URL,
        cancellation: GitProcessCancellation?
    ) -> String? {
        guard cancellation?.isCancelled != true else { return nil }
        if let branch = currentBranch(in: repository, cancellation: cancellation) {
            return branch
        }
        guard cancellation?.isCancelled != true else { return nil }
        return (try? LibGit2.isHEADDetached(at: repository.path)) == true ? "HEAD" : nil
    }

    func loadStatus(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> GitWorktreeStatus {
        // 与无取消版本保持同一口径：基于已修正的条目派生摘要。
        let entries = try loadEntries(in: repository, cancellation: cancellation)
        try checkCancellation(cancellation)
        return GitWorktreeStatus(
            isClean: entries.isEmpty,
            changeCount: entries.count,
            branch: branchName(for: repository, cancellation: cancellation)
        )
    }

    func loadEntries(in repository: URL) throws -> [GitStatusEntry] {
        if GitProcessRunner.isAvailable,
           let entries = try? GitStatusLoader.loadEntries(in: repository) {
            return Self.reconcilingCaseConflictDeletions(entries, in: repository)
        }
        return try Self.reconcilingCaseConflictDeletions(
            try LibGit2.getStatusEntries(
                at: repository.path,
                detectRenames: false
            ).map(Self.mapStatusEntry),
            in: repository
        )
    }

    func loadEntries(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> [GitStatusEntry] {
        try checkCancellation(cancellation)
        do {
            if let entries = try runCLI(cancellation, {
                try GitStatusLoader.loadEntries(in: repository, cancellation: cancellation)
            }) {
                try checkCancellation(cancellation)
                return Self.reconcilingCaseConflictDeletions(entries, in: repository)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        return try withLibGit2Cancellation(cancellation) { libCancellation in
            try checkCancellation(cancellation)
            let entries = Self.reconcilingCaseConflictDeletions(
                try LibGit2.getStatusEntries(
                    at: repository.path,
                    cancellation: libCancellation,
                    detectRenames: false
                ).map(Self.mapStatusEntry),
                in: repository
            )
            try checkCancellation(cancellation)
            return entries
        }
    }

    /// 修正 libgit2 因大小写冲突而误报的「工作区已删除」。
    ///
    /// 当 index 中同时存在仅大小写不同的同名条目时（例如 `BANGCHONG.php` 与
    /// `BangChong.php`），磁盘上只能存在一份文件。libgit2 逐条比对 index 与
    /// 工作区时，后一个变体会命中前一个变体对应的文件，于是必然有一个条目
    /// 失配并被判成「已删除」——即使该文件在磁盘上真实存在。
    ///
    /// `git status`（CLI）在同样场景下不会报这条假删除，GitOK 需要与 CLI 结论
    /// 一致，否则变更列表会多出一批并不存在的「未暂存」改动。
    ///
    /// 真实删除（文件确实不在磁盘上）必须原样保留，因此这里只剔除「被报成删除
    /// 但路径在磁盘上实际存在」的条目。
    private static func reconcilingCaseConflictDeletions(
        _ entries: [GitStatusEntry],
        in repository: URL
    ) -> [GitStatusEntry] {
        // 大小写冲突修正只可能剔除「工作区已删除」条目；没有这类条目时
        // 跳过对 index 的全量列举（`git ls-files`），避免每次状态刷新多一次扫描。
        guard entries.contains(where: { $0.worktreeStatus == "D" }) else {
            return entries
        }
        let resolverEntries = entries.map {
            GitCaseConflictResolver.Entry(
                path: $0.path,
                stagedStatus: $0.stagedStatus,
                worktreeStatus: $0.worktreeStatus
            )
        }
        let indexPaths = GitIndexPathReader.allPaths(in: repository)
        let reconciled = GitCaseConflictResolver.removingFalseDeletions(
            entries: resolverEntries,
            indexPaths: indexPaths,
            worktreeRoot: repository
        )
        guard reconciled.count != resolverEntries.count else { return entries }
        return reconciled.map {
            GitStatusEntry(
                path: $0.path,
                stagedStatus: $0.stagedStatus,
                worktreeStatus: $0.worktreeStatus
            )
        }
    }

    func loadChanges(commit hash: String, in repository: URL) throws -> [GitFileChange] {
        if GitProcessRunner.isAvailable,
           let changes = try? GitDiffLoader.loadChanges(commit: hash, in: repository) {
            return changes
        }
        do {
            return try Self.loadAllChangesNatively(commit: hash, in: repository, cancellation: nil)
        } catch {
            return try Self.mapChanges(LibGit2.getCommitDiffFiles(atCommit: hash, at: repository.path))
        }
    }

    func countCommitChanges(commit hash: String, in repository: URL) throws -> Int {
        if GitProcessRunner.isAvailable,
           let count = try? GitDiffLoader.countChanges(commit: hash, in: repository) {
            return count
        }
        do {
            return try CommitTreeDiffReader.countChanges(commit: hash, in: repository)
        } catch {
            return try LibGit2.getCommitDiffFiles(atCommit: hash, at: repository.path).count
        }
    }

    func countCommitChanges(
        commit hash: String,
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> Int {
        try checkCancellation(cancellation)
        do {
            if let count = try runCLI(cancellation, {
                try GitDiffLoader.countChanges(
                    commit: hash,
                    in: repository,
                    cancellation: cancellation
                )
            }) {
                return count
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        do {
            let count = try CommitTreeDiffReader.countChanges(
                commit: hash,
                in: repository,
                cancellation: cancellation
            )
            try checkCancellation(cancellation)
            return count
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        let count = try LibGit2.getCommitDiffFiles(atCommit: hash, at: repository.path).count
        try checkCancellation(cancellation)
        return count
    }

    func loadCommitChangesPage(
        commit hash: String,
        limit: Int,
        offset: Int,
        in repository: URL
    ) throws -> GitFileChangePage {
        if GitProcessRunner.isAvailable,
           let page = try? GitDiffLoader.loadChangesPage(
               commit: hash,
               limit: limit,
               offset: offset,
               in: repository
           ) {
            return page
        }
        do {
            return try CommitTreeDiffReader.loadChangesPage(
                commit: hash,
                limit: limit,
                offset: offset,
                in: repository
            )
        } catch {
            return try Self.makeChangePage(
                from: LibGit2.getCommitDiffFiles(atCommit: hash, at: repository.path),
                limit: limit,
                offset: offset
            )
        }
    }

    func loadCommitChangesPage(
        commit hash: String,
        limit: Int,
        offset: Int,
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> GitFileChangePage {
        try checkCancellation(cancellation)
        do {
            if let page = try runCLI(cancellation, {
                try GitDiffLoader.loadChangesPage(
                    commit: hash,
                    limit: limit,
                    offset: offset,
                    in: repository,
                    cancellation: cancellation
                )
            }) {
                return page
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        do {
            let page = try CommitTreeDiffReader.loadChangesPage(
                commit: hash,
                limit: limit,
                offset: offset,
                in: repository,
                cancellation: cancellation
            )
            try checkCancellation(cancellation)
            return page
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        let page = try Self.makeChangePage(
            from: LibGit2.getCommitDiffFiles(atCommit: hash, at: repository.path),
            limit: limit,
            offset: offset
        )
        try checkCancellation(cancellation)
        return page
    }

    func loadDiff(commit hash: String, filePath: String, in repository: URL) throws -> String {
        if GitProcessRunner.isAvailable,
           let diff = try? GitDiffLoader.loadDiff(commit: hash, filePath: filePath, in: repository) {
            return diff
        }
        do {
            return try CommitTreeDiffReader.fileDiff(
                commit: hash,
                filePath: filePath,
                in: repository
            )
        } catch {
            return try LibGit2.getFileDiff(atCommit: hash, for: filePath, at: repository.path)
        }
    }

    func loadDiff(
        commit hash: String,
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> String {
        try checkCancellation(cancellation)
        do {
            if let diff = try runCLI(cancellation, {
                try GitDiffLoader.loadDiff(
                    commit: hash,
                    filePath: filePath,
                    in: repository,
                    cancellation: cancellation
                )
            }) {
                return diff
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        do {
            let diff = try CommitTreeDiffReader.fileDiff(
                commit: hash,
                filePath: filePath,
                in: repository,
                cancellation: cancellation
            )
            try checkCancellation(cancellation)
            return diff
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try checkCancellation(cancellation)
        }

        let diff = try LibGit2.getFileDiff(atCommit: hash, for: filePath, at: repository.path)
        try checkCancellation(cancellation)
        return diff
    }

    private static func loadAllChangesNatively(
        commit hash: String,
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> [GitFileChange] {
        let total = try CommitTreeDiffReader.countChanges(
            commit: hash,
            in: repository,
            cancellation: cancellation
        )
        guard total > 0 else { return [] }
        var result: [GitFileChange] = []
        result.reserveCapacity(total)
        var offset = 0
        while offset < total {
            if cancellation?.isCancelled == true { throw CancellationError() }
            let page = try CommitTreeDiffReader.loadChangesPage(
                commit: hash,
                limit: 512,
                offset: offset,
                in: repository,
                cancellation: cancellation
            )
            result.append(contentsOf: page.changes)
            guard !page.changes.isEmpty else { break }
            offset += page.changes.count
        }
        return result
    }

    func loadWorktreeDiff(filePath: String, in repository: URL) throws -> String {
        if GitProcessRunner.isAvailable,
           let diff = try? GitDiffLoader.loadWorktreeDiff(filePath: filePath, in: repository) {
            return diff
        }
        let staged = try LibGit2.getFileDiff(for: filePath, at: repository.path, staged: true)
        let unstaged = try LibGit2.getFileDiff(for: filePath, at: repository.path, staged: false)
        return [staged, unstaged].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func loadWorktreeDiff(
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> String {
        try checkCancellation(cancellation)
        if GitProcessRunner.isAvailable {
            do {
                let diff = try GitDiffLoader.loadWorktreeDiff(
                    filePath: filePath,
                    in: repository,
                    cancellation: cancellation
                )
                try checkCancellation(cancellation)
                return diff
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try checkCancellation(cancellation)
            }
        }
        let staged = try LibGit2.getFileDiff(for: filePath, at: repository.path, staged: true)
        let unstaged = try LibGit2.getFileDiff(for: filePath, at: repository.path, staged: false)
        try checkCancellation(cancellation)
        return [staged, unstaged].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    func currentBranch(in repository: URL) -> String? {
        if GitProcessRunner.isAvailable,
           let branch = GitRefReader.currentBranch(in: repository) {
            return branch
        }
        return try? LibGit2.getCurrentBranchInfo(at: repository.path)?.name
    }

    func currentBranch(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) -> String? {
        guard cancellation?.isCancelled != true else { return nil }
        if GitProcessRunner.isAvailable,
           let branch = GitRefReader.currentBranch(in: repository, cancellation: cancellation) {
            return branch
        }
        guard cancellation?.isCancelled != true else { return nil }
        let branch = try? LibGit2.getCurrentBranchInfo(at: repository.path)?.name
        return cancellation?.isCancelled == true ? nil : branch
    }

    func latestTag(in repository: URL) -> String? {
        if GitProcessRunner.isAvailable,
           let tag = GitRefReader.latestTag(in: repository) {
            return tag
        }
        guard let description = try? LibGit2.describe(path: repository.path) else { return nil }
        return Self.tagName(from: description)
    }

    func latestTag(in repository: URL, cancellation: GitProcessCancellation?) -> String? {
        guard cancellation?.isCancelled != true else { return nil }
        if GitProcessRunner.isAvailable,
           let tag = GitRefReader.latestTag(in: repository, cancellation: cancellation) {
            return tag
        }
        guard cancellation?.isCancelled != true,
              let description = try? LibGit2.describe(path: repository.path) else { return nil }
        guard cancellation?.isCancelled != true else { return nil }
        return Self.tagName(from: description)
    }

    func firstCommitDate(in repository: URL) -> Date? {
        if GitProcessRunner.isAvailable,
           let date = GitRefReader.firstCommitDate(in: repository) {
            return date
        }
        return try? LibGit2.getFirstCommitDate(at: repository.path)
    }

    func firstCommitDate(in repository: URL, cancellation: GitProcessCancellation?) -> Date? {
        guard cancellation?.isCancelled != true else { return nil }
        if GitProcessRunner.isAvailable,
           let date = GitRefReader.firstCommitDate(in: repository, cancellation: cancellation) {
            return date
        }
        guard cancellation?.isCancelled != true else { return nil }
        let date = try? LibGit2.getFirstCommitDate(at: repository.path)
        return cancellation?.isCancelled == true ? nil : date
    }

    func unpushedCount(in repository: URL) -> Int? {
        if GitProcessRunner.isAvailable,
           let count = GitRefReader.unpushedCount(in: repository) {
            return count
        }
        return try? LibGit2.getUnPushedCommits(at: repository.path, verbose: false).count
    }

    func unpushedCount(in repository: URL, cancellation: GitProcessCancellation?) -> Int? {
        guard cancellation?.isCancelled != true else { return nil }
        if GitProcessRunner.isAvailable,
           let count = GitRefReader.unpushedCount(in: repository, cancellation: cancellation) {
            return count
        }
        guard cancellation?.isCancelled != true else { return nil }
        let count = try? LibGit2.getUnPushedCommits(at: repository.path, verbose: false).count
        return cancellation?.isCancelled == true ? nil : count
    }

    func hasRemotes(in repository: URL) -> Bool {
        if GitProcessRunner.isAvailable {
            return GitRefReader.hasRemotes(in: repository)
        }
        return (try? LibGit2.getRemoteList(at: repository.path).isEmpty) == false
    }

    func unpulledCount(in repository: URL) -> Int? {
        if GitProcessRunner.isAvailable,
           let count = GitRefReader.unpulledCount(in: repository) {
            return count
        }
        return try? LibGit2.getUnPulledCount(at: repository.path)
    }

    private static func tagName(from description: String) -> String? {
        let value = description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }

        let parts = value.split(separator: "-")
        guard parts.count >= 3,
              parts[parts.count - 2].allSatisfy(\.isNumber),
              parts[parts.count - 1].hasPrefix("g") else {
            return value
        }
        return parts.dropLast(2).joined(separator: "-")
    }

    func remoteTrackingStatus(in repository: URL) -> GitRefReader.RemoteTrackingStatus {
        if GitProcessRunner.isAvailable {
            let cliStatus = GitRefReader.remoteTrackingStatus(in: repository)
            if cliStatus.hasUpstream {
                return cliStatus
            }
        }
        guard let status = try? LibGit2.aheadBehind(at: repository.path), status.hasUpstream else {
            return GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
        }
        return GitRefReader.RemoteTrackingStatus(
            ahead: status.ahead,
            behind: status.behind,
            hasUpstream: true
        )
    }

    func remoteTrackingStatus(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) -> GitRefReader.RemoteTrackingStatus {
        guard cancellation?.isCancelled != true else {
            return GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
        }
        if GitProcessRunner.isAvailable {
            let cliStatus = GitRefReader.remoteTrackingStatus(
                in: repository,
                cancellation: cancellation
            )
            if cliStatus.hasUpstream {
                return cliStatus
            }
            guard cancellation?.isCancelled != true else {
                return GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
            }
        }
        let status = try? withLibGit2Cancellation(cancellation) { libCancellation in
            try LibGit2.aheadBehind(at: repository.path, cancellation: libCancellation)
        }
        guard cancellation?.isCancelled != true,
              let status,
              status.hasUpstream else {
            return GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
        }
        return GitRefReader.RemoteTrackingStatus(
            ahead: status.ahead,
            behind: status.behind,
            hasUpstream: true
        )
    }

    func listBranches(in repository: URL) throws -> [GitBranchSummary] {
        let local = try LibGit2.getLocalBranches(at: repository.path).map {
            GitBranchSummary(name: $0.name, isRemote: false, isCurrent: $0.isCurrent)
        }
        let remote = try LibGit2.getRemoteBranches(at: repository.path).map {
            GitBranchSummary(name: $0.id, isRemote: true, isCurrent: false)
        }
        return local + remote.filter { !$0.name.hasSuffix("/HEAD") }
    }

    func createBranch(named name: String, in repository: URL) throws {
        _ = try LibGit2.createBranch(named: name, at: repository.path)
    }

    func checkoutBranch(named name: String, in repository: URL) throws {
        try LibGit2.checkout(branch: name, at: repository.path)
    }

    func checkoutRemoteBranch(
        named remoteBranch: String,
        as localBranch: String?,
        in repository: URL
    ) throws {
        let remote = remoteBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let separator = remote.firstIndex(of: "/"), separator != remote.startIndex else {
            throw GitProviderError.backendOperationUnsupported(
                "A remote branch must include a remote name."
            )
        }

        let inferredLocal = String(remote[remote.index(after: separator)...])
        let local = (localBranch ?? inferredLocal).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !local.isEmpty else {
            throw GitProviderError.backendOperationUnsupported("A local branch name is required.")
        }

        let localBranches = try LibGit2.getLocalBranches(at: repository.path)
        guard !localBranches.contains(where: { $0.name == local }) else {
            throw GitProviderError.backendOperationUnsupported("Local branch already exists: \(local)")
        }

        let remoteBranches = try LibGit2.getRemoteBranches(at: repository.path)
        guard let remoteBranchInfo = remoteBranches.first(where: { $0.id == remote }),
              !remoteBranchInfo.latestCommitHash.isEmpty else {
            throw GitProviderError.backendOperationUnsupported("Remote branch not found: \(remote)")
        }

        // LibGit2Swift's public branch creator starts from HEAD rather than an
        // arbitrary ref. Move to the remote commit first, create the local
        // branch there, then set its upstream and switch to the local ref.
        let previousBranch = try? LibGit2.getCurrentBranchInfo(at: repository.path)?.name
        try LibGit2.checkoutCommit(remoteBranchInfo.latestCommitHash, at: repository.path)
        var createdLocalBranch = false
        do {
            _ = try LibGit2.createBranch(named: local, at: repository.path)
            createdLocalBranch = true
            try LibGit2.setUpstream(localBranch: local, upstreamBranch: remote, at: repository.path)
            try LibGit2.checkout(branch: local, at: repository.path)
        } catch {
            if createdLocalBranch {
                try? LibGit2.deleteBranch(named: local, at: repository.path)
            }
            if let previousBranch {
                try? LibGit2.checkout(branch: previousBranch, at: repository.path)
            }
            throw error
        }
    }

    func deleteBranch(named name: String, in repository: URL) throws {
        try LibGit2.deleteBranch(named: name, at: repository.path)
    }

    func renameBranch(from currentName: String, to newName: String, in repository: URL) throws {
        try LibGit2.renameBranch(named: currentName, to: newName, at: repository.path)
    }

    func setUpstream(localBranch: String, upstreamBranch: String, in repository: URL) throws {
        try LibGit2.setUpstream(localBranch: localBranch, upstreamBranch: upstreamBranch, at: repository.path)
    }

    func unsetUpstream(localBranch: String, in repository: URL) throws {
        try LibGit2.unsetUpstream(localBranch: localBranch, at: repository.path)
    }

    func publishBranch(localBranch: String, remote: String, remoteBranch: String?, in repository: URL) throws {
        try LibGit2.publishBranch(
            localBranch: localBranch,
            remote: remote,
            remoteBranch: remoteBranch,
            at: repository.path,
            setUpstream: true,
            verbose: false
        )
    }

    func publishBranch(
        localBranch: String,
        remote: String,
        remoteBranch: String?,
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws {
        let tracker = LibGit2SyncProgressTracker()
        try LibGit2.publishBranch(
            localBranch: localBranch,
            remote: remote,
            remoteBranch: remoteBranch,
            at: repository.path,
            setUpstream: true,
            verbose: false,
            onProgress: { onProgress(tracker.pushProgress(for: $0)) }
        )
    }

    func deleteRemoteBranch(named branchName: String, remote: String, in repository: URL) throws {
        try LibGit2.deleteRemoteBranch(named: branchName, remote: remote, at: repository.path, verbose: false)
    }

    func compareBranches(base: String, head: String, in repository: URL) throws -> KitGit.GitBranchCompare {
        let result = try LibGit2.compareBranches(base: base, head: head, at: repository.path)
        return KitGit.GitBranchCompare(
            base: result.base,
            head: result.head,
            ahead: result.ahead,
            behind: result.behind,
            commits: result.commits.map {
                KitGit.GitBranchCompareCommit(hash: $0.hash, author: $0.author, date: $0.date, subject: $0.subject)
            },
            files: result.files.map {
                KitGit.GitBranchCompareFile(status: $0.status, path: $0.path, oldPath: $0.oldPath)
            }
        )
    }

    func undoCommit(_ commitHash: String, parentHash: String, in repository: URL) throws -> String {
        try validateExpectedHead(commitHash, in: repository)
        try LibGit2.reset(to: parentHash, mode: "mixed", at: repository.path, verbose: false)
        return "Undo completed."
    }

    func revertCommit(_ commitHash: String, in repository: URL) throws -> String {
        try LibGit2.revertCommit(commitHash, at: repository.path, verbose: false)
        return "Revert completed."
    }

    func softReset(to targetHash: String, expectedHead: String, in repository: URL) throws -> String {
        try validateExpectedHead(expectedHead, in: repository)
        try LibGit2.reset(to: targetHash, mode: "soft", at: repository.path, verbose: false)
        return "Soft reset completed."
    }

    func mixedReset(to targetHash: String, expectedHead: String, in repository: URL) throws -> String {
        try validateExpectedHead(expectedHead, in: repository)
        try LibGit2.reset(to: targetHash, mode: "mixed", at: repository.path, verbose: false)
        return "Mixed reset completed."
    }

    func hardReset(to targetHash: String, expectedHead: String, in repository: URL) throws -> String {
        try validateExpectedHead(expectedHead, in: repository)
        try LibGit2.reset(to: targetHash, mode: "hard", at: repository.path, verbose: false)
        return "Hard reset completed."
    }

    func squash(to targetHash: String, parentHash: String, expectedHead: String, message: String, in repository: URL) throws -> String {
        try validateExpectedHead(expectedHead, in: repository)
        try LibGit2.reset(to: parentHash, mode: "soft", at: repository.path, verbose: false)
        return try LibGit2.createCommit(message: message, at: repository.path, verbose: false)
    }

    func createLightweightTag(named name: String, at commitHash: String, in repository: URL) throws -> String {
        try LibGit2.createTag(named: name, at: commitHash, in: repository.path, verbose: false)
        return "Tag created."
    }

    func createAnnotatedTag(named name: String, at commitHash: String, message: String, in repository: URL) throws -> String {
        try LibGit2.createTag(named: name, message: message, at: commitHash, in: repository.path, verbose: false)
        return "Tag created."
    }

    func deleteLocalTag(named name: String, in repository: URL) throws -> String {
        try LibGit2.deleteTag(named: name, at: repository.path, verbose: false)
        return "Tag deleted."
    }

    func pushTag(named name: String, remote: String, in repository: URL) throws -> String {
        try LibGit2PushRecovery.pushTag(named: name, remote: remote, in: repository) {
            try LibGit2.pushTag(named: name, remote: remote, at: repository.path, verbose: false)
        }
        return "Tag pushed."
    }

    func deleteRemoteTag(named name: String, remote: String, in repository: URL) throws -> String {
        try LibGit2.deleteRemoteTag(named: name, remote: remote, at: repository.path, verbose: false)
        return "Remote tag deleted."
    }

    func listStashes(in repository: URL) -> [KitGit.GitStashEntry] {
        (try? LibGit2.getStashList(at: repository.path).map {
            KitGit.GitStashEntry(
                index: $0.index,
                message: KitGit.GitStashEntry.displayMessage(from: $0.message)
            )
        }) ?? []
    }

    func listStashes(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) -> [KitGit.GitStashEntry] {
        guard cancellation?.isCancelled != true else { return [] }
        let stashes = (try? LibGit2.getStashList(at: repository.path)) ?? []
        return cancellation?.isCancelled == true ? [] : stashes.map {
            KitGit.GitStashEntry(
                index: $0.index,
                message: KitGit.GitStashEntry.displayMessage(from: $0.message)
            )
        }
    }

    func hasChangesToStash(in repository: URL) -> Bool {
        !((try? loadEntries(in: repository)) ?? []).isEmpty
    }

    func saveStash(message: String?, in repository: URL) throws {
        _ = try LibGit2.stash(message: message, at: repository.path, verbose: false)
    }

    func applyStash(_ entry: KitGit.GitStashEntry, in repository: URL) throws {
        try LibGit2.stashApply(index: entry.index, at: repository.path, verbose: false)
    }

    func popStash(_ entry: KitGit.GitStashEntry, in repository: URL) throws {
        try LibGit2.stashPop(index: entry.index, at: repository.path, verbose: false)
    }

    func dropStash(_ entry: KitGit.GitStashEntry, in repository: URL) throws {
        try LibGit2.stashDrop(index: entry.index, at: repository.path, verbose: false)
    }

    func cherryPickStatus(in repository: URL) -> GitCherryPickStatus {
        let head = repository.appendingPathComponent(".git/CHERRY_PICK_HEAD")
        guard FileManager.default.fileExists(atPath: head.path) else { return .inactive }
        let hash = try? String(contentsOf: head, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        return GitCherryPickStatus(isCherryPicking: true, commitHash: hash?.isEmpty == true ? nil : hash)
    }

    func cherryPick(commits: [String], onto branch: String?, in repository: URL) throws -> String {
        if let branch, !branch.isEmpty { try LibGit2.checkout(branch: branch, at: repository.path) }
        try LibGit2.cherryPick(commits: commits, at: repository.path, verbose: false)
        return "Cherry-pick completed."
    }

    func continueCherryPick(in repository: URL) throws -> String {
        try LibGit2.continueCherryPick(at: repository.path, verbose: false)
        return "Cherry-pick continued."
    }

    func abortCherryPick(in repository: URL) throws -> String {
        try LibGit2.abortCherryPick(at: repository.path, verbose: false)
        return "Cherry-pick aborted."
    }

    func listSubmodules(in repository: URL) -> [GitSubmoduleSummary] {
        (try? LibGit2.submodules(at: repository.path).map {
            GitSubmoduleSummary(path: $0.path, commit: $0.commitHash, url: $0.description ?? "")
        }) ?? []
    }

    func listSubmodules(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) -> [GitSubmoduleSummary] {
        guard cancellation?.isCancelled != true else { return [] }
        let modules = (try? LibGit2.submodules(at: repository.path)) ?? []
        return cancellation?.isCancelled == true ? [] : modules.map {
            GitSubmoduleSummary(path: $0.path, commit: $0.commitHash, url: $0.description ?? "")
        }
    }

    func updateSubmodules(in repository: URL) throws {
        try LibGit2.updateSubmodules(at: repository.path, initialize: true, recursive: true, verbose: false)
    }

    func validateCloneDestination(_ destination: URL) throws {
        var isDirectory: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: destination.path, isDirectory: &isDirectory)
        if exists {
            guard isDirectory.boolValue else { throw GitProviderError.backendOperationUnsupported("Destination is not a directory.") }
            guard !FileManager.default.fileExists(atPath: destination.appendingPathComponent(".git").path) else {
                throw GitProviderError.backendOperationUnsupported("Destination is already a git repository.")
            }
            guard (try? FileManager.default.contentsOfDirectory(atPath: destination.path))?.isEmpty == true else {
                throw GitProviderError.backendOperationUnsupported("Destination directory is not empty.")
            }
        }
    }

    func defaultRepositoryName(from remoteURL: String) -> String? {
        let trimmed = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pathPart: String
        if let schemeRange = trimmed.range(of: "://") {
            pathPart = String(trimmed[schemeRange.upperBound...]).split(separator: "/").dropFirst().joined(separator: "/")
        } else if let colon = trimmed.firstIndex(of: ":") {
            pathPart = String(trimmed[trimmed.index(after: colon)...])
        } else {
            pathPart = trimmed
        }
        let name = pathPart.split(separator: "/").last.map(String.init)?.replacingOccurrences(of: ".git", with: "")
        return name?.isEmpty == false ? name : nil
    }

    func clone(remoteURL: String, destination: URL) throws -> URL {
        try validateCloneDestination(destination)
        try LibGit2.clone(url: remoteURL, to: destination.path)
        return destination
    }

    func clone(
        remoteURL: String,
        destination: URL,
        progress: @escaping @Sendable (GitCloneProgress) -> Void
    ) throws -> URL {
        try cloneUsingLibGit2(
            remoteURL: remoteURL,
            destination: destination,
            progress: progress,
            cancellation: nil
        )
    }

    func clone(
        remoteURL: String,
        destination: URL,
        progress: @escaping @Sendable (GitCloneProgress) -> Void,
        cancellation: GitProcessCancellation?
    ) throws -> URL {
        try checkCancellation(cancellation)
        return try cloneUsingLibGit2(
            remoteURL: remoteURL,
            destination: destination,
            progress: progress,
            cancellation: nil
        )
    }

    private func cloneUsingLibGit2(
        remoteURL: String,
        destination: URL,
        progress: @escaping @Sendable (GitCloneProgress) -> Void,
        cancellation: GitProcessCancellation?
    ) throws -> URL {
        try validateCloneDestination(destination)
        progress(.init(phase: .preparing))

        if cancellation?.isCancelled == true {
            throw CancellationError()
        }

        let tracker = LibGit2CloneProgressTracker()
        try LibGit2.clone(
            url: remoteURL,
            to: destination.path,
            onProgress: { value in
                progress(tracker.progress(for: value))
            },
            cancellation: nil
        )

        if cancellation?.isCancelled == true {
            throw CancellationError()
        }

        progress(.init(phase: .completed, fractionCompleted: 1))
        return destination
    }

    func hasStagedChanges(in repository: URL) throws -> Bool {
        try !LibGit2.getDiffFileList(at: repository.path, staged: true).isEmpty
    }

    func addAll(in repository: URL) throws {
        try LibGit2.addFiles([], at: repository.path)
    }

    func stageFiles(_ filePaths: [String], in repository: URL) throws {
        try LibGit2.addFiles(filePaths, at: repository.path)
    }

    func unstageFiles(_ filePaths: [String], in repository: URL) throws {
        // An unmerged path has several index entries; applying a staged diff
        // cannot collapse them. A single path reset restores the HEAD entry (or
        // removes it when HEAD never had the path), which is exactly what
        // "unstage" means for a conflicted path.
        let conflicted = Set((try? LibGit2.getConflictedPaths(at: repository.path)) ?? [])
        let conflictedPaths = filePaths.filter(conflicted.contains)
        if !conflictedPaths.isEmpty {
            _ = try GitProcessRunner.run(["reset", "--"] + conflictedPaths, in: repository)
        }

        let stagedAdditions = Set(
            try GitStatusLoader.loadEntries(in: repository)
                .filter { $0.stagedStatus == "A" }
                .map(\.path)
        )
        for filePath in filePaths where !conflicted.contains(filePath) {
            if stagedAdditions.contains(filePath) {
                // Reversing an added-file patch leaves an empty blob staged in the index.
                // Git's path reset removes the index entry and preserves the working file.
                _ = try GitProcessRunner.run(["reset", "--", filePath], in: repository)
                continue
            }
            let patch = try LibGit2.getFileDiff(for: filePath, at: repository.path, staged: true)
            if !patch.isEmpty { try LibGit2.applyPatch(patch, mode: .unstage, at: repository.path) }
        }
    }

    func discardFileChanges(_ filePath: String, in repository: URL) throws {
        try LibGit2.discardFileChanges(filePath, at: repository.path)
    }

    func discardFiles(_ filePaths: [String], in repository: URL) throws {
        try LibGit2.discardFiles(filePaths, at: repository.path)
    }

    func discardAllChanges(in repository: URL) throws {
        try LibGit2.discardAllChanges(at: repository.path, verbose: false)
    }

    func commit(message: String, in repository: URL) throws -> String {
        try LibGit2.createCommit(message: message, at: repository.path, verbose: false)
    }

    func push(in repository: URL) throws -> String {
        try LibGit2PushRecovery.push(in: repository) {
            try LibGit2.push(at: repository.path, verbose: false)
        }
        return "Push completed."
    }

    func listRemotes(in repository: URL) -> [GitRemoteSummary] {
        (try? LibGit2.getRemoteList(at: repository.path).map {
            GitRemoteSummary(name: $0.name, url: $0.url, fetchURL: $0.fetchURL, pushURL: $0.pushURL)
        }) ?? []
    }

    func addRemote(name: String, url: String, in repository: URL) throws {
        try LibGit2.addRemote(name: name, url: url, at: repository.path, verbose: false)
    }

    func removeRemote(name: String, in repository: URL) throws {
        try LibGit2.removeRemote(name: name, at: repository.path, verbose: false)
    }

    func fetch(in repository: URL) throws {
        try LibGit2.fetch(at: repository.path, verbose: false)
    }

    func pull(in repository: URL) throws {
        try LibGit2.pull(at: repository.path, verbose: false)
    }

    func pull(in repository: URL, strategy: GitRemoteOperation.PullStrategy) throws {
        let libGit2Strategy: LibGit2.PullStrategy
        switch strategy {
        case .merge: libGit2Strategy = .merge
        case .fastForwardOnly: libGit2Strategy = .fastForwardOnly
        }
        try LibGit2.pull(at: repository.path, strategy: libGit2Strategy, verbose: false)
    }

    func synchronize(in repository: URL) throws -> GitRefReader.RemoteTrackingStatus {
        try fetch(in: repository)
        var status = remoteTrackingStatus(in: repository)
        if status.behind > 0 { try pull(in: repository) }
        status = remoteTrackingStatus(in: repository)
        if status.ahead > 0 { _ = try push(in: repository) }
        return remoteTrackingStatus(in: repository)
    }

    /// 带传输进度的同步：fetch 下载对象 → 整合 upstream → push 写出对象。
    /// pull 的内部 fetch 通常只更新引用（对象已在首次 fetch 下载），不会再产生传输进度。
    func synchronize(
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws -> GitRefReader.RemoteTrackingStatus {
        let tracker = LibGit2SyncProgressTracker()
        try LibGit2.fetch(
            at: repository.path,
            verbose: false,
            onProgress: { onProgress(tracker.fetchProgress(for: $0)) }
        )
        var status = remoteTrackingStatus(in: repository)
        if status.behind > 0 {
            onProgress(GitSyncProgress(stage: .integrating))
            try pull(in: repository)
        }
        status = remoteTrackingStatus(in: repository)
        if status.ahead > 0 {
            try LibGit2PushRecovery.push(in: repository) {
                try LibGit2.push(
                    at: repository.path,
                    verbose: false,
                    onProgress: { onProgress(tracker.pushProgress(for: $0)) }
                )
            }
        }
        return remoteTrackingStatus(in: repository)
    }

    func webLink(for url: String) -> URL? {
        let normalized: String
        if url.hasPrefix("git@"), let separator = url.firstIndex(of: ":") {
            let host = url[url.index(url.startIndex, offsetBy: 4)..<separator]
            let path = url[url.index(after: separator)...]
            normalized = "https://\(host)/\(path)".replacingOccurrences(of: ".git", with: "")
        } else {
            normalized = url.replacingOccurrences(of: ".git", with: "")
        }
        guard let value = URL(string: normalized) else { return nil }
        return value.pathComponents.count >= 2 ? value : nil
    }

    func isMerging(in repository: URL) -> Bool {
        (try? LibGit2.repositoryState(at: repository.path).isMerge) == true
    }

    func hasConflictOperation(in repository: URL) -> Bool {
        isMerging(in: repository) || !conflictFiles(in: repository).isEmpty
    }

    func conflictFiles(in repository: URL) -> [String] {
        // The index is the authoritative source for unmerged entries. The
        // status walk's XY mapping is only a view on top of it and previously
        // mapped GIT_STATUS_CONFLICTED to two spaces, hiding every conflicted
        // file from the conflict resolver.
        (try? LibGit2.getConflictedPaths(at: repository.path)) ?? []
    }

    func conflictEntries(in repository: URL) -> [GitConflictEntry] {
        // LibGit2Swift does not expose per-stage index entries, but the unmerged
        // shape decides whether the resolver may act without asking the user, so
        // read the exact stages through the system Git capability when it exists.
        if GitProcessRunner.isAvailable {
            return GitMergeOperation.conflictEntries(in: repository)
        }

        guard let paths = try? LibGit2.getConflictedPaths(at: repository.path) else { return [] }
        // Without the stage listing, only shapes that cannot be confused with a
        // delete/modify conflict are safe to classify:
        // - absent from HEAD and disk → the merged result deletes the file;
        // - present on disk and in HEAD → at least both sides kept it;
        // anything else (notably "deleted by us, modified by them") needs a
        // decision, so it stays unclassified and is shown as a manual row.
        let headPaths = Set((try? LibGit2.getTrackedFilePaths(at: repository.path)) ?? [])
        return paths.map { path in
            let worktreeExists = FileManager.default.fileExists(
                atPath: repository.appendingPathComponent(path).path
            )
            return GitConflictEntry(
                path: path,
                kind: Self.conflictKind(worktreeExists: worktreeExists, trackedInHead: headPaths.contains(path))
            )
        }
    }

    private static func conflictKind(worktreeExists: Bool, trackedInHead: Bool) -> GitConflictEntry.Kind {
        switch (worktreeExists, trackedInHead) {
        case (false, false):
            return .bothDeleted
        case (true, true):
            return .content
        default:
            return .unknown
        }
    }

    func mergeBranches(repository: URL, sourceBranch: String, targetBranch: String) throws -> String {
        try LibGit2.checkout(branch: targetBranch, at: repository.path)
        try LibGit2.merge(branchName: sourceBranch, at: repository.path, verbose: false)
        return "Merge completed."
    }

    func mergeFileContent(path: String, version: GitMergeFileVersion, in repository: URL) throws -> String {
        guard isMerging(in: repository) else { throw GitProviderError.backendOperationUnsupported("No merge is in progress.") }
        switch version {
        case .ours:
            guard let hash = try LibGit2.getCurrentBranchInfo(at: repository.path)?.latestCommitHash else {
                throw GitProviderError.backendOperationUnsupported("The current commit is unavailable.")
            }
            return try LibGit2.getFileContent(atCommit: hash, file: path, at: repository.path)
        case .theirs:
            return try LibGit2.getFileContent(atCommit: mergeHeadHash(in: repository), file: path, at: repository.path)
        case .base:
            guard let content = try LibGit2.mergeBaseFileContent(path: path, at: repository.path) else {
                throw GitProviderError.backendOperationUnsupported("The merge-base file is unavailable.")
            }
            return content
        }
    }

    func mergeFileDiff(path: String, in repository: URL) throws -> String {
        try LibGit2.getFileDiff(for: path, at: repository.path, staged: false)
    }

    func checkoutMergeFileVersion(path: String, version: GitMergeFileVersion, in repository: URL) throws {
        let content = try mergeFileContent(path: path, version: version, in: repository)
        let fileURL = repository.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: fileURL, atomically: true, encoding: .utf8)
        try stageFiles([path], in: repository)
    }

    func continueMerge(in repository: URL) throws -> String {
        let hash = try mergeHeadHash(in: repository)
        try LibGit2.continueMerge(branchName: hash, at: repository.path, verbose: false)
        return "Merge continued."
    }

    func abortMerge(in repository: URL) throws -> String {
        try LibGit2.abortMerge(at: repository.path, verbose: false)
        return "Merge aborted."
    }

    func finalizeMergeIfNeeded(in repository: URL) throws -> String? {
        guard isMerging(in: repository), conflictFiles(in: repository).isEmpty else { return nil }
        return try continueMerge(in: repository)
    }

    private func mergeHeadHash(in repository: URL) throws -> String {
        let gitDirectory = repository.appendingPathComponent(".git")
        let url = gitDirectory.appendingPathComponent("MERGE_HEAD")
        let value = try String(contentsOf: url, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { throw GitProviderError.backendOperationUnsupported("The merge head is unavailable.") }
        return value
    }

    private static func lineCounts(in diff: String) -> (Int, Int) {
        var added = 0
        var deleted = 0
        for line in diff.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("+++") || line.hasPrefix("---") { continue }
            if line.hasPrefix("+") { added += 1 }
            if line.hasPrefix("-") { deleted += 1 }
        }
        return (added, deleted)
    }

    private static func mapChanges(_ files: [LibGit2.DiffFile]) -> [GitFileChange] {
        files.map { file in
            let status = GitFileChange.Status(rawValue: String(file.changeType.prefix(1))) ?? .unknown
            let (added, deleted) = lineCounts(in: file.diff)
            let paths = file.file.components(separatedBy: " -> ")
            return GitFileChange(
                path: paths.last ?? file.file,
                status: status,
                addedLines: added,
                deletedLines: deleted,
                oldPath: paths.count == 2 ? paths.first : nil
            )
        }
    }

    private static func makeChangePage(
        from files: [LibGit2.DiffFile],
        limit requestedLimit: Int,
        offset requestedOffset: Int
    ) -> GitFileChangePage {
        let changes = mapChanges(files)
        let offset = max(requestedOffset, 0)
        let limit = max(requestedLimit, 0)
        guard limit > 0, offset < changes.count else {
            return GitFileChangePage(offset: offset, changes: [], hasMore: false)
        }
        let end = min(offset + limit, changes.count)
        return GitFileChangePage(
            offset: offset,
            changes: Array(changes[offset..<end]),
            hasMore: end < changes.count
        )
    }

    private func validateExpectedHead(_ expectedHead: String, in repository: URL) throws {
        let actual = try LibGit2.getCurrentBranchInfo(at: repository.path)?.latestCommitHash
        guard actual == expectedHead else {
            throw GitProviderError.backendOperationUnsupported("The current HEAD changed before the operation could start.")
        }
    }

    /// 在 git CLI 可用时执行只读查询；CLI 不可用返回 `nil` 让调用方回退 libgit2。
    /// 取消错误原样抛出，不能被当作 CLI 失败回退。
    private func runCLI<T>(
        _ cancellation: GitProcessCancellation?,
        _ operation: () throws -> T
    ) throws -> T? {
        try checkCancellation(cancellation)
        guard GitProcessRunner.isAvailable else { return nil }
        let value = try operation()
        try checkCancellation(cancellation)
        return value
    }

    private static func mapLibGit2Commits(_ values: [LibGit2.Commit]) -> [KitGit.GitCommit] {
        values.map(Self.mapCommit)
    }

    private func checkCancellation(_ cancellation: GitProcessCancellation?) throws {
        if cancellation?.isCancelled == true { throw CancellationError() }
    }

    /// Bridges the app-level cancellation handle to LibGit2Swift's native
    /// callback-aware token. Unlike the old before/after checks, cancellation
    /// now reaches an in-flight status traversal through the C callback.
    private func withLibGit2Cancellation<T>(
        _ cancellation: GitProcessCancellation?,
        _ operation: (GitCancellationToken?) throws -> T
    ) throws -> T {
        try checkCancellation(cancellation)
        guard let cancellation else {
            return try operation(nil)
        }

        let libCancellation = GitCancellationToken()
        let handlerID = cancellation.addCancellationHandler {
            libCancellation.cancel()
        }
        defer { cancellation.removeCancellationHandler(handlerID) }
        try checkCancellation(cancellation)
        return try operation(libCancellation)
    }

    private static func mapCommit(_ value: LibGit2.Commit) -> KitGit.GitCommit {
        KitGit.GitCommit(
            hash: value.hash,
            shortHash: String(value.hash.prefix(7)),
            message: value.message,
            author: value.author,
            authorEmail: value.email,
            date: value.date,
            parentHashes: value.parentHashes,
            tags: value.tags
        )
    }

    private static func mapStatusEntry(_ value: LibGit2.RepositoryStatusEntry) -> GitStatusEntry {
        GitStatusEntry(
            path: value.path,
            stagedStatus: value.stagedStatus,
            worktreeStatus: value.worktreeStatus
        )
    }
}
