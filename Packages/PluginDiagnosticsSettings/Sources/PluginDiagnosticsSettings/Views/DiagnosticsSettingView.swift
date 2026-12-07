import AppKit
import LumiUI
import ProviderStorage
import SwiftUI

/// 诊断设置视图：状态 + 诊断信息操作（对齐旧版 DiagnosticsSettingView）。
public struct DiagnosticsSettingView: View {
    /// 真实数据根目录（由宿主注入 `StorageProviding.dataRootDirectory`）。
    private let dataRootDirectory: URL?
    @State private var copiedReport = false

    public init(dataRootDirectory: URL? = nil) {
        self.dataRootDirectory = dataRootDirectory
    }

    public var body: some View {
        AppSettingsContentScaffold(maxContentWidth: nil) {
            VStack(alignment: .leading, spacing: 16) {
                statusSection
                actionsSection
            }
        }
        .navigationTitle(Text(pluginLocalization.string("Diagnostics")))
    }

    private var statusSection: some View {
        AppSettingSection(title: pluginLocalization.string("Status"), titleAlignment: .leading) {
            AppSettingRow(
                title: pluginLocalization.string("Last launch"),
                description: pluginLocalization.string("Normal"),
                icon: "checkmark.circle"
            ) {
                EmptyView()
            }
        }
    }

    private var actionsSection: some View {
        AppSettingSection(title: pluginLocalization.string("Diagnostic information"), titleAlignment: .leading) {
            VStack(spacing: 0) {
                AppSettingRow(
                    title: pluginLocalization.string("Copy diagnostic information"),
                    description: copiedReport ? pluginLocalization.string("Copied to clipboard") : pluginLocalization.string("Copy app, git and system info to the clipboard"),
                    icon: "doc.on.doc"
                ) {
                    EmptyView()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    copyDiagnosticReport()
                }
                Divider()
                AppSettingRow(
                    title: pluginLocalization.string("Open Application Support"),
                    description: pluginLocalization.string("Reveal the GitOK data directory in Finder"),
                    icon: "folder"
                ) {
                    EmptyView()
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    openApplicationSupport()
                }
            }
        }
    }

    private func copyDiagnosticReport() {
        let report = DiagnosticReport.text()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(report, forType: .string)
        copiedReport = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            copiedReport = false
        }
    }

    private func openApplicationSupport() {
        let url = dataRootDirectory ?? DefaultStorageProvider.makeDefaultDataRootDirectory()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
}
