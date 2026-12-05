import Foundation

/// Stash 条目（对齐旧版 GitStashEntry）。
public struct GitStashEntry: Equatable, Sendable, Identifiable {
    public let index: Int
    public let message: String

    public init(index: Int, message: String) {
        self.index = index
        self.message = message
    }

    public var id: Int { index }
    public var stashRef: String { "stash@{\(index)}" }

    /// 把 git reflog 原文转换成适合单行展示的 stash 描述。
    ///
    /// git 在未指定消息时会生成 `WIP on <branch>: <hash> <subject>`，指定
    /// 消息时生成 `On <branch>: <message>`。展示时去掉分支名和缩写哈希，
    /// 解析不出内容时回退原文。
    public static func displayMessage(from reflogMessage: String) -> String {
        let message = reflogMessage.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["WIP on ", "On branch ", "On "] where message.hasPrefix(prefix) {
            guard let colon = message.range(of: ": ") else { break }
            var rest = message[colon.upperBound...]
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if prefix == "WIP on ",
               let space = rest.firstIndex(of: " ") {
                let token = rest[..<space]
                if token.count >= 7, token.allSatisfy(\.isHexDigit) {
                    rest = rest[rest.index(after: space)...]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return rest.isEmpty ? message : rest
        }
        return message
    }
}

/// Stash 操作：列表、保存、应用、弹出、删除（对齐旧版 stash 能力）。
public enum GitStashOperation {
    /// 列出 stash（`git stash list`）。
    public static func list(in repository: URL) -> [GitStashEntry] {
        list(in: repository, cancellation: nil)
    }

    /// 可取消的 stash 列表读取，供切换项目敏感的工具栏状态使用。
    public static func list(
        in repository: URL,
        cancellation: GitProcessCancellation?
    ) -> [GitStashEntry] {
        guard cancellation?.isCancelled != true,
              let out = try? GitProcessRunner.run(
                ["stash", "list"],
                in: repository,
                cancellation: cancellation
              ),
              cancellation?.isCancelled != true else { return [] }
        var result: [GitStashEntry] = []
        for line in out.split(separator: "\n") {
            guard cancellation?.isCancelled != true else { return [] }
            let raw = String(line)
            guard let open = raw.firstIndex(of: "{"),
                  let close = raw.firstIndex(of: "}"),
                  open < close,
                  let index = Int(raw[raw.index(after: open)..<close]) else { continue }
            let colon = raw.firstIndex(of: ":")
            let messagePart = colon.map { raw[raw.index(after: $0)...] } ?? Substring(raw)
            var message = messagePart.trimmingCharacters(in: .whitespacesAndNewlines)
            // 去掉 "WIP on branch:" / "On branch:" 前缀，保留用户消息或 WIP 描述。
            for prefix in ["WIP on ", "On branch ", "On "] {
                if message.hasPrefix(prefix) {
                    message = String(message.dropFirst(prefix.count))
                    break
                }
            }
            result.append(GitStashEntry(index: index, message: message))
        }
        return result
    }

    /// 保存 stash（`git stash push -m`）。
    public static func save(message: String?, in repository: URL) throws {
        if let message, !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            _ = try GitProcessRunner.run(["stash", "push", "-m", message], in: repository)
        } else {
            _ = try GitProcessRunner.run(["stash", "push"], in: repository)
        }
    }

    /// 应用 stash（不清除）。
    public static func apply(_ entry: GitStashEntry, in repository: URL) throws {
        _ = try GitProcessRunner.run(["stash", "apply", entry.stashRef], in: repository)
    }

    /// 弹出 stash（应用并清除）。
    public static func pop(_ entry: GitStashEntry, in repository: URL) throws {
        _ = try GitProcessRunner.run(["stash", "pop", entry.stashRef], in: repository)
    }

    /// 删除 stash。
    public static func drop(_ entry: GitStashEntry, in repository: URL) throws {
        _ = try GitProcessRunner.run(["stash", "drop", entry.stashRef], in: repository)
    }

    /// 是否还有工作区改动（用于禁用空的 stash 保存）。
    public static func hasChanges(in repository: URL) -> Bool {
        guard let out = try? GitProcessRunner.run(
            ["status", "--porcelain"],
            in: repository
        ) else { return false }
        return !out.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
