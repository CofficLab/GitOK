import Foundation
import KitGit
import ProviderGit
import ProviderGitRepositoryWatch
import ProviderProjects

/// 负责把项目列表转换为后台工作区快照任务。
///
/// 关注点边界：
/// - `ProjectProviding` 只提供项目列表与项目事件；
/// - `GitProviding` 只负责读取 / 缓存 Git 快照；
/// - 本类型只负责排序、取消和后台调度，不向 UI 暴露状态。
///
/// 调度策略：
/// 预热的目的是让当前项目的快照缓存保持温热，从而让工作区视图切换项目时能
/// 立刻显示内容（`cachedWorktreeSnapshot` 直接返回上一次快照）。
///
/// 只预热当前项目，不再扫描项目列表里的其余仓库：
/// - 扫描本身是 libgit2 的全量工作区遍历，启动或切换时顺带扫描所有仓库
///   会占满磁盘 I/O（尤其外接卷），反而拖慢项目切换；
/// - 非当前仓库的缓存即使过期，等真正切换过去时再加载也只需一次扫描，
///   并与视图自身的加载通过 ProviderGit single-flight 合并；
/// - 当前项目在 `refreshInterval` 内已预热成功则跳过重复扫描，遇到数据变化
///   （项目 `.dataChanged` / `gitWatch` 仓库内容事件）时先作废再重新预热。
@MainActor
final class WorktreeSnapshotPreheater {
    private let projects: any ProjectProviding
    private let loadSnapshot: @Sendable (URL, GitProcessCancellation) throws -> Void
    private let invalidateSnapshot: @Sendable (URL) -> Void
    private let gitWatch: (any GitRepositoryWatching)?

    /// 仓库路径 → 上次预热完成的时间。
    private var warmedAt: [String: Date] = [:]

    /// 非当前仓库两次预热之间的最小间隔（秒）。
    private let refreshInterval: TimeInterval

    private var projectsHandle: (any ProjectProvidingObserverHandle)?
    private var gitWatchHandle: (any GitRepositoryWatchingObserverHandle)?
    private var refreshRequest: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var cancellation: GitProcessCancellation?
    private var requestedPreferredURL: URL?

    init(
        projects: any ProjectProviding,
        loadSnapshot: @escaping @Sendable (URL, GitProcessCancellation) throws -> Void,
        invalidateSnapshot: @escaping @Sendable (URL) -> Void,
        gitWatch: (any GitRepositoryWatching)?,
        refreshInterval: TimeInterval = 300
    ) {
        self.projects = projects
        self.loadSnapshot = loadSnapshot
        self.invalidateSnapshot = invalidateSnapshot
        self.gitWatch = gitWatch
        self.refreshInterval = max(0, refreshInterval)
    }

    func start() {
        projectsHandle = projects.addObserver { [weak self] event in
            self?.handle(event)
        }

        if let gitWatch {
            gitWatchHandle = gitWatch.addObserver { [weak self] event in
                self?.handle(event)
            }
        }

        requestRefresh(preferredURL: projects.currentProject?.url)
    }

    func stop() {
        projectsHandle?.cancel()
        projectsHandle = nil
        gitWatchHandle?.cancel()
        gitWatchHandle = nil
        refreshRequest?.cancel()
        refreshRequest = nil
        worker?.cancel()
        worker = nil
        cancellation?.cancel()
        cancellation = nil
        requestedPreferredURL = nil
        warmedAt.removeAll()
    }

    private func handle(_ event: ProjectProvidingEvent) {
        switch event {
        case .projectsChanged, .selectionChanged:
            requestRefresh(preferredURL: projects.currentProject?.url)
        case .dataChanged:
            refreshCurrentProject()
        case .commitSelectionChanged, .currentFileChanged:
            break
        }
    }

    private func handle(_ event: GitRepositoryWatchingEvent) {
        switch event {
        case .started, .stopped:
            // 监听生命周期不代表仓库内容变化，不能失效缓存或触发重扫。
            break
        case .headChanged, .indexChanged, .stashChanged, .refsChanged, .workingTreeChanged:
            refreshCurrentProject()
        }
    }

    private func refreshCurrentProject() {
        guard let url = projects.currentProject?.url else { return }
        invalidate(url)
        requestRefresh(preferredURL: url)
    }

    /// 作废某个仓库的预热记录（下次必定重新扫描）。
    private func invalidate(_ url: URL) {
        warmedAt.removeValue(forKey: url.standardizedFileURL.path)
        invalidateSnapshot(url)
    }

    /// 合并同一轮事件（例如打开项目同时产生 projectsChanged 和
    /// selectionChanged），避免重复取消并重建后台任务。
    private func requestRefresh(preferredURL: URL?) {
        requestedPreferredURL = preferredURL?.standardizedFileURL
        refreshRequest?.cancel()
        refreshRequest = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.startWorker()
        }
    }

    private func startWorker() {
        refreshRequest = nil
        let preferred = requestedPreferredURL
        requestedPreferredURL = nil

        // 新的目标替代旧目标：无论新目标是否需要扫描，都先取消旧 worker，
        // 避免用户切走后旧仓库仍在后台占用磁盘。
        worker?.cancel()
        worker = nil
        cancellation?.cancel()
        cancellation = nil

        guard let url = preferred?.standardizedFileURL else { return }

        // 当前项目在刷新间隔内已经预热成功则不重复扫描。
        if let warmed = warmedAt[url.path],
           Date().timeIntervalSince(warmed) < refreshInterval {
            return
        }

        let token = GitProcessCancellation()
        cancellation = token
        let loadSnapshot = self.loadSnapshot
        let path = url.path

        worker = Task.detached(priority: .utility) { [weak self] in
            guard !token.isCancelled else { return }
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            do {
                try loadSnapshot(url, token)
            } catch is CancellationError {
                return
            } catch {
                return
            }
            guard !token.isCancelled else { return }
            await self?.recordWarmed([(path, Date())])
        }
    }

    /// 记录本轮预热完成的仓库。
    private func recordWarmed(_ completed: [(String, Date)]) {
        for (path, date) in completed {
            warmedAt[path] = date
        }
    }
}
