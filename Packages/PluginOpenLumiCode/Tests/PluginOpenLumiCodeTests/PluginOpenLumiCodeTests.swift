import Foundation
import Testing
@testable import PluginOpenLumiCode

@Suite("PluginOpenLumiCode")
@MainActor
struct PluginOpenLumiCodeTests {
    @Test("插件身份与策略")
    func identity() {
        let plugin = OpenLumiCodePlugin()
        #expect(plugin.id == "com.coffic.gitok.plugin.open-lumiCode")
        #expect(plugin.pluginPolicy == .alwaysOn)
        #expect(plugin.target.rawValue == "lumiCode")
        #expect(plugin.metadata.name == "Open LumiCode")
        #expect(plugin.metadata.policy == .alwaysOn)
    }
}
