import Foundation
import KitGit
import LumiUI
import ProviderGitRepositoryWatch
import ProviderGit
import ProviderProjects
import AppKit
import SwiftUI

private let commitPageSize = 50
private let jumpToOldestTriggerDistance: CGFloat = 220

/// A write action can be suppressed before it enters Git, but is allowed to
/// finish once started so a project switch cannot interrupt a repository mutation.
private final class CommitListWriteGate: @unchecked Sendable {
    private enum State: Equatable {
        case pending
        case cancelled
        case started
    }

    private let lock = NSLock()
    private var state = State.pending

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .pending else { return false }
        state = .started
        return true
    }

    func cancelIfPending() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard state == .pending else { return false }
        state = .cancelled
        return true
    }
}

/// Commit 列表 Rail 视图：显示当前打开项目的提交历史。
///
/// 作为 Rail 注入根布局（位于侧边栏右侧、内容区左侧）。订阅
/// `ProjectProviding` 的观察者事件；`currentProject` 变化时异步读取
/// 该仓库的 commit 列表（后台线程执行 git CLI，主线程更新）。
///
/// 同时订阅 `GitRepositoryWatching` 事件（FSEventStream 监听 `.git` 目录），
/// 感知外部修改（终端 `git commit` / `git checkout` / 其他工具改仓库）后自动刷新。
///
/// 选中 commit 的状态由 `ProjectProviding` 统一维护（Lumi 式"单 Provider
/// 多处消费"）：
/// - 行点击把选中的 commit 写入 Provider，主内容区（PluginCommitDetail）
///   与 diff 视图（PluginGitDiff）据此展示；
/// - 本视图据 Provider 的选中状态高亮当前行；
/// - 切换项目时 Provider 内部联动清空选择，避免旧项目的选中残留。
///
/// 视觉对齐旧版 GitOK 的 commit 行布局（message / 作者 +
/// 相对时间 / 完整日期 / tag），并使用 LumiUI 组件（AppToolbarContainer /
/// AppListRow / AppAvatar / AppTag / AppEmptyState / AppDivider）保证与整体
/// 设计语言一致。
struct CommitRailView: View {
    private enum CommitScrollAnchor: Hashable {
        case latest
        case oldest
    }

    let projects: any ProjectProviding
    let git: any GitProviding
    let gitWatch: (any GitRepositoryWatching)?
    let avatarService: CommitAvatarService
    @LumiTheme private var theme
    @StateObject private var projectObservation: ProjectObservationModel
    @StateObject private var gitWatchObservation: GitRepositoryWatchObservationModel

    /// 常驻窗口始终对应 HEAD 日志中 `[topOffset, nextOffset)` 的连续切片。
    @State private var window = CommitWindowState()
    /// 回到最近提交时恢复的首屏快照，始终限制为一页且只在窗口覆盖 HEAD 时更新。
    @State private var latestCommitSnapshot: [GitCommit] = []
    /// 仓库当前真实 HEAD 的哈希，独立于窗口裁剪或跳转位置。
    @State private var headHash: String?
    @State private var unpushedHashes: Set<String> = []
    @State private var isLoading = false
    @State private var loadedProjectURL: URL?
    @State private var loadError: String?

    private var commits: [GitCommit] { window.commits }
    private var hasMoreCommits: Bool { window.hasMore }
    /// 加载序号：只接受最后一次刷新结果，避免旧任务覆盖新项目或新快照。
    @State private var loadToken = 0
    /// 当前 CommitList 发起的 Git 读取；项目切换时终止其 CLI 子进程。
    @State private var activeReadRequests: [UUID: GitProcessCancellation] = [:]
    /// 项目切换时阻止尚未进入 Git 的旧项目写操作启动。
    @State private var pendingWriteOperations: [UUID: CommitListWriteGate] = [:]
    /// 本次刷新新增的 commit，只用于触发顶部进入动画。
    @State private var animatedCommitHashes: Set<String> = []
    /// 首尾锚点是否处于可见区域，用于控制快速滚动按钮。
    @State private var isLatestCommitVisible = true
    @State private var isOldestCommitVisible = false
    @State private var hasScrolledDownEnough = false
    /// 点击“跳到第一个提交”后，定位并加载历史末端一页的状态。
    @State private var isJumpingToOldest = false

    // Push 状态
    @State private var pushPopoverCommitHash: String?
    @State private var isPushing = false
    @State private var pushError: String?

    // 历史操作状态
    @State private var pendingUndo: GitCommit?
    @State private var pendingRevert: GitCommit?
    @State private var pendingSoftReset: GitCommit?
    @State private var pendingMixedReset: GitCommit?
    @State private var pendingHardReset: GitCommit?
    @State private var pendingSquash: GitCommit?
    @State private var squashMessage = ""
    @State private var undoingHash: String?
    @State private var revertingHash: String?
    @State private var softResettingHash: String?
    @State private var mixedResettingHash: String?
    @State private var hardResettingHash: String?
    @State private var squashingHash: String?
    @State private var historyError: String?

    // Tag 操作状态
    @State private var pendingCreateTag: GitCommit?
    @State private var pendingCreateAnnotatedTag: GitCommit?
    @State private var tagName = ""
    @State private var annotatedTagName = ""
    @State private var annotatedTagMessage = ""
    @State private var pendingDeleteTag: String?
    @State private var pendingDeleteRemoteTag: String?
    @State private var creatingTagHash: String?
    @State private var creatingAnnotatedTagHash: String?
    @State private var deletingTagName: String?
    @State private var pushingTagName: String?
    @State private var deletingRemoteTagName: String?
    @State private var tagError: String?

    init(
        projects: any ProjectProviding,
        git: any GitProviding,
        gitWatch: (any GitRepositoryWatching)? = nil,
        avatarService: CommitAvatarService = CommitAvatarService()
    ) {
        self.projects = projects
        self.git = git
        self.gitWatch = gitWatch
        self.avatarService = avatarService
        _projectObservation = StateObject(wrappedValue: ProjectObservationModel(projects: projects))
        _gitWatchObservation = StateObject(wrappedValue: GitRepositoryWatchObservationModel(gitWatch: gitWatch))
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            theme.surface
        }
        .alert(
            pluginLocalization.string("Confirm Revert"),
            isPresented: Binding(
                get: { pendingRevert != nil },
                set: { isPresented in
                    if !isPresented { pendingRevert = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingRevert = nil
            }
            Button(pluginLocalization.string("Revert"), role: .destructive) {
                guard let commit = pendingRevert else { return }
                pendingRevert = nil
                performRevert(commit)
            }
        } message: {
            if let commit = pendingRevert {
                Text(String(
                    format: pluginLocalization.string("Revert commit \"%@\"? This creates a new commit."),
                    commit.message
                ))
            }
        }
        .alert(
            pluginLocalization.string("Confirm Undo Commit?"),
            isPresented: Binding(
                get: { pendingUndo != nil },
                set: { isPresented in
                    if !isPresented { pendingUndo = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingUndo = nil
            }
            Button(pluginLocalization.string("Undo"), role: .destructive) {
                guard let commit = pendingUndo else { return }
                pendingUndo = nil
                performUndo(commit)
            }
        } message: {
            Text(pluginLocalization.string("After undoing, this commit's changes will remain in the working tree."))
        }
        .alert(
            pluginLocalization.string("Confirm Soft Reset?"),
            isPresented: Binding(
                get: { pendingSoftReset != nil },
                set: { isPresented in
                    if !isPresented { pendingSoftReset = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingSoftReset = nil
            }
            Button(pluginLocalization.string("Soft Reset")) {
                guard let commit = pendingSoftReset else { return }
                pendingSoftReset = nil
                performSoftReset(to: commit)
            }
        } message: {
            Text(pluginLocalization.string("HEAD will move to this commit. Changes from subsequent commits will be preserved in the staging area."))
        }
        .alert(
            pluginLocalization.string("Confirm Mixed Reset?"),
            isPresented: Binding(
                get: { pendingMixedReset != nil },
                set: { isPresented in
                    if !isPresented { pendingMixedReset = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingMixedReset = nil
            }
            Button(pluginLocalization.string("Mixed Reset")) {
                guard let commit = pendingMixedReset else { return }
                pendingMixedReset = nil
                performMixedReset(to: commit)
            }
        } message: {
            Text(pluginLocalization.string("HEAD will move to this commit. Changes from subsequent commits will be preserved in the working directory but unstaged."))
        }
        .alert(
            pluginLocalization.string("Confirm Hard Reset?"),
            isPresented: Binding(
                get: { pendingHardReset != nil },
                set: { isPresented in
                    if !isPresented { pendingHardReset = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingHardReset = nil
            }
            Button(pluginLocalization.string("Hard Reset"), role: .destructive) {
                guard let commit = pendingHardReset else { return }
                pendingHardReset = nil
                performHardReset(to: commit)
            }
        } message: {
            Text(pluginLocalization.string("HEAD, the staging area, and tracked working files will be discarded back to this commit. This cannot be undone."))
        }
        .alert(
            pluginLocalization.string("Confirm Squash Commits?"),
            isPresented: Binding(
                get: { pendingSquash != nil },
                set: { isPresented in
                    if !isPresented { pendingSquash = nil }
                }
            )
        ) {
            TextField(
                pluginLocalization.string("Squash commit message"),
                text: $squashMessage
            )
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingSquash = nil
            }
            Button(pluginLocalization.string("Squash")) {
                guard let commit = pendingSquash else { return }
                pendingSquash = nil
                performSquash(to: commit)
            }
            .disabled(squashMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            if let commit = pendingSquash,
               let count = CommitListWindowPolicy.squashCommitCount(in: window, commitHash: commit.hash) {
                Text(String(format: pluginLocalization.string("This will combine %lld commits from HEAD to this commit into one."), Int64(count)))
            }
        }
        .alert(
            pluginLocalization.string("Create Tag"),
            isPresented: Binding(
                get: { pendingCreateTag != nil },
                set: { isPresented in
                    if !isPresented { pendingCreateTag = nil }
                }
            )
        ) {
            TextField(
                pluginLocalization.string("Tag name"),
                text: $tagName
            )
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingCreateTag = nil
            }
            Button(pluginLocalization.string("Create")) {
                guard let commit = pendingCreateTag else { return }
                pendingCreateTag = nil
                performCreateTag(at: commit)
            }
            .disabled(tagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } message: {
            if let commit = pendingCreateTag {
                Text(commit.message)
            }
        }
        .alert(
            pluginLocalization.string("Create Annotated Tag"),
            isPresented: Binding(
                get: { pendingCreateAnnotatedTag != nil },
                set: { isPresented in
                    if !isPresented { pendingCreateAnnotatedTag = nil }
                }
            )
        ) {
            TextField(
                pluginLocalization.string("Tag name"),
                text: $annotatedTagName
            )
            TextField(
                pluginLocalization.string("Tag message"),
                text: $annotatedTagMessage
            )
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingCreateAnnotatedTag = nil
            }
            Button(pluginLocalization.string("Create")) {
                guard let commit = pendingCreateAnnotatedTag else { return }
                pendingCreateAnnotatedTag = nil
                performCreateAnnotatedTag(at: commit)
            }
            .disabled(
                annotatedTagName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    || annotatedTagMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            )
        } message: {
            if let commit = pendingCreateAnnotatedTag {
                Text(commit.message)
            }
        }
        .alert(
            pluginLocalization.string("Confirm Delete Tag?"),
            isPresented: Binding(
                get: { pendingDeleteTag != nil },
                set: { isPresented in
                    if !isPresented { pendingDeleteTag = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingDeleteTag = nil
            }
            Button(pluginLocalization.string("Delete Tag"), role: .destructive) {
                guard let tag = pendingDeleteTag else { return }
                pendingDeleteTag = nil
                performDeleteTag(named: tag)
            }
        } message: {
            if let tag = pendingDeleteTag {
                Text(String(format: pluginLocalization.string("Delete tag \"%@\"? This cannot be undone."), tag))
            }
        }
        .alert(
            pluginLocalization.string("Confirm Delete Remote Tag?"),
            isPresented: Binding(
                get: { pendingDeleteRemoteTag != nil },
                set: { isPresented in
                    if !isPresented { pendingDeleteRemoteTag = nil }
                }
            )
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {
                pendingDeleteRemoteTag = nil
            }
            Button(pluginLocalization.string("Delete Remote Tag"), role: .destructive) {
                guard let tag = pendingDeleteRemoteTag else { return }
                pendingDeleteRemoteTag = nil
                performDeleteRemoteTag(named: tag)
            }
        } message: {
            if let tag = pendingDeleteRemoteTag {
                Text(String(format: pluginLocalization.string("Delete remote tag \"%@\"?"), tag))
            }
        }
        // 项目 / 选中 commit / 仓库数据变化 → 刷新列表或选中态高亮。
        .onReceive(projectObservation.$revision) { _ in
            reloadIfNeeded()
            refreshSelectionState()
        }
        // dataChanged（提交/推送后）→ 即使项目未变也强制刷新列表。
        .onReceive(projectObservation.$lastEvent) { event in
            if case .dataChanged = event {
                reloadIfNeeded(force: true)
            }
        }
        // .git 目录变化（HEAD / refs 等）→ 强制刷新 commit 列表
        // 感知外部修改（终端 git commit / checkout / 其他工具改仓库）
        // 注意：不响应 workingTreeChanged，工作区文件变化不影响 commit 列表
        .onReceive(gitWatchObservation.$lastEvent) { event in
            switch event {
            case .headChanged, .refsChanged:
                reloadIfNeeded(force: true)
            default:
                break
            }
        }
        .onAppear { reloadIfNeeded() }
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        if let project = projects.currentProject {
            commitListContent(for: project)
        } else {
            EmptyView()
        }
    }

    @ViewBuilder
    private func commitListContent(for project: Project) -> some View {
        if isLoading && commits.isEmpty {
            ScrollView(.vertical, showsIndicators: false) {
                CommitListSkeletonView()
                    .frame(maxWidth: .infinity)
            }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if commits.isEmpty, let loadError {
            AppEmptyState(
                icon: "exclamationmark.triangle",
                title: pluginLocalization.string("Unable to Load Commits"),
                description: loadError
            )
        } else if commits.isEmpty {
            AppEmptyState(
                icon: "clock",
                title: pluginLocalization.string("No Commits"),
                description: pluginLocalization.string("This repository has no commits yet.")
            )
        } else {
            VStack(spacing: 0) {
                if let loadError {
                    Text(loadError)
                        .font(.appCaption)
                        .foregroundStyle(theme.error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(theme.error.opacity(0.08))
                }
                if let historyError {
                    Text(historyError)
                        .font(.appCaption)
                        .foregroundStyle(theme.error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(theme.error.opacity(0.08))
                }
                if let tagError {
                    Text(tagError)
                        .font(.appCaption)
                        .foregroundStyle(theme.error)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(theme.error.opacity(0.08))
                }

                ScrollViewReader { proxy in
                    VStack(spacing: 0) {
                        if shouldShowJumpToLatest {
                            jumpToLatestButton(using: proxy)
                        }

                        ZStack(alignment: .top) {
                            ScrollView(.vertical, showsIndicators: false) {
                                VStack(spacing: 0) {
                                    CommitScrollOffsetReader { offset, maximumOffset in
                                        updateCommitScrollPosition(
                                            offset: offset,
                                            maximumOffset: maximumOffset
                                        )
                                    }
                                    .frame(width: 0, height: 0)

                                    LazyVStack(spacing: 0) {
                                        Color.clear
                                            .frame(height: 1)
                                            .id(CommitScrollAnchor.latest)

                                        ForEach(commits) { commit in
                                            commitRow(commit)
                                                .onAppear {
                                                    loadMoreIfNeeded(after: commit, using: proxy)
                                                    loadMoreTowardsLatestIfNeeded(
                                                        when: commit,
                                                        using: proxy
                                                    )
                                                }
                                            if commit.id != commits.last?.id {
                                                AppDivider()
                                            }
                                        }

                                        Color.clear
                                            .frame(height: 1)
                                            .id(CommitScrollAnchor.oldest)

                                        if isLoading {
                                            CommitListSkeletonView(rowCount: 2)
                                        }
                                    }
                                    .padding(.vertical, 4)
                                }
                            }
                        }

                        if shouldShowJumpToOldest {
                            jumpToOldestButton(using: proxy)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    // MARK: - Commit Row

    @MainActor private func commitRow(_ commit: GitCommit) -> some View {
        let isUnpushed = unpushedHashes.contains(commit.hash)
        return AppListRow(isSelected: isSelected(commit), action: { select(commit) }) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(commit.message)
                        .font(DesignTokens.Typography.subheadline.weight(.medium))
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if !commit.tags.isEmpty {
                        ForEach(commit.tags.prefix(2), id: \.self) { tag in
                            CommitTagChip(
                                tag: tag,
                                siblingTags: commit.tags,
                                commit: commit,
                                repository: projects.currentProject?.url
                            )
                        }
                    }
                    // 未推送 commit 显示 push 按钮
                    if isUnpushed {
                        pushButton(for: commit)
                    }
                }
                HStack(spacing: 6) {
                    CommitAuthorAvatarView(
                        author: commit.author,
                        email: commit.authorEmail,
                        service: avatarService
                    )
                    Text(commit.author)
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(theme.textSecondary)
                        .lineLimit(1)
                    Text(commit.shortHash)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(theme.textTertiary)
                    Spacer(minLength: 8)
                    Text(Self.relativeTime(commit.date))
                        .font(DesignTokens.Typography.caption2)
                        .foregroundStyle(theme.textTertiary)
                }
                Text(Self.fullDate(commit.date))
                    .font(DesignTokens.Typography.caption2)
                    .foregroundStyle(theme.textTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
        }
        .transition(
            animatedCommitHashes.contains(commit.hash)
                ? .asymmetric(
                    insertion: .move(edge: .top).combined(with: .opacity),
                    removal: .opacity
                )
                : .identity
        )
        .popover(
            isPresented: Binding(
                get: { pushPopoverCommitHash == commit.hash },
                set: { if !$0 { pushPopoverCommitHash = nil; pushError = nil } }
            )
        ) {
            pushPopoverContent(for: commit)
        }
        .contextMenu {
            Button {
                tagError = nil
                tagName = ""
                pendingCreateTag = commit
            } label: {
                Label(
                    pluginLocalization.string("Create Tag"),
                    systemImage: "tag"
                )
            }
            .disabled(isOperationRunning)

            Button {
                tagError = nil
                annotatedTagName = ""
                annotatedTagMessage = commit.message
                pendingCreateAnnotatedTag = commit
            } label: {
                Label(
                    pluginLocalization.string("Create Annotated Tag"),
                    systemImage: "tag.fill"
                )
            }
            .disabled(isOperationRunning)

            if !commit.tags.isEmpty {
                Menu {
                    ForEach(commit.tags, id: \.self) { tag in
                        Menu {
                            Button {
                                performPushTag(named: tag)
                            } label: {
                                Label(
                                    pluginLocalization.string("Push Tag"),
                                    systemImage: "arrow.up.circle"
                                )
                            }

                            Button {
                                pendingDeleteRemoteTag = tag
                            } label: {
                                Label(
                                    pluginLocalization.string("Delete Remote Tag"),
                                    systemImage: "icloud.slash"
                                )
                            }

                            Divider()

                            Button(role: .destructive) {
                                pendingDeleteTag = tag
                            } label: {
                                Label(
                                    pluginLocalization.string("Delete Tag"),
                                    systemImage: "tag.slash"
                                )
                            }
                        } label: {
                            Label(tag, systemImage: "tag")
                        }
                        .disabled(isOperationRunning)
                    }
                } label: {
                    Label(
                        pluginLocalization.string("Manage Tags"),
                        systemImage: "tag.fill"
                    )
                }
            }

            Divider()

            if canUndo(commit) {
                Button(role: .destructive) {
                    historyError = nil
                    pendingUndo = commit
                } label: {
                    Label(
                        pluginLocalization.string("Undo Commit"),
                        systemImage: "arrow.uturn.backward"
                    )
                }
                .disabled(
                    undoingHash != nil
                        || revertingHash != nil
                        || softResettingHash != nil
                        || mixedResettingHash != nil
                        || hardResettingHash != nil
                        || squashingHash != nil
                        || isTagOperationRunning
                )

                Divider()
            }

            Button(role: .destructive) {
                historyError = nil
                pendingRevert = commit
            } label: {
                Label(
                    pluginLocalization.string("Revert This Commit"),
                    systemImage: "arrow.counterclockwise"
                )
            }
            .disabled(
                undoingHash != nil
                    || revertingHash != nil
                    || softResettingHash != nil
                    || mixedResettingHash != nil
                    || hardResettingHash != nil
                    || squashingHash != nil
                    || isTagOperationRunning
                    || commit.parentHashes.count > 1
            )

            if canSquash(commit) {
                Button {
                    historyError = nil
                    squashMessage = commit.message
                    pendingSquash = commit
                } label: {
                    Label(
                        pluginLocalization.string("Squash to Here"),
                        systemImage: "arrow.triangle.merge"
                    )
                }
                .disabled(
                    undoingHash != nil
                        || revertingHash != nil
                        || softResettingHash != nil
                        || mixedResettingHash != nil
                        || hardResettingHash != nil
                        || squashingHash != nil
                        || isTagOperationRunning
                )

                Divider()
            }

            Menu {
                Button {
                    historyError = nil
                    pendingSoftReset = commit
                } label: {
                    Label(
                        pluginLocalization.string("Soft Reset"),
                        systemImage: "text.badge.checkmark"
                    )
                }
                Button {
                    historyError = nil
                    pendingMixedReset = commit
                } label: {
                    Label(
                        pluginLocalization.string("Mixed Reset"),
                        systemImage: "list.bullet.rectangle"
                    )
                }
                Button(role: .destructive) {
                    historyError = nil
                    pendingHardReset = commit
                } label: {
                    Label(
                        pluginLocalization.string("Hard Reset"),
                        systemImage: "trash"
                    )
                }
            } label: {
                Label(
                    pluginLocalization.string("Reset to Here"),
                    systemImage: "arrow.down.to.line"
                )
            }
            .disabled(
                undoingHash != nil
                    || revertingHash != nil
                    || softResettingHash != nil
                    || mixedResettingHash != nil
                    || hardResettingHash != nil
                    || squashingHash != nil
                    || isTagOperationRunning
            )
        }
    }

    // MARK: - Push Button & Popover

    private func pushButton(for commit: GitCommit) -> some View {
        AppIconButton(systemImage: "arrow.up.circle.fill", tint: .orange, size: .compact) {
            pushPopoverCommitHash = commit.hash
            pushError = nil
        }
        .help(pluginLocalization.string("Click to push to remote"))
    }

    private func pushPopoverContent(for commit: GitCommit) -> some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "arrow.up.circle.fill")
                    .foregroundColor(.orange)
                Text(pluginLocalization.string("Push to Remote"))
                    .font(.headline)
                Spacer()
            }

            Divider()

            if isPushing {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(pluginLocalization.string("Pushing..."))
                        .font(.body)
                        .foregroundStyle(theme.textSecondary)
                }
                .frame(maxWidth: .infinity, minHeight: 60)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle.fill")
                            .foregroundColor(.orange)
                        Text(pluginLocalization.string("Current commit has not been pushed to remote"))
                            .font(.body)
                    }

                    if let error = pushError {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.red)
                            Text(String(format: pluginLocalization.string("Push failed: %@"), error))
                                .font(.caption)
                                .foregroundStyle(theme.textSecondary)
                        }
                    }

                    HStack(spacing: 12) {
                        AppButton(pluginLocalization.string("Cancel"), style: .secondary, size: .small) {
                            pushPopoverCommitHash = nil
                            pushError = nil
                        }
                        .keyboardShortcut(.cancelAction)

                        AppButton(
                            pushError == nil ? "Push" : "Retry",
                            systemImage: pushError == nil ? "arrow.up.circle" : "arrow.clockwise",
                            style: .primary,
                            size: .small
                        ) {
                            performPush()
                        }
                        .keyboardShortcut(.defaultAction)
                    }

                    Spacer()
                }
            }
        }
        .padding(16)
        .frame(width: 280, height: pushError != nil ? 240 : (isPushing ? 120 : 180))
    }

    private func performPush() {
        guard let project = projects.currentProject else { return }
        isPushing = true
        pushError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            do {
                _ = try git.push(in: url)
                await MainActor.run {
                    finishWriteOperation(operation.id)
                    guard isCurrentProject(url) else { return }
                    isPushing = false
                    pushPopoverCommitHash = nil
                    pushError = nil
                    // 推送成功后刷新列表
                    projects.notifyDataChanged()
                }
            } catch {
                await MainActor.run {
                    finishWriteOperation(operation.id)
                    guard isCurrentProject(url) else { return }
                    isPushing = false
                    pushError = error.localizedDescription
                }
            }
        }
    }

    private func performRevert(_ commit: GitCommit) {
        guard let project = projects.currentProject else { return }

        revertingHash = commit.hash
        historyError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.revertCommit(commit.hash, in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                revertingHash = nil
                switch result {
                case .success:
                    projects.notifyDataChanged()
                case .failure(let error):
                    historyError = error.localizedDescription
                }
            }
        }
    }

    private func performUndo(_ commit: GitCommit) {
        guard let project = projects.currentProject,
              let parentHash = commit.parentHashes.first else {
            historyError = pluginLocalization.string("Undoing the initial commit is not supported.")
            return
        }

        undoingHash = commit.hash
        historyError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.undoCommit(commit.hash, parentHash: parentHash, in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                undoingHash = nil
                switch result {
                case .success:
                    projects.clearCommitSelection()
                    projects.notifyDataChanged()
                case .failure(let error):
                    historyError = error.localizedDescription
                }
            }
        }
    }

    private func performSoftReset(to commit: GitCommit) {
        guard let project = projects.currentProject,
              let expectedHead = headHash else { return }

        softResettingHash = commit.hash
        historyError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.softReset(
                    to: commit.hash,
                    expectedHead: expectedHead,
                    in: url
                )
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                softResettingHash = nil
                switch result {
                case .success:
                    projects.clearCommitSelection()
                    projects.notifyDataChanged()
                case .failure(let error):
                    historyError = error.localizedDescription
                }
            }
        }
    }

    private func performMixedReset(to commit: GitCommit) {
        guard let project = projects.currentProject,
              let expectedHead = headHash else { return }

        mixedResettingHash = commit.hash
        historyError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.mixedReset(
                    to: commit.hash,
                    expectedHead: expectedHead,
                    in: url
                )
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                mixedResettingHash = nil
                switch result {
                case .success:
                    projects.clearCommitSelection()
                    projects.notifyDataChanged()
                case .failure(let error):
                    historyError = error.localizedDescription
                }
            }
        }
    }

    private func performHardReset(to commit: GitCommit) {
        guard let project = projects.currentProject,
              let expectedHead = headHash else { return }

        hardResettingHash = commit.hash
        historyError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.hardReset(
                    to: commit.hash,
                    expectedHead: expectedHead,
                    in: url
                )
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                hardResettingHash = nil
                switch result {
                case .success:
                    projects.clearCommitSelection()
                    projects.notifyDataChanged()
                case .failure(let error):
                    historyError = error.localizedDescription
                }
            }
        }
    }

    private func performSquash(to commit: GitCommit) {
        guard let project = projects.currentProject,
              let expectedHead = headHash,
              let parentHash = commit.parentHashes.first else { return }

        let message = squashMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !message.isEmpty else { return }

        squashingHash = commit.hash
        historyError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.squash(
                    to: commit.hash,
                    parentHash: parentHash,
                    expectedHead: expectedHead,
                    message: message,
                    in: url
                )
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                squashingHash = nil
                switch result {
                case .success:
                    projects.clearCommitSelection()
                    projects.notifyDataChanged()
                case .failure(let error):
                    historyError = error.localizedDescription
                }
            }
        }
    }

    private func performCreateTag(at commit: GitCommit) {
        guard let project = projects.currentProject else { return }
        let name = tagName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }

        creatingTagHash = commit.hash
        tagError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.createLightweightTag(named: name, at: commit.hash, in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                creatingTagHash = nil
                switch result {
                case .success:
                    projects.notifyDataChanged()
                case .failure(let error):
                    tagError = error.localizedDescription
                }
            }
        }
    }

    private func performCreateAnnotatedTag(at commit: GitCommit) {
        guard let project = projects.currentProject else { return }
        let name = annotatedTagName.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = annotatedTagMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !message.isEmpty else { return }

        creatingAnnotatedTagHash = commit.hash
        tagError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.createAnnotatedTag(
                    named: name,
                    at: commit.hash,
                    message: message,
                    in: url
                )
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                creatingAnnotatedTagHash = nil
                switch result {
                case .success:
                    projects.notifyDataChanged()
                case .failure(let error):
                    tagError = error.localizedDescription
                }
            }
        }
    }

    private func performDeleteTag(named name: String) {
        guard let project = projects.currentProject else { return }
        deletingTagName = name
        tagError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.deleteLocalTag(named: name, in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                deletingTagName = nil
                switch result {
                case .success:
                    projects.notifyDataChanged()
                case .failure(let error):
                    tagError = error.localizedDescription
                }
            }
        }
    }

    private func performPushTag(named name: String) {
        guard let project = projects.currentProject else { return }
        pushingTagName = name
        tagError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.pushTag(named: name, remote: "origin", in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                pushingTagName = nil
                switch result {
                case .success:
                    projects.notifyDataChanged()
                case .failure(let error):
                    tagError = error.localizedDescription
                }
            }
        }
    }

    private func performDeleteRemoteTag(named name: String) {
        guard let project = projects.currentProject else { return }
        deletingRemoteTagName = name
        tagError = nil
        let url = project.url
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.deleteRemoteTag(named: name, remote: "origin", in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                deletingRemoteTagName = nil
                switch result {
                case .success:
                    projects.notifyDataChanged()
                case .failure(let error):
                    tagError = error.localizedDescription
                }
            }
        }
    }

    private var isTagOperationRunning: Bool {
        creatingTagHash != nil
            || creatingAnnotatedTagHash != nil
            || deletingTagName != nil
            || pushingTagName != nil
            || deletingRemoteTagName != nil
    }

    private var isOperationRunning: Bool {
        undoingHash != nil
            || revertingHash != nil
            || softResettingHash != nil
            || mixedResettingHash != nil
            || hardResettingHash != nil
            || squashingHash != nil
            || isTagOperationRunning
    }

    private var shouldShowJumpToLatest: Bool {
        commits.count > 1 && (window.topOffset > 0 || !isLatestCommitVisible)
    }

    private var shouldShowJumpToOldest: Bool {
        commits.count > 1
            && hasMoreCommits
            && hasScrolledDownEnough
            && !isOldestCommitVisible
    }

    private func jumpToLatestButton(using proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer(minLength: 0)
            AppIconButton(
                systemImage: "arrow.up.to.line",
                label: pluginLocalization.string("Back to Latest Commit"),
                size: .compact
            ) {
                scrollToLatest(using: proxy)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .background(theme.surface)
        .borderBottom()
        .transition(.move(edge: .top).combined(with: .opacity))
    }

    private func jumpToOldestButton(using proxy: ScrollViewProxy) -> some View {
        HStack {
            Spacer(minLength: 0)
            if isJumpingToOldest {
                ProgressView()
                    .controlSize(.small)
            } else {
                AppIconButton(
                    systemImage: "arrow.down.to.line",
                    label: pluginLocalization.string("Jump to First Commit"),
                    size: .compact
                ) {
                    scrollToOldest(using: proxy)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, 5)
        .background(theme.surface)
        .borderTop()
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func updateCommitScrollPosition(offset: CGFloat, maximumOffset: CGFloat) {
        let topTolerance: CGFloat = 8
        let isAtLatest = offset <= topTolerance
        let isAtOldest = maximumOffset <= topTolerance
            || maximumOffset - offset <= topTolerance

        isLatestCommitVisible = isAtLatest
        isOldestCommitVisible = isAtOldest
        hasScrolledDownEnough = offset >= jumpToOldestTriggerDistance
    }

    private func scrollToLatest(using proxy: ScrollViewProxy) {
        guard window.topOffset > 0 else {
            hasScrolledDownEnough = false
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(CommitScrollAnchor.latest, anchor: .top)
            }
            return
        }

        if !latestCommitSnapshot.isEmpty {
            window = CommitWindowState(
                commits: latestCommitSnapshot,
                topOffset: 0,
                hasMore: latestCommitSnapshot.count == commitPageSize
            )
            headHash = latestCommitSnapshot.first?.hash ?? headHash
            isLatestCommitVisible = true
            isOldestCommitVisible = false
            hasScrolledDownEnough = false

            Task { @MainActor in
                await Task.yield()
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(CommitScrollAnchor.latest, anchor: .top)
                }
            }
            return
        }

        guard let url = loadedProjectURL else { return }
        let token = loadToken
        let request = beginReadRequest()
        Task { @MainActor in
            isLoading = true
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try git.loadCommits(
                        in: url,
                        limit: commitPageSize,
                        offset: 0,
                        cancellation: request.cancellation
                    )
                }
            }.value
            finishReadRequest(request.id)
            guard token == loadToken, loadedProjectURL == url else { return }
            isLoading = false
            if case .success(let loaded) = result {
                window = CommitWindowState(
                    commits: loaded,
                    topOffset: 0,
                    hasMore: loaded.count == commitPageSize
                )
                latestCommitSnapshot = Array(loaded.prefix(commitPageSize))
                headHash = loaded.first?.hash
                isLatestCommitVisible = true
                isOldestCommitVisible = false
                hasScrolledDownEnough = false
                await Task.yield()
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(CommitScrollAnchor.latest, anchor: .top)
                }
            }
        }
    }

    /// 只加载历史末端一页，再滚动到其中最早的 commit。
    private func scrollToOldest(using proxy: ScrollViewProxy) {
        guard !isJumpingToOldest,
              !isLoading,
              let url = loadedProjectURL else { return }

        guard hasMoreCommits else {
            withAnimation(.easeInOut(duration: 0.25)) {
                proxy.scrollTo(CommitScrollAnchor.oldest, anchor: .bottom)
            }
            return
        }

        isJumpingToOldest = true
        let token = loadToken
        let request = beginReadRequest()
        Task { @MainActor in
            isLoading = true
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    let totalCount = try git.countCommits(
                        in: url,
                        cancellation: request.cancellation
                    )
                    let offset = max(0, totalCount - commitPageSize)
                    let loaded = try git.loadCommits(
                        in: url,
                        limit: commitPageSize,
                        offset: offset,
                        cancellation: request.cancellation
                    )
                    return (totalCount, offset, loaded)
                }
            }.value
            finishReadRequest(request.id)

            guard token == loadToken, loadedProjectURL == url else {
                return
            }

            switch result {
            case .success(let value):
                window = CommitWindowState(
                    commits: value.2,
                    topOffset: value.1,
                    hasMore: value.1 + value.2.count < value.0
                )
                if window.topOffset == 0 {
                    latestCommitSnapshot = Array(value.2.prefix(commitPageSize))
                    headHash = value.2.first?.hash ?? headHash
                }
                isLatestCommitVisible = window.topOffset == 0
                isOldestCommitVisible = false
                hasScrolledDownEnough = false
                isLoading = false
                isJumpingToOldest = false
                Task { @MainActor in
                    await Task.yield()
                    withAnimation(.easeInOut(duration: 0.25)) {
                        proxy.scrollTo(CommitScrollAnchor.oldest, anchor: .bottom)
                    }
                }
            case .failure(let error):
                isLoading = false
                isJumpingToOldest = false
                loadError = error.localizedDescription
            }
        }
    }

    private func canUndo(_ commit: GitCommit) -> Bool {
        CommitListWindowPolicy.canUndo(
            commit: commit,
            headHash: headHash,
            unpushedHashes: unpushedHashes
        )
    }

    private func canSquash(_ commit: GitCommit) -> Bool {
        CommitListWindowPolicy.canSquash(
            in: window,
            commit: commit,
            headHash: headHash,
            unpushedHashes: unpushedHashes
        )
    }

    private func select(_ commit: GitCommit) {
        projects.selectCommit(commit)
    }

    /// 该行是否处于选中态（以 Provider 为单一权威来源）。
    private func isSelected(_ commit: GitCommit) -> Bool {
        projects.currentCommit?.hash == commit.hash
    }

    // MARK: - Time Formatting

    @MainActor private static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()

    @MainActor private static let fullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = .autoupdatingCurrent
        return formatter
    }()

    @MainActor static func relativeTime(_ date: Date) -> String {
        relativeTimeFormatter.localizedString(for: date, relativeTo: Date())
    }

    @MainActor static func fullDate(_ date: Date) -> String {
        fullDateFormatter.string(from: date)
    }

    // MARK: - Loading

    /// 当最后一条提交进入可见区域时，加载下一页历史并裁剪超出上限的顶部行。
    ///
    /// 头部裁剪前记录底部锚点，落地后用非动画 `scrollTo` 恢复，避免上方行移除
    /// 导致可视区域突然跳动。
    private func loadMoreIfNeeded(after commit: GitCommit, using proxy: ScrollViewProxy) {
        guard commit.id == window.commits.last?.id,
              window.hasMore,
              !isLoading,
              let url = loadedProjectURL else { return }

        isLoading = true
        let token = loadToken
        let offset = window.nextOffset
        let request = beginReadRequest()
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try git.loadCommits(
                        in: url,
                        limit: commitPageSize,
                        offset: offset,
                        cancellation: request.cancellation
                    )
                }
            }.value
            finishReadRequest(request.id)
            guard token == loadToken, loadedProjectURL == url else { return }
            isLoading = false
            switch result {
            case .success(let loaded):
                let anchorID = window.commits.last?.id
                let outcome = CommitListWindowPolicy.appendingOlderPage(
                    loaded,
                    hasMore: loaded.count == commitPageSize,
                    to: window
                )
                window = outcome.state
                if outcome.droppedFromTop > 0, let anchorID {
                    await Task.yield()
                    withAnimation(.none) {
                        proxy.scrollTo(anchorID, anchor: .bottom)
                    }
                }
            case .failure(let error):
                loadError = error.localizedDescription
            }
        }
    }

    /// 当前窗口未覆盖到 HEAD（`topOffset > 0`）且首行可见时，按页向 HEAD 方向前插。
    ///
    /// 前插超限时裁剪尾部老提交；原来的首条 commit 用非动画 `scrollTo` 恢复到顶部，
    /// 避免分页完成时视图突然跳动。
    private func loadMoreTowardsLatestIfNeeded(
        when commit: GitCommit,
        using proxy: ScrollViewProxy
    ) {
        guard commit.id == window.commits.first?.id,
              !isLoading,
              let url = loadedProjectURL,
              let pageRequest = CommitListWindowPolicy.towardsLatestPageRequest(for: window) else { return }

        let previousFirstID = commit.id
        let token = loadToken
        isLoading = true
        let request = beginReadRequest()

        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try git.loadCommits(
                        in: url,
                        limit: pageRequest.limit,
                        offset: pageRequest.offset,
                        cancellation: request.cancellation
                    )
                }
            }.value
            finishReadRequest(request.id)

            guard token == loadToken, loadedProjectURL == url else {
                return
            }

            isLoading = false
            switch result {
            case .success(let loaded):
                window = CommitListWindowPolicy.prependingNewerPage(loaded, to: window).state

                await Task.yield()
                withAnimation(.none) {
                    proxy.scrollTo(previousFirstID, anchor: .top)
                }
            case .failure(let error):
                loadError = error.localizedDescription
            }
        }
    }

    /// 项目变化时重新加载 commit 列表。切换项目时 Provider 内部已联动清空
    /// 选中状态（`ProjectManager` 保证选择属于当前项目）。
    ///
    /// `force` 为 true（如提交 / 推送后收到 `dataChanged`）时即使项目未变也重载；
    /// 同项目刷新保留当前窗口 `[topOffset, nextOffset)`，避免滚动位置被重置到顶部。
    private func reloadIfNeeded(force: Bool = false) {
        guard let project = projects.currentProject else {
            cancelReadRequests()
            cancelUnstartedWriteOperations()
            loadToken &+= 1
            if loadedProjectURL != nil {
                loadedProjectURL = nil
                window = CommitWindowState()
                latestCommitSnapshot = []
                headHash = nil
                unpushedHashes = []
                isLoading = false
                loadError = nil
                animatedCommitHashes = []
            }
            isLatestCommitVisible = true
            isOldestCommitVisible = false
            hasScrolledDownEnough = false
            isJumpingToOldest = false
            return
        }
        if loadedProjectURL == project.url && !force { return }

        cancelReadRequests()
        loadToken &+= 1
        let token = loadToken
        let projectChanged = loadedProjectURL != project.url
        let isRefreshingExistingProject = loadedProjectURL == project.url
            && !window.commits.isEmpty
        if projectChanged {
            cancelUnstartedWriteOperations()
            resetProjectScopedActionState()
        }
        loadedProjectURL = project.url
        isLoading = true
        // Any new list request supersedes an in-flight jump-to-oldest request.
        // Its eventual stale completion must not clear loading state for this request.
        isJumpingToOldest = false
        if !isRefreshingExistingProject {
            window = CommitWindowState()
            latestCommitSnapshot = []
            headHash = nil
            unpushedHashes = []
            animatedCommitHashes = []
            isLatestCommitVisible = true
            isOldestCommitVisible = false
            hasScrolledDownEnough = false
            isJumpingToOldest = false
        }
        loadError = nil

        let url = project.url
        let requestedTopOffset = window.topOffset
        let requestedLimit = isRefreshingExistingProject
            ? max(commitPageSize, window.commits.count)
            : commitPageSize
        let previousCommits = window.commits
        let previousHasMore = window.hasMore

        // 首屏查询通过可取消的 CLI 读取通道，避免排在旧项目的 LibGit2Swift
        // 全局同步队列后；未推送标记独立加载，不阻塞首屏提交列表。
        let commitsRequest = beginReadRequest()
        Task.detached(priority: .userInitiated) {
            let commitsResult = Result {
                let slice = try git.loadCommits(
                    in: url,
                    limit: requestedLimit,
                    offset: requestedTopOffset,
                    cancellation: commitsRequest.cancellation
                )
                let resolvedHeadHash: String?
                if requestedTopOffset == 0 {
                    resolvedHeadHash = slice.first?.hash
                } else {
                    let headCommits = try git.loadCommits(
                        in: url,
                        limit: 1,
                        offset: 0,
                        cancellation: commitsRequest.cancellation
                    )
                    resolvedHeadHash = headCommits.first?.hash
                }
                return (slice, resolvedHeadHash)
            }
            await MainActor.run {
                finishReadRequest(commitsRequest.id)
                guard token == loadToken, loadedProjectURL == url else { return }
                // 提交历史是列表本身的唯一依赖；历史读取完成后立即结束
                // loading，不等待未推送状态查询。
                isLoading = false
                switch commitsResult {
                case .success(let value):
                    let loaded = value.0
                    headHash = value.1
                    if isRefreshingExistingProject {
                        window = CommitListWindowPolicy.refreshingWindow(
                            loaded,
                            topOffset: requestedTopOffset,
                            requestedLimit: requestedLimit,
                            previousHasMore: previousHasMore
                        )
                        if requestedTopOffset == 0 {
                            latestCommitSnapshot = Array(loaded.prefix(commitPageSize))
                        }
                    } else {
                        window = CommitWindowState(
                            commits: loaded,
                            topOffset: 0,
                            hasMore: loaded.count == commitPageSize
                        )
                        latestCommitSnapshot = Array(loaded.prefix(commitPageSize))
                    }

                    let insertedHashes = CommitListRefreshPolicy.insertedCommitHashes(
                        previous: previousCommits,
                        current: window.commits
                    )
                    let shouldAnimateInsertion = isRefreshingExistingProject
                        && requestedTopOffset == 0
                        && !insertedHashes.isEmpty
                    if shouldAnimateInsertion {
                        let updatedWindow = window
                        window = CommitWindowState(
                            commits: previousCommits,
                            topOffset: updatedWindow.topOffset,
                            hasMore: updatedWindow.hasMore
                        )
                        animatedCommitHashes = insertedHashes
                        withAnimation(.snappy(duration: 0.38)) {
                            window = updatedWindow
                        }
                        let animationToken = token
                        Task { @MainActor in
                            try? await Task.sleep(nanoseconds: 500_000_000)
                            guard animationToken == loadToken else { return }
                            animatedCommitHashes = []
                        }
                    }
                case .failure(let error):
                    loadError = error.localizedDescription
                }
            }
        }

        // 未推送状态仅用于标记提交，不应阻塞提交列表首次展示。
        let unpushedRequest = beginReadRequest()
        Task.detached(priority: .utility) {
            let unpushedResult = Result {
                try git.unpushedCommitHashes(
                    in: url,
                    cancellation: unpushedRequest.cancellation
                )
            }
            await MainActor.run {
                finishReadRequest(unpushedRequest.id)
                guard token == loadToken, loadedProjectURL == url else { return }
                unpushedHashes = CommitListRefreshPolicy.unpushedHashes(after: unpushedResult)
            }
        }
    }

    private func beginReadRequest() -> (id: UUID, cancellation: GitProcessCancellation) {
        let id = UUID()
        let cancellation = GitProcessCancellation(forceKillAfter: 1)
        activeReadRequests[id] = cancellation
        return (id, cancellation)
    }

    private func finishReadRequest(_ id: UUID) {
        activeReadRequests[id] = nil
    }

    private func cancelReadRequests() {
        let requests = Array(activeReadRequests.values)
        activeReadRequests.removeAll()
        requests.forEach { $0.cancel() }
    }

    private func resetProjectScopedActionState() {
        pushPopoverCommitHash = nil
        isPushing = false
        pushError = nil

        pendingUndo = nil
        pendingRevert = nil
        pendingSoftReset = nil
        pendingMixedReset = nil
        pendingHardReset = nil
        pendingSquash = nil
        squashMessage = ""
        undoingHash = nil
        revertingHash = nil
        softResettingHash = nil
        mixedResettingHash = nil
        hardResettingHash = nil
        squashingHash = nil
        historyError = nil

        pendingCreateTag = nil
        pendingCreateAnnotatedTag = nil
        tagName = ""
        annotatedTagName = ""
        annotatedTagMessage = ""
        pendingDeleteTag = nil
        pendingDeleteRemoteTag = nil
        creatingTagHash = nil
        creatingAnnotatedTagHash = nil
        deletingTagName = nil
        pushingTagName = nil
        deletingRemoteTagName = nil
        tagError = nil
    }

    private func isCurrentProject(_ repository: URL) -> Bool {
        projects.currentProject?.url.standardizedFileURL == repository.standardizedFileURL
    }

    private func beginWriteOperation() -> (id: UUID, gate: CommitListWriteGate) {
        let id = UUID()
        let gate = CommitListWriteGate()
        pendingWriteOperations[id] = gate
        return (id, gate)
    }

    private func finishWriteOperation(_ id: UUID) {
        pendingWriteOperations[id] = nil
    }

    private func cancelUnstartedWriteOperations() {
        let cancelledIDs = pendingWriteOperations.compactMap { id, gate in
            gate.cancelIfPending() ? id : nil
        }
        cancelledIDs.forEach { pendingWriteOperations[$0] = nil }
    }

    /// Provider 选中状态变化时刷新视图（驱动 SwiftUI 重算选中态高亮）。
    private func refreshSelectionState() {
        // 只需触发 body 重算；选中态以 Provider 为权威来源（isSelected 实时读取）。
    }
}

/// 读取 macOS 原生滚动容器的实时位置，避免依赖 LazyVStack 子视图只触发一次的 onAppear。
private struct CommitScrollOffsetReader: NSViewRepresentable {
    let onChange: @MainActor (CGFloat, CGFloat) -> Void

    func makeNSView(context: Context) -> CommitScrollOffsetTrackingView {
        CommitScrollOffsetTrackingView(onChange: onChange)
    }

    func updateNSView(_ nsView: CommitScrollOffsetTrackingView, context: Context) {
        nsView.onChange = onChange
        nsView.attachIfNeeded()
    }
}

@MainActor
private final class CommitScrollOffsetTrackingView: NSView {
    var onChange: @MainActor (CGFloat, CGFloat) -> Void

    private weak var observedScrollView: NSScrollView?
    private var observationTokens: [NSObjectProtocol] = []
    private var retryScheduled = false
    private var reportScheduled = false

    init(onChange: @escaping @MainActor (CGFloat, CGFloat) -> Void) {
        self.onChange = onChange
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            removeObservers()
            return
        }
        attachIfNeeded()
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            removeObservers()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    func attachIfNeeded() {
        guard let scrollView = enclosingScrollView() else {
            scheduleAttachRetry()
            return
        }

        guard observedScrollView !== scrollView else {
            scheduleReportScrollPosition()
            return
        }

        removeObservers()
        observedScrollView = scrollView

        let clipView = scrollView.contentView
        clipView.postsBoundsChangedNotifications = true
        clipView.postsFrameChangedNotifications = true
        scrollView.postsFrameChangedNotifications = true
        scrollView.documentView?.postsFrameChangedNotifications = true

        let notificationCenter = NotificationCenter.default
        observationTokens = [
            notificationCenter.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReportScrollPosition()
                }
            },
            notificationCenter.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReportScrollPosition()
                }
            },
            notificationCenter.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView.documentView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReportScrollPosition()
                }
            },
            notificationCenter.addObserver(
                forName: NSView.frameDidChangeNotification,
                object: scrollView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.scheduleReportScrollPosition()
                }
            },
        ]

        scheduleReportScrollPosition()
    }

    private func enclosingScrollView() -> NSScrollView? {
        var ancestor = superview
        while let view = ancestor {
            if let scrollView = view as? NSScrollView {
                return scrollView
            }
            ancestor = view.superview
        }
        return nil
    }

    private func scheduleAttachRetry() {
        guard !retryScheduled else { return }
        retryScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            retryScheduled = false
            attachIfNeeded()
        }
    }

    private func reportScrollPosition() {
        guard let scrollView = observedScrollView else { return }
        let clipView = scrollView.contentView
        let viewportHeight = clipView.bounds.height
        let documentHeight = scrollView.documentView?.bounds.height ?? 0
        let maximumOffset = max(0, documentHeight - viewportHeight)
        let offset = min(max(0, clipView.bounds.origin.y), maximumOffset)
        onChange(offset, maximumOffset)
    }

    /// Defer callbacks originating from NSViewRepresentable updates until the
    /// current SwiftUI update pass has completed. Coalesce repeated layout
    /// notifications into one position report.
    private func scheduleReportScrollPosition() {
        guard !reportScheduled else { return }
        reportScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            guard let self else { return }
            reportScheduled = false
            reportScrollPosition()
        }
    }

    private func removeObservers() {
        let notificationCenter = NotificationCenter.default
        observationTokens.forEach(notificationCenter.removeObserver)
        observationTokens.removeAll()
        observedScrollView = nil
    }

}

/// Commit 刷新时的纯数据判断，供 UI 增量更新和测试复用。
enum CommitListRefreshPolicy {
    static func insertedCommitHashes(previous: [GitCommit], current: [GitCommit]) -> Set<String> {
        let previousHashes = Set(previous.map(\.hash))
        return Set(current.lazy.map(\.hash)).subtracting(previousHashes)
    }

    /// 未推送查询失败时不能保留旧标记：推送后若查询失败，旧标记会让行内
    /// 的推送按钮一直残留，直到下一次成功查询。
    static func unpushedHashes(after result: Result<Set<String>, Error>) -> Set<String> {
        switch result {
        case .success(let hashes):
            return hashes
        case .failure:
            return []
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
/// 当外部修改仓库（如终端 `git commit` / `git checkout` / 其他工具改仓库）时，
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
