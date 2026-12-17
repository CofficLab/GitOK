import Foundation
import ProviderProjects
import Testing
@testable import PluginIcon

@MainActor
private final class FakeIconCapability: IconProjectCapability {
    var currentProject: Project?
    private var callbacks: [(ProjectProvidingEvent) -> Void] = []

    init(project: Project?) { self.currentProject = project }

    func addObserver(
        _ callback: @escaping (ProjectProvidingEvent) -> Void
    ) -> any ProjectProvidingObserverHandle {
        callbacks.append(callback)
        return FakeIconHandle()
    }

    func send(_ event: ProjectProvidingEvent) {
        for callback in callbacks {
            callback(event)
        }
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

    @Test("project selection observer reloads icons asynchronously")
    func projectSelectionObserverReloadsIcons() async throws {
        let projectA = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconSelectionA-\(UUID().uuidString)")
        let projectB = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconSelectionB-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: projectA)
            try? FileManager.default.removeItem(at: projectB)
        }
        let repository = IconRepository()
        let iconA = try repository.createIcon(in: projectA, title: "A")
        let iconB = try repository.createIcon(in: projectB, title: "B")

        let cap = FakeIconCapability(project: Project(url: projectA))
        let model = IconWorkspaceModel(
            capability: cap,
            repository: repository,
            sourceProvider: EmptyIconSourceProvider()
        )
        let observer = IconProjectObserver(capability: cap, viewModel: model)
        defer { observer.cancel() }

        let loadedA = await waitUntilIcon { model.selectedIcon?.title == iconA.title }
        #expect(loadedA)

        cap.currentProject = Project(url: projectB)
        cap.send(.selectionChanged(projectID: cap.currentProject?.id))

        let loadedB = await waitUntilIcon { model.selectedIcon?.title == iconB.title }
        #expect(loadedB)
        #expect(model.icons.map(\.path) == [iconB.path])
    }

    @Test("stale selection and source asset results are ignored")
    func staleSelectionAndSourceAssetsAreIgnored() async throws {
        let projectA = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconStaleA-\(UUID().uuidString)")
        let projectB = FileManager.default.temporaryDirectory
            .appendingPathComponent("IconStaleB-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: projectA)
            try? FileManager.default.removeItem(at: projectB)
        }
        let repository = IconRepository()
        let iconA = try repository.createIcon(in: projectA, title: "A")
        let iconB = try repository.createIcon(in: projectB, title: "B")
        let assetA = IconSourceAsset(
            id: "asset-a",
            title: "Asset A",
            url: URL(fileURLWithPath: "/tmp/icon-a.png"),
            sourceID: IconSourceID.projectImages
        )
        let assetB = IconSourceAsset(
            id: "asset-b",
            title: "Asset B",
            url: URL(fileURLWithPath: "/tmp/icon-b.png"),
            sourceID: IconSourceID.projectImages
        )
        let gate = IconAssetsGate()
        let provider = GatedIconSourceProvider(
            gate: gate,
            assetByProject: [projectA: assetA, projectB: assetB]
        )
        let cap = FakeIconCapability(project: Project(url: projectA))
        let model = IconWorkspaceModel(
            capability: cap,
            repository: repository,
            sourceProvider: provider,
            loadIcons: { repository.getIcons(from: $0) }
        )
        let observer = IconProjectObserver(capability: cap, viewModel: model)
        defer { observer.cancel() }

        model.reloadForProjectSelection()
        var waitedForA = false
        for _ in 0..<200 {
            if await gate.isWaiting(projectA) {
                waitedForA = true
                break
            }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(waitedForA)
        #expect(model.icons.map(\.path) == [iconA.path])

        cap.currentProject = Project(url: projectB)
        cap.send(.selectionChanged(projectID: cap.currentProject?.id))
        let loadedIconsB = await waitUntilIcon { model.icons.map(\.path) == [iconB.path] }
        #expect(loadedIconsB)

        await gate.release(projectB)
        let loadedAssetsB = await waitUntilIcon { model.sourceAssets == [assetB] }
        #expect(loadedAssetsB)

        await gate.release(projectA)
        try? await Task.sleep(nanoseconds: 150_000_000)
        #expect(model.icons.map(\.path) == [iconB.path])
        #expect(model.selectedIcon?.title == iconB.title)
        #expect(model.sourceAssets == [assetB])
    }
}

@MainActor
private func waitUntilIcon(
    timeout: TimeInterval = 2,
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

private final class EmptyIconSourceProvider: IconSourceProviding, @unchecked Sendable {
    let sources: [IconSourceDescriptor] = []

    func assets(for sourceID: String, in projectURL: URL) async throws -> [IconSourceAsset] {
        []
    }
}

private actor IconAssetsGate {
    private var waiting: Set<URL> = []
    private var released: Set<URL> = []
    private var continuations: [URL: [CheckedContinuation<Void, Never>]] = [:]

    func wait(for url: URL) async {
        if released.contains(url) { return }
        waiting.insert(url)
        await withCheckedContinuation { continuation in
            continuations[url, default: []].append(continuation)
        }
    }

    func isWaiting(_ url: URL) -> Bool {
        waiting.contains(url)
    }

    func release(_ url: URL) {
        released.insert(url)
        waiting.remove(url)
        let pending = continuations.removeValue(forKey: url) ?? []
        pending.forEach { $0.resume() }
    }
}

private final class GatedIconSourceProvider: IconSourceProviding, @unchecked Sendable {
    let sources = [IconSourceDescriptor(id: IconSourceID.projectImages, title: "Project Images")]
    private let gate: IconAssetsGate
    private let assetByProject: [URL: IconSourceAsset]

    init(gate: IconAssetsGate, assetByProject: [URL: IconSourceAsset]) {
        self.gate = gate
        self.assetByProject = assetByProject
    }

    func assets(for sourceID: String, in projectURL: URL) async throws -> [IconSourceAsset] {
        await gate.wait(for: projectURL)
        return assetByProject[projectURL].map { [$0] } ?? []
    }
}
