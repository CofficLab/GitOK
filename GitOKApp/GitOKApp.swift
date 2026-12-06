import AppKit
import KitGitOKLocalization
import KitGitOKUpdate
import LumiFactory
import SwiftUI

@main
struct GitOKApp: App {
    /// 共享应用代理：`gitok://` URL / 文件打开事件排队补发、设置深链、
    /// Dock 重开主窗口，全部由 HostManifest 解释。
    @NSApplicationDelegateAdaptor(HostAppDelegate.self) private var appDelegate
    @StateObject private var bootstrapper: KernelBootstrapper

    init() {
        // GitOK 是单窗口应用：关闭 macOS 的自动窗口标签页，
        // 否则系统会在「显示」菜单里注入「显示标签页栏 / 合并所有窗口」，
        // 并允许 ⌘T 把窗口合并成原生标签页。
        // 必须早于任何窗口创建，因此放在 App init 中设置。
        NSWindow.allowsAutomaticWindowTabbing = false

        HostAppDelegate.prepareForLaunch()
        AppUpdateBootstrap.start()

        let bootstrapper = KernelBootstrapper(
            manifest: GitOKHostManifest.make {
                UpdateService.shared.checkForUpdates()
            }
        )
        _bootstrapper = StateObject(wrappedValue: bootstrapper)
        appDelegate.bootstrapper = bootstrapper
    }

    var body: some Scene {
        // Window（而非 WindowGroup）+ 无标题栏 + 统一工具栏 + 设置窗 + 命令，
        // 全部由共享壳提供；AX 就绪标记走 1×1 overlay（见 GitOKHostManifest）。
        // 这里用同构场景而非直接返回 HostMacScenes，是为了在两个窗口内容外
        // 包一层 GitOKLanguageHost：切换界面语言后重建视图树、应用 locale。
        GitOKHostScenes(bootstrapper: bootstrapper)
    }
}

/// 与 `HostMacScenes` 同构的 macOS 场景，额外为两个窗口挂载
/// `GitOKLanguageHost`，让语言切换即时生效。
private struct GitOKHostScenes: Scene {
    let bootstrapper: KernelBootstrapper

    var body: some Scene {
        let identity = bootstrapper.manifest.identity

        Window(identity.appName, id: identity.mainWindowID) {
            GitOKLanguageHost {
                HostRootWindowView(bootstrapper: bootstrapper)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(
            width: identity.mainWindowDefaultSize.width,
            height: identity.mainWindowDefaultSize.height
        )

        Window(appLocalization.string("Settings"), id: identity.settingsWindowID) {
            GitOKLanguageHost {
                HostSettingsWindowView(bootstrapper: bootstrapper)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified(showsTitle: false))
        .defaultSize(
            width: identity.settingsWindowDefaultSize.width,
            height: identity.settingsWindowDefaultSize.height
        )
        .commands {
            HostCommands(bootstrapper: bootstrapper)
        }
    }
}