import Foundation
import KitGit
import LumiUI
import ProviderGit
import ProviderProjects
import SwiftUI

private func loc(_ key: String) -> String {
    WorktreeCleanLocalization.string(key, bundle: .module)
}

/// 工作区干净状态下的信息视图：展示仓库信息与 Git 用户配置。
/// 由 `PluginWorktreeClean` 独立提供（从 CommitDetail 插件迁移）。
struct CleanStateInfoView: View {
    let project: Project
    @ObservedObject var viewModel: WorktreeCleanViewModel
    let git: any GitProviding
    let openUserSettings: (() -> Void)?

    @State private var remotes: [GitRemoteSummary] = []
    @State private var branchName: String?
    @State private var repositoryDiskUsage: Int64?
    @State private var latestTag: String?
    @State private var commitCount: Int?
    @State private var firstCommitDate: Date?
    @State private var isLoadingInfo = true
    @State private var isLoadingDiskUsage = true
    @State private var copiedRemoteNames: Set<String> = []
    @State private var isLocalRepositoryCopied = false
    @State private var isLatestTagCopied = false
    @State private var loadToken = 0
    @State private var infoTask: Task<Void, Never>?
    @State private var diskUsageTask: Task<Void, Never>?
    @State private var infoCancellation: GitProcessCancellation?
    @State private var diskUsageCancellation: GitProcessCancellation?

    private let diskUsageCache = RepositoryDiskUsageCache()

    var body: some View {
        VStack(spacing: 16) {
            // 仓库信息
            AppSettingSection(title: loc("Repository Info"), titleAlignment: .leading) {
                VStack(spacing: 0) {
                    localRepositoryRow

                    Divider().padding(.vertical, 8)
                    repositoryDiskUsageRow

                    if let branchName {
                        Divider().padding(.vertical, 8)
                        currentBranchRow(branchName: branchName)
                    }

                    Divider().padding(.vertical, 8)
                    latestTagRow

                    Divider().padding(.vertical, 8)
                    commitCountRow

                    Divider().padding(.vertical, 8)
                    firstCommitRow

                    if !remotes.isEmpty {
                        Divider().padding(.vertical, 8)
                        ForEach(Array(remotes.enumerated()), id: \.element.name) { index, remote in
                            if index > 0 {
                                Divider().padding(.vertical, 8)
                            }
                            remoteRepositoryRow(for: remote)
                        }
                    } else {
                        Divider().padding(.vertical, 8)
                        noRemoteRow
                    }
                }
            }

            // Git 用户配置
            AppSettingSection(title: loc("Git User Configuration"), titleAlignment: .leading) {
                VStack(spacing: 0) {
                    userNameRow
                    Divider().padding(.vertical, 8)
                    userEmailRow
                }
            }

            GitUserPresetSectionView(
                presets: viewModel.userPresets,
                currentUserName: viewModel.currentUserName,
                currentUserEmail: viewModel.currentUserEmail,
                isLoadingUserConfiguration: viewModel.isLoadingUserConfiguration,
                isApplying: viewModel.isApplyingUserPreset,
                onApply: viewModel.applyUserPreset,
                onManage: openUserSettings
            )

            CollaboratorSectionView(
                collaborators: viewModel.collaborators,
                currentUserName: viewModel.currentUserName,
                currentUserEmail: viewModel.currentUserEmail,
                isLoadingUserConfiguration: viewModel.isLoadingUserConfiguration,
                isApplying: viewModel.isApplyingUserPreset,
                onApply: viewModel.applyCollaborator
            )
        }
        .onAppear(perform: loadInfo)
        .onChange(of: project.url) { _, _ in loadInfo() }
        .onChange(of: viewModel.repositoryInfoRevision) { _, _ in loadInfo() }
        .onDisappear(perform: cancelLoads)
    }

    // MARK: - Repository Disk Usage Row

    private var repositoryDiskUsageRow: some View {
        AppSettingRow(
            title: loc("Disk Usage"),
            description: repositoryDiskUsage.map(Self.byteCountFormatter.string)
                ?? (isLoadingDiskUsage ? "" : loc("Not Available")),
            icon: "internaldrive"
        ) {
            if isLoadingDiskUsage {
                CleanStateInfoSkeletonBar(width: 72)
            }
        }
    }

    // MARK: - Local Repository Row

    private var localRepositoryRow: some View {
        AppSettingRow(
            title: loc("Local Repository"),
            description: project.url.path,
            icon: "folder"
        ) {
            HStack(spacing: 8) {
                Group {
                    if isLocalRepositoryCopied {
                        AppIconButton(systemImage: "checkmark", size: .regular) {
                            copyLocalRepositoryPath()
                        }
                        .foregroundStyle(.green)
                    } else {
                        AppIconButton(systemImage: "doc.on.doc", size: .regular) {
                            copyLocalRepositoryPath()
                        }
                    }
                }
                AppIconButton(systemImage: "folder", size: .regular) {
                    NSWorkspace.shared.activateFileViewerSelecting([project.url])
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isLocalRepositoryCopied)
        }
    }

    // MARK: - Current Branch Row

    private func currentBranchRow(branchName: String) -> some View {
        AppSettingRow(
            title: loc("Current Branch"),
            description: branchName,
            icon: "arrow.triangle.branch"
        ) {
            EmptyView()
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("gitok.repository.info.branch")
    }

    // MARK: - Latest Tag Row

    private var latestTagRow: some View {
        AppSettingRow(
            title: loc("Latest Tag"),
            description: latestTag ?? (isLoadingInfo ? "" : loc("No Tags")),
            icon: "tag"
        ) {
            if isLoadingInfo {
                CleanStateInfoSkeletonBar(width: 84)
            } else if let latestTag, !latestTag.isEmpty {
                Group {
                    if isLatestTagCopied {
                        AppIconButton(systemImage: "checkmark", size: .regular) {
                            copyLatestTag()
                        }
                        .foregroundStyle(.green)
                    } else {
                        AppIconButton(systemImage: "doc.on.doc", size: .regular) {
                            copyLatestTag()
                        }
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: isLatestTagCopied)
            }
        }
    }

    // MARK: - Commit Count Row

    private var commitCountRow: some View {
        AppSettingRow(
            title: loc("Commits"),
            description: commitCount.map(String.init)
                ?? (isLoadingInfo ? "" : loc("Not Available")),
            icon: "number"
        ) {
            if isLoadingInfo {
                CleanStateInfoSkeletonBar(width: 72)
            }
        }
    }

    // MARK: - First Commit Row

    private var firstCommitRow: some View {
        AppSettingRow(
            title: loc("First Commit"),
            description: firstCommitDate.map { Self.dateFormatter.string(from: $0) }
                ?? (isLoadingInfo ? "" : loc("Not Available")),
            icon: "calendar"
        ) {
            if isLoadingInfo {
                CleanStateInfoSkeletonBar(width: 84)
            }
        }
    }

    // MARK: - Remote Repository Row

    private func remoteRepositoryRow(for remote: GitRemoteSummary) -> some View {
        let isCopied = copiedRemoteNames.contains(remote.name)
        return AppSettingRow(
            title: String(format: loc("Remote Repository (%@)"), remote.name),
            description: remote.url,
            icon: "cloud"
        ) {
            HStack(spacing: 8) {
                Group {
                    if isCopied {
                        AppIconButton(
                            systemImage: "checkmark",
                            size: .regular
                        ) {
                            copyRemoteURL(remote)
                        }
                        .foregroundStyle(.green)
                    } else {
                        AppIconButton(
                            systemImage: "doc.on.doc",
                            size: .regular
                        ) {
                            copyRemoteURL(remote)
                        }
                    }
                }
                if let httpsURL = git.webLink(for: remote.url) {
                    AppIconButton(systemImage: "safari", size: .regular) {
                        NSWorkspace.shared.open(httpsURL)
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: isCopied)
        }
    }

    // MARK: - No Remote Row

    private var noRemoteRow: some View {
        AppSettingRow(
            title: loc("Remote Repository"),
            description: loc("Not Configured"),
            icon: "cloud"
        ) {
            EmptyView()
        }
    }

    // MARK: - User Name Row

    private var userNameRow: some View {
        AppSettingRow(
            title: loc("User Name"),
            description: viewModel.currentUserName.isEmpty ? loc("user.name not configured") : viewModel.currentUserName,
            icon: "person"
        ) {
            if viewModel.isLoadingUserConfiguration {
                CleanStateInfoSkeletonBar(width: 72)
            }
        }
    }

    // MARK: - User Email Row

    private var userEmailRow: some View {
        AppSettingRow(
            title: loc("Email"),
            description: viewModel.currentUserEmail.isEmpty ? loc("user.email not configured") : viewModel.currentUserEmail,
            icon: "envelope"
        ) {
            if viewModel.isLoadingUserConfiguration {
                CleanStateInfoSkeletonBar(width: 72)
            }
        }
    }

    // MARK: - Load Data

    @MainActor
    private func loadInfo() {
        loadToken &+= 1
        let token = loadToken
        infoTask?.cancel()
        diskUsageTask?.cancel()
        infoCancellation?.cancel()
        diskUsageCancellation?.cancel()
        infoTask = nil
        diskUsageTask = nil

        let repositoryURL = project.url.standardizedFileURL
        remotes = []
        branchName = nil
        repositoryDiskUsage = nil
        latestTag = nil
        commitCount = nil
        firstCommitDate = nil
        isLoadingInfo = true
        isLoadingDiskUsage = true

        let infoCancellation = GitProcessCancellation(forceKillAfter: 1)
        self.infoCancellation = infoCancellation
        let git = self.git
        infoTask = Task.detached(priority: .utility) {
            // 加载远程仓库
            let loadedRemotes = git.listRemotes(in: repositoryURL)
            guard !infoCancellation.isCancelled else { return }

            // 加载当前分支
            let loadedBranchName = git.currentBranch(in: repositoryURL)
            guard !infoCancellation.isCancelled else { return }

            // 加载当前 HEAD 可追溯到的最近 tag
            let loadedLatestTag = git.latestTag(in: repositoryURL, cancellation: infoCancellation)
            guard !infoCancellation.isCancelled else { return }

            // 加载提交总数（`git rev-list --count HEAD`；空仓库 / 失败时为 nil）
            let loadedCommitCount = try? git.countCommits(in: repositoryURL, cancellation: infoCancellation)
            guard !infoCancellation.isCancelled else { return }

            // 加载第一次提交时间（空仓库 / 失败时为 nil）
            let loadedFirstCommitDate = git.firstCommitDate(
                in: repositoryURL,
                cancellation: infoCancellation
            )
            guard !infoCancellation.isCancelled else { return }

            await MainActor.run {
                guard token == loadToken,
                      project.url.standardizedFileURL == repositoryURL else { return }
                remotes = loadedRemotes
                branchName = loadedBranchName
                latestTag = loadedLatestTag
                commitCount = loadedCommitCount
                firstCommitDate = loadedFirstCommitDate
                isLoadingInfo = false
                infoTask = nil
                self.infoCancellation = nil
            }
        }

        let diskUsageCancellation = GitProcessCancellation()
        self.diskUsageCancellation = diskUsageCancellation
        let cache = diskUsageCache
        diskUsageTask = Task.detached(priority: .utility) {
            // 缓存读写与目录扫描都在后台完成，避免外接卷文件系统调用阻塞主线程。
            let cached = cache.load(at: repositoryURL)
            let freshCache: Int64? = cached.flatMap { value in
                let age = Date().timeIntervalSince(value.measuredAt)
                guard age >= 0, age <= RepositoryDiskUsageCache.maximumAge else { return nil }
                return value.byteCount
            }

            let resolvedByteCount: Int64?
            if let freshCache {
                resolvedByteCount = freshCache
            } else {
                guard !diskUsageCancellation.isCancelled else { return }
                // 统计仓库目录实际分配的文件空间（包含隐藏的 .git，排除生成目录）
                let loadedRepositoryDiskUsage = RepositoryDiskUsage.calculate(
                    at: repositoryURL,
                    cancellation: diskUsageCancellation
                )
                guard !diskUsageCancellation.isCancelled else { return }
                if let loadedRepositoryDiskUsage {
                    cache.store(loadedRepositoryDiskUsage, at: repositoryURL)
                }
                resolvedByteCount = loadedRepositoryDiskUsage
            }

            await MainActor.run {
                guard token == loadToken,
                      project.url.standardizedFileURL == repositoryURL else { return }
                if let resolvedByteCount {
                    repositoryDiskUsage = resolvedByteCount
                }
                isLoadingDiskUsage = false
                diskUsageTask = nil
                self.diskUsageCancellation = nil
            }
        }
    }

    @MainActor
    private func cancelLoads() {
        loadToken &+= 1
        infoTask?.cancel()
        diskUsageTask?.cancel()
        infoCancellation?.cancel()
        diskUsageCancellation?.cancel()
        infoTask = nil
        diskUsageTask = nil
        infoCancellation = nil
        diskUsageCancellation = nil
    }

    // MARK: - Helpers

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyLocalRepositoryPath() {
        copyText(project.url.path)
        isLocalRepositoryCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            isLocalRepositoryCopied = false
        }
    }

    private func copyLatestTag() {
        guard let latestTag else { return }
        copyText(latestTag)
        isLatestTagCopied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            isLatestTagCopied = false
        }
    }

    private func copyRemoteURL(_ remote: GitRemoteSummary) {
        copyText(remote.url)
        copiedRemoteNames.insert(remote.name)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            copiedRemoteNames.remove(remote.name)
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .none
        return formatter
    }()

    private static let byteCountFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.includesUnit = true
        formatter.includesCount = true
        formatter.isAdaptive = true
        return formatter
    }()
}

private struct CleanStateInfoSkeletonBar: View {
    let width: CGFloat

    @LumiTheme private var theme
    @LumiMotionPreferenceReader private var motionPreference
    @State private var isBreathing = false

    var body: some View {
        RoundedRectangle(cornerRadius: 4, style: .continuous)
            .fill(theme.textSecondary.opacity(0.13))
            .frame(width: width, height: 12)
            .opacity(
                motionPreference.allowsMotion
                    ? (isBreathing ? 0.58 : 0.86)
                    : 0.72
            )
            .animation(
                motionPreference.allowsMotion
                    ? .easeInOut(duration: 1.15).repeatForever(autoreverses: true)
                    : nil,
                value: isBreathing
            )
            .onAppear {
                isBreathing = motionPreference.allowsMotion
            }
            .onChange(of: motionPreference.allowsMotion) { _, allowsMotion in
                isBreathing = allowsMotion
            }
            .accessibilityHidden(true)
    }
}
