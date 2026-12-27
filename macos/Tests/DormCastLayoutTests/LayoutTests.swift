import AppKit
import DormCastCore
import SwiftUI
import Testing
@testable import DormCastApp

// Render the real AppKit-hosted views on the Mac runner without starting a
// broadcast, joining a room, or reading the display outside our own view.
@MainActor
@Test("Desktop pages fit standard and compact windows")
func renderPages() throws {
    guard let directory = ProcessInfo.processInfo.environment["DORMCAST_LAYOUT_OUTPUT"] else { return }
    let visible = ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
    _ = NSApplication.shared
    if visible {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }
    let vm = AppViewModel()
    vm.lanInterfaces = [.init(id: "en0", name: "Wi-Fi", address: "192.168.1.20",
                              mask: "255.255.255.0", hasGateway: true, isPhysical: true)]
    vm.captureDevices = [.init(id: "tap", name: "系统音频")]
    vm.outputDevices = [.init(id: "speakers", name: "MacBook Pro 扬声器")]
    vm.discoveredHosts = [.init(serviceName: "dormcast-12345678-8080", hostName: "dormcast-12345678.local",
                                ipAddress: "192.168.1.12", port: 8080, displayName: "宿舍之音"),
                          .init(serviceName: "dormcast-11112222-8080", hostName: "100.100.0.5",
                                ipAddress: "100.100.0.5", port: 8080, displayName: "一起听")]
    // Preview active layouts without starting playback or exposing local state.
    let track = NowPlayingInfo(title: "夜航", artist: "宿舍之音", album: "入夜之后",
                               playing: true, durationSeconds: 242, hasSession: true, positionAvailable: true)
    let artwork = NSImage(contentsOfFile: "Resources/wwwroot/icon-512.png")
    if visible, let artwork { NSApp.applicationIconImage = artwork }
    for tab in DormCastTab.allCases {
        vm.selectedTab = tab
        for width in [1200, 960, 780] {
            vm.isBroadcasting = tab == .broadcast && width != 1200
            vm.isReceiving = tab == .receive && width == 960
            vm.coverImage = vm.isBroadcasting ? artwork : nil
            vm.rxCoverImage = vm.isReceiving ? artwork : nil
            vm.nowPlaying = vm.isBroadcasting ? track : .empty
            vm.connectedCount = vm.isBroadcasting ? 2 : 0
            vm.tailnetJoinURL = vm.isBroadcasting ? "http://100.100.0.5:8080/" : nil
            if vm.isBroadcasting { vm.showTailnetLink() } else { vm.qrImage = nil }
            vm.receiverSnapshot = .idle
            if vm.isReceiving {
                vm.receiverSnapshot.detail = "已连接"
                vm.receiverSnapshot.referenceDevice = "广播主机"
                vm.receiverSnapshot.hostControl.enabled = true
                vm.receiverSnapshot.state = "正在收听"
                vm.receiverSnapshot.nowPlaying = track
                vm.receiverSnapshot.connected = true
            }
            vm.statusDetail = vm.isBroadcasting ? "广播已开始" : vm.isReceiving ? "已连接" : "就绪"
            let root = MainShellView(vm: vm, startServices: false)
            // WindowServer constrains visible windows to the runner's small display.
            // Keep the wide layout offscreen for an exact width check.
            let show = visible && CGFloat(width) <= (NSScreen.main?.visibleFrame.width ?? 0)
            let controller = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: controller)
            window.title = tab.title
            window.appearance = NSAppearance(named: width == 780 ? .darkAqua : .aqua)
            let view = controller.view
            if show {
                window.styleMask = [.titled, .resizable, .closable, .miniaturizable, .fullSizeContentView]
                window.toolbarStyle = .unified
                window.setContentSize(NSSize(width: CGFloat(width), height: min(740, NSScreen.main?.visibleFrame.height ?? 740)))
                window.center()
                window.makeKeyAndOrderFront(nil)
            } else {
                window.styleMask = .borderless
                window.setContentSize(NSSize(width: CGFloat(width), height: 840))
                view.frame = NSRect(x: 0, y: 0, width: CGFloat(width), height: 840)
            }
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.45))
            view.layoutSubtreeIfNeeded()
            if show { window.displayIfNeeded() }
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            #expect(png.count > 5000)
            #expect(abs(view.bounds.width - CGFloat(width)) <= 1)
            let name = "\(tab.rawValue)-\(width).png"
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name))
            // CacheDisplay may miss the system compositor's sidebar material.
            // On CI optionally capture just this window, never the entire screen.
            if show, window.windowNumber > 0 {
                let shot = Process()
                shot.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
                shot.arguments = ["-x", "-o", "-l\(window.windowNumber)", directory + "/window-" + name]
                if (try? shot.run()) != nil { shot.waitUntilExit() }
            }
            window.orderOut(nil)
            window.contentViewController = nil
        }
    }
}
