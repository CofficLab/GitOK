import XCTest
@testable import PluginGitDiff

final class LargePatchModelTests: XCTestCase {
    func testSmallPatchKeepsRichRenderer() {
        let diff = """
        diff --git a/a.txt b/a.txt
        index 1111111..2222222 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1 +1 @@
        -old
        +new
        """
        XCTAssertFalse(LargePatchRenderPolicy.prefersLargePatchRenderer(diffText: diff))
    }

    func testLargeByByteSizeUsesLargePatchRenderer() {
        let bigLine = "+" + String(repeating: "x", count: 1_024)
        var lines = ["@@ -1,1 +1,300 @@"]
        for _ in 0..<300 { lines.append(bigLine) }
        let diff = lines.joined(separator: "\n")
        XCTAssertGreaterThan(diff.utf8.count, LargePatchRenderPolicy.maxBytesForRichDiff)
        XCTAssertTrue(LargePatchRenderPolicy.prefersLargePatchRenderer(diffText: diff))
    }

    func testLargeByLineCountUsesBoundedSplit() {
        let smallLines = (0..<LargePatchRenderPolicy.maxLinesForRichDiff)
            .map { "+\($0 % 10)" }
            .joined(separator: "\n")
        XCTAssertLessThan(smallLines.utf8.count, LargePatchRenderPolicy.maxBytesForRichDiff)
        XCTAssertFalse(LargePatchRenderPolicy.prefersLargePatchRenderer(diffText: smallLines))

        let overLimit = smallLines + "\n+x"
        XCTAssertTrue(LargePatchRenderPolicy.prefersLargePatchRenderer(diffText: overLimit))
    }

    func testNextVisibleCountGrowsAndClampsToTotal() {
        XCTAssertEqual(LargePatchRenderPolicy.nextVisibleCount(current: 0, total: 0), 0)
        XCTAssertEqual(LargePatchRenderPolicy.nextVisibleCount(current: 2_000, total: 4_500), 4_000)
        XCTAssertEqual(LargePatchRenderPolicy.nextVisibleCount(current: 4_000, total: 4_500), 4_500)
        XCTAssertEqual(LargePatchRenderPolicy.nextVisibleCount(current: 4_500, total: 4_500), 4_500)
    }

    func testParseTracksLineNumbersAcrossMultipleHunksAndSkipsFileHeaders() {
        let diff = [
            "diff --git a/a.txt b/a.txt",
            "index 1111111..2222222 100644",
            "--- a/a.txt",
            "+++ b/a.txt",
            "@@ -1,3 +1,4 @@",
            " line1",
            "-line2",
            "+line2 new",
            "+extra",
            " line3",
            "@@ -10,2 +11,3 @@ func x",
            " ctx",
            "+add2",
            " ctx2",
        ].joined(separator: "\n")

        let lines = LargePatchModel.parseLines(diff)
        XCTAssertEqual(lines.map(\.id), Array(0..<10))
        XCTAssertEqual(lines.map(\.kind), [
            .hunkHeader, .context, .deletion, .addition, .addition, .context,
            .hunkHeader, .context, .addition, .context,
        ])
        XCTAssertEqual(lines[1].oldLineNumber, 1)
        XCTAssertEqual(lines[1].newLineNumber, 1)
        XCTAssertEqual(lines[2].oldLineNumber, 2)
        XCTAssertNil(lines[2].newLineNumber)
        XCTAssertNil(lines[3].oldLineNumber)
        XCTAssertEqual(lines[3].newLineNumber, 2)
        XCTAssertEqual(lines[4].newLineNumber, 3)
        XCTAssertEqual(lines[5].oldLineNumber, 3)
        XCTAssertEqual(lines[5].newLineNumber, 4)

        XCTAssertEqual(lines[7].oldLineNumber, 10)
        XCTAssertEqual(lines[7].newLineNumber, 11)
        XCTAssertEqual(lines[8].newLineNumber, 12)
        XCTAssertEqual(lines[9].oldLineNumber, 11)
        XCTAssertEqual(lines[9].newLineNumber, 13)
    }

    func testHeaderLikeContentInsideHunkUsesBudgetNotPrefixAlone() {
        let diff = [
            "--- a/old.txt",
            "+++ b/new.txt",
            "@@ -1,2 +1,3 @@",
            "--- looks like old header",
            "\\ No newline at end of file",
            "+++ looks like new header",
            "-second old",
            "+second new",
            "+third new",
            "--- b/next.txt",
            "+++ b/next.txt",
            "@@ -5 +6 @@",
            " tail",
        ].joined(separator: "\n")

        let lines = LargePatchModel.parseLines(diff)
        XCTAssertEqual(lines.map(\.kind), [
            .hunkHeader, .deletion, .meta, .addition, .deletion, .addition, .addition,
            .hunkHeader, .context,
        ])
        XCTAssertNil(lines[2].oldLineNumber)
        XCTAssertNil(lines[2].newLineNumber)
        XCTAssertEqual(lines[1].oldLineNumber, 1)
        XCTAssertEqual(lines[4].oldLineNumber, 2)
        XCTAssertEqual(lines[3].newLineNumber, 1)
        XCTAssertEqual(lines[5].newLineNumber, 2)
        XCTAssertEqual(lines[6].newLineNumber, 3)
        XCTAssertEqual(lines[8].oldLineNumber, 5)
        XCTAssertEqual(lines[8].newLineNumber, 6)
    }

    func testAddedFileStartingWithHeaderTokensIsStillAdditions() {
        let diff = [
            "diff --git a/h.txt b/h.txt",
            "new file mode 100644",
            "--- /dev/null",
            "+++ b/h.txt",
            "@@ -0,0 +1,2 @@",
            "+--- yaml front matter",
            "++++ not a header",
        ].joined(separator: "\n")

        let lines = LargePatchModel.parseLines(diff)
        XCTAssertEqual(lines.count, 3)
        XCTAssertEqual(lines[1].kind, .addition)
        XCTAssertEqual(lines[2].kind, .addition)
        XCTAssertEqual(lines.map(\.newLineNumber), [nil, 1, 2])
    }

    func testParsesFiftyThousandLineHunkAccurately() {
        var parts = ["diff --git a/big.txt b/big.txt", "@@ -1,50000 +1,50000 @@"]
        for index in 1...50_000 {
            parts.append(index.isMultiple(of: 2) ? "-old \(index)" : " ctx \(index)")
        }
        let parsed = LargePatchModel.parseLines(parts.joined(separator: "\n"))
        XCTAssertEqual(parsed.count, 50_001)
        XCTAssertEqual(parsed.first?.kind, .hunkHeader)
        XCTAssertEqual(parsed.last?.oldLineNumber, 50_000)
    }
}
