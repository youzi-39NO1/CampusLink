import CampusNetwork
import Darwin
import Foundation

/// Exercises the production stop path with private files and no core/routes.
/// Any attempted external command fails the case; no network is configured.
@main
private enum TUNCleanupRegression {
    private final class Fixture {
        let parent: URL
        var created: PrivateRuntimeDirectory?
        var commands = 0
        var logs: [String] = []
        var cancelled = false
        var failCreation = false

        init(_ parent: URL) { self.parent = parent }

        func lifecycle() -> TUNLifecycle {
            TUNLifecycle(run: { _, _, _ in
                self.commands += 1
                throw NetworkError("离线回归禁止执行外部命令。")
            }, log: { self.logs.append($0) }, shouldStop: { self.cancelled }, makeDirectory: {
                if self.failCreation { throw NetworkError("模拟私有目录创建失败。") }
                let directory = try PrivateRuntimeDirectory.create(parent: self.parent, prefix: "campuslink-tun.")
                self.created = directory
                return directory
            })
        }
    }

    static func main() throws {
        guard geteuid() != 0 else { throw NetworkError("请以普通用户运行此离线回归。") }
        let parent = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appendingPathComponent("campuslink-tun-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: parent) }

        var passed = 0
        func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
            guard value() else { throw NetworkError(message) }
        }
        func check(_ name: String, _ operation: () throws -> Void) throws {
            try operation()
            passed += 1
            print("PASS \(name)")
        }
        func setLANMode(_ lifecycle: TUNLifecycle) throws {
            // preflight stores the mode before its explicit non-root rejection.
            // The authorization guard precedes lock creation and all network IO.
            do {
                try lifecycle.preflight(physicalInterface: "en0", lanProxy: LANProxySettings())
                throw NetworkError("普通用户预检查不应成功。")
            } catch {
                try require(error.localizedDescription == "系统接管需要管理员授权。",
                            "局域网测试必须在权限检查处终止。")
            }
        }

        try check("未启动时停止与重复停止均不创建任何资源") {
            let fixture = Fixture(parent), lifecycle = fixture.lifecycle()
            try require(lifecycle.stop().isEmpty && lifecycle.stop().isEmpty, "空闲停止不应报警。")
            try require(!lifecycle.hasResources && !lifecycle.hasNetworkResources && !lifecycle.snapshot.isActive,
                        "空闲停止不能报告网络活跃。")
            try require(fixture.created == nil && fixture.commands == 0, "空闲停止不能创建目录或调用系统命令。")
        }

        for lan in [false, true] {
            let mode = lan ? "LAN" : "TUN"
            try check("\(mode) 创建私有文件后取消可完整清理且允许再次启动") {
                let fixture = Fixture(parent), lifecycle = fixture.lifecycle()
                if lan { try setLANMode(lifecycle) }
                try lifecycle.prepareDirectory()
                let directory = fixture.created!
                let config = try directory.fileURL("config.json")
                try Data("{}".utf8).write(to: config)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: config.path)
                fixture.cancelled = true
                try require(lifecycle.stop().isEmpty, "取消后的文件清理应成功。")
                try require(!FileManager.default.fileExists(atPath: directory.path), "停止必须清理本轮目录。")
                try require(!lifecycle.hasResources && !lifecycle.hasNetworkResources, "清理后不得报告残留网络。")
                try require(lan ? !lifecycle.lanProxySnapshot.isActive : !lifecycle.snapshot.isActive,
                            "成功停止必须取消活跃状态。")
                try lifecycle.prepareDirectory()
                try require(lifecycle.stop().isEmpty && fixture.commands == 0, "再次创建和停止仍不能执行外部命令。")
            }

            try check("\(mode) 仅文件清理失败保持 inactive 并保留恢复记录，恢复权限后可重试") {
                let fixture = Fixture(parent), lifecycle = fixture.lifecycle()
                if lan { try setLANMode(lifecycle) }
                try lifecycle.prepareDirectory()
                let directory = fixture.created!
                let url = try directory.validatedURL()
                let record = try directory.fileURL("recovery.json")
                let sentinel = Data("keep-recovery-record".utf8)
                try sentinel.write(to: record)
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: record.path)
                try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: url.path)
                defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }

                let warnings = lifecycle.stop()
                try require(warnings.contains { $0.contains("私有恢复目录清理失败") }, "必须明确记录文件清理失败。")
                try require(lifecycle.hasResources && !lifecycle.hasNetworkResources, "文件残留与网络资源必须分开。")
                try require(lan ? !lifecycle.lanProxySnapshot.isActive : !lifecycle.snapshot.isActive,
                            "文件错误不能把核心标记为活跃。")
                let detail = lan ? lifecycle.lanProxySnapshot.detail : lifecycle.snapshot.detail
                try require(detail.contains("已确认停止") && detail.contains("恢复文件"), "状态必须准确说明只剩恢复文件。")
                let preservedRecord = try Data(contentsOf: record)
                try require(preservedRecord == sentinel, "失败不能破坏旧恢复记录。")
                var refused = false
                do { try lifecycle.prepareDirectory() } catch { refused = true }
                try require(refused, "不得覆盖未清理的恢复目录。")

                try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
                try require(lifecycle.stop().isEmpty && !lifecycle.hasResources, "恢复权限后应完成清理。")
                try require(fixture.commands == 0, "文件重试不得触发任何网络命令。")
            }

            try check("\(mode) 目录已不存在时清理可重复执行") {
                let fixture = Fixture(parent), lifecycle = fixture.lifecycle()
                if lan { try setLANMode(lifecycle) }
                try lifecycle.prepareDirectory()
                try fixture.created!.remove()
                try require(lifecycle.stop().isEmpty && lifecycle.stop().isEmpty && !lifecycle.hasResources,
                            "目录已不存在不应阻塞停止。")
                try require(fixture.commands == 0, "目录已不存在不应执行网络命令。")
            }
        }

        try check("创建目录失败不会生成错误路径或伪造核心活跃状态") {
            let fixture = Fixture(parent), lifecycle = fixture.lifecycle()
            fixture.failCreation = true
            var refused = false
            do { try lifecycle.prepareDirectory() } catch { refused = true }
            try require(refused && fixture.created == nil, "创建失败必须原样抛出错误。")
            try require(lifecycle.stop().isEmpty && !lifecycle.hasResources && !lifecycle.snapshot.isActive,
                        "失败后不能写入根目录或保留伪造资源。")
            try require(fixture.commands == 0, "创建失败不得执行外部命令。")
        }
        print("TUN cleanup regression: \(passed)/\(passed) passed (-O, offline)")
    }
}
