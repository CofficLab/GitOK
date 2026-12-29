import Foundation

enum LargePatchLineKind: Equatable, Sendable {
    case addition
    case deletion
    case context
    case hunkHeader
    case meta
}

struct LargePatchLine: Equatable, Sendable, Identifiable {
    let id: Int
    let kind: LargePatchLineKind
    let text: Substring
    let oldLineNumber: Int?
    let newLineNumber: Int?
}

enum LargePatchRenderPolicy {
    static let maxBytesForRichDiff = 256 * 1024
    static let maxLinesForRichDiff = 4_000
    static let initialVisibleLines = 2_000
    static let batchSize = 2_000

    static func prefersLargePatchRenderer(diffText: String) -> Bool {
        if diffText.utf8.count > maxBytesForRichDiff { return true }
        return diffText.split(
            separator: "\n",
            maxSplits: maxLinesForRichDiff,
            omittingEmptySubsequences: false
        ).count > maxLinesForRichDiff
    }

    static func nextVisibleCount(current: Int, total: Int) -> Int {
        guard total > 0 else { return 0 }
        let clamped = max(0, min(current, total))
        return min(total, clamped + batchSize)
    }
}

enum LargePatchModel {
    private static let metadataPrefixes: [Substring] = [
        "diff --git ", "index ", "new file mode ", "deleted file mode ",
        "old mode ", "new mode ", "similarity index ", "dissimilarity index ",
        "rename from ", "rename to ", "copy from ", "copy to ",
        "Binary files ", "GIT binary patch", "--- ", "+++ ",
    ]

    static func parseLines(_ diffText: String) -> [LargePatchLine] {
        var result: [LargePatchLine] = []
        result.reserveCapacity(min(16_384, diffText.utf8.count / 32 + 16))

        var oldNumber = 0
        var newNumber = 0
        var remainingOld = 0
        var remainingNew = 0
        var inHunk = false

        for rawLine in diffText.split(separator: "\n", omittingEmptySubsequences: false) {
            let line: Substring = rawLine.last == "\r" ? rawLine.dropLast() : rawLine

            if line.hasPrefix("@@"), let header = parseHunkHeader(line) {
                oldNumber = header.oldStart
                newNumber = header.newStart
                remainingOld = header.oldCount
                remainingNew = header.newCount
                inHunk = true
                result.append(LargePatchLine(
                    id: result.count,
                    kind: .hunkHeader,
                    text: line,
                    oldLineNumber: nil,
                    newLineNumber: nil
                ))
                continue
            }

            if inHunk && (remainingOld > 0 || remainingNew > 0) {
                let marker = line.first
                if marker == "+" {
                    result.append(LargePatchLine(
                        id: result.count,
                        kind: .addition,
                        text: line,
                        oldLineNumber: nil,
                        newLineNumber: newNumber
                    ))
                    newNumber += 1
                    remainingNew = max(0, remainingNew - 1)
                    continue
                }
                if marker == "-" {
                    result.append(LargePatchLine(
                        id: result.count,
                        kind: .deletion,
                        text: line,
                        oldLineNumber: oldNumber,
                        newLineNumber: nil
                    ))
                    oldNumber += 1
                    remainingOld = max(0, remainingOld - 1)
                    continue
                }
                if marker == " " || line.isEmpty {
                    result.append(LargePatchLine(
                        id: result.count,
                        kind: .context,
                        text: line,
                        oldLineNumber: oldNumber,
                        newLineNumber: newNumber
                    ))
                    oldNumber += 1
                    newNumber += 1
                    remainingOld = max(0, remainingOld - 1)
                    remainingNew = max(0, remainingNew - 1)
                    continue
                }
                if marker == "\\" {
                    result.append(LargePatchLine(
                        id: result.count,
                        kind: .meta,
                        text: line,
                        oldLineNumber: nil,
                        newLineNumber: nil
                    ))
                    continue
                }
            }

            if remainingOld == 0 && remainingNew == 0 {
                inHunk = false
            }

            if line.isEmpty || metadataPrefixes.contains(where: { line.hasPrefix($0) }) {
                continue
            }
            result.append(LargePatchLine(
                id: result.count,
                kind: .meta,
                text: line,
                oldLineNumber: nil,
                newLineNumber: nil
            ))
        }
        return result
    }

    private static func parseHunkHeader(_ line: Substring) -> (oldStart: Int, oldCount: Int, newStart: Int, newCount: Int)? {
        let fields = line.split(separator: " ", maxSplits: 4)
        guard fields.count >= 3, fields[0] == "@@" else { return nil }
        guard let oldRange = parseRange(fields[1], sign: "-"),
              let newRange = parseRange(fields[2], sign: "+") else { return nil }
        return (oldRange.start, oldRange.count, newRange.start, newRange.count)
    }

    private static func parseRange(_ token: Substring, sign: Character) -> (start: Int, count: Int)? {
        guard token.first == sign else { return nil }
        let parts = token.dropFirst().split(separator: ",", maxSplits: 1, omittingEmptySubsequences: false)
        guard let first = parts.first, let start = Int(first), start >= 0 else { return nil }
        if parts.count > 1 {
            guard let count = Int(parts[1]), count >= 0 else { return nil }
            return (start, count)
        }
        return (start, 1)
    }
}
