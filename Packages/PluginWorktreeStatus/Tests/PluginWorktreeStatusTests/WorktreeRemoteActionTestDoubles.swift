import Foundation
import KitGit
import ProviderGit
import ProviderProjects
import Testing
@testable import PluginWorktreeStatus

// MARK: - Project Double

@MainActor
final class RemoteActionFakeProjects: ProjectProviding {
    var projects: [Project] = []
    var currentProject: Project?
    var currentCommit: GitCommit?
    var currentFile: String?
    var currentCommitFiles: [GitFileChange]?
    var isLoadingCommitFiles = false
    var currentCommitFilesLoadError: String?
    private(set) var dataChangedCount = 0

    private var observers: [(id: UUID, callback: (ProjectProvidingEvent) -> Void)] = []

    func addObserver(
        _ callback: @escaping (ProjectProvidingEvent) -> Void
    ) -> any ProjectProvidingObserverHandle {
        let id = UUID()
        observers.append((id, callback))
        return RemoteActionFakeHandle { [weak self] in
            self?.observers.removeAll { $0.id == id }
        }
    }

    func emit(_ event: ProjectProvidingEvent) {
        for observer in observers {
            observer.callback(event)
        }
    }

    func selectProject(id: UUID?) {
        currentProject = projects.first { $0.id == id }
        emit(.selectionChanged(projectID: id))
    }

    func project(url: URL) -> Project {
        if let existing = projects.first(where: { $0.url.standardizedFileURL == url.standardizedFileURL }) {
            return existing
        }
        let project = Project(url: url)
        projects.append(project)
        return project
    }

    func openProject(at url: URL) {}
    func closeCurrentProject() {}
    func addProject(at url: URL) {}
    func removeProject(id: UUID) {}
    func renameProject(id: UUID, newName: String) throws {}
    func pinProject(id: UUID, isPinned: Bool) {}
    func moveProject(id: UUID, beforeID: UUID?) {}
    func selectCommit(_ commit: GitCommit) {}
    func selectFile(_ file: String?) {}
    func clearCommitSelection() {}
    func setCurrentProject(id: UUID?) {
        selectProject(id: id)
    }
    func refresh() {}
    func notifyDataChanged() {
        dataChangedCount += 1
        emit(.dataChanged)
    }
    func persist() {}
}

private final class RemoteActionFakeHandle: ProjectProvidingObserverHandle {
    private let onCancel: () -> Void

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    func cancel() {
        onCancel()
    }
}

// MARK: - Backend Double

struct RemoteActionPublishCall: Equatable, Sendable {
    let localBranch: String
    let remote: String
    let remoteBranch: String?
    let repository: URL
}

final class RemoteActionFakeBackend: WorktreeRemoteActionBackend, @unchecked Sendable {
    typealias SyncHandler = @Sendable (URL, @escaping @Sendable (GitSyncProgress) -> Void) throws -> Void
    typealias PublishHandler = @Sendable (String, String, String?, URL, @escaping @Sendable (GitSyncProgress) -> Void) throws -> Void
    typealias ConflictCheckHandler = @Sendable (URL) -> Bool

    private let lock = NSLock()
    private var _currentBranch: String? = "main"
    private var _remotes: [GitRemoteSummary] = [
        GitRemoteSummary(name: "origin", url: "git@example.com:demo/repo.git")
    ]
    private var _hasConflictOperation = false
    private var _conflictCheckHandler: ConflictCheckHandler?
    private var _syncHandler: SyncHandler = { _, _ in }
    private var _publishHandler: PublishHandler = { _, _, _, _, _ in }
    private var _synchronizeCalls: [URL] = []
    private var _publishCalls: [RemoteActionPublishCall] = []
    private var _conflictCheckCalls: [URL] = []

    var currentBranch: String? {
        get { lock.withLock { _currentBranch } }
        set { lock.withLock { _currentBranch = newValue } }
    }

    var remotes: [GitRemoteSummary] {
        get { lock.withLock { _remotes } }
        set { lock.withLock { _remotes = newValue } }
    }

    var hasConflictOperation: Bool {
        get { lock.withLock { _hasConflictOperation } }
        set { lock.withLock { _hasConflictOperation = newValue } }
    }

    var conflictCheckHandler: ConflictCheckHandler? {
        get { lock.withLock { _conflictCheckHandler } }
        set { lock.withLock { _conflictCheckHandler = newValue } }
    }

    var conflictCheckCalls: [URL] { lock.withLock { _conflictCheckCalls } }

    var syncHandler: SyncHandler {
        get { lock.withLock { _syncHandler } }
        set { lock.withLock { _syncHandler = newValue } }
    }

    var publishHandler: PublishHandler {
        get { lock.withLock { _publishHandler } }
        set { lock.withLock { _publishHandler = newValue } }
    }

    var synchronizeCalls: [URL] { lock.withLock { _synchronizeCalls } }
    var publishCalls: [RemoteActionPublishCall] { lock.withLock { _publishCalls } }

    func currentBranch(in repository: URL) -> String? {
        lock.withLock { _currentBranch }
    }

    func listRemotes(in repository: URL) -> [GitRemoteSummary] {
        lock.withLock { _remotes }
    }

    func hasConflictOperation(in repository: URL) -> Bool {
        let (handler, fallback) = lock.withLock {
            _conflictCheckCalls.append(repository)
            return (_conflictCheckHandler, _hasConflictOperation)
        }
        return handler?(repository) ?? fallback
    }

    func synchronize(
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws {
        let handler = lock.withLock {
            _synchronizeCalls.append(repository)
            return _syncHandler
        }
        try handler(repository, onProgress)
    }

    func publishBranch(
        localBranch: String,
        remote: String,
        remoteBranch: String?,
        in repository: URL,
        onProgress: @escaping @Sendable (GitSyncProgress) -> Void
    ) throws {
        let handler = lock.withLock {
            _publishCalls.append(
                RemoteActionPublishCall(
                    localBranch: localBranch,
                    remote: remote,
                    remoteBranch: remoteBranch,
                    repository: repository
                )
            )
            return _publishHandler
        }
        try handler(localBranch, remote, remoteBranch, repository, onProgress)
    }
}

// MARK: - Suspended Operation Gate

/// 让一个远程操作停在执行中，测试可随时发射进度、释放成功或失败。
final class SuspendedRemoteOperation: @unchecked Sendable {
    private let condition = NSCondition()
    private var started = false
    private var released = false
    private var result: Result<Void, Error> = .success(())
    private var progressHandler: (@Sendable (GitSyncProgress) -> Void)?

    func enter(progress: @escaping @Sendable (GitSyncProgress) -> Void) throws {
        condition.lock()
        started = true
        progressHandler = progress
        condition.broadcast()
        while !released {
            condition.wait()
        }
        let outcome = result
        condition.unlock()
        try outcome.get()
    }

    var hasStarted: Bool {
        condition.lock()
        defer { condition.unlock() }
        return started
    }

    func emit(_ progress: GitSyncProgress) {
        condition.lock()
        let handler = progressHandler
        condition.unlock()
        handler?(progress)
    }

    func release(_ result: Result<Void, Error> = .success(())) {
        condition.lock()
        self.result = result
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: - Conflict Check Gate

/// 让冲突检查停在后台，用于验证主操作不会同步阻塞主线程且结果可被隔离。
final class SuspendedConflictCheck: @unchecked Sendable {
    private let condition = NSCondition()
    private var startedCount = 0
    private var released = false
    private var result = false

    func check() -> Bool {
        condition.lock()
        startedCount += 1
        condition.broadcast()
        while !released {
            condition.wait()
        }
        let outcome = result
        condition.unlock()
        return outcome
    }

    var started: Bool {
        condition.lock()
        defer { condition.unlock() }
        return startedCount > 0
    }

    var calls: Int {
        condition.lock()
        defer { condition.unlock() }
        return startedCount
    }

    func release(_ result: Bool) {
        condition.lock()
        self.result = result
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

// MARK: - Feedback Recorder

@MainActor
final class RemoteActionFeedbackRecorder {
    var toasts: [(title: String, message: String)] = []
    var conflictRequests = 0
}

// MARK: - Async Waiting

@MainActor
enum RemoteActionTestWait {
    static func until(
        timeout: TimeInterval = 2,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
    }
}
