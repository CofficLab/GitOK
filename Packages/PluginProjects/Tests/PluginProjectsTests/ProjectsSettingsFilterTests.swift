import Foundation
import ProviderProjects
import XCTest
@testable import PluginProjects

final class ProjectsSettingsFilterTests: XCTestCase {
    private let projects = [
        Project(url: URL(fileURLWithPath: "/Users/me/AlphaApp"), title: "Alpha App"),
        Project(url: URL(fileURLWithPath: "/Users/me/BetaKit"), title: "Beta Kit"),
        Project(url: URL(fileURLWithPath: "/Users/me/gamma-tools"), title: "Gamma"),
    ]

    func testEmptyKeywordKeepsAllRows() {
        XCTAssertEqual(ProjectsSettingsFilter.filter(projects, keyword: "").count, projects.count)
    }

    func testFilterMatchesTitleCaseInsensitively() {
        let result = ProjectsSettingsFilter.filter(projects, keyword: "alpha")
        XCTAssertEqual(result.map(\.title), ["Alpha App"])
    }

    func testFilterMatchesPath() {
        let result = ProjectsSettingsFilter.filter(projects, keyword: "beta")
        XCTAssertEqual(result.map(\.title), ["Beta Kit"])
    }

    func testFilterReturnsEmptyWhenNothingMatches() {
        XCTAssertTrue(ProjectsSettingsFilter.filter(projects, keyword: "zzz").isEmpty)
    }
}
