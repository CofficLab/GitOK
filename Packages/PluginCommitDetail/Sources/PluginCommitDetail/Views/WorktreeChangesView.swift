import Foundation
import KitGit
import LumiUI
import ProviderContentView
import ProviderGit
import SwiftUI

private func loc(_ key: String) -> String {
    CommitDetailLocalization.string(key, bundle: .module)
}

private final class WorktreeChangesWriteGate: @unchecked Sendable {
    private enum State {
        case pending
        case cancelled
        case started
    }

    private let lock = NSLock()
    private var state = State.pending

    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending = state else { return false }
        state = .started
        return true
    }

    func cancelIfPending() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard case .pending = state else { return false }
        state = .cancelled
        return true
    }
}

/// 工作区变动文件列表视图。
///
/// 当 `CommitDetailViewModel.selectedCommit` 为 nil（用户点击了工作区状态条）
/// 且当前项目有未提交变更时展示。加载 `git status --porcelain` 文件列表，
/// 选中文件时通过插件注入的 intent 写入 Provider，右侧 git diff 插件据此展示 diff。
///
/// 工作区干净（无未提交变更）时不渲染任何内容、不占布局——「干净状态视图」
/// （仓库信息 + Git 用户配置）已独立到 `PluginWorktreeClean` 插件，作为主内容区
/// 的另一块贡献展示，两个插件的内容块互斥。
///
/// 外部仓库数据变化（提交 / 推送 / 分支切换）由 `CommitDetailObserver` 翻译成
/// ViewModel 的 `worktreeRevision`，这里只订阅 ViewModel，不直接监听通知。
private struct MissingRepositoryError: LocalizedError {
    let path: String

    var errorDescription: String? {
        "Repository path no longer exists: \(path)"
    }
}

struct WorktreeChangesView: View {
    private enum BatchAction: Sendable {
        case stage
        case unstage
    }

    @ObservedObject var viewModel: CommitDetailViewModel
    let git: any GitProviding
    let onSelectFile: (String?) -> Void
    let onDataChanged: () -> Void
    @LumiTheme private var theme

    @State private var entries: [GitStatusEntry] = []
    @State private var visibleEntryLimit = WorktreeListWindowPolicy.initialVisibleLimit
    @State private var loadError: String?
    @State private var actionError: String?
    @State private var stagingPath: String?
    @State private var unstagingPath: String?
    @State private var discardingPaths: Set<String> = []
    @State private var isPreparingDiscardAll = false
    @State private var isDiscardingAll = false
    @State private var selectedPaths: Set<String> = []
    @State private var batchAction: BatchAction?
    @State private var discardCandidates: [GitStatusEntry] = []
    @State private var discardAllCandidates: [GitStatusEntry] = []
    @State private var loadedProjectURL: URL?
    @State private var hasLoadedSnapshot = false
    @State private var loadToken = 0
    @State private var activeReadCancellation: GitProcessCancellation?
    @State private var reloadRequestedWhileReading = false
    @State private var activeDiscardPreparationCancellation: GitProcessCancellation?
    @State private var discardPreparationToken = 0
    @State private var pendingWriteOperations: [UUID: WorktreeChangesWriteGate] = [:]

    var body: some View {
        Group {
            switch content {
            case .loading:
                ScrollView(.vertical, showsIndicators: false) {
                    WorktreeChangesSkeletonView()
                        .frame(maxWidth: .infinity)
                }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background {
                        theme.surface
                    }
                    .accessibilityIdentifier("gitok.worktree.loading")
            case .failed(let message):
                AppEmptyState(
                    icon: "exclamationmark.triangle",
                    title: loc("Unable to Load Changes"),
                    description: message
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    theme.surface
                }
            case .clean:
                // 工作区确认干净（与干净概览共用同一份判定）：变更列表不占布局，
                // 由 PluginWorktreeClean 展示仓库信息。
                EmptyView()
            case .changes(let loaded):
                let visibleSlice = loaded.prefix(visibleEntryLimit)
                let batchSummary = WorktreeBatchSummary(entries: loaded, selectedPaths: selectedPaths)
                VStack(spacing: 0) {
                    header
                    if let actionError {
                        Text(actionError)
                            .font(.appCaption)
                            .foregroundStyle(theme.error)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(theme.error.opacity(0.08))
                    }
                    // 与其他列表（CommitRailView / CommitDetailLayout）一致：
                    // ScrollView + LazyVStack + AppListRow（自带选中 / hover 背景与描边），
                    // 行间用 AppDivider 分隔；大列表按窗口渐进展开以缩小 ForEach 差分规模。
                    ScrollView(.vertical, showsIndicators: false) {
                        LazyVStack(spacing: 0) {
                            ForEach(visibleSlice) { entry in
                                fileRow(entry)
                                if entry.id != visibleSlice.last?.id {
                                    AppDivider()
                                }
                            }

                            if visibleSlice.count < loaded.count {
                                HStack {
                                    Spacer()
                                    ProgressView()
                                        .controlSize(.small)
                                    Spacer()
                                }
                                .padding(.vertical, 8)
                                .accessibilityIdentifier("gitok.worktree.loadMore")
                                .onAppear {
                                    visibleEntryLimit = WorktreeListWindowPolicy.nextLimit(
                                        current: visibleEntryLimit,
                                        total: loaded.count
                                    )
                                }
                            }
                        }
                        .padding(.vertical, 4)
                    }
                    if !selectedPaths.isEmpty {
                        batchActionBar(batchSummary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background {
                    theme.surface
                }
            }
        }
        .onAppear { reloadIfNeeded() }
        .onDisappear {
            cancelActiveRead()
            cancelDiscardPreparation()
            cancelUnstartedWriteOperations()
            resetProjectScopedActionState()
        }
        .onReceive(viewModel.$worktreeRevision) { _ in
            // 仓库数据变化 → 强制重扫。刷新而不是作废共享快照：
            // 作废会让状态条 / 干净概览一起丢掉数据并各自重扫，
            // 刷新则保留上一份快照供立即展示，同时把新结果写回共享缓存。
            reloadIfNeeded(force: true)
        }
        .onReceive(viewModel.$worktreeOwner) { owner in
            // 共享归属与本地条目脱节时主动对账，避免永久停在加载占位。
            guard let projectURL = viewModel.selectedProjectURL else { return }
            guard WorktreeChangesReloadPolicy.shouldReconcile(
                owner: owner,
                entriesCount: entries.count,
                isReading: activeReadCancellation != nil,
                isCurrentProject: loadedProjectURL == projectURL
            ) else { return }
            reloadIfNeeded(force: true)
        }
        .alert(
            loc("Confirm Discard"),
            isPresented: Binding(
                get: { !discardCandidates.isEmpty },
                set: { isPresented in
                    if !isPresented { discardCandidates.removeAll() }
                }
            )
        ) {
            Button(loc("Cancel"), role: .cancel) {
                discardCandidates.removeAll()
            }
            Button(loc("Discard"), role: .destructive) {
                guard !discardCandidates.isEmpty else { return }
                let entries = discardCandidates
                discardCandidates.removeAll()
                discard(entries)
            }
        } message: {
            Text(discardMessage)
        }
        .alert(
            loc("Confirm Discard All"),
            isPresented: Binding(
                get: { !discardAllCandidates.isEmpty },
                set: { isPresented in
                    if !isPresented { discardAllCandidates.removeAll() }
                }
            )
        ) {
            Button(loc("Cancel"), role: .cancel) {
                discardAllCandidates.removeAll()
            }
            Button(loc("Discard All Changes"), role: .destructive) {
                guard !discardAllCandidates.isEmpty else { return }
                let count = discardAllCandidates.count
                discardAllCandidates.removeAll()
                discardAll(count: count)
            }
        } message: {
            Text(discardAllMessage)
        }
    }

    // MARK: - Header

    private var header: some View {
        AppToolbarContainer(
            height: 32,
            backgroundStyle: .panel,
            padding: EdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        ) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.doc")
                    .font(.appCaptionEmphasized)
                Text(loc("Changes"))
                    .font(.appCaptionEmphasized)
                Spacer()
                Text("\(entries.count)")
                    .font(.appMicro)
                    .foregroundStyle(theme.textTertiary)
                    .accessibilityElement()
                    .accessibilityLabel("\(entries.count)")
                    .accessibilityIdentifier("gitok.worktree.count")
                if isPreparingDiscardAll || isDiscardingAll {
                    ContentLoadingIndicator(
                        isDiscardingAll ? loc("Discarding all changes...") : loc("Preparing changes..."),
                        controlSize: .small
                    )
                } else {
                    AppIconButton(
                        systemImage: "trash",
                        label: loc("Discard All Changes"),
                        tint: theme.warning,
                        size: .compact
                    ) {
                        prepareDiscardAll()
                    }
                    .disabled(isActionInProgress)
                    .accessibilityIdentifier("gitok.worktree.discard-all")
                }
            }
        }
        .borderBottom()
    }

    private func fileRow(_ entry: GitStatusEntry) -> some View {
        let isSelected = viewModel.selectedFile == entry.path
        return HStack(spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    toggleBatchSelection(for: entry)
                } label: {
                    Image(systemName: selectedPaths.contains(entry.path) ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(selectedPaths.contains(entry.path) ? theme.primary : theme.textTertiary)
                }
                .buttonStyle(.plain)
                .disabled(isActionInProgress)
                .help(selectedPaths.contains(entry.path) ? loc("Clear Selection") : loc("Select File"))
                .accessibilityIdentifier("gitok.worktree.select.\(entry.path)")

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.path)
                        .font(DesignTokens.Typography.caption1)
                        .foregroundStyle(theme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .accessibilityIdentifier("gitok.worktree.file.\(entry.path)")

                    HStack(spacing: 5) {
                        Image(systemName: statusIcon(entry))
                            .font(.system(size: 11))
                            .foregroundStyle(CommitDetailChangeColors.worktreeStatus(entry))
                            .frame(width: 16)

                        Text(statusLabel(entry))
                            .font(DesignTokens.Typography.caption2)
                            .foregroundStyle(theme.textTertiary)
                            .lineLimit(1)
                            .accessibilityIdentifier("gitok.worktree.status.\(entry.path)")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .onTapGesture { onSelectFile(entry.path) }

                Spacer(minLength: 8)

                if entry.isStaged {
                    if unstagingPath == entry.path {
                        ContentLoadingIndicator(loc("Unstaging..."), controlSize: .small)
                    } else {
                        AppIconButton(
                            systemImage: "minus.circle",
                            label: loc("Unstage"),
                            tint: theme.primary,
                            size: .compact
                        ) {
                            unstage(entry)
                        }
                        .disabled(isActionInProgress)
                        .accessibilityIdentifier("gitok.worktree.unstage.\(entry.path)")
                    }
                } else if entry.isUntracked || entry.isWorktreeModified {
                    if stagingPath == entry.path {
                        ContentLoadingIndicator(loc("Staging..."), controlSize: .small)
                    } else {
                        AppIconButton(
                            systemImage: "plus.circle",
                            label: loc("Stage"),
                            tint: theme.primary,
                            size: .compact
                        ) {
                            stage(entry)
                        }
                        .disabled(isActionInProgress)
                        .accessibilityIdentifier("gitok.worktree.stage.\(entry.path)")
                    }
                }

                if discardingPaths.contains(entry.path) {
                    ContentLoadingIndicator(loc("Discarding..."), controlSize: .small)
                } else {
                    AppIconButton(
                        systemImage: "trash",
                        label: loc("Discard"),
                        tint: theme.warning,
                        size: .compact
                    ) {
                        requestDiscard(entry)
                    }
                    .disabled(isActionInProgress)
                    .accessibilityIdentifier("gitok.worktree.discard.\(entry.path)")
                }
            }
            .padding(.horizontal, AppUI.Spacing.md)
            .padding(.vertical, AppUI.Spacing.sm)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? theme.appListRowSelectedBackground : theme.appListRowBackground)
        .overlay {
            if isSelected {
                Rectangle().stroke(theme.primary.opacity(0.3), lineWidth: 1)
            }
        }
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(CommitDetailChangeColors.worktreeStatus(entry))
                .frame(width: 3)
                .allowsHitTesting(false)
        }
    }

    // MARK: - Status Helpers

    private func statusIcon(_ entry: GitStatusEntry) -> String {
        if entry.isUntracked { return "plus.circle" }
        let status = entry.isStaged ? entry.stagedStatus : entry.worktreeStatus
        switch status {
        case "M": return "pencil.circle"
        case "A": return "plus.circle"
        case "D": return "trash.circle"
        case "R": return "arrow.triangle.2.circlepath"
        case "C": return "doc.on.doc"
        default: return "circle"
        }
    }

    private func statusLabel(_ entry: GitStatusEntry) -> String {
        if entry.isUntracked { return loc("Untracked") }
        if entry.isStaged && entry.isWorktreeModified { return loc("Staged + Modified") }
        if entry.isStaged { return loc("Staged") }
        return loc("Not Staged")
    }

    // MARK: - Actions

    private var isActionInProgress: Bool {
        stagingPath != nil || unstagingPath != nil || !discardingPaths.isEmpty
            || isPreparingDiscardAll || isDiscardingAll || batchAction != nil
    }

    private var discardMessage: String {
        guard !discardCandidates.isEmpty else { return "" }
        if discardCandidates.count == 1, let entry = discardCandidates.first {
            return String(format: loc("Discard changes for %@? This cannot be undone."), entry.path)
        }
        return String(format: loc("Discard changes for %lld selected files? This cannot be undone."), discardCandidates.count)
    }

    private var discardAllMessage: String {
        guard !discardAllCandidates.isEmpty else { return "" }
        return String(
            format: loc("Discard all %lld changes, including staged, unstaged, and untracked files? This cannot be undone."),
            discardAllCandidates.count
        )
    }

    private func batchActionBar(_ summary: WorktreeBatchSummary) -> some View {
        HStack(spacing: 8) {
            Text("\(loc("Selected")) \(selectedPaths.count)")
                .font(.appCaption)
                .foregroundStyle(theme.textSecondary)
                .monospacedDigit()

            AppButton(
                loc("Stage"),
                systemImage: "plus.circle",
                style: .secondary,
                size: .small
            ) {
                performBatch(.stage)
            }
            .disabled(summary.stageablePaths.isEmpty || isActionInProgress)
            .accessibilityIdentifier("gitok.worktree.batch.stage")

            AppButton(
                loc("Unstage"),
                systemImage: "minus.circle",
                style: .secondary,
                size: .small
            ) {
                performBatch(.unstage)
            }
            .disabled(summary.unstageablePaths.isEmpty || isActionInProgress)
            .accessibilityIdentifier("gitok.worktree.batch.unstage")

            AppButton(
                loc("Discard"),
                systemImage: "trash",
                style: .destructive,
                size: .small
            ) {
                requestDiscard(summary.selectedEntries)
            }
            .disabled(summary.selectedEntries.isEmpty || isActionInProgress)

            Spacer()

            AppButton(
                loc("Select All Current"),
                systemImage: "checklist",
                style: .secondary,
                size: .small
            ) {
                selectedPaths = Set(entries.map(\.path))
            }
            .disabled(entries.isEmpty || selectedPaths.count == entries.count || isActionInProgress)

            AppButton(
                loc("Clear Selection"),
                systemImage: "xmark.circle",
                style: .ghost,
                size: .small
            ) {
                selectedPaths.removeAll()
            }
            .disabled(isActionInProgress)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(theme.primary.opacity(0.08))
        .borderTop()
    }

    private func toggleBatchSelection(for entry: GitStatusEntry) {
        if selectedPaths.contains(entry.path) {
            selectedPaths.remove(entry.path)
        } else {
            selectedPaths.insert(entry.path)
        }
    }

    private func requestDiscard(_ entry: GitStatusEntry) {
        requestDiscard([entry])
    }

    private func requestDiscard(_ entries: [GitStatusEntry]) {
        guard !isActionInProgress else { return }
        guard !entries.isEmpty else { return }
        discardCandidates = entries
    }

    /// 先重新读取一次工作区，确认弹窗展示的是最新快照，避免后台刷新期间丢失新文件。
    private func prepareDiscardAll() {
        guard let projectURL = viewModel.selectedProjectURL else { return }
        guard !isActionInProgress else { return }

        let url = projectURL
        discardPreparationToken &+= 1
        let token = discardPreparationToken
        let cancellation = GitProcessCancellation(forceKillAfter: 1)
        activeDiscardPreparationCancellation = cancellation
        isPreparingDiscardAll = true
        actionError = nil
        Task.detached(priority: .userInitiated) {
            let result = Result {
                try git.loadWorktreeSnapshot(in: url, cancellation: cancellation).entries
            }
            await MainActor.run {
                guard token == discardPreparationToken,
                      loadedProjectURL == url,
                      isCurrentProject(url) else { return }
                activeDiscardPreparationCancellation = nil
                isPreparingDiscardAll = false
                switch result {
                case .success(let loaded):
                    discardAllCandidates = loaded
                case .failure(let error):
                    actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func stage(_ entry: GitStatusEntry) {
        guard let projectURL = viewModel.selectedProjectURL else { return }

        stagingPath = entry.path
        actionError = nil
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.stageFiles([entry.path], in: projectURL)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(projectURL) else { return }
                stagingPath = nil
                switch result {
                case .success:
                    notifyDataChanged()
                case .failure(let error):
                    actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func unstage(_ entry: GitStatusEntry) {
        guard let projectURL = viewModel.selectedProjectURL else { return }

        unstagingPath = entry.path
        actionError = nil
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.unstageFiles([entry.path], in: projectURL)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(projectURL) else { return }
                unstagingPath = nil
                switch result {
                case .success:
                    notifyDataChanged()
                case .failure(let error):
                    actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func discard(_ entries: [GitStatusEntry]) {
        guard let projectURL = viewModel.selectedProjectURL else { return }
        let paths = entries.map(\.path)

        discardingPaths = Set(paths)
        actionError = nil
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.discardFiles(paths, in: projectURL)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(projectURL) else { return }
                discardingPaths.removeAll()
                switch result {
                case .success:
                    selectedPaths.subtract(paths)
                    notifyDataChanged()
                case .failure(let error):
                    actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func discardAll(count: Int) {
        guard let projectURL = viewModel.selectedProjectURL else { return }
        guard count > 0 else { return }

        isDiscardingAll = true
        actionError = nil
        let url = projectURL
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                try git.discardAllChanges(in: url)
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(url) else { return }
                isDiscardingAll = false
                switch result {
                case .success:
                    entries.removeAll()
                    selectedPaths.removeAll()
                    notifyDataChanged()
                case .failure(let error):
                    actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    private func performBatch(_ action: BatchAction) {
        guard let projectURL = viewModel.selectedProjectURL else { return }

        let summary = WorktreeBatchSummary(entries: entries, selectedPaths: selectedPaths)
        let paths: [String]
        switch action {
        case .stage:
            paths = summary.stageablePaths
        case .unstage:
            paths = summary.unstageablePaths
        }
        guard !paths.isEmpty else { return }

        batchAction = action
        actionError = nil
        let operation = beginWriteOperation()
        Task.detached(priority: .userInitiated) {
            guard operation.gate.begin() else { return }
            let result = Result {
                switch action {
                case .stage:
                    try git.stageFiles(paths, in: projectURL)
                case .unstage:
                    try git.unstageFiles(paths, in: projectURL)
                }
            }
            await MainActor.run {
                finishWriteOperation(operation.id)
                guard isCurrentProject(projectURL) else { return }
                batchAction = nil
                switch result {
                case .success:
                    selectedPaths.removeAll()
                    notifyDataChanged()
                case .failure(let error):
                    actionError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
            }
        }
    }

    // MARK: - Loading

    /// 当前内容状态：共享归属 + 本地条目 + 错误信息推导。
    private var content: WorktreeChangesContent {
        WorktreeChangesContentPolicy.resolve(
            owner: viewModel.worktreeOwner,
            entries: entries,
            loadError: loadError
        )
    }

    private func reloadIfNeeded(force: Bool = false) {
        guard let projectURL = viewModel.selectedProjectURL else {
            activeReadCancellation?.cancel()
            activeReadCancellation = nil
            cancelDiscardPreparation()
            cancelUnstartedWriteOperations()
            resetProjectScopedActionState()
            loadToken &+= 1
            loadedProjectURL = nil
            hasLoadedSnapshot = false
            entries = []
            visibleEntryLimit = WorktreeListWindowPolicy.initialVisibleLimit
            reloadRequestedWhileReading = false
            actionError = nil
            stagingPath = nil
            unstagingPath = nil
            discardingPaths.removeAll()
            isPreparingDiscardAll = false
            isDiscardingAll = false
            selectedPaths.removeAll()
            batchAction = nil
            discardCandidates.removeAll()
            discardAllCandidates.removeAll()
            return
        }
        let isProjectSwitch = loadedProjectURL != projectURL
        let decision = WorktreeChangesReloadPolicy.decide(
            hasLoadedSnapshot: hasLoadedSnapshot,
            entriesCount: entries.count,
            owner: viewModel.worktreeOwner,
            isProjectSwitch: isProjectSwitch,
            force: force,
            isReading: activeReadCancellation != nil
        )
        switch decision {
        case .skip:
            return
        case .coalesceForce:
            // Do not starve the current read when file-system events keep
            // arriving. One follow-up refresh is enough to observe changes
            // that happened while this snapshot was being collected.
            reloadRequestedWhileReading = true
            return
        case .reload:
            break
        }
        let cachedSnapshot = isProjectSwitch
            ? git.cachedWorktreeSnapshot(in: projectURL)
            : nil

        activeReadCancellation?.cancel()
        activeReadCancellation = nil
        loadToken &+= 1
        let token = loadToken
        loadedProjectURL = projectURL
        if isProjectSwitch {
            reloadRequestedWhileReading = false
            cancelDiscardPreparation()
            cancelUnstartedWriteOperations()
            resetProjectScopedActionState()
            hasLoadedSnapshot = cachedSnapshot != nil
            entries = cachedSnapshot?.entries ?? []
            selectedPaths.removeAll()
            batchAction = nil
            discardCandidates.removeAll()
            discardAllCandidates.removeAll()
            loadError = nil
        }

        let url = projectURL
        let cancellation = GitProcessCancellation(forceKillAfter: 1)
        activeReadCancellation = cancellation
        // 工作区变更是后台快照读取，不应以 userInitiated 优先级占用并发线程。
        Task.detached(priority: .utility) {
            let result = Result<[GitStatusEntry], Error> {
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw MissingRepositoryError(path: url.path)
                }
                // 强制刷新跳过快照的新鲜度窗口（数据可能已经变了），
                // 普通读取则尽量复用共享缓存，避免同一仓库重复扫描。
                if force {
                    return try git.refreshWorktreeSnapshot(in: url, cancellation: cancellation).entries
                }
                return try git.loadWorktreeSnapshot(in: url, cancellation: cancellation).entries
            }
            await MainActor.run {
                guard token == loadToken, loadedProjectURL == url else { return }
                let shouldReload = reloadRequestedWhileReading
                reloadRequestedWhileReading = false
                activeReadCancellation = nil
                switch result {
                case .success(let loaded):
                    hasLoadedSnapshot = true
                    if WorktreeEntriesRefreshPolicy.changed(previous: entries, current: loaded) {
                        entries = loaded
                        selectedPaths.formIntersection(Set(loaded.map(\.path)))
                    }
                    loadError = nil
                case .failure(let error):
                    if error is MissingRepositoryError {
                        hasLoadedSnapshot = false
                        entries = []
                    }
                    loadError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                }
                if shouldReload {
                    reloadIfNeeded(force: true)
                }
            }
        }
    }

    private func cancelActiveRead() {
        activeReadCancellation?.cancel()
        activeReadCancellation = nil
        loadToken &+= 1
        reloadRequestedWhileReading = false
    }

    private func notifyDataChanged() {
        if let url = viewModel.selectedProjectURL {
            git.invalidateWorktreeSnapshot(in: url)
        }
        onDataChanged()
    }

    private func cancelDiscardPreparation() {
        activeDiscardPreparationCancellation?.cancel()
        activeDiscardPreparationCancellation = nil
        discardPreparationToken &+= 1
        isPreparingDiscardAll = false
    }

    private func resetProjectScopedActionState() {
        visibleEntryLimit = WorktreeListWindowPolicy.initialVisibleLimit
        actionError = nil
        stagingPath = nil
        unstagingPath = nil
        discardingPaths.removeAll()
        isPreparingDiscardAll = false
        isDiscardingAll = false
        selectedPaths.removeAll()
        batchAction = nil
        discardCandidates.removeAll()
        discardAllCandidates.removeAll()
    }

    private func beginWriteOperation() -> (id: UUID, gate: WorktreeChangesWriteGate) {
        let id = UUID()
        let gate = WorktreeChangesWriteGate()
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

    private func isCurrentProject(_ repository: URL) -> Bool {
        viewModel.selectedProjectURL?.standardizedFileURL == repository.standardizedFileURL
    }
}

/// 工作区刷新时只在状态条目真正变化后更新列表，避免后台检查造成 UI 闪烁。
enum WorktreeEntriesRefreshPolicy {
    static func changed(previous: [GitStatusEntry], current: [GitStatusEntry]) -> Bool {
        previous != current
    }
}
