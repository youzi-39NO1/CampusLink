import CampusNetwork
import Darwin
import Foundation

private struct RegressionFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

@main
private enum PrivateRuntimeDirectoryRegression {
    private static let prefix = "campuslink-test."

    private static func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw RegressionFailure(message: message) }
    }

    private static func reject(_ operation: () throws -> Void) throws {
        do { try operation() }
        catch is NetworkError { return }
        throw RegressionFailure(message: "应明确拒绝不安全目录/文件，实际未拒绝")
    }

    private static func mode(_ url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    private static func makeParent(_ root: URL, _ name: String) throws -> URL {
        let parent = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        return parent
    }

    private static func create(_ parent: URL) throws -> PrivateRuntimeDirectory {
        try PrivateRuntimeDirectory.create(parent: parent, prefix: prefix)
    }

    private static func temporaryParent() throws -> URL {
        guard let path = realpath(FileManager.default.temporaryDirectory.path, nil) else {
            throw RegressionFailure(message: "无法解析本机测试临时目录")
        }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path), isDirectory: true)
    }

    static func main() throws {
        // POSIX realpath avoids Foundation's /private path alias rewriting.
        // Every mutation below is confined to this fresh directory.
        let root = try temporaryParent()
            .appendingPathComponent("campuslink-directory-regression-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        let parent = try makeParent(root, "private-parent")
        let protected = root.appendingPathComponent("protected.txt")
        let sentinel = Data("sentinel-must-not-change".utf8)
        try sentinel.write(to: protected, options: .withoutOverwriting)

        var passed = 0
        var failures: [String] = []
        func check(_ name: String, _ operation: () throws -> Void) {
            do {
                try operation()
                try require(try Data(contentsOf: protected) == sentinel, "受保护哨兵被修改")
                passed += 1
                print("PASS \(name)")
            } catch {
                failures.append("\(name)：\(error.localizedDescription)")
                print("FAIL \(name)：\(error.localizedDescription)")
            }
        }

        check("-O 重复 256 轮创建、恢复记录读写、权限和删除") {
            var paths = Set<String>()
            for iteration in 0..<256 {
                let directory = try create(parent)
                let url = try directory.validatedURL()
                try require(url.deletingLastPathComponent() == parent, "创建路径逃出测试父目录")
                try require(paths.insert(directory.path).inserted, "随机目录名重复")
                try require(try mode(url) == 0o700, "目录权限应为 0700")
                let journal = try directory.fileURL("recovery.json")
                let payload = try JSONSerialization.data(withJSONObject: ["iteration": iteration])
                try payload.write(to: journal, options: .atomic)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: journal.path)
                // Add unrelated allocations before checking the owned path.
                let churn = (0..<64).map { "\(iteration)-\($0)-" + UUID().uuidString }
                let revalidated = try directory.validatedURL()
                try require(churn.count == 64 && revalidated == url, "目录身份改变")
                try require(try Data(contentsOf: journal) == payload, "恢复记录内容错误")
                try require(try mode(journal) == 0o600, "恢复文件权限应为 0600")
                try directory.remove()
                try require(!FileManager.default.fileExists(atPath: url.path), "目录未清除")
            }
        }

        check("拒绝根目录、空 URL、相对路径及非规范父目录") {
            try reject { _ = try PrivateRuntimeDirectory(url: URL(fileURLWithPath: "/", isDirectory: true), parent: parent, prefix: prefix) }
            try reject { _ = try PrivateRuntimeDirectory(url: URL(fileURLWithPath: "", isDirectory: true), parent: parent, prefix: prefix) }
            try reject { _ = try PrivateRuntimeDirectory.create(parent: URL(string: "relative-parent")!, prefix: prefix) }
            try reject { _ = try PrivateRuntimeDirectory.create(parent: URL(fileURLWithPath: "relative", isDirectory: true, relativeTo: root), prefix: prefix) }
            try reject { _ = try PrivateRuntimeDirectory.create(parent: URL(fileURLWithPath: "/", isDirectory: true), prefix: prefix) }
            try reject { _ = try PrivateRuntimeDirectory.create(parent: URL(fileURLWithPath: parent.path + "/../private-parent", isDirectory: true), prefix: prefix) }
        }

        check("拒绝错误父目录、固定前缀及随机后缀") {
            let directory = try create(parent)
            defer { try? directory.remove() }
            let other = try makeParent(root, "other-parent")
            let url = try directory.validatedURL()
            try reject { _ = try PrivateRuntimeDirectory(url: url, parent: other, prefix: prefix) }
            try reject { _ = try PrivateRuntimeDirectory(url: url, parent: parent, prefix: "different.") }
            for name in [prefix + "ABC12", prefix + "ABC1234", prefix + "ABC12_"] {
                try reject { _ = try PrivateRuntimeDirectory(url: parent.appendingPathComponent(name), parent: parent, prefix: prefix) }
            }
            for invalidPrefix in ["", "../escape.", "/", "invalid/name."] {
                try reject { _ = try PrivateRuntimeDirectory.create(parent: parent, prefix: invalidPrefix) }
            }
        }

        check("拒绝目录权限变化，修复后可重试删除") {
            let directory = try create(parent)
            let url = try directory.validatedURL()
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            try reject { _ = try directory.validatedURL() }
            try reject { _ = try directory.fileURL("recovery.json") }
            try reject { try directory.remove() }
            try require(FileManager.default.fileExists(atPath: url.path), "拒绝时不得删除目录")
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            try directory.remove()
            try directory.remove()
        }

        check("原目录移走后，同名替换目录不得接管或删除") {
            let directory = try create(parent)
            let url = try directory.validatedURL()
            let moved = parent.appendingPathComponent("retained-original", isDirectory: true)
            try FileManager.default.moveItem(at: url, to: moved)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            try reject { _ = try directory.validatedURL() }
            try reject { try directory.remove() }
            try require(FileManager.default.fileExists(atPath: url.path), "替换目录被删除")
            try FileManager.default.removeItem(at: url)
            try FileManager.default.moveItem(at: moved, to: url)
            try directory.remove()
        }

        check("目录被 symlink 替换时不跟随，不修改目标") {
            let directory = try create(parent)
            let url = try directory.validatedURL()
            try directory.remove()
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: root)
            try reject { _ = try directory.validatedURL() }
            try reject { _ = try directory.fileURL("protected.txt") }
            try reject { try directory.remove() }
            try require(try FileManager.default.destinationOfSymbolicLink(atPath: url.path) == root.path, "符号链接被移除")
            try FileManager.default.removeItem(at: url)
            try directory.remove()
        }

        check("单文件名限制及现有文件 symlink 拒绝") {
            let directory = try create(parent)
            defer { try? directory.remove() }
            for name in ["", ".", "..", "../protected.txt", "/protected.txt", "nested/file", "nested\\file", "file\0tail"] {
                try reject { _ = try directory.fileURL(name) }
            }
            let linked = try directory.fileURL("recovery.json")
            try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: protected)
            try reject { _ = try directory.fileURL("recovery.json") }
            try FileManager.default.removeItem(at: linked)
            let journal = try directory.fileURL("recovery.json")
            try Data("owned".utf8).write(to: journal, options: .withoutOverwriting)
            _ = try directory.fileURL("recovery.json")
        }

        check("目录被普通文件替换时拒绝使用与清理") {
            let directory = try create(parent)
            let url = try directory.validatedURL()
            try directory.remove()
            try Data("replacement".utf8).write(to: url, options: .withoutOverwriting)
            try reject { _ = try directory.validatedURL() }
            try reject { try directory.remove() }
            try require(try Data(contentsOf: url) == Data("replacement".utf8), "替换文件被删除或修改")
            try FileManager.default.removeItem(at: url)
            try directory.remove()
        }

        check("父目录被替换时拒绝使用与删除，恢复原父目录后可重试") {
            let privateParent = try makeParent(root, "replaceable-parent")
            let directory = try create(privateParent)
            let movedParent = root.appendingPathComponent("original-parent", isDirectory: true)
            try FileManager.default.moveItem(at: privateParent, to: movedParent)
            try FileManager.default.createDirectory(at: privateParent, withIntermediateDirectories: false,
                                                   attributes: [.posixPermissions: 0o700])
            try reject { _ = try directory.validatedURL() }
            try reject { try directory.remove() }
            try FileManager.default.removeItem(at: privateParent)
            try FileManager.default.moveItem(at: movedParent, to: privateParent)
            try directory.remove()
        }

        check("父目录被 symlink 替换时拒绝创建与清理") {
            let privateParent = try makeParent(root, "symlink-parent")
            let directory = try create(privateParent)
            let movedParent = root.appendingPathComponent("symlink-original-parent", isDirectory: true)
            try FileManager.default.moveItem(at: privateParent, to: movedParent)
            try FileManager.default.createSymbolicLink(at: privateParent, withDestinationURL: movedParent)
            try reject { _ = try create(privateParent) }
            try reject { _ = try directory.validatedURL() }
            try reject { try directory.remove() }
            try FileManager.default.removeItem(at: privateParent)
            try FileManager.default.moveItem(at: movedParent, to: privateParent)
            try directory.remove()
        }

        check("目录已不存在时删除幂等成功，读取则拒绝") {
            let directory = try create(parent)
            try directory.remove()
            try directory.remove()
            try reject { _ = try directory.validatedURL() }
            try reject { _ = try directory.fileURL("recovery.json") }
        }

        check("递归清理只移除子符号链接，不跟随链接目标") {
            let directory = try create(parent)
            let link = try directory.fileURL("external-link")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
            try directory.remove()
            try require(FileManager.default.fileExists(atPath: protected.path), "清理不得跟随外部链接")
        }

        print("Private runtime directory regression: \(passed)/\(passed + failures.count) passed (-O).")
        if !failures.isEmpty { throw RegressionFailure(message: failures.joined(separator: "\n")) }
    }
}
