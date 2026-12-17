import CoreGraphics
import Foundation
import KitGit
import Testing
@testable import PluginWorktreeStatus

@Suite("WorktreeRemoteAction 展示解析")
struct WorktreeRemoteActionPresentationTests {

    // MARK: - 活动文案

    @Test("空闲状态没有活动文案与进度文案")
    func idleStateHasNoActivityOrProgress() {
        let state = WorktreeRemoteActionState()
        #expect(WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 }) == nil)
        #expect(WorktreeRemoteActionStatusFormatter.progressText(for: state) == nil)
    }

    @Test("同步与发布在尚无进度时显示各自阶段标题")
    func operationWithoutProgressShowsStageTitle() {
        var state = WorktreeRemoteActionState()
        state.operation = .synchronize
        #expect(WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 }) == "Synchronizing")

        state.operation = .publish
        #expect(WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 }) == "Pushing")
    }

    @Test("进度事件决定活动文案与百分比")
    func progressDrivesActivityAndPercentText() {
        var state = WorktreeRemoteActionState()
        state.operation = .synchronize

        state.progress = GitSyncProgress(stage: .fetching, fractionCompleted: 0.456)
        #expect(
            WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 })
                == "Downloading · 46%"
        )
        #expect(WorktreeRemoteActionStatusFormatter.progressText(for: state) == "46%")

        state.progress = GitSyncProgress(stage: .integrating)
        #expect(
            WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 })
                == "Applying updates"
        )
        #expect(WorktreeRemoteActionStatusFormatter.progressText(for: state) == nil)

        state.progress = GitSyncProgress(stage: .pushing, fractionCompleted: 1)
        #expect(
            WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 })
                == "Uploading · 100%"
        )
        #expect(WorktreeRemoteActionStatusFormatter.progressText(for: state) == "100%")
    }

    @Test("有传输速率时把速率追加到活动文案")
    func activityTextIncludesTransferRate() {
        var state = WorktreeRemoteActionState()
        state.operation = .synchronize
        state.progress = GitSyncProgress(
            stage: .fetching,
            fractionCompleted: 0.5,
            bytesPerSecond: 4 * 1024 * 1024
        )

        let text = WorktreeRemoteActionStatusFormatter.activityText(for: state, localize: { $0 })
        #expect(text?.hasPrefix("Downloading · 50% · ") == true)
        #expect(text?.hasSuffix("/s") == true)
    }

    @Test("本地化闭包被用于阶段文案")
    func localizationClosureIsUsed() {
        var state = WorktreeRemoteActionState()
        state.operation = .synchronize
        state.progress = GitSyncProgress(stage: .fetching, fractionCompleted: 0.5)

        let text = WorktreeRemoteActionStatusFormatter.activityText(
            for: state,
            localize: { "[\($0)]" }
        )
        #expect(text == "[Downloading] · 50%")
    }

    // MARK: - 按钮状态解析

    @Test("空闲且有 badge 时显示 badge，无 badge 时显示主操作图标")
    func idleButtonShowsBadgeOrAction() {
        #expect(
            WorktreeActionButtonStateResolver.resolve(
                isLoading: false,
                isRemoteBusy: false,
                showsSuccess: false,
                badge: "↑2 ↓1",
                mode: .synchronize
            ) == .badge("↑2 ↓1")
        )
        #expect(
            WorktreeActionButtonStateResolver.resolve(
                isLoading: false,
                isRemoteBusy: false,
                showsSuccess: false,
                badge: nil,
                mode: .publish
            ) == .action(.publish)
        )
    }

    @Test("加载中或远程操作进行中时显示 loading")
    func loadingOrRemoteBusyShowsLoader() {
        #expect(
            WorktreeActionButtonStateResolver.resolve(
                isLoading: true,
                isRemoteBusy: false,
                showsSuccess: false,
                badge: "↑2",
                mode: .synchronize
            ) == .loading
        )
        #expect(
            WorktreeActionButtonStateResolver.resolve(
                isLoading: false,
                isRemoteBusy: true,
                showsSuccess: false,
                badge: "↑2",
                mode: .synchronize
            ) == .loading
        )
    }

    @Test("成功反馈优先于 badge 与 loading")
    func successFeedbackTakesPriority() {
        #expect(
            WorktreeActionButtonStateResolver.resolve(
                isLoading: false,
                isRemoteBusy: false,
                showsSuccess: true,
                badge: "↑2",
                mode: .synchronize
            ) == .success
        )
    }

    @Test("loading、远程操作进行中或成功反馈期间按钮禁用")
    func disabledRules() {
        #expect(
            WorktreeActionButtonStateResolver.isDisabled(
                isLoading: false,
                isRemoteBusy: false,
                showsSuccess: false
            ) == false
        )
        #expect(
            WorktreeActionButtonStateResolver.isDisabled(
                isLoading: true,
                isRemoteBusy: false,
                showsSuccess: false
            )
        )
        #expect(
            WorktreeActionButtonStateResolver.isDisabled(
                isLoading: false,
                isRemoteBusy: true,
                showsSuccess: false
            )
        )
        #expect(
            WorktreeActionButtonStateResolver.isDisabled(
                isLoading: false,
                isRemoteBusy: false,
                showsSuccess: true
            )
        )
    }
}
