import Foundation
import ProviderGit
import Testing
@testable import PluginCommitDetail

@Suite("WorktreeChangesReloadPolicy")
struct WorktreeChangesReloadPolicyTests {
    // MARK: - decide

    @Test("Switching projects always reloads")
    func projectSwitchAlwaysReloads() {
        #expect(
            WorktreeChangesReloadPolicy.decide(
                hasLoadedSnapshot: true,
                entriesCount: 3,
                owner: .changes,
                isProjectSwitch: true,
                force: false,
                isReading: true
            ) == .reload(force: false)
        )
        #expect(
            WorktreeChangesReloadPolicy.decide(
                hasLoadedSnapshot: true,
                entriesCount: 3,
                owner: .changes,
                isProjectSwitch: true,
                force: true,
                isReading: true
            ) == .reload(force: true)
        )
    }

    @Test("Force requests coalesce while a read is already in flight")
    func forceCoalescesWhileReading() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: false,
            entriesCount: 0,
            owner: .pending,
            isProjectSwitch: false,
            force: true,
            isReading: true
        )

        #expect(decision == .coalesceForce)
    }

    @Test("Non-forced requests are skipped while a read is already in flight")
    func nonForcedSkipsWhileReading() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: false,
            entriesCount: 0,
            owner: .pending,
            isProjectSwitch: false,
            force: false,
            isReading: true
        )

        #expect(decision == .skip)
    }

    @Test("A forced request reloads even when a snapshot was already loaded")
    func forcedReloadsWithLoadedSnapshot() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: true,
            entriesCount: 6,
            owner: .changes,
            isProjectSwitch: false,
            force: true,
            isReading: false
        )

        #expect(decision == .reload(force: true))
    }

    @Test("An appeared view with non-empty entries skips the non-forced reload")
    func nonForcedSkipsWithUsableEntries() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: true,
            entriesCount: 2,
            owner: .changes,
            isProjectSwitch: false,
            force: false,
            isReading: false
        )

        #expect(decision == .skip)
    }

    @Test("A clean owner with an empty snapshot is considered loaded")
    func cleanOwnerWithEmptySnapshotSkipsReload() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: true,
            entriesCount: 0,
            owner: .clean,
            isProjectSwitch: false,
            force: false,
            isReading: false
        )

        #expect(decision == .skip)
    }

    /// 回归：之前 `hasLoadedSnapshot == true` 会无条件跳过重读。若本地上次
    /// 读到的是空快照（干净），之后共享归属变成「有变更」，视图会永久停在
    /// 加载占位——再出现时必须重新读取。
    @Test("An empty snapshot with a changes owner reloads instead of sticking on loading")
    func emptySnapshotWithChangesOwnerReloads() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: true,
            entriesCount: 0,
            owner: .changes,
            isProjectSwitch: false,
            force: false,
            isReading: false
        )

        #expect(decision == .reload(force: false))
    }

    @Test("An empty snapshot with a pending owner reloads instead of sticking on loading")
    func emptySnapshotWithPendingOwnerReloads() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: true,
            entriesCount: 0,
            owner: .pending,
            isProjectSwitch: false,
            force: false,
            isReading: false
        )

        #expect(decision == .reload(force: false))
    }

    @Test("A first appearance without any snapshot loads")
    func firstAppearanceLoads() {
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: false,
            entriesCount: 0,
            owner: .pending,
            isProjectSwitch: false,
            force: false,
            isReading: false
        )

        #expect(decision == .reload(force: false))
    }

    // MARK: - shouldReconcile

    @Test("Owner broadcast reconciles when local entries are missing and no read is active")
    func reconcileWhenOwnerReportsChangesWithoutEntries() {
        for owner in [WorktreeContentOwner.changes, .pending] {
            #expect(
                WorktreeChangesReloadPolicy.shouldReconcile(
                    owner: owner,
                    entriesCount: 0,
                    isReading: false,
                    isCurrentProject: true
                )
            )
        }
    }

    @Test("Reconciliation is skipped for a clean owner or non-empty entries")
    func reconcileSkipsCleanOwnerOrEntries() {
        #expect(
            !WorktreeChangesReloadPolicy.shouldReconcile(
                owner: .clean,
                entriesCount: 0,
                isReading: false,
                isCurrentProject: true
            )
        )
        #expect(
            !WorktreeChangesReloadPolicy.shouldReconcile(
                owner: .changes,
                entriesCount: 1,
                isReading: false,
                isCurrentProject: true
            )
        )
    }

    @Test("Reconciliation waits for an active read and ignores other projects")
    func reconcileSkipsWhileReadingOrForOtherProject() {
        #expect(
            !WorktreeChangesReloadPolicy.shouldReconcile(
                owner: .changes,
                entriesCount: 0,
                isReading: true,
                isCurrentProject: true
            )
        )
        #expect(
            !WorktreeChangesReloadPolicy.shouldReconcile(
                owner: .changes,
                entriesCount: 0,
                isReading: false,
                isCurrentProject: false
            )
        )
    }
}
