import AppKit
import Foundation
import LumiUI
import SwiftUI
import Testing
@testable import PluginGitConflictResolver

/// 冲突弹层的悬停回归测试。
///
/// macOS 的 hover 由 `NSTrackingArea` 按坐标派发，暗色遮罩只挡点击、不挡
/// hover；弹层必须通过 `appHoverSuppressed` 显式关闭内容区的悬停。这些用例
/// 锁定「注入开关」和「应用源码只使用 appHover」两件事，防止回归。
///
/// 注意：这里刻意不驱动 RunLoop，且源码扫描不放在 MainActor 上。并行跑测试
/// 时，长时间占用主线程或嵌套 RunLoop 都会让其它异步用例超时。
@Suite("ConflictResolverHoverGate")
struct ConflictResolverHoverGateTests {

    // MARK: - Probe

    private final class SuppressionRecorder {
        var values: [Bool] = []
    }

    private struct SuppressionProbe: View {
        @Environment(\.appHoverSuppressed) private var suppressed
        let recorder: SuppressionRecorder

        var body: some View {
            let _ = recorder.values.append(suppressed)
            Color.clear
        }
    }

    // MARK: - 弹层开关注入

    @Test("弹层未呈现时内容区悬停不被抑制")
    @MainActor
    func idleOverlayDoesNotSuppressContentHover() {
        let recorder = SuppressionRecorder()
        let hosting = makeHosting(recorder: recorder, viewModel: GitConflictResolverViewModel())
        hosting.layoutSubtreeIfNeeded()

        #expect(recorder.values.last == false, "弹层未呈现时内容区悬停不应被抑制")
    }

    @Test("弹层呈现时内容区悬停被抑制")
    @MainActor
    func presentedOverlaySuppressesContentHover() {
        let viewModel = GitConflictResolverViewModel()
        viewModel.update(
            projectURL: URL(fileURLWithPath: "/tmp/conflict-repo"),
            conflictedFiles: ["conflict.txt"],
            isOperationInProgress: true,
            isCherryPicking: false
        )
        #expect(viewModel.isPresented)

        let recorder = SuppressionRecorder()
        let hosting = makeHosting(recorder: recorder, viewModel: viewModel)
        hosting.layoutSubtreeIfNeeded()

        #expect(recorder.values.last == true, "弹层呈现后内容区悬停必须被抑制")
    }

    @MainActor
    private func makeHosting(
        recorder: SuppressionRecorder,
        viewModel: GitConflictResolverViewModel
    ) -> NSHostingView<ConflictResolverOverlayHost> {
        let host = ConflictResolverOverlayHost(
            content: AnyView(SuppressionProbe(recorder: recorder)),
            projects: TestProjectsProviding(),
            git: TestGitProviding(),
            viewModel: viewModel
        )
        let hosting = NSHostingView(rootView: host)
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        return hosting
    }

    // MARK: - 源码卫兵

    @Test("GitOK 源码只通过 appHover 注册悬停")
    func onlyAppHoverIsUsedInAppSources() throws {
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // PluginGitConflictResolverTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // PluginGitConflictResolver
            .deletingLastPathComponent() // Packages
            .deletingLastPathComponent() // GitOK
        let scanRoots = ["Packages", "GitOKApp"].map {
            repoRoot.appendingPathComponent($0, isDirectory: true)
        }

        var offenders: [String] = []
        for root in scanRoots {
            guard let enumerator = FileManager.default.enumerator(
                at: root,
                includingPropertiesForKeys: nil
            ) else { continue }
            while let file = enumerator.nextObject() as? URL {
                let components = Set(file.pathComponents)
                let isSkippedDirectory = file.hasDirectoryPath && (
                    components.contains(".build")
                        || components.contains(".swiftpm")
                        || components.contains("DerivedData")
                        || components.contains("Tests")
                )
                if isSkippedDirectory {
                    enumerator.skipDescendants()
                    continue
                }
                if components.contains(".build")
                    || components.contains(".swiftpm")
                    || components.contains("Tests")
                    || components.contains("DerivedData") {
                    continue
                }
                guard file.pathExtension == "swift" else { continue }
                let text = try String(contentsOf: file, encoding: .utf8)
                // `\b` 排除 `.onHoverChanged` 这类同前缀的无关标识符。
                if text.range(of: "\\.onHover\\b", options: .regularExpression) != nil {
                    offenders.append(file.path.replacingOccurrences(of: repoRoot.path + "/", with: ""))
                }
            }
        }

        #expect(
            offenders.isEmpty,
            "这些源码绕过了 appHover 门控，弹层出现时 hover 会穿透：\(offenders)"
        )
    }
}
