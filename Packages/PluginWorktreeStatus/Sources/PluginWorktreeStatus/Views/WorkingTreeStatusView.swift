import KitGit
import LumiUI
import ProviderGitRepositoryWatch
import ProviderGit
import ProviderGitConflictResolver
import ProviderProjects
import ProviderToast
import SwiftUI

private func loc(_ key: String) -> String {
    WorktreeStatusLocalization.string(key, bundle: .module)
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

/// The two intentional actions represented by the compact rail control.
/// Keeping this mapping separate from the view makes the button's visual state
/// deterministic and easy to cover without reaching into SwiftUI state.
enum WorktreeStatusActionMode: Equatable {
    case publish
    case synchronize

    static func resolve(hasUpstream: Bool) -> Self {
        hasUpstream ? .synchronize : .publish
    }
}

enum WorktreeSyncBadgeFormatter {
    static func text(ahead: Int, behind: Int, hasUpstream: Bool) -> String? {
        guard hasUpstream else { return nil }
        if ahead > 0, behind > 0 {
            return "↑\(ahead) ↓\(behind)"
        }
        if ahead > 0 {
            return "↑\(ahead)"
        }
        if behind > 0 {
            return "↓\(behind)"
        }
        return nil
    }
}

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

/// 工作区状态 Rail 区块视图：复刻旧版 GitOK 的 commit 列表顶部状态头。
///
/// 视觉：72pt 高，左侧两行文字（标题+副标题），右侧主题色 Branch Pulse 按钮
/// （显示 ↑/↓ 计数，点击执行 fetch/pull/push 主操作）。
///
/// 功能：未提交更改计数、未推送/未拉取计数、远程跟踪状态、
/// fetch/pull/push 操作、活动状态显示。点击状态区域时清除当前选中
/// commit（`projects.clearCommitSelection()`），触发详情区展示工作区变动文件。
///
/// 选中态（对齐旧版 WorkingStateSummaryView）：未选中任何 commit 时工作区
/// 处于选中态，背景高亮（`theme.appListRowSelectedBackground` + 主色描边）；
/// 用户点选 commit 行后取消选中，背景恢复 `theme.surface`。
struct WorkingTreeStatusView: View {
    let projects: any ProjectProviding
    let git: any GitProviding
    let gitWatch: (any GitRepositoryWatching)?
    let toast: (any ToastProviding)?
    let requestConflictResolution: @MainActor () -> Void
    @LumiTheme private var theme
    @LumiMotionPreferenceReader private var motionPreference
    @StateObject private var projectObservation: ProjectObservationModel
    @StateObject private var gitWatchObservation: GitRepositoryWatchObservationModel

    // 工作区状态
    @State private var changeCount: Int = 0
    @State private var isClean: Bool = true
    @State private var branch: String?

    // 远程跟踪状态
    @State private var trackingStatus = GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)

    // 活动状态
    @State private var activityStatus: String?
    @State private var isSynchronizing = false
    @State private var isPushing = false
    @State private var syncProgress: GitSyncProgress?
    @State private var actionFeedback: WorktreeActionFeedback = .idle
    @State private var reservedActionButtonWidth: CGFloat?

    @State private var loadedProjectURL: URL?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var loadToken = 0
    @State private var statusCancellation: GitProcessCancellation?
    @State private var reloadRequestedWhileLoading = false

    init(
        projects: any ProjectProviding,
        git: any GitProviding,
        gitWatch: (any GitRepositoryWatching)? = nil,
        toast: (any ToastProviding)? = nil,
        requestConflictResolution: @escaping @MainActor () -> Void = {}
    ) {
        self.projects = projects
        self.git = git
        self.gitWatch = gitWatch
        self.toast = toast
        self.requestConflictResolution = requestConflictResolution
        _projectObservation = StateObject(wrappedValue: ProjectObservationModel(projects: projects))
        _gitWatchObservation = StateObject(wrappedValue: GitRepositoryWatchObservationModel(gitWatch: gitWatch))
    }

    var body: some View {
        Group {
            if let project = projects.currentProject,
               FileManager.default.fileExists(atPath: project.url.path) {
                summaryRow
            }
        }
        .onReceive(projectObservation.$lastEvent) { event in
            guard let event else { return }
            if let url = projects.currentProject?.url {
                git.invalidateWorktreeSnapshot(in: url)
            }
            if case .dataChanged = event {
                reloadIfNeeded(force: true)
            } else {
                reloadIfNeeded()
            }
        }
        .onReceive(gitWatchObservation.$lastEvent) { event in
            guard event != nil else { return }
            if let url = projects.currentProject?.url {
                git.invalidateWorktreeSnapshot(in: url)
            }
            // 仓库或工作区变化 → 强制刷新工作区状态；后台刷新不切换 loading UI。
            reloadIfNeeded(force: true)
        }
        .onAppear { reloadIfNeeded() }
        .onDisappear {
            loadToken &+= 1
            statusCancellation?.cancel()
            statusCancellation = nil
        }
    }

    // MARK: - Summary Row (复刻旧版 WorkingStateSummaryView，72pt 高)

    /// 工作区是否处于选中态（对齐旧版 `isWorkingStateSelected`）：
    /// 当前项目下未选中任何 commit 即视为选中工作区。
    private var isSelected: Bool {
        projects.currentCommit == nil
    }

    private var summaryRow: some View {
        HStack(spacing: 14) {
            statusText
            Spacer(minLength: 8)
            syncButton
        }
        .padding(.horizontal, 16)
        .frame(height: 72)
        .frame(maxWidth: .infinity)
        .background {
            // 选中态背景高亮（与 commit 行 AppListRow 选中样式一致）。
            if isSelected {
                theme.appListRowSelectedBackground
            } else {
                theme.surface
            }
        }
        .overlay {
            if isSelected {
                Rectangle()
                    .stroke(theme.primary.opacity(0.3), lineWidth: 1)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            // 点击工作区状态条 → 清除当前选中 commit，触发详情区展示工作区变动文件。
            projects.clearCommitSelection()
        }
    }

    // MARK: - Status Text (左侧两行文字)

    private var statusText: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(statusTitle)
                .font(DesignTokens.Typography.body.weight(.semibold))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .animation(
                    LumiMotion.enabled(.easeInOut(duration: 0.22), preference: motionPreference),
                    value: statusTitle
                )

            Text(statusSubtitle)
                .font(DesignTokens.Typography.caption1.weight(.medium))
                .foregroundStyle(theme.textSecondary)
                .lineLimit(1)
                .animation(
                    LumiMotion.enabled(.easeInOut(duration: 0.22), preference: motionPreference),
                    value: statusSubtitle
                )
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var statusTitle: String {
        if isLoading {
            return loc("Loading")
        }
        if let activityStatus {
            return activityStatus
        }
        if loadError != nil {
            return loc("Unable to Load Git Status")
        }
        if isClean {
            return loc("Working Tree Clean")
        } else {
            return loc("Changes Pending")
        }
    }

    private var statusSubtitle: String {
        if isLoading {
            return ""
        }
        if let loadError {
            return loadError
        }
        if !isClean {
            return String(format: loc("(%lld) Uncommitted"), changeCount)
        }
        if trackingStatus.hasUpstream, trackingStatus.behind > 0 {
            return String(format: loc("%lld remote commits available to pull"), trackingStatus.behind)
        }
        return loc("All Changes Committed")
    }

    // MARK: - Sync Button (右侧蓝色同步按钮，复刻旧版 WorkspaceSyncButton)

    @ViewBuilder
    private var syncButton: some View {
        WorktreeActionButton(
            mode: primaryActionMode,
            badge: syncBadgeText,
            isLoading: isLoading,
            activity: activityStatus,
            progressText: syncProgressText,
            showsSuccess: actionFeedback == .success,
            reservedWidth: reservedActionButtonWidth,
            action: performPrimaryAction
        )
        .disabled(isSynchronizing || isPushing || isLoading || actionFeedback == .success)
        .help(primaryActionHelp)
    }

    private var primaryActionMode: WorktreeStatusActionMode {
        WorktreeStatusActionMode.resolve(hasUpstream: trackingStatus.hasUpstream)
    }

    private var primaryActionHelp: String {
        trackingStatus.hasUpstream ? loc("Synchronize with remote") : loc("Publish branch")
    }

    private var syncBadgeText: String? {
        WorktreeSyncBadgeFormatter.text(
            ahead: trackingStatus.ahead,
            behind: trackingStatus.behind,
            hasUpstream: trackingStatus.hasUpstream
        )
    }

    private func performPrimaryAction() {
        if let project = projects.currentProject,
           git.hasConflictOperation(in: project.url) {
            // 合并/Cherry-pick 已经在进行时，工作区按钮的语义应变成
            // “继续处理冲突”，不能再次发起同步。
            requestConflictResolution()
            reloadIfNeeded(force: true)
            return
        }
        if trackingStatus.hasUpstream {
            performSynchronize()
        } else {
            performPublish()
        }
    }

    // MARK: - Remote Operations

    private func performSynchronize() {
        guard let project = projects.currentProject else { return }
        beginRemoteAction()
        isSynchronizing = true
        activityStatus = loc("Synchronizing")
        syncProgress = nil
        let url = project.url

        // 远程传输进度由 libgit2 回调产生（在同步任务线程上），
        // 通过 AsyncStream 汇入 MainActor，避免每次回调都新建 Task。
        let (stream, continuation) = AsyncStream<GitSyncProgress>.makeStream()
        Task { @MainActor in
            for await progress in stream {
                syncProgress = progress
                activityStatus = activityLabel(for: progress)
            }
        }
        Task.detached(priority: .userInitiated) {
            let result = Result {
                try git.synchronize(in: url, onProgress: { continuation.yield($0) })
            }
            continuation.finish()
            await MainActor.run {
                isSynchronizing = false
                syncProgress = nil
                activityStatus = nil
                switch result {
                case .success:
                    showActionSuccess()
                    reloadIfNeeded(force: true)
                case let .failure(error):
                    reservedActionButtonWidth = nil
                    presentSyncFailure(error: error, repository: url)
                }
            }
        }
    }

    /// 首次推送不能调用裸 `git push`：没有 upstream 时 Git 会直接失败。
    /// 这里通过稳定的 Git Provider 发布当前分支，并同时设置 upstream。
    private func performPublish() {
        guard let project = projects.currentProject else { return }
        beginRemoteAction()
        isPushing = true
        activityStatus = loc("Pushing")
        syncProgress = nil
        let url = project.url

        let (stream, continuation) = AsyncStream<GitSyncProgress>.makeStream()
        Task { @MainActor in
            for await progress in stream {
                syncProgress = progress
                activityStatus = activityLabel(for: progress)
            }
        }
        Task.detached(priority: .userInitiated) {
            let result = Result<Void, Error> {
                guard let branch = git.currentBranch(in: url) else {
                    throw WorktreeStatusPublishError.noCurrentBranch
                }

                let remotes = git.listRemotes(in: url)
                let remote = remotes
                    .first(where: { $0.name == "origin" })
                    ?? remotes.first
                guard let remote else {
                    throw WorktreeStatusPublishError.noRemote
                }

                try git.publishBranch(
                    localBranch: branch,
                    remote: remote.name,
                    remoteBranch: branch,
                    in: url,
                    onProgress: { continuation.yield($0) }
                )
            }
            continuation.finish()
            await MainActor.run {
                isPushing = false
                syncProgress = nil
                activityStatus = nil
                switch result {
                case .success:
                    showActionSuccess()
                    reloadIfNeeded(force: true)
                case let .failure(error):
                    reservedActionButtonWidth = nil
                    presentSyncFailure(
                        operation: loc("Push failed"),
                        message: error.localizedDescription
                    )
                }
            }
        }
    }

    private func beginRemoteAction() {
        actionFeedback = .idle
        // 预留进度展示宽度（orbit loader + "100%"），避免传输中途按钮宽度跳动。
        reservedActionButtonWidth = max(
            WorktreeActionButton.width(for: syncBadgeText),
            WorktreeActionButton.progressWidth
        )
    }

    /// 远程传输阶段的活动标题，如 "Downloading · 45% · 4.2 MB/s"。
    private func activityLabel(for progress: GitSyncProgress) -> String {
        let base: String
        switch progress.stage {
        case .fetching: base = loc("Downloading")
        case .integrating: base = loc("Applying updates")
        case .pushing: base = loc("Uploading")
        }
        var parts = [base]
        if let fraction = progress.fractionCompleted {
            parts.append("\(Int((fraction * 100).rounded()))%")
        }
        if let rate = progress.bytesPerSecond {
            parts.append(byteRateText(rate))
        }
        return parts.joined(separator: " · ")
    }

    private func byteRateText(_ bytesPerSecond: Double) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .memory
        return "\(formatter.string(fromByteCount: Int64(bytesPerSecond)))/s"
    }

    private var syncProgressText: String? {
        guard let fraction = syncProgress?.fractionCompleted else { return nil }
        return "\(Int((fraction * 100).rounded()))%"
    }

    private func showActionSuccess() {
        actionFeedback = .success
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            actionFeedback = .idle
            reservedActionButtonWidth = nil
        }
    }

    /// 同步失败进入公共 Toast 提供者的持久化错误面板，避免普通 Toast
    /// 自动消失或截断关键信息。
    @MainActor
    private func presentSyncFailure(error: Error, repository: URL) {
        let operation: String
        let message: String
        if let syncError = error as? GitRemoteOperation.SyncError {
            // Merge 冲突由 GitConflictResolverPlugin 接管并自动打开冲突面板；
            // 不再叠加阻断层，避免把可操作的冲突解决 UI 盖住。
            if case .merge = syncError.step,
               git.hasConflictOperation(in: repository) {
                reloadIfNeeded(force: true)
                requestConflictResolution()
                return
            }
            operation = loc(syncError.step.localizationKey)
            message = syncError.message
        } else {
            operation = loc("Sync failed")
            message = error.localizedDescription
        }
        presentSyncFailure(operation: operation, message: message)
    }

    @MainActor
    private func presentSyncFailure(operation: String, message: String) {
        toast?.presentError(title: operation, message: message)
        reloadIfNeeded(force: true)
    }

    // MARK: - Loading

    /// 项目变化时重新加载工作区状态和远程跟踪状态；force 为 true 时强制刷新。
    private func reloadIfNeeded(force: Bool = false) {
        guard let project = projects.currentProject else {
            loadToken &+= 1
            statusCancellation?.cancel()
            statusCancellation = nil
            reloadRequestedWhileLoading = false
            loadedProjectURL = nil
            isClean = true
            changeCount = 0
            branch = nil
            trackingStatus = GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
            isLoading = false
            return
        }
        let projectChanged = loadedProjectURL != project.url
        if !projectChanged, !force { return }
        if !projectChanged, force, statusCancellation != nil {
            // Coalesce watcher events instead of repeatedly cancelling the
            // same-project read and starving it under continuous file writes.
            reloadRequestedWhileLoading = true
            return
        }

        loadToken &+= 1
        let token = loadToken
        statusCancellation?.cancel()
        statusCancellation = nil
        loadedProjectURL = project.url
        loadError = nil
        let cachedSnapshot = projectChanged
            ? git.cachedWorktreeSnapshot(in: project.url)
            : nil
        if projectChanged {
            reloadRequestedWhileLoading = false
            // Never present the previous project's snapshot while the new
            // project's first read is in flight.
            if let cachedSnapshot {
                isClean = cachedSnapshot.status.isClean
                changeCount = cachedSnapshot.status.changeCount
                branch = cachedSnapshot.status.branch
            } else {
                isClean = true
                changeCount = 0
                branch = nil
            }
            trackingStatus = GitRefReader.RemoteTrackingStatus(
                ahead: 0,
                behind: 0,
                hasUpstream: false
            )
        }
        // 只有首次加载或切换项目时才显示 loading。监听器触发的后台刷新
        // 保留当前按钮内容，避免每次文件事件都闪成 loading 动画。
        if projectChanged {
            isLoading = cachedSnapshot == nil
        }

        let url = project.url
        guard FileManager.default.fileExists(atPath: url.path) else {
            isLoading = false
            isClean = false
            changeCount = 0
            branch = nil
            trackingStatus = GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
            return
        }
        let cancellation = GitProcessCancellation(forceKillAfter: 1)
        statusCancellation = cancellation

        // LibGit2 读取是同步调用；工作区状态属于后台刷新，使用 utility
        // 优先级避免它阻塞界面任务。
        Task.detached(priority: .utility) {
            let statusResult = Result {
                try git.loadWorktreeSnapshot(in: url, cancellation: cancellation).status
            }
            let tracking: GitRefReader.RemoteTrackingStatus
            if case .success = statusResult,
               !cancellation.isCancelled {
                tracking = git.remoteTrackingStatus(in: url, cancellation: cancellation)
            } else {
                tracking = GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)
            }
            await MainActor.run {
                guard token == loadToken, loadedProjectURL == url else { return }
                let shouldReload = reloadRequestedWhileLoading
                reloadRequestedWhileLoading = false
                statusCancellation = nil
                isLoading = false
                switch statusResult {
                case .success(let loaded):
                    isClean = loaded.isClean
                    changeCount = loaded.changeCount
                    branch = loaded.branch
                    loadError = nil
                case .failure(let error):
                    loadError = error.localizedDescription
                }
                trackingStatus = tracking
                if shouldReload {
                    reloadIfNeeded(force: true)
                }
            }
        }
    }
}

// MARK: - Branch Pulse Button

private enum WorktreeActionFeedback: Equatable {
    case idle
    case success
}

/// A compact, theme-aware primary action control for the worktree rail.
///
/// The button stays icon-only to fit the narrow rail. It expands only when a
/// remote delta badge is present. Its branch mark and orbit loader are drawn
/// locally instead of using the system button/progress treatment.
private struct WorktreeActionButton: View {
    let mode: WorktreeStatusActionMode
    let badge: String?
    let isLoading: Bool
    let activity: String?
    /// 远程传输进行中的百分比文本（如 "45%"）；nil 表示尚无可用进度。
    let progressText: String?
    let showsSuccess: Bool
    let reservedWidth: CGFloat?
    let action: () -> Void

    /// orbit loader + 三位数百分比的完整宽度，作为远程操作期间的按钮预留宽度。
    static let progressWidth: CGFloat = 96

    @LumiTheme private var theme
    @LumiMotionPreferenceReader private var motionPreference
    @State private var isHovered = false

    private var isBusy: Bool { activity != nil }

    private var contentState: WorktreeActionButtonContentState {
        if showsSuccess {
            return .success
        }
        if isLoading || isBusy {
            return .loading
        }
        if let badge {
            return .badge(badge)
        }
        return .action(mode)
    }

    var body: some View {
        Button(action: action) {
            buttonContent
            .foregroundStyle(actionColor)
            .padding(.horizontal, 10)
            // Keep the compact minimum width, but let the badge grow for
            // multi-digit ahead/behind counts instead of clipping its text.
            .frame(minWidth: buttonWidth)
            .frame(height: 34)
            .background(buttonBackground)
            .overlay(buttonBorder)
            .clipShape(Capsule())
            .shadow(
                color: actionColor.opacity(isHovered ? 0.18 : 0.10),
                radius: isHovered ? 7 : 3,
                y: 1
            )
            .scaleEffect(isHovered && motionPreference.allowsMotion ? 1.015 : 1)
        }
        .buttonStyle(.plain)
        .animation(
            LumiMotion.enabled(.easeInOut(duration: 0.22), preference: motionPreference),
            value: contentState
        )
        .animation(
            LumiMotion.enabled(.easeInOut(duration: 0.22), preference: motionPreference),
            value: buttonWidth
        )
        .appHover { hovering in
            LumiMotion.animate(
                LumiMotion.enabled(LumiMotion.hover, preference: motionPreference)
            ) {
                isHovered = hovering
            }
        }
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(badge ?? "")
    }

    private var buttonWidth: CGFloat {
        if isLoading || isBusy || showsSuccess {
            return reservedWidth ?? max(36, Self.width(for: badge))
        }
        return Self.width(for: badge)
    }

    static func width(for badge: String?) -> CGFloat {
        guard let badge else { return 36 }
        return badge.contains(" ") ? 82 : 58
    }

    /// The row uses `primary` for the selected workspace; the action uses the
    /// separate informational accent so remote work reads as a different
    /// visual layer.
    private var actionColor: Color {
        theme.info
    }

    @ViewBuilder
    private var buttonContent: some View {
        ZStack {
            switch contentState {
            case .success:
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .transition(contentTransition)
            case .loading:
                if let progressText {
                    HStack(spacing: 6) {
                        WorktreeOrbitLoader()
                        Text(progressText)
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .monospacedDigit()
                            .fixedSize()
                    }
                    .transition(contentTransition)
                } else {
                    WorktreeOrbitLoader()
                        .transition(contentTransition)
                }
            case .badge:
                badgeView
                    .transition(contentTransition)
            case .action:
                WorktreePrimaryActionIcon(mode: mode)
                    .transition(contentTransition)
            }
        }
        // The loader and action glyphs remain compact, while a badge such as
        // `↑100` must be allowed to use its intrinsic width.
        .frame(minWidth: 20, minHeight: 20)
    }

    private var contentTransition: AnyTransition {
        motionPreference.allowsMotion
            ? .opacity.combined(with: .scale(scale: 0.86))
            : .opacity
    }

    private var accessibilityTitle: String {
        if showsSuccess {
            return loc("Sync completed")
        }
        if isLoading && !isBusy {
            return loc("Loading")
        }
        if let activity {
            return activity
        }
        return mode == .publish ? loc("Publish branch") : loc("Synchronize with remote")
    }

    @ViewBuilder
    private var badgeView: some View {
        if let badge, !isLoading, !isBusy {
            if badge.hasPrefix("↑"), !badge.contains(" ") {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.up")
                    Text(String(badge.dropFirst()))
                }
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
            } else if badge.hasPrefix("↓"), !badge.contains(" ") {
                HStack(spacing: 3) {
                    Image(systemName: "arrow.down")
                    Text(String(badge.dropFirst()))
                }
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .fixedSize(horizontal: true, vertical: false)
            } else {
                Text(badge)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    private var buttonBackground: some View {
        Capsule(style: .continuous)
            .fill(actionColor.opacity(isHovered ? 0.18 : 0.11))
    }

    private var buttonBorder: some View {
        Capsule(style: .continuous)
            .stroke(actionColor.opacity(isHovered ? 0.34 : 0.18), lineWidth: 0.75)
    }
}

private enum WorktreeActionButtonContentState: Equatable {
    case loading
    case success
    case badge(String)
    case action(WorktreeStatusActionMode)
}

/// Large, immediately recognizable action glyph. Remote counts remain a
/// secondary badge so the direction itself is the visual protagonist.
private struct WorktreePrimaryActionIcon: View {
    let mode: WorktreeStatusActionMode

    var body: some View {
        Image(systemName: mode == .publish ? "arrow.up" : "arrow.triangle.2.circlepath")
            .font(.system(size: 19, weight: .bold))
        .frame(width: 20, height: 20)
    }
}

/// Theme-colored orbit loader. The center stays recognizable as a sync mark
/// while the outer sweep communicates that the remote operation is active.
private struct WorktreeOrbitLoader: View {
    @LumiTheme private var theme
    @LumiMotionPreferenceReader private var motionPreference
    @State private var rotation: Double = 0

    var body: some View {
        ZStack {
            Circle()
                .stroke(theme.info.opacity(0.20), lineWidth: 1)

            Circle()
                .trim(from: 0.08, to: 0.76)
                .stroke(
                    AngularGradient(
                        colors: [
                            theme.info,
                            theme.primarySecondary.opacity(0.75),
                            theme.info.opacity(0.25),
                        ],
                        center: .center
                    ),
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round)
                )
                .rotationEffect(.degrees(rotation - 90))

            Image(systemName: "arrow.triangle.2.circlepath")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(theme.info)
        }
        .frame(width: 20, height: 20)
        .animation(
            motionPreference.allowsMotion
                ? .linear(duration: 1.15).repeatForever(autoreverses: false)
                : nil,
            value: rotation
        )
        .onAppear {
            guard motionPreference.allowsMotion else { return }
            rotation = 360
        }
    }
}

/// 项目观察模型：订阅 `ProjectProviding` 的观察者事件，
/// 把变化转成 `@Published revision` 以驱动 SwiftUI 视图重算。
@MainActor
final class ProjectObservationModel: ObservableObject {
    @Published private(set) var revision = 0
    @Published private(set) var lastEvent: ProjectProvidingEvent?
    private var handle: (any ProjectProvidingObserverHandle)?

    init(projects: any ProjectProviding) {
        handle = projects.addObserver { [weak self] event in
            self?.lastEvent = event
            self?.revision += 1
        }
    }
}

/// Git 仓库监听观察模型：订阅 `GitRepositoryWatching` 的事件，
/// 把 .git 目录变化（HEAD / index / stash / refs）转成 `@Published revision`
/// 以驱动 SwiftUI 视图强制刷新。
///
/// 当外部修改仓库（如终端 `git stash` / `git checkout` / 其他工具改仓库）时，
/// FSEventStream 监听到 .git 目录变化，`GitRepositoryWatching` 广播事件，
/// 本模型接收并触发视图刷新，从而能感知外部修改。
@MainActor
final class GitRepositoryWatchObservationModel: ObservableObject {
    @Published private(set) var revision = 0
    @Published private(set) var lastEvent: GitRepositoryWatchingEvent?
    private var handle: (any GitRepositoryWatchingObserverHandle)?

    init(gitWatch: (any GitRepositoryWatching)?) {
        guard let gitWatch else { return }
        handle = gitWatch.addObserver { [weak self] event in
            self?.lastEvent = event
            self?.revision += 1
        }
    }
}
