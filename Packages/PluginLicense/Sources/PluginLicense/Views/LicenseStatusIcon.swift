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
    @State private var hasLicense = false
    @State private var isSheetPresented = false
    @State private var gitWatchHandle: (any GitRepositoryWatchingObserverHandle)?

    public init(
        projects: any ProjectProviding,
        gitWatch: (any GitRepositoryWatching)? = nil
    ) {
        self.projects = projects
        self.gitWatch = gitWatch
        _observation = StateObject(wrappedValue: ProjectObservationModel(projects: projects))
    }

    public var body: some View {
        Group {
            if projects.currentProject != nil {
                AppStatusBarTile(systemImage: "doc.plaintext", action: { isSheetPresented.toggle() })
                    .help(hasLicense ? "View LICENSE" : "LICENSE not found, click to create")
                    .sheet(isPresented: $isSheetPresented) {
                        LicenseViewer(projects: projects)
                            .frame(minWidth: 600, minHeight: 400)
                    }
            }
        }
        .onReceive(observation.$revision) { _ in check() }
        .onReceive(observation.$lastEvent) { event in
            if case .dataChanged = event {
                check()
            }
        }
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
        }
    }

    private func check() {
        guard let url = projects.currentProject?.url else {
            hasLicense = false
            return
        }
        hasLicense = LicenseFile.find(in: url) != nil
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
