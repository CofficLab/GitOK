import Foundation

public enum GitDiffLoaderError: Error, LocalizedError, Equatable, Sendable {
    case invalidFilePath(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidFilePath(path):
            return "Invalid repository file path: \(path)"
        }
    }
}

/// 某个 commit 中单个文件的一次变更。
public struct GitFileChange: Identifiable, Equatable, Sendable {
    public enum Status: String, Sendable {
        case added = "A"
        case deleted = "D"
        case modified = "M"
        case renamed = "R"
        case copied = "C"
        case unmerged = "U"
        case unknown = "?"
    }

    /// 当前（commit 内）路径。
    public let path: String
    /// 变更类型。
    public let status: Status
    /// 新增行数（numstat；二进制或不可解析时为 0）。
    public let addedLines: Int
    /// 删除行数（numstat；二进制或不可解析时为 0）。
    public let deletedLines: Int
    /// rename/copy 的原始路径（仅 R/C 有值）。
    public let oldPath: String?

    public var id: String { "\(status.rawValue):\(oldPath ?? ""):\(path)" }

    public init(path: String, status: Status, addedLines: Int, deletedLines: Int, oldPath: String? = nil) {
        self.path = path
        self.status = status
        self.addedLines = addedLines
        self.deletedLines = deletedLines
        self.oldPath = oldPath
    }

    public var displayPath: String {
        if let oldPath, status == .renamed || status == .copied {
            return "\(oldPath) → \(path)"
        }
        return path
    }
}

/// 单次分页读取的 commit 文件变更。
public struct GitFileChangePage: Equatable, Sendable {
    public let offset: Int
    public let changes: [GitFileChange]
    public let hasMore: Bool

    public init(offset: Int, changes: [GitFileChange], hasMore: Bool) {
        self.offset = offset
        self.changes = changes
        self.hasMore = hasMore
    }
}

/// 通过 git CLI 加载单个 commit 的变动（文件列表 + unified diff）。
public enum GitDiffLoader {
    /// Diff enumeration can traverse large trees or invoke clean filters; bound
    /// each CLI stage so a stale detail request cannot keep loading forever.
    public static let commandTimeout: TimeInterval = 15

    public static func loadBlobData(
        commit: String,
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> Data {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let data = try GitProcessRunner.runData(
            ["cat-file", "blob", "\(commit):\(filePath)"],
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        )
        if cancellation?.isCancelled == true { throw CancellationError() }
        return data
    }

    public static func loadWorktreeFileData(
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> Data {
        if cancellation?.isCancelled == true { throw CancellationError() }

        let repositoryURL = repository.standardizedFileURL
        let fileURL = repositoryURL.appendingPathComponent(filePath).standardizedFileURL
        let repositoryPrefix = repositoryURL.path.hasSuffix("/")
            ? repositoryURL.path
            : repositoryURL.path + "/"
        guard fileURL.path.hasPrefix(repositoryPrefix) else {
            throw GitDiffLoaderError.invalidFilePath(filePath)
        }

        let data = try Data(contentsOf: fileURL)
        if cancellation?.isCancelled == true { throw CancellationError() }
        return data
    }

    /// 统一用 `git show --first-parent --root` 作为名称状态与行数统计来源：
    /// - 普通提交取与父提交的差异；
    /// - merge 提交取与第一父提交的差异（与 LibGit2 后端口径一致，且不被 `-m` 拆成多份）；
    /// - 根提交与空树比较，且显式 `--root` 不受仓库配置 `log.showRoot=false` 影响；
    /// - `--no-color` / `--no-ext-diff` / `--no-textconv` / `--no-show-signature`
    ///   防止用户 git 配置向机器可读输出注入颜色码、外部 diff 或签名信息。
    private static func nameStatusCommand(hash: String) -> [String] {
        [
            "show", "--first-parent", "--root", "--format=",
            "--no-color", "--no-ext-diff", "--no-textconv", "--no-show-signature",
            "--name-status", "-z", "--find-renames", hash,
        ]
    }

    private static func numstatCommand(hash: String) -> [String] {
        [
            "show", "--first-parent", "--root", "--format=",
            "--no-color", "--no-ext-diff", "--no-textconv", "--no-show-signature",
            "--numstat", "-z", "--find-renames", hash,
        ]
    }

    private struct NulTokenParser {
        private var buffer = Data()

        mutating func append(_ data: Data, handle: (Data) -> Bool) -> Bool {
            buffer.append(data)
            while let separator = buffer.firstIndex(of: 0) {
                let token = Data(buffer[..<separator])
                buffer.removeSubrange(buffer.startIndex...separator)
                if !handle(token) {
                    return false
                }
            }
            return true
        }

        mutating func finish(handle: (Data) -> Bool) -> Bool {
            guard !buffer.isEmpty else { return true }
            let token = buffer
            buffer.removeAll(keepingCapacity: false)
            return handle(token)
        }
    }

    /// 统计 commit 的变更文件数，只保留计数，不保留路径数组。
    public static func countChanges(
        commit hash: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> Int {
        if cancellation?.isCancelled == true { throw CancellationError() }
        var parser = NulTokenParser()
        var pendingStatus: String?
        var expectedPaths = 0
        var pathCount = 0

        try GitProcessRunner.stream(
            Self.nameStatusCommand(hash: hash),
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        ) { data in
            parser.append(data) { token in
                let value = String(decoding: token, as: UTF8.self)
                if pendingStatus == nil {
                    pendingStatus = value
                    expectedPaths = value.first == "R" || value.first == "C" ? 2 : 1
                    return true
                }

                expectedPaths -= 1
                if expectedPaths == 0 {
                    pathCount += 1
                    pendingStatus = nil
                }
                return true
            }
        }
        if cancellation?.isCancelled == true { throw CancellationError() }
        _ = parser.finish { _ in true }
        return pathCount
    }

    /// 读取 commit 中指定偏移和数量的变更文件。
    ///
    /// 名称状态使用 NUL 分隔输出并在读完目标页后尽早终止 git；numstat
    /// 只扫描流，不把其它文件的统计信息放入内存。
    public static func loadChangesPage(
        commit hash: String,
        limit requestedLimit: Int,
        offset requestedOffset: Int,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> GitFileChangePage {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let limit = max(requestedLimit, 0)
        let offset = max(requestedOffset, 0)
        guard limit > 0 else {
            return GitFileChangePage(offset: offset, changes: [], hasMore: false)
        }

        var parser = NulTokenParser()
        var pendingStatus: String?
        var paths: [String] = []
        var changeIndex = 0
        var changes: [GitFileChange] = []
        var hasMore = false

        func consume(_ token: Data) -> Bool {
            let value = String(decoding: token, as: UTF8.self)
            if pendingStatus == nil {
                pendingStatus = value
                paths.removeAll(keepingCapacity: true)
                return true
            }

            paths.append(value)
            let statusValue = pendingStatus ?? "?"
            let isRename = statusValue.first == "R" || statusValue.first == "C"
            let expectedPaths = isRename ? 2 : 1
            guard paths.count == expectedPaths else { return true }

            if changeIndex >= offset {
                if changes.count < limit {
                    let status = GitFileChange.Status(rawValue: String(statusValue.prefix(1))) ?? .unknown
                    changes.append(
                        GitFileChange(
                            path: paths.last ?? "",
                            status: status,
                            addedLines: 0,
                            deletedLines: 0,
                            oldPath: isRename ? paths.first : nil
                        )
                    )
                } else {
                    hasMore = true
                    return false
                }
            }

            changeIndex += 1
            pendingStatus = nil
            paths.removeAll(keepingCapacity: true)
            return true
        }

        var streamCompleted = true
        try GitProcessRunner.stream(
            Self.nameStatusCommand(hash: hash),
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        ) { data in
            let keepGoing = parser.append(data, handle: consume)
            if !keepGoing { streamCompleted = false }
            return keepGoing
        }
        if cancellation?.isCancelled == true { throw CancellationError() }
        if streamCompleted {
            _ = parser.finish(handle: consume)
        }

        guard !changes.isEmpty else {
            return GitFileChangePage(offset: offset, changes: [], hasMore: false)
        }

        var stats: [String: (added: Int, deleted: Int)] = [:]
        let targetPaths = Set(changes.flatMap { change in
            [change.path, change.oldPath].compactMap { $0 }
        })
        var foundPaths: Set<String> = []
        var numstatParser = NulTokenParser()
        var waitingRenamePaths = false
        var renameStat: (added: Int, deleted: Int)?
        var renamePaths: [String] = []

        func consumeNumstat(_ token: Data) -> Bool {
            let value = String(decoding: token, as: UTF8.self)
            if waitingRenamePaths {
                renamePaths.append(value)
                if renamePaths.count == 2 {
                    if let renameStat {
                        stats[renamePaths[1]] = renameStat
                        stats[renamePaths[0]] = renameStat
                        if targetPaths.contains(renamePaths[0]) { foundPaths.insert(renamePaths[0]) }
                        if targetPaths.contains(renamePaths[1]) { foundPaths.insert(renamePaths[1]) }
                    }
                    waitingRenamePaths = false
                    renamePaths.removeAll(keepingCapacity: true)
                }
                return !targetPaths.isSubset(of: foundPaths)
            }

            let fields = value.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { return true }

            // Binary files use "-" for both counts; record them as zero so
            // they do not force a scan through the rest of a huge commit.
            let added = Int(fields[0]) ?? 0
            let deleted = Int(fields[1]) ?? 0

            let path = String(fields[2])
            if path.isEmpty {
                waitingRenamePaths = true
                renameStat = (added, deleted)
            } else {
                if targetPaths.contains(path) {
                    stats[path] = (added, deleted)
                    foundPaths.insert(path)
                }
            }
            return !targetPaths.isSubset(of: foundPaths)
        }

        var numstatStreamCompleted = true
        try GitProcessRunner.stream(
            Self.numstatCommand(hash: hash),
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout,
            onOutput: { data in
                let keepGoing = numstatParser.append(data, handle: consumeNumstat)
                if !keepGoing { numstatStreamCompleted = false }
                return keepGoing
            }
        )
        if cancellation?.isCancelled == true { throw CancellationError() }
        if numstatStreamCompleted {
            _ = numstatParser.finish(handle: consumeNumstat)
        }

        let completedChanges = changes.map { change in
            let stat = stats[change.path] ?? stats[change.oldPath ?? ""] ?? (0, 0)
            return GitFileChange(
                path: change.path,
                status: change.status,
                addedLines: stat.added,
                deletedLines: stat.deleted,
                oldPath: change.oldPath
            )
        }
        return GitFileChangePage(offset: offset, changes: completedChanges, hasMore: hasMore)
    }

    /// 读取指定 commit 涉及的文件变更（名称 + 状态 + 增删行）。
    ///
    /// 数据来自两条流式命令（名称状态 + numstat），均带 `--first-parent --root`，
    /// 覆盖根提交与 merge 提交的第一父差异，且逐页读取、支持取消。
    public static func loadChanges(
        commit hash: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> [GitFileChange] {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let total = try countChanges(commit: hash, in: repository, cancellation: cancellation)
        guard total > 0 else { return [] }

        var result: [GitFileChange] = []
        result.reserveCapacity(total)
        var offset = 0
        let pageSize = 256
        while offset < total {
            if cancellation?.isCancelled == true { throw CancellationError() }
            let page = try loadChangesPage(
                commit: hash,
                limit: pageSize,
                offset: offset,
                in: repository,
                cancellation: cancellation
            )
            result.append(contentsOf: page.changes)
            guard !page.changes.isEmpty else { break }
            offset += page.changes.count
        }
        return result
    }

    /// 读取指定 commit 中某个文件的 unified diff（无颜色、无 commit 头）。
    ///
    /// 先用 `--raw -z` 流式定位目标路径对应的变更记录（命中即终止进程）：
    /// - 若该记录是重命名 / 复制，同时把新旧路径放进 pathspec 调用 `git diff`，
    ///   避免只传新路径时 pathspec 先过滤掉旧路径、把纯重命名显示成整文件新增；
    /// - 其余情况使用 `git show --first-parent --root --format= -- <path>`，
    ///   对根提交新增文件也返回完整补丁（内容全部为 `+` 行），且不受
    ///   `log.showRoot=false` 配置影响。
    public static func loadDiff(
        commit hash: String,
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> String {
        if cancellation?.isCancelled == true { throw CancellationError() }
        if let rename = try findRenamePaths(commit: hash, filePath: filePath, in: repository, cancellation: cancellation) {
            if cancellation?.isCancelled == true { throw CancellationError() }
            let output = try GitProcessRunner.run(
                Self.configOverrides + [
                    "diff", "--no-color", "--no-ext-diff", "--no-textconv", "--find-renames",
                    "\(hash)^1", hash, "--", rename.oldPath, rename.newPath,
                ],
                in: repository,
                cancellation: cancellation,
                timeout: commandTimeout
            )
            if cancellation?.isCancelled == true { throw CancellationError() }
            return output
        }

        let output = try GitProcessRunner.run(
            Self.configOverrides + [
                "show", "--first-parent", "--root", "--format=",
                "--no-color", "--no-ext-diff", "--no-textconv", "--no-show-signature",
                "--find-renames", hash, "--", filePath,
            ],
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        )
        if cancellation?.isCancelled == true { throw CancellationError() }
        return output
    }

    /// 在 `git show --raw -z` 流中查找路径：返回非 nil 表示该路径命中重命名/复制。
    /// 非重命名命中时提前停止流并返回 nil（调用方走常规 `git show`）。
    private static func findRenamePaths(
        commit hash: String,
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) throws -> (oldPath: String, newPath: String)? {
        enum RawState {
            case header
            case firstPath(status: String)
            case secondPath(status: String, firstPath: String)
        }

        var state = RawState.header
        var parser = NulTokenParser()
        var matched: (isRename: Bool, oldPath: String?, newPath: String)?
        matched = nil

        let rawCommand = [
            "show", "--first-parent", "--root", "--format=",
            "--no-color", "--no-ext-diff", "--no-textconv", "--no-show-signature",
            "--raw", "-z", "--find-renames", hash,
        ]

        func consume(_ token: Data) -> Bool {
            let value = String(decoding: token, as: UTF8.self)
            switch state {
            case .header:
                guard value.hasPrefix(":"),
                      let status = value.split(separator: " ").last.map(String.init)
                else { return true }
                state = .firstPath(status: status)
                return true
            case .firstPath(let status):
                let code = status.first.map(String.init) ?? "?"
                if code == "R" || code == "C" {
                    state = .secondPath(status: status, firstPath: value)
                    return true
                }
                state = .header
                if value == filePath {
                    matched = (false, nil, value)
                    return false
                }
                return true
            case .secondPath(_, let firstPath):
                state = .header
                if value == filePath || firstPath == filePath {
                    matched = (true, firstPath, value)
                    return false
                }
                return true
            }
        }

        var streamCompleted = true
        try GitProcessRunner.stream(
            rawCommand,
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        ) { data in
            let keepGoing = parser.append(data, handle: consume)
            if !keepGoing { streamCompleted = false }
            return keepGoing
        }
        if cancellation?.isCancelled == true { throw CancellationError() }
        if streamCompleted {
            _ = parser.finish(handle: consume)
        }
        guard let matched, matched.isRename, let oldPath = matched.oldPath else { return nil }
        return (oldPath, matched.newPath)
    }

    private static let configOverrides = [
        "-c", "core.quotepath=false",
        "-c", "diff.noprefix=false",
        "-c", "diff.mnemonicPrefix=false",
    ]

    /// 读取工作区（未提交）中某个文件的 unified diff。
    ///
    /// 与 `loadDiff(commit:filePath:in:)`（commit 内某文件的 diff）对应，
    /// 用于"未选中 commit、只选中工作区变动文件"的场景：
    /// - 已跟踪文件（含暂存 / 未暂存）：`git diff HEAD -- <path>`，相对
    ///   最后一次提交展示该文件当前的全部改动；无 HEAD（如只有暂存、尚无
    ///   提交）时回退 `git diff --cached -- <path>`。
    /// - 未跟踪文件：`git diff --no-index /dev/null -- <path>`，整文件作为新增展示。
    /// - 未跟踪目录（路径以 `/` 结尾）：git 无法对目录生成文本 diff，返回空串，
    ///   由视图层提示 "No Text Diff"。
    public static func loadWorktreeDiff(
        filePath: String,
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> String {
        if cancellation?.isCancelled == true { throw CancellationError() }
        if filePath.hasSuffix("/") {
            return ""
        }
        let untrackedOutput = try GitProcessRunner.run(
            ["ls-files", "--others", "--exclude-standard", "-z", "--", filePath],
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        )
        if cancellation?.isCancelled == true { throw CancellationError() }
        if !untrackedOutput.isEmpty {
            // `git diff --no-index` 有差异时退出码为 1，属正常结果，需容忍。
            return try GitProcessRunner.run(
                Self.configOverrides + ["diff", "--no-index", "--no-color", "--no-ext-diff", "/dev/null", "--", filePath],
                in: repository,
                successExitCodes: [0, 1],
                cancellation: cancellation,
                timeout: commandTimeout
            )
        }
        do {
            return try GitProcessRunner.run(
                Self.configOverrides + ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "HEAD", "--", filePath],
                in: repository,
                cancellation: cancellation,
                timeout: commandTimeout
            )
        } catch {
            if cancellation?.isCancelled == true { throw CancellationError() }
            return try GitProcessRunner.run(
                Self.configOverrides + ["diff", "--no-color", "--no-ext-diff", "--no-textconv", "--cached", "--", filePath],
                in: repository,
                cancellation: cancellation,
                timeout: commandTimeout
            )
        }
    }
}
