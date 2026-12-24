import AppKit
import SwiftUI

@MainActor
private enum MenuBarIconCache {
    static let disconnected: NSImage? = {
        guard let url = Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png"),
              let img = NSImage(contentsOf: url) else {
            return nil
        }
        img.size = NSSize(width: 18, height: 18)
        img.isTemplate = true
        return img
    }()

    // Dynamic drawing handler resolves NSAppearance.currentDrawing() at status-bar paint time,
    // so Light Mode + dark wallpaper (or multi-display menu bars) always pick the right oar contrast.
    static let connected: NSImage? = {
        guard let base = disconnected else { return nil }
        let out = NSImage(size: NSSize(width: 22, height: 18), flipped: false) { _ in
            let match = NSAppearance.currentDrawing().bestMatch(from: [.darkAqua, .vibrantDark, .aqua, .vibrantLight])
            let isDark = (match == .darkAqua || match == .vibrantDark)
            let oarColor: NSColor = isDark ? .white : .black
            let tinted = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
                base.draw(in: rect)
                oarColor.set()
                rect.fill(using: .sourceIn)
                return true
            }
            tinted.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            NSColor(calibratedRed: 0.06, green: 0.78, blue: 0.51, alpha: 1.0).setFill()
            NSBezierPath(ovalIn: NSRect(x: 15.5, y: 1.5, width: 5.5, height: 5.5)).fill()
            return true
        }
        out.isTemplate = false
        return out
    }()

    static func image(connected isConnected: Bool) -> NSImage? {
        isConnected ? connected : disconnected
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let hintKey = "didShowMenuBarHint_v1"

    func applicationDidFinishLaunching(_ notification: Notification) {
        if !UserDefaults.standard.bool(forKey: hintKey) {
            UserDefaults.standard.set(true, forKey: hintKey)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self.showMenuBarHint()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMenuBarHint()
        return true
    }

    private func showMenuBarHint() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "OarLink 已在菜单栏运行"
        alert.informativeText = "请点击屏幕右上角菜单栏的「交叉船桨」图标打开连接面板。\n\n若使用刘海屏 MacBook 且未看到图标，可能是顶部菜单栏图标过多被刘海遮挡，暂时隐藏几个不常用图标即可显现。"
        alert.addButton(withTitle: "知道了")
        alert.runModal()
    }
}

@main
struct OarLinkApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var vpn = VPNManager()

    var body: some Scene {
        MenuBarExtra {
            ContentView(vpn: vpn)
        } label: {
            if let img = MenuBarIconCache.image(connected: vpn.state.isConnected) {
                Image(nsImage: img)
            } else {
                Image(systemName: vpn.state.isConnected ? "lock.shield.fill" : "lock.shield")
            }
        }
        .menuBarExtraStyle(.window)
    }
}
