import SwiftUI
import AppKit

final class ChaosAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure app activates properly when launched directly from SwiftPM binary or .app bundle
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}

@main
struct ChaosConnectMacApp: App {
    @NSApplicationDelegateAdaptor(ChaosAppDelegate.self) private var appDelegate
    @StateObject private var model = AppViewModel()

    var body: some Scene {
        WindowGroup("ChaosConnect") {
            MainView(model: model)
                .frame(minWidth: 1020, minHeight: 680)
                .onDisappear {
                    model.disconnect(dropACL: false)
                }
        }
        .windowStyle(.automatic)
        .defaultSize(width: 1200, height: 780)
        .commands {
            CommandMenu("设备") {
                Button(model.isConnected ? "断开会话" : "连接手环") {
                    if model.isConnected {
                        model.disconnect(dropACL: false)
                    } else {
                        model.connectSelectedDevice()
                    }
                }
                .keyboardShortcut("k", modifiers: [.command])

                Button("刷新已配对设备") {
                    model.refreshPairedDevices()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            }
            CommandMenu("日志") {
                Button(model.showLogDrawer ? "隐藏实时日志" : "显示实时日志") {
                    model.showLogDrawer.toggle()
                }
                .keyboardShortcut("l", modifiers: [.command, .shift])

                Button("清空实时日志") {
                    model.clearLogs()
                }
                .keyboardShortcut("k", modifiers: [.command, .option])

                Button("导出日志…") {
                    model.exportLogsWithSavePanel()
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
            }
        }
    }
}
