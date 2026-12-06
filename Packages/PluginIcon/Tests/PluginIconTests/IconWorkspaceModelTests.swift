import Foundation
import ProviderProjects
import Testing
@testable import PluginIcon

@MainActor
private final class FakeIconCapability: IconProjectCapability {
    var currentProject: Project?
    init(project: Project?) { self.currentProject = project }
    func addObserver(
        _ callback: @escaping (ProjectProvidingEvent) -> Void
    ) -> any ProjectProvidingObserverHandle {
        FakeIconHandle()
    }
}

private final class FakeIconHandle: ProjectProvidingObserverHandle {
    func cancel() {}
}

@MainActor
@Suite("IconWorkspaceModel")
struct IconWorkspaceModelTests {
    @Test("first source asset import keeps the imported image")
    func firstSourceAssetImportKeepsImage() async throws {
        let projectURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconImport-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: projectURL) }
        let sourceURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("icon-source-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceURL)

        let model = IconWorkspaceModel(
            capability: FakeIconCapability(project: Project(url: projectURL))
        )
        #expect(model.icons.isEmpty)

        model.importSourceAsset(
            IconSourceAsset(
                id: "asset-1",
                title: "Asset",
                url: sourceURL,
                sourceID: IconSourceID.projectImages
            )
        )

        // importSourceAsset 在 MainActor Task 中执行，这里让出主线程等待完成。
        for _ in 0..<100 where model.imageURL == nil {
            await Task.yield()
        }

        #expect(model.icons.count == 1)
        #expect(model.imageURL != nil)
        #expect(model.selectedAssetID == "asset-1")
        let icon = try #require(model.selectedIcon)
        #expect(icon.iconId == "asset-1")
        #expect(icon.imageURL != nil)
    }
}
