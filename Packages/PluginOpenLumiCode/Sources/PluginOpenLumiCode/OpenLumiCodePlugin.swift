import Foundation
import KernelCore
import KitOpenIn

/// OpenLumiCodePlugin — open the current project folder in LumiCode.
///
/// 始终启用（`.alwaysOn`），用户不可禁用；未安装 LumiCode 时不占工具栏位。
@MainActor
public final class OpenLumiCodePlugin: OpenInPluginBase {
    public override var pluginPolicy: PluginEnablePolicy { .alwaysOn }

    public init() {
        super.init(target: .lumiCode)
    }
}
