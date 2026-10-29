import AppKit
import CampusNetwork
import SwiftUI

@main
struct CampusLinkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = AppModel.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("CampusLink · 超级链路", id: "main") {
            ContentView().environmentObject(model)
                .frame(minWidth: 980, minHeight: 690)
        }
        .defaultSize(width: 1100, height: 760)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandMenu("连接") {
                Button("启动聚合") { model.start() }.disabled(!model.canStart).keyboardShortcut("r", modifiers: [.command])
                Button(model.stopActionTitle) { model.stop() }.disabled(!model.isSessionActive)
            }
        }
        MenuBarExtra("超级链路", systemImage: model.phase == .running ? "point.3.filled.connected.trianglepath.dotted" : "point.3.connected.trianglepath.dotted") {
            Text("超级链路 · \(model.phase.label)")
            Divider()
            Button("显示主窗口") {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }
            if model.isSessionActive {
                Button(model.stopActionTitle) { model.stop() }.disabled(model.phase == .stopping)
            } else { Button("启动聚合") { model.start() }.disabled(!model.canStart) }
            Text(model.connectionStatus)
            Divider()
            Button("退出超级链路") { NSApp.terminate(nil) }.keyboardShortcut("q")
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if AppModel.shared.isSessionActive || AppModel.shared.hasPendingLANCredentialSave {
            AppModel.shared.requestQuit()
            return .terminateLater
        }
        return .terminateNow
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
