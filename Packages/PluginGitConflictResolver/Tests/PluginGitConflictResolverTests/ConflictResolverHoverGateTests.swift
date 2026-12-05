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
@MainActor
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

    @Test("弹层呈现时抑制内容悬停，关闭后恢复")
    func overlaySuppressesContentHover() {
        let viewModel = GitConflictResolverViewModel()
        let recorder = SuppressionRecorder()
        let host = ConflictResolverOverlayHost(
            content: AnyView(SuppressionProbe(recorder: recorder)),
            projects: TestProjectsProviding(),
            git: TestGitProviding(),
            viewModel: viewModel
        )
        let hosting = NSHostingView(rootView: host)
        hosting.frame = NSRect(x: 0, y: 0, width: 400, height: 300)
        render(hosting)

        #expect(recorder.values.last == false, "弹层未呈现时内容区悬停不应被抑制")

        viewModel.update(
            projectURL: URL(fileURLWithPath: "/tmp/conflict-repo"),
            conflictedFiles: ["conflict.txt"],
            isOperationInProgress: true,
            isCherryPicking: false
        )
        render(hosting)

        #expect(viewModel.isPresented)
        #expect(recorder.values.contains(true), "弹层呈现后内容区悬停必须被抑制")
        #expect(recorder.values.last == true)

        viewModel.dismiss()
        render(hosting)

        #expect(!viewModel.isPresented)
        #expect(recorder.values.last == false, "弹层关闭后内容区悬停必须恢复")
    }

    private func render(_ hosting: NSHostingView<some View>) {
        hosting.layoutSubtreeIfNeeded()
        let deadline = Date().addingTimeInterval(0.2)
        while Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            hosting.layoutSubtreeIfNeeded()
        }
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
