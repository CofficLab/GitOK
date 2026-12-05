import AppKit
import KitGit
import KitOpenIn
import LumiUI
import ProviderProjects
import ProviderGit
import SwiftUI

/// 冲突文件列表：展示合并中的冲突文件，可复制路径或定位到 Finder。
public struct ConflictResolverList: View {
    let projects: any ProjectProviding
    let git: any GitProviding
    @ObservedObject private var viewModel: GitConflictResolverViewModel
    private let onDismiss: (() -> Void)?
    @State private var conflictDiff: String?
    @State private var isActionRunning = false
    @State private var actionError: String?
    @State private var showAbortConfirmation = false
    @State private var moreActionsFile: String?

    public init(
        projects: any ProjectProviding,
        git: any GitProviding,
        viewModel: GitConflictResolverViewModel,
        onDismiss: (() -> Void)? = nil
    ) {
        self.projects = projects
        self.git = git
        _viewModel = ObservedObject(wrappedValue: viewModel)
        self.onDismiss = onDismiss
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
                .padding(.horizontal, DesignTokens.Spacing.md)
            actionBar
                .padding(.horizontal, DesignTokens.Spacing.md)
            if let actionError {
                AppErrorBanner(message: LocalizedStringKey(actionError))
                    .padding(.horizontal, DesignTokens.Spacing.md)
            }
            AppDivider()
                .padding(.horizontal, DesignTokens.Spacing.md)
            conflictList
        }
        .padding(.vertical, DesignTokens.Spacing.md)
        .alert(
            pluginLocalization.string(viewModel.isCherryPicking ? "Confirm Abort Cherry-pick?" : "Confirm Abort Merge?"),
            isPresented: $showAbortConfirmation
        ) {
            Button(pluginLocalization.string("Cancel"), role: .cancel) {}
            Button(
                pluginLocalization.string(viewModel.isCherryPicking ? "Abort Cherry-pick" : "Abort Merge"),
                role: .destructive
            ) {
                abortMerge()
            }
        } message: {
            Text(pluginLocalization.string(viewModel.isCherryPicking
                    ? "This discards the in-progress cherry-pick and restores the pre-cherry-pick state."
                    : "This discards the in-progress merge and restores the pre-merge state."))
        }
        .sheet(
            isPresented: Binding(
                get: { conflictDiff != nil },
                set: { isPresented in
                    if !isPresented { conflictDiff = nil }
                }
            )
        ) {
            ScrollView {
                Text(conflictDiff ?? "")
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(16)
            }
            .frame(minWidth: 640, minHeight: 420)
        }
    }

    /// 冲突文件列表区域。
    ///
    /// 这个 ScrollView 刻意撑满弹层宽度（不参与外层的水平内边距），滚动条
    /// 因此会绘制在面板的 trailing 边缘，而不是内缩一个 padding。滚动内容的
    /// 水平内边距由内层 VStack 自行保留，所以文件行不会贴到面板圆角上。
    private var conflictList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if viewModel.isLoading && !viewModel.hasLoadedSnapshot {
                    AppStatusBanner(
                        kind: .loading,
                        title: pluginLocalization.string("Checking conflicts…"),
                        message: pluginLocalization.string("Reading the current Git operation.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 120)
                } else if !viewModel.displayedConflictFiles.isEmpty {
                    ForEach(viewModel.displayedConflictFiles, id: \.self) { file in
                        conflictRow(
                            file,
                            isResolved: viewModel.isConflictFileResolved(file)
                        )
                    }
                } else if viewModel.isOperationInProgress && viewModel.hasAutoResolvableConflicts {
                    // 只剩可自动解决的冲突时不展示「可以继续」：继续按钮此刻
                    // 仍被禁用，需要先让用户执行一次自动解决。
                    VStack(spacing: DesignTokens.Spacing.md) {
                        AppStatusBanner(
                            kind: .info,
                            title: pluginLocalization.string("Conflicts Can Be Resolved Automatically"),
                            message: pluginLocalization.string(
                                "Only one-sided or deleted-on-both-sides entries remain. Resolving them stages the merge result without editing files."
                            )
                        )
                        .frame(maxWidth: .infinity, minHeight: 120)

                        AppButton(
                            pluginLocalization.string("Resolve Automatically"),
                            systemImage: "wand.and.stars",
                            style: .primary,
                            size: .small,
                            action: resolveAutomatically
                        )
                        .disabled(isActionRunning)
                        .accessibilityIdentifier("gitok.git.conflict.resolve-automatically-card")
                    }
                    .frame(maxWidth: .infinity)
                } else if viewModel.isOperationInProgress {
                    // 正文区没有文件行可展示时才使用这里的圆形「继续」按钮；
                    // 正文区有文件行（含已解决/已暂存的文件）时，该入口位于顶部操作栏。
                    VStack(spacing: DesignTokens.Spacing.md) {
                        AppStatusBanner(
                            kind: .success,
                            title: pluginLocalization.string(viewModel.isCherryPicking ? "Cherry-pick is ready to continue" : "Merge ready to complete"),
                            message: pluginLocalization.string(viewModel.isCherryPicking
                                    ? "All conflicts are resolved. Continue the cherry-pick to finish it."
                                    : "All conflicts are resolved. Continue the merge to create the merge commit.")
                        )
                        .frame(maxWidth: .infinity, minHeight: 120)

                        ContinueMergeCardButton(
                            title: pluginLocalization.string(viewModel.isCherryPicking ? "Continue Cherry-pick" : "Continue Merge"),
                            systemImage: "arrow.right.circle.fill",
                            isDisabled: !presentation.canContinue,
                            action: continueMerge
                        )
                    }
                    .frame(maxWidth: .infinity)
                } else if viewModel.conflictedFiles.isEmpty {
                    AppEmptyState(
                        icon: "checkmark.circle",
                        title: pluginLocalization.string("No merge conflicts")
                    )
                    .frame(maxWidth: .infinity, minHeight: 120)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
        }
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 12) {
            GlassSectionHeader(
                icon: "exclamationmark.triangle.fill",
                title: pluginLocalization.string("Conflict Resolution"),
                subtitle: headerSubtitle,
                iconColor: theme.warning,
                spacing: DesignTokens.Spacing.xs
            )
            Spacer(minLength: 0)
            if let onDismiss {
                AppCircularIconButton(
                    systemImage: "xmark",
                    accessibilityLabel: pluginLocalization.string("Close"),
                    size: 28,
                    action: onDismiss
                )
                .help(pluginLocalization.string("Close"))
                .accessibilityIdentifier("gitok.git.conflict.close")
            }
        }
    }

    private var headerSubtitle: String {
        presentation.localizedSummary
    }

    /// 派生展示状态的单一来源。
    private var presentation: ConflictResolverPresentation {
        ConflictResolverPresentation(viewModel: viewModel, isActionRunning: isActionRunning)
    }

    private var actionBar: some View {
        HStack(spacing: 8) {
            // 正文区还有人工文件行时由顶部操作栏提供自动解决入口；
            // 只剩自动冲突时入口在正文区，避免同一弹层出现两个相同按钮。
            if presentation.canAutoResolve && viewModel.hasContentRows {
                AppButton(
                    pluginLocalization.string("Resolve Automatically"),
                    systemImage: "wand.and.stars",
                    style: .primary,
                    size: .small,
                    action: resolveAutomatically
                )
                .disabled(isActionRunning)
                .accessibilityIdentifier("gitok.git.conflict.resolve-automatically")
            }

            // 有待暂存文件就保留按钮，执行动作时置灰而非消失：
            // 按钮在操作过程中忽隐忽现会让用户以为状态变了。
            if !presentation.pendingStageFiles.isEmpty {
                AppButton(
                    pluginLocalization.string("Stage Resolved Files"),
                    systemImage: "checkmark.circle",
                    style: .primary,
                    size: .small,
                    action: stageResolvedFiles
                )
                .disabled(isActionRunning)
                .accessibilityIdentifier("gitok.git.conflict.stage")
            }

            if isActionRunning {
                ProgressView()
                    .controlSize(.small)
            }

            Spacer(minLength: DesignTokens.Spacing.xl)

            if viewModel.showsToolbarContinueAction {
                AppButton(
                    pluginLocalization.string(viewModel.isCherryPicking ? "Continue Cherry-pick" : "Continue Merge"),
                    systemImage: "arrow.right.circle.fill",
                    // 还有文件待暂存时，「暂存已解决文件」是当前主操作，
                    // 继续入口退为次要样式，避免两个主按钮争夺注意力。
                    style: presentation.isContinuePrimaryAction ? .primary : .secondary,
                    size: .small,
                    action: continueMerge
                )
                .disabled(!presentation.canContinue)
                .accessibilityIdentifier("gitok.git.conflict.continue")
            }

            AppButton(
                pluginLocalization.string(viewModel.isCherryPicking ? "Abort Cherry-pick" : "Abort Merge"),
                systemImage: "xmark.circle",
                style: .destructive,
                size: .small,
                action: { showAbortConfirmation = true }
            )
            .disabled(!presentation.canAbort)
            .accessibilityIdentifier("gitok.git.conflict.abort")
        }
    }

    private func conflictRow(_ file: String, isResolved: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isResolved ? "checkmark.circle.fill" : "exclamationmark.triangle")
                .foregroundStyle(isResolved ? theme.success : theme.warning)
            Text(file)
                .font(.system(size: 13))
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if isResolved {
                AppTag(
                    viewModel.conflictedFiles.contains(file)
                        ? pluginLocalization.string("Resolved; stage to continue")
                        : pluginLocalization.string("Staged"),
                    systemImage: viewModel.conflictedFiles.contains(file) ? "checkmark" : "checkmark.circle.fill",
                    style: .accent
                )
            }
            AppIconButton(systemImage: "doc.on.doc", label: pluginLocalization.string("Copy Path"), tint: theme.textSecondary) {
                copyText(file)
            }
            AppIconButton(systemImage: "folder", label: pluginLocalization.string("Reveal in Finder"), tint: theme.textSecondary) {
                reveal(file)
            }
            AppIconButton(systemImage: "ellipsis.circle", tint: theme.textSecondary) {
                moreActionsFile = moreActionsFile == file ? nil : file
            }
            .accessibilityLabel(pluginLocalization.string("More Actions"))
            .help(pluginLocalization.string("More Actions"))
            .disabled(isActionRunning)
            .accessibilityIdentifier("gitok.git.conflict.more.\(file)")
            .popover(
                isPresented: moreActionsBinding(for: file),
                arrowEdge: .bottom
            ) {
                ConflictFileActionsPopover(
                    onUseOurs: {
                        moreActionsFile = nil
                        checkout(file, version: .ours)
                    },
                    onUseTheirs: {
                        moreActionsFile = nil
                        checkout(file, version: .theirs)
                    },
                    onUseBase: {
                        moreActionsFile = nil
                        checkout(file, version: .base)
                    },
                    onOpenInVSCode: {
                        moreActionsFile = nil
                        openInVSCode(file)
                    },
                    onViewDiff: {
                        moreActionsFile = nil
                        showDiff(file)
                    }
                )
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .appSurface(
            style: .listRow,
            cornerRadius: DesignTokens.Radius.sm,
            borderColor: theme.appSubtleBorder
        )
    }

    private func moreActionsBinding(for file: String) -> Binding<Bool> {
        Binding(
            get: { moreActionsFile == file },
            set: { isPresented in
                if !isPresented, moreActionsFile == file {
                    moreActionsFile = nil
                }
            }
        )
    }

    private func checkout(_ file: String, version: GitMergeFileVersion) {
        guard let url = projects.currentProject?.url else { return }
        isActionRunning = true
        actionError = nil
        Task.detached(priority: .userInitiated) {
            do {
                try git.checkoutMergeFileVersion(path: file, version: version, in: url)
                await MainActor.run {
                    isActionRunning = false
                    projects.notifyDataChanged()
                }
            } catch {
                await MainActor.run {
                    isActionRunning = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func stageResolvedFiles() {
        let files = presentation.pendingStageFiles
        guard let url = projects.currentProject?.url,
              !files.isEmpty else { return }
        isActionRunning = true
        actionError = nil
        Task.detached(priority: .userInitiated) {
            do {
                try git.stageFiles(files, in: url)
                await MainActor.run {
                    isActionRunning = false
                    projects.notifyDataChanged()
                }
            } catch {
                await MainActor.run {
                    isActionRunning = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    /// 一次性解决不需要人工判断的冲突：单侧新增按工作区内容暂存，
    /// 双方删除则把索引条目还原到 HEAD（路径不在 HEAD 时即移除条目）。
    private func resolveAutomatically() {
        let stageFiles = viewModel.autoStageFiles
        let deletionFiles = viewModel.autoDeletionFiles
        guard let url = projects.currentProject?.url,
              !stageFiles.isEmpty || !deletionFiles.isEmpty else { return }
        isActionRunning = true
        actionError = nil
        Task.detached(priority: .userInitiated) {
            do {
                if !stageFiles.isEmpty {
                    try git.stageFiles(stageFiles, in: url)
                }
                if !deletionFiles.isEmpty {
                    try git.unstageFiles(deletionFiles, in: url)
                }
                await MainActor.run {
                    isActionRunning = false
                    projects.notifyDataChanged()
                }
            } catch {
                await MainActor.run {
                    isActionRunning = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func continueMerge() {
        guard let url = projects.currentProject?.url else { return }
        guard viewModel.conflictedFiles.isEmpty else {
            actionError = pluginLocalization.string(viewModel.isCherryPicking
                    ? "Resolve all conflicts before continuing the cherry-pick."
                    : "Resolve all conflicts before continuing the merge.")
            return
        }
        isActionRunning = true
        actionError = nil
        let cherryPicking = viewModel.isCherryPicking
        Task.detached(priority: .userInitiated) {
            do {
                if cherryPicking {
                    _ = try git.continueCherryPick(in: url)
                } else {
                    _ = try git.continueMerge(in: url)
                }
                await MainActor.run {
                    isActionRunning = false
                    projects.notifyDataChanged()
                }
            } catch {
                await MainActor.run {
                    isActionRunning = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func abortMerge() {
        guard let url = projects.currentProject?.url else { return }
        isActionRunning = true
        actionError = nil
        let cherryPicking = viewModel.isCherryPicking
        Task.detached(priority: .userInitiated) {
            do {
                if cherryPicking {
                    _ = try git.abortCherryPick(in: url)
                } else {
                    _ = try git.abortMerge(in: url)
                }
                await MainActor.run {
                    isActionRunning = false
                    projects.notifyDataChanged()
                }
            } catch {
                await MainActor.run {
                    isActionRunning = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func showDiff(_ file: String) {
        guard let url = projects.currentProject?.url else { return }
        isActionRunning = true
        actionError = nil
        Task.detached(priority: .userInitiated) {
            do {
                let diff = try git.mergeFileDiff(path: file, in: url)
                await MainActor.run {
                    isActionRunning = false
                    conflictDiff = diff
                }
            } catch {
                await MainActor.run {
                    isActionRunning = false
                    actionError = error.localizedDescription
                }
            }
        }
    }

    private func copyText(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func reveal(_ file: String) {
        guard let url = projects.currentProject?.url else { return }
        let target = url.appendingPathComponent(file)
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    private func openInVSCode(_ file: String) {
        guard let url = projects.currentProject?.url else { return }
        AppLauncher.openFile(url.appendingPathComponent(file), in: .vscode)
    }

    @LumiTheme private var theme: LumiUITheme
}

private struct ConflictFileActionsPopover: View {
    let onUseOurs: () -> Void
    let onUseTheirs: () -> Void
    let onUseBase: () -> Void
    let onOpenInVSCode: () -> Void
    let onViewDiff: () -> Void

    var body: some View {
        AppCard(
            style: .elevated,
            cornerRadius: DesignTokens.Radius.sm,
            padding: EdgeInsets(
                top: DesignTokens.Spacing.sm,
                leading: DesignTokens.Spacing.sm,
                bottom: DesignTokens.Spacing.sm,
                trailing: DesignTokens.Spacing.sm
            ),
            showShadow: false
        ) {
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                ConflictFileActionButton(
                    title: pluginLocalization.string("Use Ours"),
                    systemImage: "arrow.left",
                    style: .ghost,
                    identifier: "gitok.git.conflict.use-ours",
                    action: onUseOurs
                )
                ConflictFileActionButton(
                    title: pluginLocalization.string("Use Theirs"),
                    systemImage: "arrow.right",
                    style: .ghost,
                    identifier: "gitok.git.conflict.use-theirs",
                    action: onUseTheirs
                )
                ConflictFileActionButton(
                    title: pluginLocalization.string("Use Base"),
                    systemImage: "arrow.uturn.backward",
                    style: .ghost,
                    identifier: "gitok.git.conflict.use-base",
                    action: onUseBase
                )
                ConflictFileActionButton(
                    title: pluginLocalization.string("Open in VS Code"),
                    systemImage: "chevron.left.forwardslash.chevron.right",
                    style: .ghost,
                    identifier: "gitok.git.conflict.open-editor",
                    action: onOpenInVSCode
                )
                AppDivider()
                ConflictFileActionButton(
                    title: pluginLocalization.string("View Conflict Diff"),
                    systemImage: "doc.text.magnifyingglass",
                    style: .secondary,
                    identifier: "gitok.git.conflict.view-diff",
                    action: onViewDiff
                )
            }
        }
        .frame(width: 220)
    }
}

private struct ConflictFileActionButton: View {
    enum Style {
        case ghost
        case secondary
    }

    let title: String
    let systemImage: String
    let style: Style
    let identifier: String
    let action: () -> Void

    @LumiTheme private var theme: LumiUITheme
    @LumiMotionPreferenceReader private var motionPreference
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: systemImage)
                    .frame(width: 16)
                Text(title)
                Spacer(minLength: 0)
            }
            .font(DesignTokens.Typography.caption1)
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(backgroundColor)
            .overlay(
                RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous)
                    .stroke(theme.appSubtleBorder.opacity(isHovered ? 1 : 0), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.sm, style: .continuous))
            .scaleEffect(
                isHovered && motionPreference.allowsMotion
                    ? LumiMotion.hoverScale
                    : 1
            )
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityIdentifier(identifier)
        .appHover { hovering in
            LumiMotion.animate(
                LumiMotion.enabled(LumiMotion.hover, preference: motionPreference)
            ) {
                isHovered = hovering
            }
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .ghost:
            theme.primary
        case .secondary:
            theme.textPrimary
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .ghost:
            isHovered ? theme.appAccentSoftFill : .clear
        case .secondary:
            isHovered ? theme.appListRowHoverBackground : theme.appStatusMutedFill
        }
    }
}

/// 圆形「继续合并」按钮：绿色圆形按钮（内含箭头图标）+ 下方文字标签。
/// 只在弹层正文区没有文件行可展示时使用；正文区有文件行时改由顶部
/// 操作栏的「继续」按钮提供入口，避免同一屏出现两个相同入口。
private struct ContinueMergeCardButton: View {
    let title: String
    let systemImage: String
    let isDisabled: Bool
    let action: () -> Void

    @LumiTheme private var theme: LumiUITheme
    @LumiMotionPreferenceReader private var motionPreference
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                ZStack {
                    Circle()
                        .fill(backgroundColor)
                        .frame(width: 64, height: 64)
                        .shadow(
                            color: isDisabled ? .clear : Color.black.opacity(0.16),
                            radius: 10,
                            x: 0,
                            y: 4
                        )

                    Image(systemName: systemImage)
                        .font(.system(size: 26, weight: .semibold))
                        .foregroundStyle(foregroundColor)
                }

                Text(title)
                    .font(DesignTokens.Typography.callout.weight(.medium))
                    .foregroundStyle(titleColor)
            }
            .padding(.horizontal, DesignTokens.Spacing.lg)
            .padding(.vertical, DesignTokens.Spacing.sm)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .accessibilityIdentifier("gitok.git.conflict.continue-card")
        .scaleEffect(
            isEffectivelyHovered && motionPreference.allowsMotion
                ? LumiMotion.hoverScale
                : 1
        )
        .appHover { hovering in
            LumiMotion.animate(
                LumiMotion.enabled(LumiMotion.hover, preference: motionPreference)
            ) {
                isHovered = hovering && !isDisabled
            }
        }
    }

    private var isEffectivelyHovered: Bool {
        isHovered && !isDisabled
    }

    private var foregroundColor: Color {
        isDisabled ? theme.primary.opacity(0.72) : .white
    }

    private var backgroundColor: Color {
        if isDisabled {
            return theme.primary.opacity(0.14)
        }
        return isEffectivelyHovered ? theme.primary.opacity(0.9) : theme.primary
    }

    private var titleColor: Color {
        isDisabled ? theme.primary.opacity(0.5) : theme.primary
    }
}
