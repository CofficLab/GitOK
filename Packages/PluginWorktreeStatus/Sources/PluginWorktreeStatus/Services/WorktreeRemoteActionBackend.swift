import Foundation
import KitGit
import ProviderGit

/// 工作区远程操作所需的 Git 能力窄接口。
///
/// 把远程同步/发布从视图执行逻辑中拆出，既让执行结果可以按仓库归属管理，
/// 也让测试可以注入可控的成功、失败、进度与冲突场景。
protocol WorktreeRemoteActionBackend: Sendable {
    func currentBranch(in repository: URL) -> String?
    func listRemotes(in repository: URL) -> [GitRemoteSummary]
    func hasConflictOperation(in repository: URL) -> Bool
    func synchronize(
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws
    func publishBranch(
        localBranch: String,
        remote: String,
        remoteBranch: String?,
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws
}

struct GitProvidingRemoteActionBackend: WorktreeRemoteActionBackend {
    let git: any GitProviding

    func currentBranch(in repository: URL) -> String? {
        git.currentBranch(in: repository)
    }

    func listRemotes(in repository: URL) -> [GitRemoteSummary] {
        git.listRemotes(in: repository)
    }

    func hasConflictOperation(in repository: URL) -> Bool {
        git.hasConflictOperation(in: repository)
    }

    func synchronize(
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws {
        _ = try git.synchronize(in: repository, onProgress: onProgress)
    }

    func publishBranch(
        localBranch: String,
        remote: String,
        remoteBranch: String?,
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws {
        try git.publishBranch(
            localBranch: localBranch,
            remote: remote,
            remoteBranch: remoteBranch,
            in: repository,
            onProgress: onProgress
        )
    }
}
