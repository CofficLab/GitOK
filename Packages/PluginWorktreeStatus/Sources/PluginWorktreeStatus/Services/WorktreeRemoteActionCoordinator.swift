import Combine
import Foundation
import KitGit
import ProviderGit
import ProviderProjects

private enum WorktreeStatusPublishError: LocalizedError {
    case noCurrentBranch
    case noRemote

    var errorDescription: String? {
        switch self {
        case .noCurrentBranch:
            "Unable to publish because the repository is not on a local branch."
        case .noRemote:
            "Unable to publish because the repository has no remote configured."
        }
    }
}

private enum WorktreeRemoteFailure: Equatable {
    case toast(title: String, message: String)
    case conflictResolution
}

private extension GitRemoteOperation.SyncStep {
    var localizationKey: String {
        switch self {
        case .fetch: "Fetch failed"
        case .merge: "Merge failed"
        case .push: "Push failed"
        }
    }
}

/// 远程同步 / 发布操作的执行与状态协调器。
///
/// 第一性原理：远程操作属于**发起它的仓库**，不属于当前选中的视图。
/// - 所有 UI 状态按仓库 URL 隔离，视图只读取当前项目的状态；
/// - 切换项目不取消后台操作，切回原项目可继续看到真实进度；
/// - 失败与冲突提示只展示在发起该操作的仓库成为当前项目时，
///   绝不会把 A 的 Toast / 冲突面板弹到 B 上；
/// - 操作完成时发布 `lastCompletion`，由视图仅对当前项目刷新工作区状态。
@MainActor
final class WorktreeRemoteActionCoordinator: ObservableObject {
    typealias Localizer = @MainActor (String) -> String

    @Published private(set) var states: [String: WorktreeRemoteActionState] = [:]
    @Published private(set) var lastCompletion: WorktreeRemoteActionCompletion?

    private struct ActiveOperation {
        let id: UUID
        let operation: WorktreeRemoteActionState.Operation
        let streamTask: Task<Void, Never>
    }

    private let backend: any WorktreeRemoteActionBackend
    private let projects: any ProjectProviding
    private let presentToast: @MainActor (String, String) -> Void
    private let requestConflictResolution: @MainActor () -> Void
    private let localize: Localizer
    private let successDisplayDuration: TimeInterval

    private var activeOperations: [String: ActiveOperation] = [:]
    private var pendingFailures: [String: WorktreeRemoteFailure] = [:]
    private var successTasks: [String: Task<Void, Never>] = [:]
    private var primaryActionTasks: [String: Task<Void, Never>] = [:]
    private var projectsObserver: (any ProjectProvidingObserverHandle)?

    init(
        backend: any WorktreeRemoteActionBackend,
        projects: any ProjectProviding,
        presentToast: @escaping @MainActor (String, String) -> Void = { _, _ in },
        requestConflictResolution: @escaping @MainActor () -> Void = {},
        localize: Localizer? = nil,
        successDisplayDuration: TimeInterval = 0.45
    ) {
        self.backend = backend
        self.projects = projects
        self.presentToast = presentToast
        self.requestConflictResolution = requestConflictResolution
        self.localize = localize ?? { key in
            WorktreeStatusLocalization.string(key, bundle: .module)
        }
        self.successDisplayDuration = successDisplayDuration
        self.projectsObserver = projects.addObserver { [weak self] event in
            guard let self else { return }
            switch event {
            case .selectionChanged, .projectsChanged:
                self.presentPendingFailureIfNeeded()
            case .dataChanged, .commitSelectionChanged, .currentFileChanged:
                break
            }
        }
    }

    convenience init(
        git: any GitProviding,
        projects: any ProjectProviding,
        presentToast: @escaping @MainActor (String, String) -> Void = { _, _ in },
        requestConflictResolution: @escaping @MainActor () -> Void = {},
        localize: Localizer? = nil,
        successDisplayDuration: TimeInterval = 0.45
    ) {
        self.init(
            backend: GitProvidingRemoteActionBackend(git: git),
            projects: projects,
            presentToast: presentToast,
            requestConflictResolution: requestConflictResolution,
            localize: localize,
            successDisplayDuration: successDisplayDuration
        )
    }

    // MARK: - Query

    func state(for repository: URL) -> WorktreeRemoteActionState {
        states[Self.key(for: repository)] ?? WorktreeRemoteActionState()
    }

    // MARK: - Actions

    func startSynchronize(in repository: URL, reservedWidth: CGFloat? = nil) {
        startOperation(.synchronize, in: repository, reservedWidth: reservedWidth)
    }

    func startPublish(in repository: URL, reservedWidth: CGFloat? = nil) {
        startOperation(.publish, in: repository, reservedWidth: reservedWidth)
    }

    /// 主操作入口：先在后台检查是否存在进行中的合并 / cherry-pick，
    /// 存在则请求冲突解决，否则按 `hasUpstream` 发起同步或发布。
    func performPrimaryAction(
        in repository: URL,
        hasUpstream: Bool,
        reservedWidth: CGFloat? = nil
    ) {
        let normalized = repository.standardizedFileURL
        let key = normalized.path
        guard activeOperations[key] == nil,
              primaryActionTasks[key] == nil else { return }

        let backend = self.backend
        primaryActionTasks[key] = Task { @MainActor [weak self] in
            let hasConflict = await Task.detached(priority: .utility) {
                backend.hasConflictOperation(in: normalized)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.primaryActionTasks[key] = nil
            guard self.activeOperations[key] == nil else { return }

            if hasConflict {
                if self.isCurrentProject(key) {
                    self.requestConflictResolution()
                    self.projects.notifyDataChanged()
                } else {
                    self.pendingFailures[key] = .conflictResolution
                }
                return
            }

            if hasUpstream {
                self.startSynchronize(in: normalized, reservedWidth: reservedWidth)
            } else {
                self.startPublish(in: normalized, reservedWidth: reservedWidth)
            }
        }
    }

    func shutdown() {
        projectsObserver?.cancel()
        projectsObserver = nil
        for task in successTasks.values {
            task.cancel()
        }
        successTasks.removeAll()
        for task in primaryActionTasks.values {
            task.cancel()
        }
        primaryActionTasks.removeAll()
        for active in activeOperations.values {
            active.streamTask.cancel()
        }
        activeOperations.removeAll()
        pendingFailures.removeAll()
    }

    // MARK: - Operation Lifecycle

    private func startOperation(
        _ operation: WorktreeRemoteActionState.Operation,
        in repository: URL,
        reservedWidth: CGFloat?
    ) {
        let normalized = repository.standardizedFileURL
        let key = normalized.path
        guard activeOperations[key] == nil else { return }

        primaryActionTasks[key]?.cancel()
        primaryActionTasks[key] = nil
        successTasks[key]?.cancel()
        successTasks[key] = nil

        let operationID = UUID()
        let (stream, continuation) = AsyncStream<GitSyncProgress>.makeStream()
        let streamTask = Task { @MainActor [weak self] in
            for await progress in stream {
                guard let self, self.activeOperations[key]?.id == operationID else { continue }
                self.updateState(forKey: key) { state in
                    state.progress = progress
                }
            }
        }
        activeOperations[key] = ActiveOperation(
            id: operationID,
            operation: operation,
            streamTask: streamTask
        )
        updateState(forKey: key) { state in
            state.operation = operation
            state.progress = nil
            state.showsSuccess = false
            state.reservedWidth = reservedWidth
        }

        let backend = self.backend
        Task.detached(priority: .userInitiated) { [weak self] in
            let result: Result<Void, Error> = Result {
                switch operation {
                case .synchronize:
                    try backend.synchronize(
                        in: normalized,
                        onProgress: { continuation.yield($0) }
                    )
                case .publish:
                    guard let branch = backend.currentBranch(in: normalized) else {
                        throw WorktreeStatusPublishError.noCurrentBranch
                    }
                    let remotes = backend.listRemotes(in: normalized)
                    let remote = remotes.first(where: { $0.name == "origin" }) ?? remotes.first
                    guard let remote else {
                        throw WorktreeStatusPublishError.noRemote
                    }
                    try backend.publishBranch(
                        localBranch: branch,
                        remote: remote.name,
                        remoteBranch: branch,
                        in: normalized,
                        onProgress: { continuation.yield($0) }
                    )
                }
            }
            continuation.finish()
            var hasConflictOperation = false
            if case .failure(let error) = result,
               operation == .synchronize,
               let syncError = error as? GitRemoteOperation.SyncError,
               case .merge = syncError.step {
                hasConflictOperation = backend.hasConflictOperation(in: normalized)
            }
            await self?.finishOperation(
                key: key,
                operationID: operationID,
                repository: normalized,
                result: result,
                hasConflictOperation: hasConflictOperation
            )
        }
    }

    private func finishOperation(
        key: String,
        operationID: UUID,
        repository: URL,
        result: Result<Void, Error>,
        hasConflictOperation: Bool
    ) {
        guard let active = activeOperations[key], active.id == operationID else { return }
        activeOperations.removeValue(forKey: key)
        active.streamTask.cancel()

        switch result {
        case .success:
            updateState(forKey: key) { state in
                state.operation = nil
                state.progress = nil
                state.reservedWidth = nil
                state.showsSuccess = true
            }
            scheduleSuccessClear(forKey: key)
            lastCompletion = WorktreeRemoteActionCompletion(
                id: UUID(),
                repository: repository,
                succeeded: true
            )
            if isCurrentProject(key) {
                projects.notifyDataChanged()
            }
        case .failure(let error):
            updateState(forKey: key) { state in
                state.operation = nil
                state.progress = nil
                state.reservedWidth = nil
                state.showsSuccess = false
            }
            let failure = makeFailure(
                error: error,
                operation: active.operation,
                hasConflictOperation: hasConflictOperation
            )
            pendingFailures[key] = failure
            presentPendingFailureIfNeeded()
            lastCompletion = WorktreeRemoteActionCompletion(
                id: UUID(),
                repository: repository,
                succeeded: false
            )
        }
    }

    private func makeFailure(
        error: Error,
        operation: WorktreeRemoteActionState.Operation,
        hasConflictOperation: Bool
    ) -> WorktreeRemoteFailure {
        if operation == .publish {
            return .toast(
                title: localize("Push failed"),
                message: error.localizedDescription
            )
        }
        if let syncError = error as? GitRemoteOperation.SyncError {
            if case .merge = syncError.step,
               hasConflictOperation {
                return .conflictResolution
            }
            return .toast(
                title: localize(syncError.step.localizationKey),
                message: syncError.message
            )
        }
        return .toast(
            title: localize("Sync failed"),
            message: error.localizedDescription
        )
    }

    // MARK: - Feedback

    private func presentPendingFailureIfNeeded() {
        guard let current = projects.currentProject?.url.standardizedFileURL.path,
              let failure = pendingFailures.removeValue(forKey: current) else {
            return
        }
        switch failure {
        case .conflictResolution:
            requestConflictResolution()
        case let .toast(title, message):
            presentToast(title, message)
        }
    }

    private func scheduleSuccessClear(forKey key: String) {
        successTasks[key]?.cancel()
        let duration = successDisplayDuration
        guard duration > 0 else {
            updateState(forKey: key) { $0.showsSuccess = false }
            return
        }
        successTasks[key] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.successTasks[key] = nil
            self.updateState(forKey: key) { $0.showsSuccess = false }
        }
    }

    // MARK: - State Storage

    private func updateState(
        forKey key: String,
        _ mutate: (inout WorktreeRemoteActionState) -> Void
    ) {
        var state = states[key] ?? WorktreeRemoteActionState()
        mutate(&state)
        if state == WorktreeRemoteActionState() {
            states.removeValue(forKey: key)
        } else {
            states[key] = state
        }
    }

    private static func key(for repository: URL) -> String {
        repository.standardizedFileURL.path
    }

    private func isCurrentProject(_ key: String) -> Bool {
        projects.currentProject?.url.standardizedFileURL.path == key
    }
}
