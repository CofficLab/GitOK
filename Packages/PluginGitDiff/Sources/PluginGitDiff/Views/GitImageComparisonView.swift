import AppKit
import LumiUI
import SwiftUI

/// 图片 diff 的对比预览。
///
/// 修改场景并排展示旧版（左）与新版（右）；新增、删除场景只有一个版本时
/// 直接展示该版本，不需要版本切换控件。
struct GitImageComparisonPreview: View {
    let currentData: Data?
    let previousData: Data?
    let path: String
    @LumiTheme private var theme

    private enum Version {
        case previous
        case current

        var captionKey: String {
            switch self {
            case .previous: "Previous"
            case .current: "New"
            }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            AppDivider()
            content
        }
        .background(theme.surface)
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "photo")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(theme.primary)
            VStack(alignment: .leading, spacing: 2) {
                Text(changeTitle)
                    .font(.appBodyEmphasized)
                Text(path)
                    .font(.appCaption)
                    .foregroundStyle(theme.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button {
                openInDefaultApp()
            } label: {
                Label(GitDiffLocalization.string("Open", bundle: .module), systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var content: some View {
        switch (previousData, currentData) {
        case let (previous?, current?):
            HStack(spacing: 0) {
                imagePanel(version: .previous, data: previous)
                Divider()
                imagePanel(version: .current, data: current)
            }
        case let (previous?, nil):
            imagePanel(version: .previous, data: previous)
        case let (nil, current?):
            imagePanel(version: .current, data: current)
        case (nil, nil):
            unavailable
        }
    }

    private func imagePanel(version: Version, data: Data) -> some View {
        VStack(spacing: 0) {
            Text(panelCaption(version: version, data: data))
                .font(.appCaptionEmphasized)
                .foregroundStyle(theme.textSecondary)
                .padding(.vertical, 8)
            if let image = NSImage(data: data) {
                // SVG 与透明 PNG 常用深色线条，直接放在暗色 theme.surface 上会看不清。
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .padding(16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.white)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(Color.black.opacity(0.1), lineWidth: 1)
                    )
                    .padding(16)
            } else {
                unavailable
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var unavailable: some View {
        AppEmptyState(
            icon: "photo",
            title: GitDiffLocalization.string("Image Preview Unavailable", bundle: .module),
            description: GitDiffLocalization.string("The selected version is not a valid image.", bundle: .module)
        )
    }

    private var changeTitle: String {
        switch (currentData != nil, previousData != nil) {
        case (true, true):
            GitDiffLocalization.string("Image Change Preview", bundle: .module)
        case (true, false):
            GitDiffLocalization.string("Added Image", bundle: .module)
        case (false, true):
            GitDiffLocalization.string("Deleted Image", bundle: .module)
        default:
            GitDiffLocalization.string("Image Preview", bundle: .module)
        }
    }

    private func panelCaption(version: Version, data: Data) -> String {
        let label = GitDiffLocalization.string(version.captionKey, bundle: .module)
        let size = ByteCountFormatter.string(fromByteCount: Int64(data.count), countStyle: .file)
        return String(format: GitDiffLocalization.string("%@ · %@", bundle: .module), label, size)
    }

    private func openInDefaultApp() {
        guard let data = currentData ?? previousData else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitOK-DiffPreview", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let filename = URL(fileURLWithPath: path).lastPathComponent
        let destination = directory.appendingPathComponent(filename.isEmpty ? "preview.png" : filename)
        do {
            try data.write(to: destination, options: .atomic)
            NSWorkspace.shared.open(destination)
        } catch {
            // The inline preview remains available when opening externally fails.
        }
    }
}
