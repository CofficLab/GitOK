import Foundation

/// 通过 git CLI 读取仓库提交历史的轻量加载器，支持可取消的界面读取请求。
///
/// 执行 `git -C <目录> log` 并用 `\x1f` 分隔字段解析，避免 subject 中的
/// 空格 / 特殊字符影响解析。输出格式：
/// `%H\x1f%h\x1f%s\x1f%an\x1f%ae\x1f%aI`（完整哈希 / 短哈希 / 主题 / 作者 / 邮箱 / ISO 时间）。
///
/// 该加载器用于 LibGit2Swift 无法及时取消的项目切换敏感读取，以及需要
/// CLI 特有语义的历史查询。类型无状态，可在后台线程调用。
public enum GitCommitLoader {
    /// 提交列表读取属于只读查询；仓库异常时不能让首屏 skeleton 永久存在。
    public static let commandTimeout: TimeInterval = 15

    /// 读取仓库中从 `offset` 开始的 `limit` 条提交（git 拓扑顺序，与 `git log` 一致）。
    ///
    /// `offset` 与 `limit` 组成稳定的 Git 日志分页游标，调用方可以把后续
    /// 页面追加到已有结果，而不需要一次性把整个仓库历史读入内存。
    /// 必须保持 `git log --topo-order` 的原始输出顺序，不能对单页再按作者日期
    /// 重排：作者日期（如 cherry-pick 保留的旧日期）与提交遍历顺序不一致时，
    /// 单页内重排会让相邻页错位、重复或乱序。
    /// `allRefs` 为 `true` 时跨所有本地 refs 读取提交，而不是只读取当前 HEAD
    /// 可达的提交。
    /// - Throws: `GitCommitLoaderError`（非 git 仓库 / 命令失败 / 输出不可解析）。
    public static func loadCommits(
        in repository: URL,
        limit: Int = 50,
        offset: Int = 0,
        allRefs: Bool = false,
        cancellation: GitProcessCancellation? = nil
    ) throws -> [GitCommit] {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let command = try buildCommand(
            in: repository,
            limit: limit,
            offset: offset,
            allRefs: allRefs
        )
        let output = try runGit(command, in: repository, cancellation: cancellation)
        if cancellation?.isCancelled == true { throw CancellationError() }
        return parse(output)
    }

    /// 获取当前 HEAD 可达的提交总数，不返回提交详情。
    ///
    /// 用于提交列表按页定位到历史末端，避免为了计算最早一页而把整个
    /// 仓库历史读入应用内存。
    public static func countCommits(
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> Int {
        if cancellation?.isCancelled == true { throw CancellationError() }
        _ = try buildCommand(in: repository, limit: 1, offset: 0)
        let output = try runGit(
            ["/usr/bin/git", "-C", repository.path, "rev-list", "--count", "HEAD"],
            in: repository,
            timeout: commandTimeout,
            cancellation: cancellation
        )
        if cancellation?.isCancelled == true { throw CancellationError() }
        guard let count = Int(output.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw GitCommitLoaderError.gitFailed("Unable to parse commit count.")
        }
        return count
    }

    // MARK: - Command

    private static func buildCommand(
        in repository: URL,
        limit: Int,
        offset: Int,
        allRefs: Bool = false
    ) throws -> [String] {
        guard repository.hasDirectoryPath || FileManager.default.fileExists(atPath: repository.path) else {
            throw GitCommitLoaderError.notARepository(repository)
        }
        // 快速判定是否为 git 仓库：目录下存在 `.git` 或本身是 bare 仓库。
        let gitDir = repository.appendingPathComponent(".git")
        let isBare = FileManager.default.fileExists(atPath: repository.appendingPathComponent("HEAD").path)
        guard FileManager.default.fileExists(atPath: gitDir.path) || isBare else {
            throw GitCommitLoaderError.notARepository(repository)
        }
        var command = [
            "/usr/bin/git", "-C", repository.path,
            "log",
            "--topo-order",
            "--no-color",
            "--format=\(format)",
            "-n", "\(limit)",
        ]
        if allRefs {
            command.append("--all")
        }
        if offset > 0 {
            command += ["--skip", "\(offset)"]
        }
        return command
    }

    /// 获取未推送到远程的提交哈希集合。
    ///
    /// 使用 `git log @{upstream}..HEAD --format=%H` 获取当前分支领先上游的提交。
    /// 若无上游分支（未设置 tracking）则返回空集合。
    public static func unpushedCommitHashes(
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> Set<String> {
        if cancellation?.isCancelled == true { throw CancellationError() }
        let output = try GitProcessRunner.run(
            ["log", "@{upstream}..HEAD", "--format=%H"],
            in: repository,
            cancellation: cancellation,
            timeout: commandTimeout
        )
        let hashes = output
            .split(separator: "\n", omittingEmptySubsequences: true)
            .map(String.init)
        return Set(hashes)
    }

    /// 字段分隔：`%H \x1f %h \x1f %s \x1f %an \x1f %ae \x1f %aI \x1f %P \x1f %D`
    /// （完整哈希 / 短哈希 / 主题 / 作者 / 邮箱 / ISO 时间 / 父哈希 / ref 名）。
    private static let format = "%H%x1f%h%x1f%s%x1f%an%x1f%ae%x1f%aI%x1f%P%x1f%D"

    // MARK: - Process

    private static func runGit(
        _ command: [String],
        in repository: URL,
        cancellation: GitProcessCancellation? = nil
    ) throws -> String {
        try runGit(command, in: repository, timeout: commandTimeout, cancellation: cancellation)
    }

    private static func runGit(
        _ command: [String],
        in repository: URL,
        timeout: TimeInterval,
        cancellation: GitProcessCancellation? = nil
    ) throws -> String {
        do {
            // GitProcessRunner 会在进程运行期间持续消费 stdout/stderr，避免大
            // 输出填满 Pipe 后 git 等待读取、而调用方又在等待进程退出的死锁。
            return try GitProcessRunner.run(
                Array(command.dropFirst()),
                in: repository,
                cancellation: cancellation,
                timeout: timeout
            )
        } catch let error as GitProcessRunner.Error {
            switch error {
            case .gitUnavailable(let message):
                throw GitCommitLoaderError.gitUnavailable(message)
            case .gitFailed(let message):
                throw GitCommitLoaderError.gitFailed(message)
            case .timedOut(let command):
                throw GitCommitLoaderError.timedOut(command)
            }
        }
    }

    // MARK: - Parse

    /// 解析 git log 输出为提交数组（按行拆分，`\x1f` 分隔字段）。
    static func parse(_ output: String) -> [GitCommit] {
        let lines = output.split(separator: "\n", omittingEmptySubsequences: true)
        let formatter = ISO8601DateFormatter()
        return lines.compactMap { line -> GitCommit? in
            let fields = line.split(separator: "\u{1f}", omittingEmptySubsequences: false).map(String.init)
            guard fields.count >= 5 else { return nil }
            let hash = fields[0]
            // 兼容旧缓存/调用方传入的五字段格式：邮箱缺失时仍可显示提交。
            let authorEmail: String
            let date: Date
            let parentIndex: Int
            let tagsIndex: Int
            if let legacyDate = formatter.date(from: fields[4]) {
                authorEmail = ""
                date = legacyDate
                parentIndex = 5
                tagsIndex = 6
            } else {
                guard fields.count >= 6, let currentDate = formatter.date(from: fields[5]) else { return nil }
                authorEmail = fields[4]
                date = currentDate
                parentIndex = 6
                tagsIndex = 7
            }
            guard !hash.isEmpty else { return nil }
            let parents = fields.count > parentIndex
                ? fields[parentIndex].split(separator: " ").map(String.init)
                : []
            let tags = fields.count > tagsIndex
                ? parseTags(from: fields[tagsIndex])
                : []
            return GitCommit(
                hash: hash,
                shortHash: fields[1],
                message: fields[2],
                author: fields[3],
                authorEmail: authorEmail,
                date: date,
                parentHashes: parents,
                tags: tags
            )
        }
    }

    /// 从 git log `%D` 输出解析 tag 名。`%D` 形如 `HEAD -> main, tag: v1.0, origin/main`，
    /// 只提取 `tag: <name>` 部分，剔除 `<name>^{}` 的 peeled 标记。
    static func parseTags(from refNames: String) -> [String] {
        guard !refNames.isEmpty else { return [] }
        return refNames
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .compactMap { ref -> String? in
                guard ref.hasPrefix("tag:") else { return nil }
                var name = ref.dropFirst(4).trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { return nil }
                if name.hasSuffix("^{}") {
                    name.removeLast(3)
                }
                return name
            }
    }
}

/// Git 提交加载错误。
public enum GitCommitLoaderError: Error, Equatable, LocalizedError {
    case notARepository(URL)
    case gitUnavailable(String)
    case gitFailed(String)
    case timedOut(String)

    public var errorDescription: String? {
        switch self {
        case .notARepository(let url):
            String(format: pluginLocalization.string("This directory is not a Git repository: %@"), url.lastPathComponent)
        case .gitUnavailable:
            pluginLocalization.string("Git command not found. Please make sure git is installed.")
        case .gitFailed(let message):
            message
        case .timedOut(let command):
            String(format: pluginLocalization.string("Git command timed out: %@"), command)
        }
    }
}
