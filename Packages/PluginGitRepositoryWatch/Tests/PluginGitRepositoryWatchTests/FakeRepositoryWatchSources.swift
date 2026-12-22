import Foundation
@testable import PluginGitRepositoryWatch

/// 测试用监听源句柄；记录是否被 provider 停止。
final class FakeRepositoryWatchHandle: RepositoryWatchHandle, @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func stop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

/// 可控的监听源集合：替代 FSEventStream，测试主动触发 `.git` / 工作区变化。
@MainActor
final class FakeRepositoryWatchSources {
    struct Entry {
        let url: URL
        let onChange: @MainActor () -> Void
        let handle: FakeRepositoryWatchHandle
    }

    private(set) var gitEntries: [Entry] = []
    private(set) var workingTreeEntries: [Entry] = []

    var factory: WatchSourceFactory {
        WatchSourceFactory(
            makeGitWatcher: { [weak self] url, onChange in
                let handle = FakeRepositoryWatchHandle()
                self?.gitEntries.append(Entry(url: url, onChange: onChange, handle: handle))
                return handle
            },
            makeWorkingTreeWatcher: { [weak self] url, onChange in
                let handle = FakeRepositoryWatchHandle()
                self?.workingTreeEntries.append(Entry(url: url, onChange: onChange, handle: handle))
                return handle
            }
        )
    }

    func fireGitChange() {
        gitEntries.last?.onChange()
    }

    func fireWorkingTreeChange() {
        workingTreeEntries.last?.onChange()
    }
}
