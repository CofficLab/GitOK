import KitGit
import LumiUI
import ProviderProjects
import ProviderGit
import SwiftUI

/// 工具栏分支选择弹层：搜索 + 新建分支 + 本地 / 远程分支列表。
///
/// header 对齐工具栏中部的项目管理弹层 `ProjectToolbarPopoverView`：
/// - header 为搜索框 + 新建分支按钮（+），点击后展开内嵌输入行，回车创建并切换；
/// - 点击本地分支执行 checkout 并关闭弹层；
/// - 点击远程分支会创建对应的本地跟踪分支并切换过去；
/// - 打开时先用上次缓存渲染，再后台刷新，避免等 libgit2 队列；
/// - 无项目 / 加载失败时显示空状态。
///
/// 分支列表的行结构与样式对齐 Commit 列表（`PluginCommitList.CommitRailView`）：
/// - 每行包在 `AppListRow` 中，获得与提交行一致的悬停 / 选中底色与边框；
/// - 主行为分支名（`subheadline` 中黑），次行为状态提示（当前分支 / 可切换 / 检出到本地）；
/// - 行间以 `AppDivider` 分隔且行间距为 0，空状态复用 `AppEmptyState`。
struct BranchPickerPopoverView: View {
    let projects: any ProjectProviding
    let git: any GitProviding
    let viewModel: GitBranchStatusViewModel
    /// 切换 / 新建成功后由本视图置为 false，关闭工具栏按钮的弹层。
    let isPresented: Binding<Bool>
    private let reader: BranchListReader
    private let cacheStore: BranchListCacheStore
    @LumiTheme private var theme
    @StateObject private var observation: ProjectObservationModel
    @State private var branches: [GitBranchSummary] = []
    @State private var searchText = ""
    @State private var isCreatingNew = false
    @State private var newBranchName = ""
    @State private var isLoading = false
    @State private var isRefreshing = false
    @State private var isPerformingAction = false
    @State private var errorMessage: String?
    @State private var pendingDeletion: PendingBranchDeletion?
    @State private var loadGeneration = 0
    @State private var projectGeneration = 0
    @State private var loadTask: Task<Void, Never>?
    @FocusState private var isNewBranchFieldFocused: Bool

    init(
        projects: any ProjectProviding,
        git: any GitProviding,
        viewModel: GitBranchStatusViewModel,
        isPresented: Binding<Bool>
    ) {
        self.projects = projects
        self.git = git
        self.viewModel = viewModel
        self.isPresented = isPresented
        self.reader = BranchListReader.live(git: git)
        self.cacheStore = BranchListCacheStore()
        _observation = StateObject(wrappedValue: ProjectObservationModel(projects: projects))
    }

    private var localBranches: [GitBranchSummary] {
        BranchLogic.filter(branches: branches.filter { !$0.isRemote }, query: searchText)
    }

    private var remoteBranches: [GitBranchSummary] {
        BranchLogic.filter(branches: branches.filter { $0.isRemote }, query: searchText)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            if isCreatingNew {
                newBranchInput
            }
            Divider()
            listContent
            if let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
            }
        }
        .frame(width: 360)
        .frame(minHeight: 240, maxHeight: 480)
        .onAppear(perform: load)
        .onReceive(observation.$lastEvent) { event in
            switch event {
            case .selectionChanged:
                projectGeneration += 1
                branches = []
                errorMessage = nil
                isLoading = false
                isPerformingAction = false
                load()
            case .dataChanged:
                load()
            default:
                break
            }
        }
        .onDisappear(perform: cancelLoad)
        .alert(
            Text(pendingDeletion?.title ?? ""),
            isPresented: Binding(
                get: { pendingDeletion != nil },
                set: { isPresented in
                    if !isPresented { pendingDeletion = nil }
                }
            ),
            presenting: pendingDeletion
        ) { pending in
            Button(pluginLocalization.string("Cancel"), role: .cancel) {}
            Button(pluginLocalization.string("Delete"), role: .destructive) {
                delete(pending)
            }
        } message: { pending in
            Text(pending.message)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 8) {
            TextField(pluginLocalization.string("Search"), text: $searchText)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("gitok.git.branch.search")

            if isRefreshing && !isLoading {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityHidden(true)
            }

            Button {
                if isCreatingNew {
                    isCreatingNew = false
                    newBranchName = ""
                } else {
                    isCreatingNew = true
                    newBranchName = ""
                    isNewBranchFieldFocused = true
                }
            } label: {
                Image(systemName: isCreatingNew ? "xmark" : "plus")
            }
            .buttonStyle(.bordered)
            .help(isCreatingNew ? pluginLocalization.string("Cancel") : pluginLocalization.string("New Branch"))
            .disabled(isPerformingAction)
            .accessibilityIdentifier("gitok.git.branch.create.toggle")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    private var newBranchInput: some View {
        HStack(spacing: 8) {
            TextField(pluginLocalization.string("New branch name"), text: $newBranchName)
                .textFieldStyle(.roundedBorder)
                .focused($isNewBranchFieldFocused)
                .onSubmit { createBranch() }
                .accessibilityIdentifier("gitok.git.branch.new-name")

            Button(pluginLocalization.string("Create")) {
                createBranch()
            }
            .buttonStyle(.borderedProminent)
            .disabled(newBranchName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isPerformingAction)
            .accessibilityIdentifier("gitok.git.branch.create")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 10)
    }

    // MARK: - List

    @ViewBuilder
    private var listContent: some View {
        if isLoading && branches.isEmpty {
            BranchPickerSkeletonView()
                .frame(maxWidth: .infinity)
        } else if branches.isEmpty {
            emptyState(title: pluginLocalization.string("No Branches"), icon: "arrow.triangle.branch")
        } else if localBranches.isEmpty && remoteBranches.isEmpty {
            emptyState(title: pluginLocalization.string("No Results"), icon: "magnifyingglass")
        } else {
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(localBranches) { branch in
                        branchRow(branch)
                        if branch.id != localBranches.last?.id || !remoteBranches.isEmpty {
                            AppDivider()
                        }
                    }
                    if !remoteBranches.isEmpty {
                        remoteSectionHeader
                        ForEach(remoteBranches) { branch in
                            branchRow(branch)
                            if branch.id != remoteBranches.last?.id {
                                AppDivider()
                            }
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(maxHeight: 380)
        }
    }

    /// 远程分支分组标题：本地 / 远程混排时提供与 Commit 列表一致的分组层级。
    private var remoteSectionHeader: some View {
        AppSectionLabel(pluginLocalization.string("Remote Branches"))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, AppUI.Spacing.md)
            .padding(.top, 8)
            .padding(.bottom, 4)
    }

    private func emptyState(title: String, icon: String) -> some View {
        AppEmptyState(icon: icon, title: title, size: .compact)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
    }

    /// 分支行：对齐 Commit 列表的行结构（`CommitRailView.commitRow`）。
    ///
    /// 主行为分支名，次行为状态提示（当前分支 / 可切换 / 检出到本地）；
    /// 行本身包在 `AppListRow` 里，复用提交行的悬停与选中态。
    @ViewBuilder
    private func branchRow(_ branch: GitBranchSummary) -> some View {
        let isCurrent = branch.isCurrent || branch.name == viewModel.currentBranch
        let row = AppListRow(
            isSelected: isCurrent,
            action: {
                if branch.isRemote {
                    switchRemoteBranch(branch)
                } else {
                    switchBranch(branch)
                }
            }
        ) {
            VStack(alignment: .leading, spacing: 4) {
                titleLine(branch)
                stateLine(branch, isCurrent: isCurrent)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 5)
        }
        .disabled(isPerformingAction)
        .accessibilityIdentifier("gitok.git.branch.option.\(branch.name)")

        if isCurrent {
            row
        } else {
            row.contextMenu {
                if branch.isRemote {
                    Button {
                        switchRemoteBranch(branch)
                    } label: {
                        Label(pluginLocalization.string("Checkout locally"), systemImage: "arrow.down.to.line")
                    }
                    Button(role: .destructive) {
                        pendingDeletion = .remote(branch.name)
                    } label: {
                        Label(pluginLocalization.string("Delete Remote Branch"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("gitok.git.branch.delete-remote.\(branch.name)")
                } else {
                    Button(role: .destructive) {
                        pendingDeletion = .local(branch)
                    } label: {
                        Label(pluginLocalization.string("Delete Local Branch"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("gitok.git.branch.delete.\(branch.name)")
                }
            }
        }
    }

    /// 主行：分支名 + 远程分支的行内删除按钮。
    private func titleLine(_ branch: GitBranchSummary) -> some View {
        HStack(spacing: 8) {
            Text(branch.name)
                .font(DesignTokens.Typography.subheadline.weight(.medium))
                .foregroundStyle(theme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)

            Spacer(minLength: 8)

            if branch.isRemote {
                AppIconButton(
                    systemImage: "trash",
                    tint: theme.warning,
                    size: .compact
                ) {
                    pendingDeletion = .remote(branch.name)
                }
                .help(pluginLocalization.string("Delete Remote Branch"))
                .accessibilityLabel(pluginLocalization.string("Delete Remote Branch"))
                .accessibilityIdentifier("gitok.git.branch.delete-remote.\(branch.name)")
            }
        }
    }

    /// 次行：状态图标 + 提示，模仿提交行的作者 / 时间元信息行。
    private func stateLine(_ branch: GitBranchSummary, isCurrent: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: stateIcon(branch, isCurrent: isCurrent))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(isCurrent ? theme.primary : theme.textTertiary)

            Text(stateText(branch, isCurrent: isCurrent))
                .font(DesignTokens.Typography.caption2)
                .foregroundStyle(isCurrent ? theme.primary : theme.textSecondary)
                .lineLimit(1)

            Spacer(minLength: 8)
        }
    }

    private func stateIcon(_ branch: GitBranchSummary, isCurrent: Bool) -> String {
        if isCurrent { return "checkmark.circle.fill" }
        return branch.isRemote ? "network" : "arrow.triangle.branch"
    }

    private func stateText(_ branch: GitBranchSummary, isCurrent: Bool) -> String {
        if isCurrent {
            return pluginLocalization.string("Current Branch")
        }
        return branch.isRemote
            ? pluginLocalization.string("Checkout locally")
            : pluginLocalization.string("Switch Branch")
    }

    // MARK: - Actions

    @MainActor
    private func load() {
        loadGeneration += 1
        let generation = loadGeneration
        let requestProjectGeneration = projectGeneration
        loadTask?.cancel()
        loadTask = nil

        guard let url = projects.currentProject?.url else {
            branches = []
            isLoading = false
            isRefreshing = false
            errorMessage = nil
            return
        }
        let repositoryURL = url.standardizedFileURL
        let cachedBranches = cacheStore.branches(for: repositoryURL)
        if !cachedBranches.isEmpty {
            branches = cachedBranches
            isLoading = false
        } else if branches.isEmpty {
            isLoading = true
        } else {
            isLoading = false
        }
        isRefreshing = true
        errorMessage = nil

        loadTask = Task { @MainActor in
            let result = await Task.detached(priority: .utility) {
                Result { try reader.loadBranches(in: repositoryURL) }
            }.value

            guard !Task.isCancelled,
                  loadGeneration == generation,
                  projectGeneration == requestProjectGeneration,
                  projects.currentProject?.url.standardizedFileURL == repositoryURL
            else { return }

            loadTask = nil
            isLoading = false
            isRefreshing = false
            switch result {
            case .success(let loaded):
                branches = loaded
                cacheStore.save(loaded, for: repositoryURL)
            case .failure(let error):
                // 读取失败时保留缓存列表，用户仍可基于上次结果切换分支。
                if branches.isEmpty {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    @MainActor
    private func cancelLoad() {
        loadGeneration += 1
        loadTask?.cancel()
        loadTask = nil
        isRefreshing = false
    }

    @MainActor
    private func switchBranch(_ branch: GitBranchSummary) {
        guard let url = projects.currentProject?.url, branch.name != viewModel.currentBranch else { return }
        let repositoryURL = url.standardizedFileURL
        let requestProjectGeneration = projectGeneration
        errorMessage = nil
        isPerformingAction = true
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try git.checkoutBranch(named: branch.name, in: repositoryURL) }
            }.value
            if case .success = result,
               projects.currentProject?.url.standardizedFileURL == repositoryURL {
                projects.notifyDataChanged()
            }
            guard projectGeneration == requestProjectGeneration,
                  projects.currentProject?.url.standardizedFileURL == repositoryURL else { return }
            isPerformingAction = false
            switch result {
            case .success:
                isPresented.wrappedValue = false
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    @MainActor
    private func switchRemoteBranch(_ branch: GitBranchSummary) {
        guard let url = projects.currentProject?.url else { return }
        let repositoryURL = url.standardizedFileURL
        let requestProjectGeneration = projectGeneration
        errorMessage = nil
        isPerformingAction = true
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result { try git.checkoutRemoteBranch(named: branch.name, as: nil, in: repositoryURL) }
            }.value
            if case .success = result,
               projects.currentProject?.url.standardizedFileURL == repositoryURL {
                projects.notifyDataChanged()
            }
            guard projectGeneration == requestProjectGeneration,
                  projects.currentProject?.url.standardizedFileURL == repositoryURL else { return }
            isPerformingAction = false
            switch result {
            case .success:
                isPresented.wrappedValue = false
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    @MainActor
    private func createBranch() {
        guard let url = projects.currentProject?.url else { return }
        let repositoryURL = url.standardizedFileURL
        let requestProjectGeneration = projectGeneration
        let name = newBranchName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        errorMessage = nil
        isPerformingAction = true
        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try git.createBranch(named: name, in: repositoryURL)
                    try git.checkoutBranch(named: name, in: repositoryURL)
                }
            }.value
            if case .success = result,
               projects.currentProject?.url.standardizedFileURL == repositoryURL {
                projects.notifyDataChanged()
            }
            guard projectGeneration == requestProjectGeneration,
                  projects.currentProject?.url.standardizedFileURL == repositoryURL else { return }
            isPerformingAction = false
            switch result {
            case .success:
                isCreatingNew = false
                newBranchName = ""
                isPresented.wrappedValue = false
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }

    @MainActor
    private func delete(_ pending: PendingBranchDeletion) {
        pendingDeletion = nil
        guard let url = projects.currentProject?.url else { return }
        let repositoryURL = url.standardizedFileURL
        let requestProjectGeneration = projectGeneration
        errorMessage = nil
        isPerformingAction = true

        let deletedName: String
        switch pending {
        case .local(let branch): deletedName = branch.name
        case .remote(let name): deletedName = name
        }

        Task { @MainActor in
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    switch pending {
                    case .local(let branch):
                        try git.deleteBranch(named: branch.name, in: repositoryURL)
                    case .remote(let name):
                        let parts = name.split(separator: "/", maxSplits: 1).map(String.init)
                        let remote = parts.count == 2 ? parts[0] : "origin"
                        try git.deleteRemoteBranch(named: name, remote: remote, in: repositoryURL)
                    }
                }
            }.value

            guard projectGeneration == requestProjectGeneration,
                  projects.currentProject?.url.standardizedFileURL == repositoryURL else { return }
            isPerformingAction = false
            switch result {
            case .success:
                branches.removeAll { $0.name == deletedName }
                cacheStore.save(branches, for: repositoryURL)
                projects.notifyDataChanged()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// 待确认的分支删除：本地走保守删除（未合并会被 git 拒绝），远程推 `--delete`。
private enum PendingBranchDeletion: Identifiable {
    case local(GitBranchSummary)
    case remote(String)

    var id: String {
        switch self {
        case .local(let branch): return "local/\(branch.id)"
        case .remote(let name): return "remote/\(name)"
        }
    }

    var title: String {
        switch self {
        case .local:
            return pluginLocalization.string("Confirm Delete Branch")
        case .remote:
            return pluginLocalization.string("Confirm Delete Remote Branch?")
        }
    }

    var message: String {
        switch self {
        case .local(let branch):
            return String(
                format: pluginLocalization.string(
                    "Delete local branch \"%@\"? Git will prevent deleting unmerged branches."
                ),
                branch.name
            )
        case .remote(let name):
            return String(
                format: pluginLocalization.string("Delete remote branch \"%@\"?"),
                name
            )
        }
    }
}
