import Foundation
import Testing
@testable import PluginBanner
@testable import ProviderProjects

// MARK: - Fakes

@MainActor
private final class FakeBannerCapability: BannerProjectCapability {
    var currentProject: Project?
    private var callbacks: [(ProjectProvidingEvent) -> Void] = []

    init(project: Project?) { self.currentProject = project }

    func addObserver(_ callback: @escaping (ProjectProvidingEvent) -> Void) -> any ProjectProvidingObserverHandle {
        callbacks.append(callback)
        return FakeHandle()
    }

    func send(_ event: ProjectProvidingEvent) {
        for callback in callbacks {
            callback(event)
        }
    }
}

private final class FakeHandle: ProjectProvidingObserverHandle {
    func cancel() {}
}

// MARK: - Device / config / error

@MainActor
@Test("banner export device dimensions and prefixes")
func bannerExportDeviceDimensions() {
    #expect(BannerExportDevice.iMac.width == 4480)
    #expect(BannerExportDevice.iMac.height == 2520)
    #expect(BannerExportDevice.MacBook.width == 2880)
    #expect(BannerExportDevice.iPhoneBig.width == 1290)
    #expect(BannerExportDevice.iPhoneSmall.width == 1242)
    #expect(BannerExportDevice.iPad_mini.width == 1488)

    #expect(BannerExportDevice.iMac.filePrefix == "banner")
    #expect(BannerExportDevice.MacBook.filePrefix == "banner")
    #expect(BannerExportDevice.iPhoneBig.filePrefix == "iphone-appstore-screenshot")
    #expect(BannerExportDevice.iPhoneSmall.filePrefix == "iphone-appstore-screenshot")
    #expect(BannerExportDevice.iPad_mini.filePrefix == "banner")

    #expect(BannerExporter.standardDevices.count == 5)
    #expect(BannerExporter.macAppStoreDevices == [.iMac, .MacBook])
    #expect(BannerExporter.iPhoneAppStoreDevices == [.iPhoneBig, .iPhoneSmall])
}

@Test("export error description is non-empty")
func exportErrorDescription() {
    let err = BannerExportError.renderFailed(.iMac)
    #expect(err.errorDescription?.isEmpty == false)
}

@Test("repository image id / url edge cases")
func repositoryImageIDURLEdgeCases() {
    let repo = BannerRepository()
    let projectURL = URL(fileURLWithPath: "/tmp/proj-\(UUID().uuidString)")

    // imageID: no project -> raw path
    #expect(repo.imageID(for: URL(fileURLWithPath: "/elsewhere/a.png"), projectURL: nil) == "/elsewhere/a.png")
    // imageID: inside project -> relative
    #expect(repo.imageID(for: URL(fileURLWithPath: projectURL.path + "/images/a.png"), projectURL: projectURL) == "images/a.png")
    // imageID: outside project -> absolute path returned
    #expect(repo.imageID(for: URL(fileURLWithPath: "/elsewhere/b.png"), projectURL: projectURL) == "/elsewhere/b.png")

    // imageURL: file:// prefix
    #expect(repo.imageURL(for: "file:///tmp/x.png", in: projectURL).absoluteString == "file:///tmp/x.png")
    // imageURL: absolute path that does not exist -> appended relative
    #expect(repo.imageURL(for: "/images/missing.png", in: projectURL).path == projectURL.path + "/images/missing.png")
    // imageURL: relative
    #expect(repo.imageURL(for: "images/a.png", in: projectURL).path == projectURL.path + "/images/a.png")
}

@Test("localization wrapper returns non-empty string")
func localizationWrapper() {
    let s = BannerLocalization.string("Banner created", bundle: .module, locale: Locale(identifier: "en"))
    #expect(s.isEmpty == false)
}

// MARK: - Workspace model

@MainActor
@Test("workspace model resets draft when no project")
func workspaceModelNoProject() {
    let cap = FakeBannerCapability(project: nil)
    let model = BannerWorkspaceModel(capability: cap)
    #expect(model.banners.isEmpty)
    #expect(model.selectedBannerID == nil)
    #expect(model.currentProject == nil)
    #expect(model.selectedBanner == nil)

    // Mutating calls with no project are no-ops and do not crash.
    model.createBanner()
    model.deleteSelectedBanner()
    model.saveDraft()
    #expect(model.banners.isEmpty)
}

@MainActor
@Test("workspace model create / select / delete / save round trip")
func workspaceModelRoundTrip() throws {
    let projectURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerModel-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: projectURL) }
    let project = Project(url: projectURL)

    let cap = FakeBannerCapability(project: project)
    let model = BannerWorkspaceModel(capability: cap)
    #expect(model.banners.isEmpty)

    model.createBanner()
    #expect(model.banners.count == 1)
    #expect(model.selectedBanner != nil)
    #expect(model.message != nil)

    // Edit draft and save (classic branch).
    model.title = "My Banner"
    model.subTitle = "Sub"
    model.featuresText = "F1\nF2\n\nF3"
    model.templateID = BannerTemplateID.classic
    model.saveDraft()

    // Reload from disk: draft should be restored with split features.
    model.reload()
    #expect(model.title == "My Banner")
    #expect(model.featuresText.split(separator: "\n").count == 3)
    #expect(model.renderConfiguration.features == ["F1", "F2", "F3"])

    // Switch to minimal template and save.
    model.templateID = BannerTemplateID.minimal
    model.title = "Mini"
    model.saveDraft()
    model.reload()
    #expect(model.templateID == BannerTemplateID.minimal)
    #expect(model.title == "Mini")

    // selectBanner with unknown id is ignored; with nil clears selection.
    model.selectBanner(id: "does-not-exist")
    #expect(model.selectedBannerID != nil)
    model.selectBanner(id: nil)
    #expect(model.selectedBannerID == nil)

    // Create a second banner, select it, then delete selected.
    model.createBanner()
    #expect(model.banners.count == 2)
    model.deleteSelectedBanner()
    #expect(model.banners.count == 1)
}

@MainActor
@Test("first image import keeps the imported image in the new banner")
func workspaceModelFirstImportKeepsImage() throws {
    let projectURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerImport-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: projectURL) }
    let sourceURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("banner-source-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: sourceURL) }
    try Data([0x89, 0x50, 0x4E, 0x47]).write(to: sourceURL)

    let model = BannerWorkspaceModel(
        capability: FakeBannerCapability(project: Project(url: projectURL))
    )
    #expect(model.banners.isEmpty)

    model.importImage(from: sourceURL)

    #expect(model.banners.count == 1)
    #expect(model.imageURL != nil)
    let banner = try #require(model.selectedBanner)
    #expect(banner.classicData?.imageId?.hasPrefix(".gitok/banners/images/") == true)
}

@MainActor
@Test("workspace model export paths produce message")
func workspaceModelExportPaths() throws {
    let projectURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerExportModel-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: projectURL) }
    let project = Project(url: projectURL)
    let cap = FakeBannerCapability(project: project)
    let model = BannerWorkspaceModel(capability: cap)
    model.createBanner()

    let out = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerOut-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: out) }

    model.exportStandardPNG(to: out)
    model.exportMacAppStoreScreenshots(to: out)
    model.exportIPhoneAppStoreScreenshots(to: out)
    // Export should have populated a success message.
    #expect(model.message != nil)
}


// MARK: - Selection reload

@MainActor
private func waitUntilBanner(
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

/// 同步阻塞指定项目 URL 的加载，用于确定性地构造旧结果晚到的场景。
private final class BlockingBannerLoader: @unchecked Sendable {
    private let condition = NSCondition()
    private let blockedURL: URL
    private let blockedResult: [BannerFile]
    private let otherResults: [URL: [BannerFile]]
    private var started = false
    private var released = false

    init(
        blockedURL: URL,
        blockedResult: [BannerFile],
        otherResults: [URL: [BannerFile]] = [:]
    ) {
        self.blockedURL = blockedURL
        self.blockedResult = blockedResult
        self.otherResults = otherResults
    }

    func load(_ url: URL) -> [BannerFile] {
        if url == blockedURL {
            condition.lock()
            started = true
            condition.broadcast()
            while !released {
                condition.wait()
            }
            condition.unlock()
            return blockedResult
        }
        return otherResults[url] ?? []
    }

    func isStarted() -> Bool {
        condition.lock()
        defer { condition.unlock() }
        return started
    }

    func waitUntilStarted() async -> Bool {
        await waitUntilBanner { self.isStarted() }
    }

    func release() {
        condition.lock()
        released = true
        condition.broadcast()
        condition.unlock()
    }
}

@MainActor
@Test("project selection reloads banners asynchronously")
func workspaceModelSelectionReloadsBanners() async throws {
    let projectA = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerSelectionA-\(UUID().uuidString)")
    let projectB = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerSelectionB-\(UUID().uuidString)")
    defer {
        try? FileManager.default.removeItem(at: projectA)
        try? FileManager.default.removeItem(at: projectB)
    }
    let repository = BannerRepository()
    let bannerA = try repository.createBanner(in: projectA)
    let bannerB = try repository.createBanner(in: projectB)

    let cap = FakeBannerCapability(project: Project(url: projectA))
    let model = BannerWorkspaceModel(capability: cap)
    let observer = BannerProjectObserver(capability: cap, viewModel: model)
    defer { observer.cancel() }

    let loadedA = await waitUntilBanner { model.banners.map(\.path) == [bannerA.path] }
    #expect(loadedA)

    cap.currentProject = Project(url: projectB)
    cap.send(.selectionChanged(projectID: cap.currentProject?.id))

    let loadedB = await waitUntilBanner { model.banners.map(\.path) == [bannerB.path] }
    #expect(loadedB)
    #expect(model.selectedBanner?.path == bannerB.path)
}

@MainActor
@Test("stale selection reload result does not overwrite current project banners")
func workspaceModelStaleSelectionResultIsIgnored() async throws {
    let projectA = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerStaleA-\(UUID().uuidString)")
    let projectB = FileManager.default.temporaryDirectory
        .appendingPathComponent("BannerStaleB-\(UUID().uuidString)")
    let bannerA = BannerFile(
        path: projectA.appendingPathComponent(".gitok/banners/a.json").path,
        projectURL: projectA
    )
    let bannerB = BannerFile(
        path: projectB.appendingPathComponent(".gitok/banners/b.json").path,
        projectURL: projectB
    )
    let loader = BlockingBannerLoader(
        blockedURL: projectA,
        blockedResult: [bannerA],
        otherResults: [projectB: [bannerB]]
    )
    let cap = FakeBannerCapability(project: Project(url: projectA))
    let model = BannerWorkspaceModel(
        capability: cap,
        repository: BannerRepository(),
        loadBanners: loader.load
    )
    defer { loader.release() }

    model.reloadForProjectSelection()
    let started = await loader.waitUntilStarted()
    #expect(started)
    #expect(model.banners.isEmpty)

    cap.currentProject = Project(url: projectB)
    model.reloadForProjectSelection()
    let loadedB = await waitUntilBanner { model.banners.map(\.path) == [bannerB.path] }
    #expect(loadedB)

    loader.release()
    try? await Task.sleep(nanoseconds: 150_000_000)
    #expect(model.banners.map(\.path) == [bannerB.path])
    #expect(model.selectedBanner?.path == bannerB.path)
}
