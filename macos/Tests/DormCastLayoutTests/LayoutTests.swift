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
    _ = NSApplication.shared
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
                vm.receiverSnapshot.state = "正在收听"
                vm.receiverSnapshot.nowPlaying = track
                vm.receiverSnapshot.connected = true
            }
            let view = NSHostingView(rootView: MainShellView(vm: vm, startServices: false))
            let rect = NSRect(x: 0, y: 0, width: CGFloat(width), height: 840)
            let window = NSWindow(contentRect: rect, styleMask: .borderless, backing: .buffered, defer: false)
            window.appearance = NSAppearance(named: width == 780 ? .darkAqua : .aqua)
            window.contentView = view
            view.frame = rect
            view.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.12))
            view.layoutSubtreeIfNeeded()
            let bitmap = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: bitmap)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            #expect(png.count > 5000)
            #expect(view.bounds.size == rect.size)
            try png.write(to: URL(fileURLWithPath: directory).appendingPathComponent("\(tab.rawValue)-\(width).png"))
            window.contentView = nil
        }
    }
}
