import Foundation
import KitGit
import ProviderGit
import ProviderGitRepositoryWatch
import ProviderProjects

/// 将项目选择与仓库 HEAD/refs 变化映射为当前分支 ViewModel 的刷新。
@MainActor
final class GitBranchStatusObserver {
    private let capability: any GitBranchStatusCapability
    private let git: any GitProviding
    private weak var viewModel: GitBranchStatusViewModel?
    private var projectHandle: (any ProjectProvidingObserverHandle)?
    private var repositoryHandle: (any GitRepositoryWatchingObserverHandle)?
    private var reloadGeneration = 0

    /// 当前在途的分支读取。
    ///
    /// 新的刷新请求到达时必须持有并在下次 reload 前终止上一次读取；否则
    /// 失效的 git 读取会继续占用线程池工作线程，最终让 loading 状态永远无法结束。
    private var branchTask: Task<String?, Never>?
    private var branchCancellation: GitProcessCancellation?

    init(
        capability: any GitBranchStatusCapability,
        git: any GitProviding,
        viewModel: GitBranchStatusViewModel
    ) {
        self.capability = capability
        self.git = git
        self.viewModel = viewModel
        projectHandle = capability.addProjectObserver { [weak self] event in
            switch event {
            case .selectionChanged, .dataChanged:
                self?.reload()
            default:
                break
            }
        }
        repositoryHandle = capability.addRepositoryObserver { [weak self] event in
            switch event {
            case .headChanged, .refsChanged:
                self?.reload()
            case .started, .stopped, .indexChanged, .stashChanged, .workingTreeChanged:
                // 监听生命周期不代表分支变化；项目切换由 .selectionChanged 负责，
                // 忽略 .started 可避免对同一项目重复发起分支读取。
                break
            }
        }
        reload()
    }

    func cancel() {
        reloadGeneration += 1
        cancelBranchRead()
        projectHandle?.cancel()
        projectHandle = nil
        repositoryHandle?.cancel()
        repositoryHandle = nil
        viewModel = nil
    }

    private func reload() {
        reloadGeneration += 1
        let generation = reloadGeneration

        // 先终止上一次读取：新事件已经到达，旧结果对 UI 已无意义。
        cancelBranchRead()

        guard let url = capability.currentProject?.url else {
            viewModel?.update(projectURL: nil, branch: nil)
            return
        }

        // 目录存在性检查放到后台：项目切换到外接卷或休眠磁盘时，
        // 主线程观察者链不应为一次 stat 阻塞侧边栏高亮。
        Task { @MainActor [weak self] in
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: url.path)
            }.value
            guard let self, self.reloadGeneration == generation else { return }
            guard exists else {
                self.viewModel?.update(projectURL: nil, branch: nil)
                return
            }
            self.startBranchRead(in: url, generation: generation)
        }
    }

    private func startBranchRead(in url: URL, generation: Int) {
        guard reloadGeneration == generation else { return }
        viewModel?.beginLoading(projectURL: url)
        let git = self.git
        let cancellation = GitProcessCancellation()
        let task = Task.detached(priority: .utility) {
            git.currentBranch(in: url, cancellation: cancellation)
        }
        branchCancellation = cancellation
        branchTask = task
        Task { @MainActor [weak self] in
            let branch = await task.value
            guard let self, self.reloadGeneration == generation else { return }
            self.branchTask = nil
            self.branchCancellation = nil
            self.viewModel?.update(projectURL: url, branch: branch)
        }
    }

    /// 终止在途的分支读取并清除引用。
    private func cancelBranchRead() {
        branchTask?.cancel()
        branchTask = nil
        branchCancellation?.cancel()
        branchCancellation = nil
    }
}
