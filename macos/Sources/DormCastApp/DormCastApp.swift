import AppKit
import SwiftUI

@main
struct DormCastApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var viewModel = AppViewModel()

    var body: some Scene {
        WindowGroup("宿舍之音 · DormCast") {
            MainShellView(vm: viewModel)
                .onAppear {
                    appDelegate.attach(viewModel: viewModel)
                }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1120, height: 760)
        .commands {
            CommandGroup(replacing: .appTermination) {
                Button("退出宿舍之音") {
                    appDelegate.requestQuit()
                }
                .keyboardShortcut("q", modifiers: .command)
            }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private weak var viewModel: AppViewModel?
    private weak var mainWindow: NSWindow?
    private var statusItem: NSStatusItem?
    private var isQuitting = false

    private var toggleBroadcastMenuItem: NSMenuItem?
    private var toggleMuteMenuItem: NSMenuItem?
    private var listenersCountMenuItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        setupMenuBarItem()
        DispatchQueue.main.async { [weak self] in
            self?.configureMainWindowIfNeeded()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showMainWindow()
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isQuitting {
            return .terminateNow
        }
        requestQuit()
        return .terminateLater
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if isQuitting {
            return true
        }
        sender.orderOut(nil)
        return false
    }

    func attach(viewModel: AppViewModel) {
        self.viewModel = viewModel
        viewModel.onMenuBarStateChanged = { [weak self] in
            self?.refreshMenuBarState()
        }
        configureMainWindowIfNeeded()
        refreshMenuBarState()
    }

    private func configureMainWindowIfNeeded() {
        guard let window = NSApp.windows.first(where: { !($0 is NSPanel) }) else { return }
        if mainWindow !== window {
            mainWindow = window
            window.delegate = self
            window.title = "宿舍之音 · DormCast \(viewModel?.appVersion ?? "0.9.5")"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
            window.minSize = NSSize(width: 780, height: 580)
            window.styleMask.insert(.fullSizeContentView)
        }
    }

    private func setupMenuBarItem() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem = item
        updateStatusIcon(isLive: false)

        let menu = NSMenu()
        let showItem = NSMenuItem(title: "打开主界面", action: #selector(handleShowWindow), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)

        menu.addItem(.separator())

        let broadcastItem = NSMenuItem(title: "开始广播", action: #selector(handleToggleBroadcast), keyEquivalent: "")
        broadcastItem.target = self
        toggleBroadcastMenuItem = broadcastItem
        menu.addItem(broadcastItem)

        let muteItem = NSMenuItem(title: "静音", action: #selector(handleToggleMute), keyEquivalent: "")
        muteItem.target = self
        toggleMuteMenuItem = muteItem
        menu.addItem(muteItem)

        let countItem = NSMenuItem(title: "收听设备：0 台", action: nil, keyEquivalent: "")
        countItem.isEnabled = false
        listenersCountMenuItem = countItem
        menu.addItem(countItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出程序", action: #selector(handleQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
    }

    private func refreshMenuBarState() {
        guard let vm = viewModel else { return }
        let live = vm.isBroadcasting
        updateStatusIcon(isLive: live)
        statusItem?.button?.toolTip = live ? "宿舍之音 · 正在广播 (\(vm.connectedCount) 台)" : "宿舍之音 · 未广播"

        toggleBroadcastMenuItem?.title = live ? "停止广播" : "开始广播"
        toggleBroadcastMenuItem?.isEnabled = vm.canPressStartStop
        toggleMuteMenuItem?.title = vm.isMuted ? "取消静音" : "静音"
        toggleMuteMenuItem?.isEnabled = vm.speakerVolume != nil
        listenersCountMenuItem?.title = "收听设备：\(vm.connectedCount) 台"
    }

    private func updateStatusIcon(isLive: Bool) {
        statusItem?.button?.image = Self.makeTrayIcon(live: isLive)
        statusItem?.button?.image?.isTemplate = !isLive
    }

    /// Custom drawn concentric-wave status bar icon matching `NativeTray.cs`.
    private static func makeTrayIcon(live: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { rect in
            let center = NSPoint(x: rect.midX, y: rect.midY)
            let strokeColor: NSColor = live
                ? NSColor(srgbRed: 201.0 / 255.0, green: 243.0 / 255.0, blue: 127.0 / 255.0, alpha: 1.0)
                : NSColor.labelColor

            strokeColor.setFill()
            let dotRect = NSRect(x: center.x - 2.0, y: center.y - 2.0, width: 4.0, height: 4.0)
            NSBezierPath(ovalIn: dotRect).fill()

            strokeColor.setStroke()
            for radius in [4.5, 7.5] {
                let leftArc = NSBezierPath()
                leftArc.lineWidth = 1.5
                leftArc.lineCapStyle = .round
                leftArc.appendArc(withCenter: center, radius: radius, startAngle: 132, endAngle: 228)
                leftArc.stroke()

                let rightArc = NSBezierPath()
                rightArc.lineWidth = 1.5
                rightArc.lineCapStyle = .round
                rightArc.appendArc(withCenter: center, radius: radius, startAngle: -48, endAngle: 48)
                rightArc.stroke()
            }
            return true
        }
        return image
    }

    @objc private func handleShowWindow() {
        showMainWindow()
    }

    @objc private func handleToggleBroadcast() {
        guard let vm = viewModel else { return }
        Task { await vm.toggleBroadcast() }
    }

    @objc private func handleToggleMute() {
        viewModel?.toggleLocalMute()
    }

    @objc private func handleQuit() {
        requestQuit()
    }

    func showMainWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = mainWindow ?? NSApp.windows.first(where: { !($0 is NSPanel) }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func requestQuit() {
        guard !isQuitting else { return }
        isQuitting = true
        Task {
            await viewModel?.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
            NSApp.terminate(nil)
        }
    }
}
