import Foundation

/// 在仓库根目录识别常见许可证文件。
///
/// 优先级：`LICENSE` > `LICENSE.*` > `LICENCE` > `LICENCE.*` > `COPYING*`
/// > `UNLICENSE*`，全部不区分大小写；目录不作为许可证文件。
enum LicenseFile {
    static func find(in directory: URL) -> URL? {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return nil
        }
        var best: (priority: Int, name: String)?
        for name in names {
            guard let priority = self.priority(of: name) else { continue }
            let url = directory.appendingPathComponent(name)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
                  !isDirectory.boolValue else { continue }
            if best == nil || (priority, name.lowercased()) < (best!.priority, best!.name.lowercased()) {
                best = (priority, name)
            }
        }
        return best.map { directory.appendingPathComponent($0.name) }
    }

    private static func priority(of name: String) -> Int? {
        let upper = name.uppercased()
        let bases = ["LICENSE", "LICENCE", "COPYING", "UNLICENSE"]
        for (index, base) in bases.enumerated() {
            if upper == base { return index * 2 }
            if upper.hasPrefix(base + ".") { return index * 2 + 1 }
        }
        return nil
    }
}
