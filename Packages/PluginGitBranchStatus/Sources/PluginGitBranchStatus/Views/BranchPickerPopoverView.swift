import KitGit
import ProviderProjects
import ProviderGit
import SwiftUI

/// 工具栏分支选择弹层：搜索 + 新建分支 + 本地 / 远程分支列表。
///
/// 结构与样式对齐工具栏中部的项目管理弹层 `ProjectToolbarPopoverView`：
/// - header 为搜索框 + 新建分支按钮（+），点击后展开内嵌输入行，回车创建并切换；
/// - 本地分支列表当前分支高亮打勾，点击其他分支执行 checkout 并关闭弹层；
/// - 点击远程分支会创建对应的本地跟踪分支并切换过去；
/// - 打开时先用上次缓存渲染，再后台刷新，避免等 libgit2 队列；
/// - 无项目 / 加载失败时显示空状态。
struct BranchPickerPopoverView: View {
    let projects: any ProjectProviding
    let git: any GitProviding
    let viewModel: GitBranchStatusViewModel
    /// 切换 / 新建成功后由本视图置为 false，关闭工具栏按钮的弹层。
    let isPresented: Binding<Bool>
    private let reader: BranchListReader
    private let cacheStore: BranchListCacheStore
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
        .frame(width: 320)
        .frame(minHeight: 220, maxHeight: 420)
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
                .frame(maxWidth: .infinity, minHeight: 80)
        } else if branches.isEmpty {
            emptyState(title: pluginLocalization.string("No Branches"), icon: "arrow.triangle.branch")
        } else if localBranches.isEmpty && remoteBranches.isEmpty {
            emptyState(title: pluginLocalization.string("No Results"), icon: "magnifyingglass")
        } else {
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(localBranches) { branch in
                        row(for: branch)
                    }
                    if !remoteBranches.isEmpty {
                        if !localBranches.isEmpty {
                            Divider()
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                        }
                        remoteSection
                    }
                }
                .padding(8)
            }
            .frame(maxHeight: 300)
        }
    }

    private var remoteSection: some View {
        VStack(spacing: 2) {
            ForEach(remoteBranches) { branch in
                HStack(spacing: 2) {
                    Button {
                        switchRemoteBranch(branch)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "network")
                                .foregroundStyle(.secondary)
                            Text(branch.name)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Spacer()
                            Image(systemName: "arrow.down.to.line")
                                .foregroundStyle(.secondary)
                        }
                        .contentShape(Rectangle())
                        .padding(.leading, 10)
                        .padding(.trailing, 6)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(.plain)
                    .disabled(isPerformingAction)
                    .help(pluginLocalization.string("Checkout locally"))

                    Button {
                        pendingDeletion = .remote(branch.name)
                    } label: {
                        Image(systemName: "trash")
                            .foregroundStyle(.secondary)
                            .padding(6)
                    }
                    .buttonStyle(.plain)
                    .disabled(isPerformingAction)
                    .help(pluginLocalization.string("Delete Remote Branch"))
                    .accessibilityIdentifier("gitok.git.branch.delete-remote.\(branch.name)")
                }
                .padding(.trailing, 4)
            }
        }
    }

    private func emptyState(title: String, icon: String) -> some View {
        VStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 24))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    @ViewBuilder
    private func row(for branch: GitBranchSummary) -> some View {
        let isCurrent = branch.isCurrent || branch.name == viewModel.currentBranch
        let rowButton = Button {
            switchBranch(branch)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: isCurrent ? "checkmark.circle.fill" : "arrow.triangle.branch")
                    .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                Text(branch.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer()
                if isCurrent {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isCurrent ? Color.accentColor.opacity(0.12) : Color.clear)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("gitok.git.branch.option.\(branch.name)")

        if isCurrent {
            rowButton
        } else {
            rowButton.contextMenu {
                Button(role: .destructive) {
                    pendingDeletion = .local(branch)
                } label: {
                    Label(pluginLocalization.string("Delete Local Branch"), systemImage: "trash")
                }
                .accessibilityIdentifier("gitok.git.branch.delete.\(branch.name)")
            }
        }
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
