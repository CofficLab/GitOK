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
/// 工作区状态视图对项目 / 仓库监听事件的响应策略。
///
/// 切换项目只需要读取目标项目的缓存/预热快照；失效新项目快照会迫使它做一次
/// 完整扫描，导致切换变慢。监听生命周期事件（`.started` / `.stopped`）也不
/// 代表仓库内容变化，不应触发失效与强制重读。
@MainActor
enum WorktreeStatusEventPolicy {
    enum Action: Equatable {
        case ignore
        case reloadCurrent
        case invalidateAndReload
    }

    static func projectAction(for event: ProjectProvidingEvent) -> Action {
        switch event {
        case .selectionChanged:
            .reloadCurrent
        case .dataChanged:
            .invalidateAndReload
        case .projectsChanged, .commitSelectionChanged, .currentFileChanged:
            .ignore
        }
    }

    static func watchAction(for event: GitRepositoryWatchingEvent) -> Action {
        event.isRepositoryDataChange ? .invalidateAndReload : .ignore
    }
}

struct WorkingTreeStatusView: View {
    let projects: any ProjectProviding
    let git: any GitProviding
    let gitWatch: (any GitRepositoryWatching)?
    let requestConflictResolution: @MainActor () -> Void
    @LumiTheme private var theme
    @LumiMotionPreferenceReader private var motionPreference
    @StateObject private var projectObservation: ProjectObservationModel
    @StateObject private var gitWatchObservation: GitRepositoryWatchObservationModel
    @ObservedObject private var remoteActions: WorktreeRemoteActionCoordinator

    // 工作区状态
    @State private var changeCount: Int = 0
    @State private var isClean: Bool = true
    @State private var branch: String?

    // 远程跟踪状态
    @State private var trackingStatus = GitRefReader.RemoteTrackingStatus(ahead: 0, behind: 0, hasUpstream: false)

    @State private var loadedProjectURL: URL?
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var loadToken = 0
    @State private var statusCancellation: GitProcessCancellation?
    @State private var reloadRequestedWhileLoading = false

    init(
        projects: any ProjectProviding,
        git: any GitProviding,
        remoteActions: WorktreeRemoteActionCoordinator,
        gitWatch: (any GitRepositoryWatching)? = nil,
        requestConflictResolution: @escaping @MainActor () -> Void = {}
    ) {
        self.projects = projects
        self.git = git
        self.gitWatch = gitWatch
        self.requestConflictResolution = requestConflictResolution
        _remoteActions = ObservedObject(wrappedValue: remoteActions)
        _projectObservation = StateObject(wrappedValue: ProjectObservationModel(projects: projects))
        _gitWatchObservation = StateObject(wrappedValue: GitRepositoryWatchObservationModel(gitWatch: gitWatch))
    }

    var body: some View {
        Group {
            if projects.currentProject != nil {
                summaryRow
            }
        }
        .onReceive(projectObservation.$lastEvent) { event in
            guard let event else { return }
            switch WorktreeStatusEventPolicy.projectAction(for: event) {
            case .ignore:
                break
            case .reloadCurrent:
                reloadIfNeeded()
            case .invalidateAndReload:
                if let url = projects.currentProject?.url {
                    git.invalidateWorktreeSnapshot(in: url)
                }
                reloadIfNeeded(force: true)
            }
        }
        .onReceive(gitWatchObservation.$lastEvent) { event in
            guard let event else { return }
            guard WorktreeStatusEventPolicy.watchAction(for: event) == .invalidateAndReload else {
                return
            }
            if let url = projects.currentProject?.url {
                git.invalidateWorktreeSnapshot(in: url)
            }
            // 仓库或工作区变化 → 强制刷新工作区状态；后台刷新不切换 loading UI。
            reloadIfNeeded(force: true)
        }
        .onReceive(remoteActions.$lastCompletion) { completion in
            guard let completion,
                  let currentURL = projects.currentProject?.url.standardizedFileURL,
                  completion.repository.standardizedFileURL == currentURL else { return }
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

    private var currentRemoteState: WorktreeRemoteActionState {
        guard let url = projects.currentProject?.url else {
            return WorktreeRemoteActionState()
        }
        return remoteActions.state(for: url)
    }

    private var currentRemoteActivityText: String? {
        WorktreeRemoteActionStatusFormatter.activityText(
            for: currentRemoteState,
            localize: { loc($0) }
        )
    }

    private var statusTitle: String {
        if isLoading {
            return loc("Loading")
        }
        if let activity = currentRemoteActivityText {
            return activity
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
        let state = currentRemoteState
        WorktreeActionButton(
            mode: primaryActionMode,
            badge: syncBadgeText,
            isLoading: isLoading,
            isBusy: state.isBusy,
            activity: currentRemoteActivityText,
            progressText: WorktreeRemoteActionStatusFormatter.progressText(for: state),
            showsSuccess: state.showsSuccess,
            reservedWidth: state.reservedWidth,
            action: performPrimaryAction
        )
        .disabled(WorktreeActionButtonStateResolver.isDisabled(
            isLoading: isLoading,
            isRemoteBusy: state.isBusy,
            showsSuccess: state.showsSuccess
        ))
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
        guard let project = projects.currentProject else { return }
        if git.hasConflictOperation(in: project.url) {
            // 合并/Cherry-pick 已经在进行时，工作区按钮的语义应变成
            // “继续处理冲突”，不能再次发起同步。
            requestConflictResolution()
            reloadIfNeeded(force: true)
            return
        }
        let reservedWidth = max(
            WorktreeActionButton.width(for: syncBadgeText),
            WorktreeActionButton.progressWidth
        )
        if trackingStatus.hasUpstream {
            remoteActions.startSynchronize(in: project.url, reservedWidth: reservedWidth)
        } else {
            remoteActions.startPublish(in: project.url, reservedWidth: reservedWidth)
        }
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

/// A compact, theme-aware primary action control for the worktree rail.
///
/// The button stays icon-only to fit the narrow rail. It expands only when a
/// remote delta badge is present. Its branch mark and orbit loader are drawn
/// locally instead of using the system button/progress treatment.
private struct WorktreeActionButton: View {
    let mode: WorktreeStatusActionMode
    let badge: String?
    let isLoading: Bool
    let isBusy: Bool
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

    private var contentState: WorktreeActionButtonContentState {
        WorktreeActionButtonStateResolver.resolve(
            isLoading: isLoading,
            isRemoteBusy: isBusy,
            showsSuccess: showsSuccess,
            badge: badge,
            mode: mode
        )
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
