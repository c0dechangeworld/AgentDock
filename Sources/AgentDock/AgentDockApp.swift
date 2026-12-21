import AppKit
import SwiftUI

@main
struct AgentDockApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContent(store: .shared)
        } label: {
            Image(systemName: CheckinStore.shared.menuBarIconName)
        }
        .menuBarExtraStyle(.window)
    }
}

/// 常规激活策略：Dock 与菜单栏都有图标。
/// 点击 Dock 图标时由 AppKit 弹出/置前功能窗口（SwiftUI 的 WindowGroup
/// 无对应 Dock 回调，故这里手动管理一个 NSWindow）。
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var panel: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// 点击 Dock 图标：已运行且无可见窗口时弹出功能窗口。
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        if !flag || panel == nil || !(panel?.isVisible ?? false) {
            showPanel()
        }
        return false
    }

    /// 菜单栏里也提供一个入口，行为与 Dock 点击一致。
    @objc func openPanel() {
        NSApp.activate(ignoringOtherApps: true)
        showPanel()
    }

    private func showPanel() {
        if panel == nil {
            let store = MainActor.assumeIsolated { CheckinStore.shared }
            let host = NSHostingController(rootView: MenuContent(store: store))
            let window = NSWindow(contentViewController: host)
            window.title = "AgentDock"
            // 内容区已有标题，隐藏系统标题栏文字，避免重复。
            window.titleVisibility = .hidden
            window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
            window.setContentSize(NSSize(width: 420, height: 620))
            window.minSize = NSSize(width: 360, height: 420)
            window.center()
            window.isReleasedWhenClosed = false
            panel = window
        }
        panel?.makeKeyAndOrderFront(nil)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            CheckinStore.shared.flushPendingWrites()
        }
    }
}
