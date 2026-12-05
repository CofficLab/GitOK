import LumiUI
import ProviderProjects
import ProviderGit
import SwiftUI

/// 根视图级冲突弹层宿主。
///
/// 冲突产生时由 ViewModel 自动打开；状态栏入口也通过同一个 ViewModel
/// 打开。根视图 Overlay 保证弹层不依赖某个局部控件或当前工作场景。
@MainActor
struct ConflictResolverOverlayHost: View {
    let content: AnyView
    let projects: any ProjectProviding
    let git: any GitProviding
    @ObservedObject var viewModel: GitConflictResolverViewModel
    @LumiTheme private var theme

    var body: some View {
        ZStack {
            content
                // macOS 的 hover 由 NSTrackingArea 按坐标派发，暗色遮罩只挡
                // 点击、不挡 hover；弹层呈现时必须显式抑制下层悬停。
                .environment(\.appHoverSuppressed, viewModel.isPresented)

            if viewModel.isPresented {
                Color.black
                    // Dark UIs need a deep dim to establish modal focus.
                    .opacity(0.4)
                    .ignoresSafeArea()
                    .transition(.opacity)

                ConflictResolverList(
                    projects: projects,
                    git: git,
                    viewModel: viewModel,
                    onDismiss: viewModel.dismiss
                )
                .frame(width: 680, height: 560)
                // A modal needs a stable surface. Using regularMaterial here made
                // the dialog inherit the dimmed workspace and appear gray.
                // elevatedSurface keeps the panel visibly above the window
                // background (surface), which plain .panel cannot.
                .appSurface(
                    style: .custom(theme.elevatedSurface),
                    cornerRadius: 12,
                    borderColor: theme.textSecondary.opacity(0.3)
                )
                .appClipRounded(12)
                .shadow(
                    color: Color.black.opacity(0.5),
                    radius: 32,
                    y: 12
                )
                .transition(.scale(scale: 0.96).combined(with: .opacity))
                .zIndex(1)
                // Identity the whole panel surface for UI tests. Attaching the
                // identifier to a leaf like the header text would make every
                // descendant inherit it, so a lookup by identifier would match
                // the first child instead of the panel geometry.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("gitok.git.conflict.panel")
            }
        }
        .animation(.easeInOut(duration: 0.18), value: viewModel.isPresented)
    }
}
