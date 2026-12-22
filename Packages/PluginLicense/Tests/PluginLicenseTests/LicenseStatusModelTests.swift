import Foundation
import Testing
@testable import PluginLicense

@MainActor
@Suite("LicenseStatusModel")
struct LicenseStatusModelTests {

    private final class BlockingProbe: @unchecked Sendable {
        private let condition = NSCondition()
        private var started = false
        private var released = false
        private var calls: [String] = []

        func probe(_ url: URL) -> Bool {
            condition.lock()
            calls.append(url.lastPathComponent)
            started = true
            condition.broadcast()
            while !released {
                condition.wait()
            }
            condition.unlock()
            return url.lastPathComponent == "with-license"
        }

        func isStarted() -> Bool {
            condition.lock()
            defer { condition.unlock() }
            return started
        }

        func waitUntilStarted() async -> Bool {
            let deadline = Date().addingTimeInterval(2)
            while Date() < deadline {
                if isStarted() { return true }
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            return isStarted()
        }

        func release() {
            condition.lock()
            released = true
            condition.broadcast()
            condition.unlock()
        }

        func callCount() -> Int {
            condition.lock()
            defer { condition.unlock() }
            return calls.count
        }
    }

    private func waitUntil(timeout: TimeInterval = 2, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return condition()
    }

    @Test("探测在后台执行，结果回到主线程更新")
    func probeUpdatesHasLicense() async {
        let model = LicenseStatusModel(probe: { _ in true })
        #expect(!model.hasLicense)

        model.check(for: URL(fileURLWithPath: "/tmp/Repo"))

        let updated = await waitUntil { model.hasLicense }
        #expect(updated)
    }

    @Test("没有当前项目时立即清空状态且不探测")
    func clearingProjectResetsState() async {
        let calls = ProbeCounter()
        let model = LicenseStatusModel(probe: { _ in
            calls.increment()
            return true
        })
        model.check(for: URL(fileURLWithPath: "/tmp/Repo"))
        let updated = await waitUntil { model.hasLicense }
        #expect(updated)

        model.check(for: nil)

        #expect(!model.hasLicense)
        #expect(calls.value == 1)
    }

    @Test("切换项目后过期的后台探测结果不会覆盖新状态")
    func staleProbeDoesNotOverrideNewProject() async {
        let blocking = BlockingProbe()
        let model = LicenseStatusModel(probe: blocking.probe)

        model.check(for: URL(fileURLWithPath: "/tmp/with-license"))
        let started = await blocking.waitUntilStarted()
        #expect(started)

        // 旧探测阻塞期间切到没有许可证的项目（空目录或已清空项目）。
        model.check(for: nil)
        #expect(!model.hasLicense)
        blocking.release()
        try? await Task.sleep(nanoseconds: 80_000_000)

        #expect(!model.hasLicense, "过期探测结果不得覆盖当前状态")
    }

    @Test("相同项目重复检查不会重复探测")
    func repeatedCheckForSameProjectIsCoalesced() async {
        let blocking = BlockingProbe()
        let model = LicenseStatusModel(probe: blocking.probe)
        let url = URL(fileURLWithPath: "/tmp/with-license")

        model.check(for: url)
        let started = await blocking.waitUntilStarted()
        #expect(started)
        model.check(for: url)
        let callsDuringFlight = blocking.callCount()
        #expect(callsDuringFlight == 1)

        blocking.release()
        let updated = await waitUntil { model.hasLicense }
        #expect(updated)

        // 探测完成后再次显式检查同一路径会重新探测。
        model.check(for: url)
        let secondWave = await waitUntil { blocking.callCount() == 2 }
        #expect(secondWave)
        blocking.release()
        model.cancel()
    }
}

private final class ProbeCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}
