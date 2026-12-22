import Foundation
import ProviderGitRepositoryWatch

/// 可停止的监听源（`.git` / 工作区目录），用于把 FSEvents 抽象为可注入依赖。
protocol RepositoryWatchHandle: AnyObject, Sendable {
    func stop()
}

extension GitDirectoryWatcher: RepositoryWatchHandle {}
extension WorkingTreeWatcher: RepositoryWatchHandle {}

/// 创建监听源的工厂；生产环境使用 FSEventStream，测试可注入假监听源。
struct WatchSourceFactory {
    let makeGitWatcher: @MainActor (URL, @escaping @MainActor () -> Void) throws -> any RepositoryWatchHandle
    let makeWorkingTreeWatcher: @MainActor (URL, @escaping @MainActor () -> Void) throws -> any RepositoryWatchHandle

    static let live = WatchSourceFactory(
        makeGitWatcher: { url, onChange in
            try GitDirectoryWatcher(url: url, onChange: onChange)
        },
        makeWorkingTreeWatcher: { url, onChange in
            try WorkingTreeWatcher(url: url, onChange: onChange)
        }
    )
}

/// `GitRepositoryWatching` 的真正实现。
///
/// 内部用两个 FSEventStream 监听器：
/// - `GitDirectoryWatcher` 监听 `.git` 目录，检测 git 内部状态变化；
/// - `WorkingTreeWatcher` 监听项目根目录，检测工作区文件变化。
///
/// 收到事件后 debounce 500ms：
/// - `.git` 变化：重新读取快照，按维度（HEAD / index / stash / refs）对比，广播对应事件；
/// - 工作区变化：广播 `.workingTreeChanged`（消费方如工作区状态条应重新计算变更文件数）。
///
/// 对齐旧版 `GitWatcherCoordinator`：
/// - 500ms debounce 合并突发事件（比如提交会同时改 HEAD + index + refs）；
/// - 仅在指纹真正变化时广播（避免 FSEventStream 噪音误触发）；
/// - 切换项目时自动 stop 旧 + start 新。
///
/// 项目切换发生在主线程的同步观察者链里，因此 `.git` 解析、快照读取
/// （可能读取并哈希整个 index）、后续快照对比以及旧监听源的停止都放到后台
/// 执行；主线程只维护目标状态、创建轻量监听源并广播。
@MainActor
public final class GitRepositoryWatchProvider: GitRepositoryWatching {

    public private(set) var watchingRepositoryURL: URL?

    /// 最近一次请求监听的目标仓库（包含正在后台准备的请求）。
    private var requestedRepositoryURL: URL?

    /// 监听准备 / 切换的代数；任何陈旧的后台结果都不得覆盖当前状态。
    private var setupGeneration: UInt64 = 0

    /// 正在后台准备监听的任务。
    private var startTask: Task<Void, Never>?

    struct Configuration {
        var gitChangeDebounce: TimeInterval = 0.5
        var workingTreeDebounce: TimeInterval = 0.5
        var workingTreeThrottleInterval: TimeInterval = 2.0
    }

    /// 实际监听的 `.git` 目录路径（解析 worktree 后）；未监听时为 nil。
    private var watchedGitDirectory: String?

    /// 上次快照，用于 diff；未监听时为 nil。
    private var lastSnapshot: GitDirectorySnapshot?

    /// `.git` 目录监听器；未监听时为 nil。
    private var watcher: (any RepositoryWatchHandle)?

    /// 工作区根目录监听器；未监听时为 nil。
    private var workingTreeWatcher: (any RepositoryWatchHandle)?

    /// `.git` 目录 debounce 任务；每次 onChange 取消前一个并重建。
    private var debounceTask: Task<Void, Never>?

    /// 后台读取 `.git` 快照的任务；同一时刻只允许一个在途读取。
    private var snapshotCheckTask: Task<Void, Never>?

    /// 在途快照读取期间又收到变化事件时，读取结束后再补查一次。
    private var snapshotCheckPending = false

    /// 工作区 debounce 任务。
    private var workingTreeDebounceTask: Task<Void, Never>?

    /// 节流窗口内被合并的末尾 `.workingTreeChanged` 补发任务。
    private var trailingWorkingTreeBroadcastTask: Task<Void, Never>?

    /// .workingTreeChanged 节流状态。
    private var workingTreeThrottle: WorkingTreeChangeThrottle

    private let configuration: Configuration
    private let sourceFactory: WatchSourceFactory

    /// 订阅方列表（拷贝后再遍历，避免回调内增删订阅导致迭代失效）。
    private var observers: [(id: UUID, callback: (GitRepositoryWatchingEvent) -> Void)] = []

    public convenience init() {
        self.init(configuration: .init(), sourceFactory: .live)
    }

    init(
        configuration: Configuration = .init(),
        sourceFactory: WatchSourceFactory = .live
    ) {
        self.configuration = configuration
        self.sourceFactory = sourceFactory
        self.workingTreeThrottle = WorkingTreeChangeThrottle(
            interval: configuration.workingTreeThrottleInterval
        )
    }

    // MARK: - Contract

    public func addObserver(
        _ callback: @escaping (GitRepositoryWatchingEvent) -> Void
    ) -> any GitRepositoryWatchingObserverHandle {
        let id = UUID()
        observers.append((id, callback))
        return DefaultHandle { [weak self] in
            self?.observers.removeAll { $0.id == id }
        }
    }

    public func startWatching(repositoryURL: URL) {
        let standardized = repositoryURL.standardizedFileURL
        guard requestedRepositoryURL != standardized else { return }

        setupGeneration &+= 1
        let generation = setupGeneration

        // 先取消上一次尚未完成的准备，再立即摘下旧监听状态。
        startTask?.cancel()
        startTask = nil
        clearActiveWatcher(emitStoppedEvent: false)
        requestedRepositoryURL = standardized

        startTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard let provider = self else { return }
            let outcome: PrepareOutcome
            if Task.isCancelled {
                outcome = .cancelled
            } else {
                outcome = Self.prepareWatcher(repositoryURL: standardized)
            }
            await provider.completeStart(
                outcome: outcome,
                repositoryURL: standardized,
                generation: generation
            )
        }
    }

    public func stopWatching() {
        guard requestedRepositoryURL != nil || watchingRepositoryURL != nil else { return }

        let wasActivelyWatching = watchingRepositoryURL != nil
        setupGeneration &+= 1
        requestedRepositoryURL = nil
        startTask?.cancel()
        startTask = nil
        clearActiveWatcher(emitStoppedEvent: false)
        if wasActivelyWatching {
            broadcast(.stopped)
        }
    }

    // MARK: - Internal (for tests)

    /// 当前是否有活跃的 FSEventStream。
    var isWatcherActive: Bool { watcher != nil }

    /// 当前是否仍有后台监听准备任务。
    var isPreparingWatcher: Bool { startTask != nil }

    /// 当前 `.git` 目录路径（测试用）。
    var watchedGitDirectoryPath: String? { watchedGitDirectory }

    // MARK: - Prepare / Install

    private enum PrepareOutcome: Sendable {
        case ready(PreparedWatcher)
        case failed
        case cancelled
    }

    private struct PreparedWatcher: Sendable {
        let gitDirectory: URL
        let snapshot: GitDirectorySnapshot
    }

    /// 在后台完成 `.git` 解析与快照读取（可能读取并哈希整个 index / refs）。
    private nonisolated static func prepareWatcher(repositoryURL: URL) -> PrepareOutcome {
        do {
            let gitDirectory = try GitDirectoryResolver.resolveGitDirectory(for: repositoryURL)
            if Task.isCancelled { return .cancelled }

            let snapshot = GitDirectoryResolver.readSnapshot(gitDirectory: gitDirectory)
            if Task.isCancelled { return .cancelled }

            return .ready(PreparedWatcher(gitDirectory: gitDirectory, snapshot: snapshot))
        } catch {
            return .failed
        }
    }

    private func completeStart(
        outcome: PrepareOutcome,
        repositoryURL: URL,
        generation: UInt64
    ) {
        guard setupGeneration == generation,
              requestedRepositoryURL == repositoryURL else { return }

        startTask = nil

        switch outcome {
        case .ready(let prepared):
            do {
                // FSEventStream 在主线程创建 / 启动，确保回调派发可靠；
                // 最重的 `.git` 解析与快照读取已在后台完成。
                let watcher = try sourceFactory.makeGitWatcher(prepared.gitDirectory) { [weak self] in
                    self?.scheduleChangeCheck(expectedGeneration: generation)
                }
                do {
                    let workingTreeWatcher = try sourceFactory.makeWorkingTreeWatcher(repositoryURL) { [weak self] in
                        self?.scheduleWorkingTreeChangeCheck(expectedGeneration: generation)
                    }
                    watchedGitDirectory = prepared.gitDirectory.path
                    lastSnapshot = prepared.snapshot
                    self.watcher = watcher
                    self.workingTreeWatcher = workingTreeWatcher
                    watchingRepositoryURL = repositoryURL
                    broadcast(.started(repositoryURL: repositoryURL))
                } catch {
                    watcher.stop()
                    requestedRepositoryURL = nil
                }
            } catch {
                requestedRepositoryURL = nil
            }
        case .failed, .cancelled:
            // 解析失败（非 git 仓库 / .git 不可读）或已取消 → 静默回到未监听，
            // 不广播；允许后续再次尝试。
            requestedRepositoryURL = nil
            watchingRepositoryURL = nil
            watchedGitDirectory = nil
            lastSnapshot = nil
        }
    }

    // MARK: - Private

    private func clearActiveWatcher(emitStoppedEvent: Bool) {
        debounceTask?.cancel()
        debounceTask = nil
        snapshotCheckTask?.cancel()
        snapshotCheckTask = nil
        snapshotCheckPending = false
        workingTreeDebounceTask?.cancel()
        workingTreeDebounceTask = nil
        trailingWorkingTreeBroadcastTask?.cancel()
        trailingWorkingTreeBroadcastTask = nil

        if let watcher {
            self.watcher = nil
            Task.detached(priority: .utility) {
                watcher.stop()
            }
        }
        if let workingTreeWatcher {
            self.workingTreeWatcher = nil
            Task.detached(priority: .utility) {
                workingTreeWatcher.stop()
            }
        }
        watchedGitDirectory = nil
        lastSnapshot = nil
        workingTreeThrottle.reset()
        watchingRepositoryURL = nil
        if emitStoppedEvent {
            broadcast(.stopped)
        }
    }

    private func scheduleChangeCheck(expectedGeneration: UInt64) {
        debounceTask?.cancel()
        let delay = configuration.gitChangeDebounce
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.setupGeneration == expectedGeneration else { return }
            self.checkForGitDirectoryChange(expectedGeneration: expectedGeneration)
        }
    }

    private func checkForGitDirectoryChange(expectedGeneration: UInt64) {
        guard setupGeneration == expectedGeneration,
              let watchedGitDirectory else { return }

        if snapshotCheckTask != nil {
            snapshotCheckPending = true
            return
        }

        let gitDirectory = URL(fileURLWithPath: watchedGitDirectory, isDirectory: true)
        snapshotCheckTask = Task { @MainActor [weak self] in
            let currentSnapshot = await Task.detached(priority: .utility) {
                GitDirectoryResolver.readSnapshot(gitDirectory: gitDirectory)
            }.value
            guard !Task.isCancelled, let self else { return }
            self.finishGitDirectoryCheck(
                currentSnapshot,
                expectedGitDirectory: watchedGitDirectory,
                expectedGeneration: expectedGeneration
            )
        }
    }

    private func finishGitDirectoryCheck(
        _ currentSnapshot: GitDirectorySnapshot,
        expectedGitDirectory: String,
        expectedGeneration: UInt64
    ) {
        guard setupGeneration == expectedGeneration,
              watchedGitDirectory == expectedGitDirectory else {
            return
        }
        snapshotCheckTask = nil

        if let previousSnapshot = lastSnapshot {
            let headChanged = currentSnapshot.head != previousSnapshot.head
                || currentSnapshot.headRef != previousSnapshot.headRef
            let indexChanged = currentSnapshot.index != previousSnapshot.index
            let stashChanged = currentSnapshot.stash != previousSnapshot.stash
            let refsChanged = currentSnapshot.refs != previousSnapshot.refs

            if headChanged || indexChanged || stashChanged || refsChanged {
                lastSnapshot = currentSnapshot

                // 按维度广播；多个维度同时变化时全部广播（消费方各自按需处理）。
                if headChanged {
                    broadcast(.headChanged(
                        previousHead: previousSnapshot.head,
                        head: currentSnapshot.head
                    ))
                }
                if indexChanged {
                    broadcast(.indexChanged)
                }
                if stashChanged {
                    broadcast(.stashChanged)
                }
                if refsChanged {
                    broadcast(.refsChanged)
                }
            }
        }

        if snapshotCheckPending {
            snapshotCheckPending = false
            checkForGitDirectoryChange(expectedGeneration: expectedGeneration)
        }
    }

    // MARK: - Working Tree

    /// 调度工作区变化检查（debounce 500ms + throttle 2s）。
    ///
    /// 工作区变化不需要像 `.git` 目录那样做快照对比（文件太多，对比成本高），
    /// 直接广播 `.workingTreeChanged`，让消费方自行调用 `git status` 重算。
    ///
    /// 为应对 FSEventStream 持续触发（如 IDE 编译时不断写文件），增加 2 秒节流：
    /// 同一窗口内只广播一次，避免消费方（如文件列表）频繁刷新。
    private func scheduleWorkingTreeChangeCheck(expectedGeneration: UInt64) {
        workingTreeDebounceTask?.cancel()
        let delay = configuration.workingTreeDebounce
        workingTreeDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.setupGeneration == expectedGeneration else { return }
            self.broadcastWorkingTreeChangeIfThrottleAllows(expectedGeneration: expectedGeneration)
        }
    }

    /// 节流广播 `.workingTreeChanged`；2 秒窗口内合并为一次末尾补发。
    ///
    /// 窗口内到达的变化不能直接丢弃：突变结束时最后一次变化往往才是最终状态，
    /// 丢弃后消费方（变更列表 / 状态条）会一直停留在旧快照上（issue #29）。
    private func broadcastWorkingTreeChangeIfThrottleAllows(expectedGeneration: UInt64) {
        switch workingTreeThrottle.registerChange(at: Date()) {
        case .broadcastNow:
            trailingWorkingTreeBroadcastTask?.cancel()
            trailingWorkingTreeBroadcastTask = nil
            broadcast(.workingTreeChanged)
        case .scheduleTrailing(let delay):
            scheduleTrailingWorkingTreeBroadcast(
                after: delay,
                expectedGeneration: expectedGeneration
            )
        case .coalesceIntoScheduledTrailing:
            break
        }
    }

    /// 在节流窗口结束时补发一次 `.workingTreeChanged`；窗口内多次变化只补发一次。
    private func scheduleTrailingWorkingTreeBroadcast(
        after delay: TimeInterval,
        expectedGeneration: UInt64
    ) {
        trailingWorkingTreeBroadcastTask?.cancel()
        trailingWorkingTreeBroadcastTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(max(0, delay) * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            guard self.setupGeneration == expectedGeneration else { return }
            self.trailingWorkingTreeBroadcastTask = nil
            self.workingTreeThrottle.trailingBroadcastFired(at: Date())
            self.broadcast(.workingTreeChanged)
        }
    }

    private func broadcast(_ event: GitRepositoryWatchingEvent) {
        let current = observers
        for observer in current {
            observer.callback(event)
        }
    }

    // MARK: - Handle

    private final class DefaultHandle: GitRepositoryWatchingObserverHandle {
        private let onCancel: () -> Void

        init(onCancel: @escaping () -> Void) {
            self.onCancel = onCancel
        }

        func cancel() {
            onCancel()
        }
    }
}
