import Foundation
import Testing
@testable import PluginLicense

@Suite("LicenseFile")
struct LicenseFileTests {
    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("LicenseFile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test("prefers the exact LICENSE file")
    func prefersExactName() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("LICENSE.md"))
        try Data().write(to: directory.appendingPathComponent("LICENSE"))

        #expect(LicenseFile.find(in: directory)?.lastPathComponent == "LICENSE")
    }

    @Test("accepts conventional names case-insensitively")
    func acceptsConventionalNames() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("License.txt"))

        #expect(LicenseFile.find(in: directory)?.lastPathComponent == "License.txt")
    }

    @Test("falls back to COPYING and UNLICENSE")
    func fallsBackToOtherNames() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("COPYING"))

        #expect(LicenseFile.find(in: directory)?.lastPathComponent == "COPYING")

        try FileManager.default.removeItem(at: directory.appendingPathComponent("COPYING"))
        try Data().write(to: directory.appendingPathComponent("UNLICENSE"))

        #expect(LicenseFile.find(in: directory)?.lastPathComponent == "UNLICENSE")
    }

    @Test("ignores unrelated files and license directories")
    func ignoresUnrelatedEntries() throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data().write(to: directory.appendingPathComponent("LICENSE-OTHER"))
        try Data().write(to: directory.appendingPathComponent("README.md"))
        try FileManager.default.createDirectory(
            at: directory.appendingPathComponent("LICENSE"),
            withIntermediateDirectories: true
        )

        #expect(LicenseFile.find(in: directory) == nil)
    }
}
