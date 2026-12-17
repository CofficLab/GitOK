import Foundation
import LumiUI
import ProviderGitRepositoryWatch
import ProviderProjects
import ProviderStatusBar
import SwiftUI

/// LICENSE 状态图标：存在时点击查看内容（对齐旧版 LicenseStatusIcon）。
public struct LicenseStatusIcon: View {
    let projects: any ProjectProviding
    let gitWatch: (any GitRepositoryWatching)?
    @StateObject private var observation: ProjectObservationModel
    @StateObject private var licenseModel: LicenseStatusModel
    @State private var isSheetPresented = false
    @State private var gitWatchHandle: (any GitRepositoryWatchingObserverHandle)?

    public init(
        projects: any ProjectProviding,
        gitWatch: (any GitRepositoryWatching)? = nil
    ) {
        self.projects = projects
        self.gitWatch = gitWatch
        _observation = StateObject(wrappedValue: ProjectObservationModel(projects: projects))
        _licenseModel = StateObject(wrappedValue: LicenseStatusModel())
    }

    public var body: some View {
        Group {
            if projects.currentProject != nil {
                AppStatusBarTile(systemImage: "doc.plaintext", action: { isSheetPresented.toggle() })
                    .help(licenseModel.hasLicense ? "View LICENSE" : "LICENSE not found, click to create")
                    .sheet(isPresented: $isSheetPresented) {
                        LicenseViewer(projects: projects)
                            .frame(minWidth: 600, minHeight: 400)
                    }
            }
        }
        .onReceive(observation.$revision) { _ in check() }
        .onAppear {
            check()
            gitWatchHandle = gitWatch?.addObserver { event in
                switch event {
                case .workingTreeChanged, .headChanged, .refsChanged:
                    check()
                default:
                    break
                }
            }
        }
        .onDisappear {
            gitWatchHandle?.cancel()
            gitWatchHandle = nil
            licenseModel.cancel()
        }
    }

    private func check() {
        licenseModel.check(for: projects.currentProject?.url)
    }
}

/// 在后台识别当前项目的许可证文件，并只保留最新请求的结果。
///
/// 项目目录可能位于外接卷，状态栏视图渲染时不能在主线程同步做目录枚举。
@MainActor
final class LicenseStatusModel: ObservableObject {
    @Published private(set) var hasLicense = false

    private let probe: @Sendable (URL) -> Bool
    private var requestedURL: URL?
    private var task: Task<Void, Never>?

    init(probe: @escaping @Sendable (URL) -> Bool = { LicenseFile.find(in: $0) != nil }) {
        self.probe = probe
    }

    func check(for url: URL?) {
        let normalized = url?.standardizedFileURL
        guard requestedURL != normalized || task == nil else { return }
        task?.cancel()
        task = nil
        requestedURL = normalized
        guard let normalized else {
            hasLicense = false
            return
        }

        let probe = self.probe
        task = Task { @MainActor [weak self] in
            let found = await Task.detached(priority: .utility) {
                probe(normalized)
            }.value
            guard !Task.isCancelled,
                  let self,
                  self.requestedURL == normalized else { return }
            self.hasLicense = found
            self.task = nil
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}

/// 项目观察模型：订阅 `ProjectProviding` 事件。
@MainActor
final class ProjectObservationModel: ObservableObject {
    @Published private(set) var revision = 0
    @Published private(set) var lastEvent: ProjectProvidingEvent?
    private var handle: (any ProjectProvidingObserverHandle)?

    init(projects: any ProjectProviding) {
        handle = projects.addObserver { [weak self] event in
            // License 按项目目录判断，只依赖仓库数据。
            guard event.isRepositoryScoped else { return }
            self?.lastEvent = event
            self?.revision += 1
        }
    }
}
