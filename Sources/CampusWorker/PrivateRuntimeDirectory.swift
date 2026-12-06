import CampusNetwork
import Darwin
import Foundation

/// A directory created by this worker, with a fixed parent and an identity
/// captured before it is used. Paths are never accepted from configuration/IPC.
struct PrivateRuntimeDirectory {
    private struct Identity {
        let device: dev_t
        let inode: ino_t
        let owner: uid_t

        init(_ information: stat) {
            device = information.st_dev
            inode = information.st_ino
            owner = information.st_uid
        }

        func matches(_ information: stat) -> Bool {
            device == information.st_dev && inode == information.st_ino && owner == information.st_uid
        }
    }

    private let url: URL
    private let parent: URL
    private let prefix: String
    private let identity: Identity
    private let parentIdentity: Identity

    /// For diagnostics only; mutations must use the checked methods below.
    var path: String { url.path }

    static func create(parent: URL, prefix: String) throws -> Self {
        try validateParentPath(parent, prefix: prefix)
        _ = try directoryInformation(parent)
        var template = Array(parent.appendingPathComponent(prefix + "XXXXXX").path.utf8CString)
        // mkdtemp returns a pointer into this buffer. Copy the path while the
        // buffer is borrowed: Release may release it immediately after closure.
        let createdPath = try template.withUnsafeMutableBufferPointer { buffer -> String in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else {
                throw NetworkError("无法创建专用核心目录：\(String(cString: strerror(errno)))。")
            }
            return String(cString: base)
        }
        return try Self(url: URL(fileURLWithPath: createdPath, isDirectory: true),
                        parent: parent, prefix: prefix)
    }

    /// Internal initializer also lets offline regressions exercise rejection
    /// of malformed/unowned paths without giving the worker a user path API.
    init(url: URL, parent: URL, prefix: String) throws {
        try Self.validateShape(url, parent: parent, prefix: prefix)
        let parentInformation = try Self.directoryInformation(parent)
        let information = try Self.directoryInformation(url)
        guard information.st_uid == geteuid(), information.st_mode & 0o7777 == 0o700 else {
            throw NetworkError("专用核心目录的所有者或权限不安全。")
        }
        self.url = url
        self.parent = parent
        self.prefix = prefix
        identity = Identity(information)
        parentIdentity = Identity(parentInformation)
    }

    func validatedURL() throws -> URL {
        try validateParentAndShape()
        try validateIdentity(Self.directoryInformation(url))
        return url
    }

    func fileURL(_ name: String) throws -> URL {
        let directory = try validatedURL()
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
            throw NetworkError("专用核心目录仅允许单个文件名。")
        }
        let file = directory.appendingPathComponent(name, isDirectory: false)
        var information = stat()
        if lstat(file.path, &information) == 0 {
            guard information.st_mode & S_IFMT != S_IFLNK else {
                throw NetworkError("专用核心文件已被符号链接替换，拒绝使用。")
            }
        } else if errno != ENOENT {
            throw NetworkError("无法检查专用核心文件：\(String(cString: strerror(errno)))。")
        }
        return file
    }

    /// A missing directory is an idempotent success. A replacement, permission
    /// change or inspection failure deliberately leaves the record available.
    func remove() throws {
        try validateParentAndShape()
        var information = stat()
        if lstat(url.path, &information) != 0 {
            if errno == ENOENT { return }
            throw NetworkError("无法检查待清理的专用核心目录：\(String(cString: strerror(errno)))。")
        }
        try validateIdentity(information)
        try FileManager.default.removeItem(at: url)
    }

    private func validateParentAndShape() throws {
        try Self.validateShape(url, parent: parent, prefix: prefix)
        let information = try Self.directoryInformation(parent)
        guard parentIdentity.matches(information) else {
            throw NetworkError("专用核心目录的父目录身份已变化，拒绝使用或清理。")
        }
    }

    private func validateIdentity(_ information: stat) throws {
        guard information.st_mode & S_IFMT == S_IFDIR,
              information.st_mode & 0o7777 == 0o700,
              information.st_uid == geteuid(), identity.matches(information) else {
            throw NetworkError("专用核心目录的身份、所有者或权限已变化，拒绝使用或清理。")
        }
    }

    private static func validateShape(_ url: URL, parent: URL, prefix: String) throws {
        try validateParentPath(parent, prefix: prefix)
        guard isCanonicalAbsoluteFileURL(url), url.path != "/",
              url.deletingLastPathComponent().path == parent.path,
              url.lastPathComponent.hasPrefix(prefix) else {
            throw NetworkError("专用核心目录不在固定父目录内，拒绝使用或清理。")
        }
        let suffix = url.lastPathComponent.dropFirst(prefix.count)
        guard suffix.count == 6,
              suffix.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw NetworkError("专用核心目录的随机名称无效，拒绝使用或清理。")
        }
    }

    private static func validateParentPath(_ parent: URL, prefix: String) throws {
        guard isCanonicalAbsoluteFileURL(parent), parent.path != "/",
              !prefix.isEmpty,
              prefix.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil else {
            throw NetworkError("专用核心目录的父路径或固定前缀无效。")
        }
        // Foundation may map /private/tmp to /tmp (and /private/var/run to
        // /var/run) even though the latter spellings contain symlinks. Check
        // each actual component instead of relying on URL standardization.
        var componentPath = ""
        for component in parent.path.split(separator: "/") {
            componentPath += "/" + component
            _ = try directoryInformation(URL(fileURLWithPath: componentPath, isDirectory: true))
        }
    }

    private static func isCanonicalAbsoluteFileURL(_ url: URL) -> Bool {
        guard url.isFileURL, url.baseURL == nil, url.host == nil || url.host == "",
              url.query == nil, url.fragment == nil, url.path.hasPrefix("/"),
              !url.path.contains("\0") else { return false }
        let components = url.path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func directoryInformation(_ url: URL) throws -> stat {
        var information = stat()
        guard lstat(url.path, &information) == 0 else {
            throw NetworkError("无法检查专用核心目录：\(String(cString: strerror(errno)))。")
        }
        guard information.st_mode & S_IFMT == S_IFDIR else {
            throw NetworkError("专用核心目录不是实际目录，拒绝使用或清理。")
        }
        return information
    }
}
