import CoreGraphics
import Foundation
import KitGit
import ProviderProjects
import Testing
@testable import PluginWorktreeStatus

@MainActor
@Suite("WorktreeRemoteActionCoordinator")
struct WorktreeRemoteActionCoordinatorTests {
    private let repoA = URL(fileURLWithPath: "/tmp/GitOK-Remote-A")
    private let repoB = URL(fileURLWithPath: "/tmp/GitOK-Remote-B")

    private struct Harness {
        let backend: RemoteActionFakeBackend
        let projects: RemoteActionFakeProjects
        let recorder: RemoteActionFeedbackRecorder
        let coordinator: WorktreeRemoteActionCoordinator
        let projectA: Project
        let projectB: Project
    }

    private func makeHarness(
        successDisplayDuration: TimeInterval = 0.5
    ) -> Harness {
        let backend = RemoteActionFakeBackend()
        let projects = RemoteActionFakeProjects()
        let recorder = RemoteActionFeedbackRecorder()
        let projectA = projects.project(url: repoA)
        let projectB = projects.project(url: repoB)
        projects.currentProject = projectA
        let coordinator = WorktreeRemoteActionCoordinator(
            backend: backend,
            projects: projects,
            presentToast: { title, message in
                recorder.toasts.append((title, message))
            },
            requestConflictResolution: {
                recorder.conflictRequests += 1
            },
            localize: { $0 },
            successDisplayDuration: successDisplayDuration
        )
        return Harness(
            backend: backend,
            projects: projects,
            recorder: recorder,
            coordinator: coordinator,
            projectA: projectA,
            projectB: projectB
        )
    }

    // MARK: - 核心回归：切项目后只看新项目的状态

    @Test("切换到另一个项目后，新项目不继承旧项目的 loading 状态")
    func switchingProjectsDoesNotLeakBusyState() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }
        #expect(h.coordinator.state(for: repoA).isBusy)
        #expect(h.coordinator.state(for: repoA).operation == .synchronize)

        h.projects.selectProject(id: h.projectB.id)

        let stateB = h.coordinator.state(for: repoB)
        #expect(stateB == WorktreeRemoteActionState())
        #expect(!stateB.isBusy)
        #expect(stateB.operation == nil)
        #expect(stateB.progress == nil)
        #expect(stateB.reservedWidth == nil)
        // B 的按钮应显示 B 自己的 badge，且可点击。
        #expect(
            WorktreeActionButtonStateResolver.resolve(
                isLoading: false,
                isRemoteBusy: stateB.isBusy,
                showsSuccess: stateB.showsSuccess,
                badge: "↑2",
                mode: .synchronize
            ) == .badge("↑2")
        )
        #expect(
            !WorktreeActionButtonStateResolver.isDisabled(
                isLoading: false,
                isRemoteBusy: stateB.isBusy,
                showsSuccess: stateB.showsSuccess
            )
        )
        // A 的操作仍在 A 自己的状态里。
        #expect(h.coordinator.state(for: repoA).isBusy)

        gate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    @Test("旧项目的进度更新不会写进当前项目的状态")
    func progressFromBackgroundProjectDoesNotLeak() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }
        h.projects.selectProject(id: h.projectB.id)

        gate.emit(GitSyncProgress(stage: .fetching, fractionCompleted: 0.4))
        await RemoteActionTestWait.until {
            h.coordinator.state(for: repoA).progress?.fractionCompleted == 0.4
        }

        #expect(h.coordinator.state(for: repoA).progress?.fractionCompleted == 0.4)
        #expect(h.coordinator.state(for: repoB) == WorktreeRemoteActionState())
        let stateB = h.coordinator.state(for: repoB)
        #expect(
            WorktreeRemoteActionStatusFormatter.activityText(
                for: stateB,
                localize: { $0 }
            ) == nil
        )
        #expect(
            WorktreeRemoteActionStatusFormatter.activityText(
                for: h.coordinator.state(for: repoA),
                localize: { $0 }
            ) == "Downloading · 40%"
        )

        gate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    @Test("旧项目在后台成功后，当前项目状态与反馈完全不受影响")
    func backgroundSuccessDoesNotAffectCurrentProject() async {
        let h = makeHarness(successDisplayDuration: 0.5)
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }
        h.projects.selectProject(id: h.projectB.id)

        gate.release()
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        let completion = h.coordinator.lastCompletion
        #expect(completion?.repository.standardizedFileURL == repoA.standardizedFileURL)
        #expect(completion?.succeeded == true)
        #expect(h.coordinator.state(for: repoA).isBusy == false)
        #expect(h.coordinator.state(for: repoA).showsSuccess == true)
        #expect(h.coordinator.state(for: repoB) == WorktreeRemoteActionState())
        #expect(h.recorder.toasts.isEmpty)
        #expect(h.recorder.conflictRequests == 0)
        #expect(h.projects.dataChangedCount == 0)
    }

    @Test("当前项目同步成功后通知仓库数据变化，让未推送标记立即刷新")
    func currentProjectSuccessNotifiesDataChanged() async {
        let h = makeHarness(successDisplayDuration: 0.5)

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.coordinator.lastCompletion?.succeeded == true)
        #expect(h.projects.dataChangedCount == 1)
    }

    @Test("当前项目发布成功后同样通知仓库数据变化")
    func currentProjectPublishSuccessNotifiesDataChanged() async {
        let h = makeHarness(successDisplayDuration: 0.5)

        h.coordinator.startPublish(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.coordinator.lastCompletion?.succeeded == true)
        #expect(h.projects.dataChangedCount == 1)
    }

    // MARK: - 主操作冲突预检（后台执行）

    @Test("主操作预检无冲突且存在上游时发起同步")
    func primaryActionStartsSynchronizeWhenNoConflict() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.performPrimaryAction(in: repoA, hasUpstream: true, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }

        #expect(h.backend.synchronizeCalls.count == 1)
        #expect(h.backend.publishCalls.isEmpty)
        #expect(h.coordinator.state(for: repoA).operation == .synchronize)
        #expect(h.coordinator.state(for: repoA).reservedWidth == 96)

        gate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    @Test("主操作预检无冲突且无上游时发起发布")
    func primaryActionStartsPublishWhenNoUpstream() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.publishHandler = { _, _, _, _, progress in try gate.enter(progress: progress) }

        h.coordinator.performPrimaryAction(in: repoA, hasUpstream: false, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }

        #expect(h.backend.publishCalls.count == 1)
        #expect(h.backend.synchronizeCalls.isEmpty)
        #expect(h.coordinator.state(for: repoA).operation == .publish)

        gate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    @Test("主操作预检发现冲突时请求冲突解决且不发起同步")
    func primaryActionDetectsConflictWithoutStartingOperation() async {
        let h = makeHarness()
        h.backend.hasConflictOperation = true

        h.coordinator.performPrimaryAction(in: repoA, hasUpstream: true, reservedWidth: 96)
        await RemoteActionTestWait.until { h.recorder.conflictRequests == 1 }

        #expect(h.recorder.conflictRequests == 1)
        #expect(h.backend.synchronizeCalls.isEmpty)
        #expect(h.backend.publishCalls.isEmpty)
        #expect(h.coordinator.state(for: repoA) == WorktreeRemoteActionState())
        #expect(h.projects.dataChangedCount == 1)
    }

    @Test("主操作冲突检查在后台进行，期间切到其他项目不会弹错面板")
    func primaryActionConflictCheckDoesNotLeakAcrossProjects() async {
        let h = makeHarness()
        let gate = SuspendedConflictCheck()
        h.backend.conflictCheckHandler = { _ in gate.check() }

        h.coordinator.performPrimaryAction(in: repoA, hasUpstream: true, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.started }
        h.projects.selectProject(id: h.projectB.id)

        gate.release(true)
        try? await Task.sleep(nanoseconds: 30_000_000)

        #expect(h.recorder.conflictRequests == 0)
        #expect(h.backend.synchronizeCalls.isEmpty)
        #expect(h.projects.dataChangedCount == 0)

        h.projects.selectProject(id: h.projectA.id)

        #expect(h.recorder.conflictRequests == 1)
        #expect(h.projects.dataChangedCount == 0)
    }

    @Test("冲突预检进行中重复点击被忽略")
    func duplicatePrimaryActionWhileCheckingConflictIsIgnored() async {
        let h = makeHarness()
        let gate = SuspendedConflictCheck()
        h.backend.conflictCheckHandler = { _ in gate.check() }
        let operationGate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try operationGate.enter(progress: progress) }

        h.coordinator.performPrimaryAction(in: repoA, hasUpstream: true, reservedWidth: 96)
        h.coordinator.performPrimaryAction(in: repoA, hasUpstream: true, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.started }

        gate.release(false)
        await RemoteActionTestWait.until { operationGate.hasStarted }

        #expect(gate.calls == 1)
        #expect(h.backend.synchronizeCalls.count == 1)

        operationGate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    // MARK: - 失败与冲突展示

    @Test("当前项目的同步失败立即弹出 Toast")
    func currentProjectFailurePresentsToastImmediately() async {
        let h = makeHarness()
        h.backend.syncHandler = { _, _ in
            throw GitRemoteOperation.SyncError(step: .fetch, message: "network down")
        }

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.coordinator.lastCompletion?.succeeded == false)
        #expect(h.coordinator.state(for: repoA) == WorktreeRemoteActionState())
        #expect(h.recorder.toasts.count == 1)
        #expect(h.recorder.toasts.first?.title == "Fetch failed")
        #expect(h.recorder.toasts.first?.message == "network down")
        #expect(h.recorder.conflictRequests == 0)
    }

    @Test("同步各阶段错误映射到对应标题")
    func syncErrorStepTitles() async {
        let cases: [(GitRemoteOperation.SyncStep, String)] = [
            (.fetch, "Fetch failed"),
            (.merge, "Merge failed"),
            (.push, "Push failed"),
        ]

        for (step, expectedTitle) in cases {
            let h = makeHarness()
            h.backend.syncHandler = { _, _ in
                throw GitRemoteOperation.SyncError(step: step, message: "step failed")
            }

            h.coordinator.startSynchronize(in: repoA)
            await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

            #expect(h.recorder.toasts.count == 1)
            #expect(h.recorder.toasts.first?.title == expectedTitle)
            #expect(h.recorder.toasts.first?.message == "step failed")
        }
    }

    @Test("旧项目在后台失败时不打扰当前项目，切回旧项目才展示失败")
    func backgroundFailureIsDeferredUntilProjectIsCurrent() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }
        h.projects.selectProject(id: h.projectB.id)

        gate.release(.failure(NSError(
            domain: "test",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "boom"]
        )))
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.recorder.toasts.isEmpty)
        #expect(h.coordinator.state(for: repoB) == WorktreeRemoteActionState())
        #expect(h.coordinator.state(for: repoA) == WorktreeRemoteActionState())

        h.projects.selectProject(id: h.projectA.id)

        #expect(h.recorder.toasts.count == 1)
        #expect(h.recorder.toasts.first?.title == "Sync failed")
        #expect(h.recorder.toasts.first?.message.contains("boom") == true)

        // 再次切换不会重复展示已经消费过的失败。
        h.projects.selectProject(id: h.projectB.id)
        h.projects.selectProject(id: h.projectA.id)
        #expect(h.recorder.toasts.count == 1)
    }

    @Test("旧项目后台发生 merge 冲突时，切回该项目的瞬间请求冲突解决")
    func backgroundMergeConflictRequestsResolutionOnReturn() async {
        let h = makeHarness()
        h.backend.hasConflictOperation = true
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { gate.hasStarted }
        h.projects.selectProject(id: h.projectB.id)

        gate.release(.failure(GitRemoteOperation.SyncError(step: .merge, message: "conflict")))
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.recorder.conflictRequests == 0)
        #expect(h.recorder.toasts.isEmpty)

        h.projects.selectProject(id: h.projectA.id)

        #expect(h.recorder.conflictRequests == 1)
        #expect(h.recorder.toasts.isEmpty)
    }

    @Test("当前项目 merge 冲突直接请求冲突解决且不弹 Toast")
    func currentProjectMergeConflictRequestsResolution() async {
        let h = makeHarness()
        h.backend.hasConflictOperation = true
        h.backend.syncHandler = { _, _ in
            throw GitRemoteOperation.SyncError(step: .merge, message: "conflict")
        }

        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.recorder.conflictRequests == 1)
        #expect(h.recorder.toasts.isEmpty)
    }

    // MARK: - 并发与操作隔离

    @Test("同一项目操作进行中时忽略重复启动")
    func duplicateStartIsIgnoredWhileBusy() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { gate.hasStarted }
        h.coordinator.startSynchronize(in: repoA)
        h.coordinator.startPublish(in: repoA)
        try? await Task.sleep(nanoseconds: 30_000_000)

        #expect(h.backend.synchronizeCalls.count == 1)
        #expect(h.backend.publishCalls.isEmpty)
        #expect(h.coordinator.state(for: repoA).operation == .synchronize)

        gate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    @Test("不同项目的远程操作可并行进行且进度、完成互不干扰")
    func operationsOnDifferentProjectsAreIndependent() async {
        let h = makeHarness(successDisplayDuration: 0.5)
        let gateA = SuspendedRemoteOperation()
        let gateB = SuspendedRemoteOperation()
        let normalizedA = repoA.standardizedFileURL
        let normalizedB = repoB.standardizedFileURL
        h.backend.syncHandler = { url, progress in
            if url.standardizedFileURL == normalizedA {
                try gateA.enter(progress: progress)
            } else {
                try gateB.enter(progress: progress)
            }
        }

        h.coordinator.startSynchronize(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { gateA.hasStarted }

        h.projects.selectProject(id: h.projectB.id)
        h.coordinator.startSynchronize(in: repoB, reservedWidth: 58)
        await RemoteActionTestWait.until { gateB.hasStarted }

        #expect(h.coordinator.state(for: repoA).operation == .synchronize)
        #expect(h.coordinator.state(for: repoB).operation == .synchronize)
        #expect(h.coordinator.state(for: repoA).reservedWidth == 96)
        #expect(h.coordinator.state(for: repoB).reservedWidth == 58)

        gateA.emit(GitSyncProgress(stage: .fetching, fractionCompleted: 0.2))
        gateB.emit(GitSyncProgress(stage: .fetching, fractionCompleted: 0.8))
        await RemoteActionTestWait.until {
            h.coordinator.state(for: repoA).progress?.fractionCompleted == 0.2
                && h.coordinator.state(for: repoB).progress?.fractionCompleted == 0.8
        }

        #expect(h.coordinator.state(for: repoA).progress?.fractionCompleted == 0.2)
        #expect(h.coordinator.state(for: repoB).progress?.fractionCompleted == 0.8)

        gateB.release()
        await RemoteActionTestWait.until { h.coordinator.lastCompletion?.repository.standardizedFileURL == normalizedB }

        #expect(h.coordinator.state(for: repoB).isBusy == false)
        #expect(h.coordinator.state(for: repoB).showsSuccess == true)
        #expect(h.coordinator.state(for: repoA).isBusy == true)
        #expect(h.coordinator.state(for: repoA).progress?.fractionCompleted == 0.2)
        #expect(h.coordinator.state(for: repoA).reservedWidth == 96)

        gateA.release()
        await RemoteActionTestWait.until { h.coordinator.lastCompletion?.repository.standardizedFileURL == normalizedA }

        #expect(h.coordinator.state(for: repoA).isBusy == false)
        #expect(h.coordinator.state(for: repoA).reservedWidth == nil)
    }

    @Test("启动新操作会清除旧的成功反馈")
    func newOperationClearsSuccessFeedback() async {
        let h = makeHarness(successDisplayDuration: 10)
        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { h.coordinator.state(for: repoA).showsSuccess }

        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }
        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { gate.hasStarted }

        let state = h.coordinator.state(for: repoA)
        #expect(state.operation == .synchronize)
        #expect(state.showsSuccess == false)

        gate.release()
        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).isBusy }
    }

    // MARK: - Publish

    @Test("publish 使用当前分支并优先 origin remote")
    func publishUsesCurrentBranchAndOriginRemote() async {
        let h = makeHarness()
        h.backend.currentBranch = "feature/remote-isolation"
        h.backend.remotes = [
            GitRemoteSummary(name: "backup", url: "git@example.com:backup/repo.git"),
            GitRemoteSummary(name: "origin", url: "git@example.com:demo/repo.git"),
        ]
        let gate = SuspendedRemoteOperation()
        h.backend.publishHandler = { _, _, _, _, progress in try gate.enter(progress: progress) }

        h.coordinator.startPublish(in: repoA, reservedWidth: 96)
        await RemoteActionTestWait.until { gate.hasStarted }

        #expect(h.coordinator.state(for: repoA).operation == .publish)
        #expect(h.backend.publishCalls.count == 1)
        let call = h.backend.publishCalls.first
        #expect(call?.localBranch == "feature/remote-isolation")
        #expect(call?.remote == "origin")
        #expect(call?.remoteBranch == "feature/remote-isolation")
        #expect(call?.repository.standardizedFileURL == repoA.standardizedFileURL)

        gate.emit(GitSyncProgress(stage: .pushing, fractionCompleted: 0.5))
        await RemoteActionTestWait.until { h.coordinator.state(for: repoA).progress != nil }
        #expect(
            WorktreeRemoteActionStatusFormatter.activityText(
                for: h.coordinator.state(for: repoA),
                localize: { $0 }
            ) == "Uploading · 50%"
        )

        gate.release()
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }
        #expect(h.coordinator.lastCompletion?.succeeded == true)
    }

    @Test("publish 没有本地分支时不调用后端并弹出 Push failed")
    func publishWithoutBranchFails() async {
        let h = makeHarness()
        h.backend.currentBranch = nil

        h.coordinator.startPublish(in: repoA)
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.backend.publishCalls.isEmpty)
        #expect(h.recorder.toasts.count == 1)
        #expect(h.recorder.toasts.first?.title == "Push failed")
        #expect(h.coordinator.state(for: repoA) == WorktreeRemoteActionState())
    }

    @Test("publish 没有 remote 时不调用后端并弹出 Push failed")
    func publishWithoutRemoteFails() async {
        let h = makeHarness()
        h.backend.remotes = []

        h.coordinator.startPublish(in: repoA)
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        #expect(h.backend.publishCalls.isEmpty)
        #expect(h.recorder.toasts.count == 1)
        #expect(h.recorder.toasts.first?.title == "Push failed")
    }

    // MARK: - 成功反馈与生命周期

    @Test("成功反馈会定时清除并回到空闲状态")
    func successFeedbackExpires() async {
        let h = makeHarness(successDisplayDuration: 0.08)

        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { h.coordinator.state(for: repoA).showsSuccess }

        #expect(h.coordinator.state(for: repoA).showsSuccess == true)
        #expect(h.coordinator.state(for: repoA).isBusy == false)

        await RemoteActionTestWait.until { !h.coordinator.state(for: repoA).showsSuccess }

        #expect(h.coordinator.state(for: repoA) == WorktreeRemoteActionState())
    }

    @Test("shutdown 后不再响应项目切换展示挂起的失败")
    func shutdownCancelsProjectObservation() async {
        let h = makeHarness()
        let gate = SuspendedRemoteOperation()
        h.backend.syncHandler = { _, progress in try gate.enter(progress: progress) }

        h.coordinator.startSynchronize(in: repoA)
        await RemoteActionTestWait.until { gate.hasStarted }
        h.projects.selectProject(id: h.projectB.id)

        gate.release(.failure(NSError(domain: "test", code: 1)))
        await RemoteActionTestWait.until { h.coordinator.lastCompletion != nil }

        h.coordinator.shutdown()
        h.projects.selectProject(id: h.projectA.id)

        #expect(h.recorder.toasts.isEmpty)
    }
}
