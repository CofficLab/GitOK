import Foundation
import XCTest
@testable import PluginGitRepositoryWatch

/// `WorkingTreeChangeThrottle` 的节流决策：窗口内变化不能被丢弃，必须合并为末尾补发。
final class WorkingTreeChangeThrottleTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_000)

    func testFirstChangeBroadcastsImmediately() {
        var throttle = WorkingTreeChangeThrottle(interval: 2)

        XCTAssertEqual(throttle.registerChange(at: base), .broadcastNow)
        XCTAssertEqual(throttle.lastBroadcastAt, base)
        XCTAssertFalse(throttle.hasPendingTrailingBroadcast)
    }

    func testChangeInsideWindowSchedulesTrailingBroadcast() {
        var throttle = WorkingTreeChangeThrottle(interval: 2)
        _ = throttle.registerChange(at: base)

        let action = throttle.registerChange(at: base.addingTimeInterval(0.5))

        XCTAssertEqual(action, .scheduleTrailing(after: 1.5))
        XCTAssertTrue(throttle.hasPendingTrailingBroadcast)
    }

    func testFurtherChangesInsideWindowCoalesceIntoScheduledTrailing() {
        var throttle = WorkingTreeChangeThrottle(interval: 2)
        _ = throttle.registerChange(at: base)
        _ = throttle.registerChange(at: base.addingTimeInterval(0.5))

        // 窗口内继续变化：不再重复调度，等待已排定的补发。
        XCTAssertEqual(
            throttle.registerChange(at: base.addingTimeInterval(1.0)),
            .coalesceIntoScheduledTrailing
        )
        XCTAssertEqual(
            throttle.registerChange(at: base.addingTimeInterval(1.6)),
            .coalesceIntoScheduledTrailing
        )
    }

    func testTrailingBroadcastRestartsWindow() {
        var throttle = WorkingTreeChangeThrottle(interval: 2)
        _ = throttle.registerChange(at: base)
        _ = throttle.registerChange(at: base.addingTimeInterval(0.5))

        let trailingAt = base.addingTimeInterval(2)
        throttle.trailingBroadcastFired(at: trailingAt)

        XCTAssertFalse(throttle.hasPendingTrailingBroadcast)
        XCTAssertEqual(throttle.lastBroadcastAt, trailingAt)
        // 补发之后窗口重新计时：紧接着的变化会合并为下一次补发。
        guard case .scheduleTrailing(let delay) = throttle.registerChange(
            at: trailingAt.addingTimeInterval(0.4)
        ) else {
            return XCTFail("expected scheduleTrailing")
        }
        XCTAssertEqual(delay, 1.6, accuracy: 0.001)
    }

    func testChangeAfterWindowBroadcastsImmediately() {
        var throttle = WorkingTreeChangeThrottle(interval: 2)
        _ = throttle.registerChange(at: base)

        let action = throttle.registerChange(at: base.addingTimeInterval(2))

        XCTAssertEqual(action, .broadcastNow)
        XCTAssertEqual(throttle.lastBroadcastAt, base.addingTimeInterval(2))
        XCTAssertFalse(throttle.hasPendingTrailingBroadcast)
    }

    func testResetClearsWindowAndPendingTrailing() {
        var throttle = WorkingTreeChangeThrottle(interval: 2)
        _ = throttle.registerChange(at: base)
        _ = throttle.registerChange(at: base.addingTimeInterval(0.5))

        throttle.reset()

        XCTAssertNil(throttle.lastBroadcastAt)
        XCTAssertFalse(throttle.hasPendingTrailingBroadcast)
        XCTAssertEqual(throttle.registerChange(at: base.addingTimeInterval(0.6)), .broadcastNow)
    }
}
