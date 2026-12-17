import AppKit
import SwiftUI

public struct PermissionGuideSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: AppViewModel

    public init(vm: AppViewModel) {
        self.vm = vm
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 24))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("macOS 系统权限指引")
                        .font(.system(size: 18, weight: .semibold))
                    Text("零驱动采集系统音频与局域网广播需要以下系统授权")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            permissionRow(
                icon: "waveform.badge.mic",
                title: "系统音频录音（System Audio Recording）",
                description: "macOS 14.2+ 使用 CoreAudio Process Tap 直接采集系统播放声音，无需安装 BlackHole 等虚拟声卡。若提示无权限，请在「隐私与安全性 → 仅系统音频录音」中勾选宿舍之音。",
                buttonTitle: "打开系统音频录音设置",
                settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture"
            )

            permissionRow(
                icon: "network",
                title: "本地网络（Local Network）",
                description: "用于发布 mDNS 固定地址 (.local)、扫描局域网广播主机以及与同一宿舍设备建立低延迟直连。",
                buttonTitle: "打开本地网络设置",
                settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork"
            )

            permissionRow(
                icon: "music.note.list",
                title: "自动化与辅助功能控制（Automation & Accessibility）",
                description: "macOS 15.4+ 限制第三方应用直接读取系统全局 MediaRemote 歌名。授权「自动化」可读取 Apple Music / Spotify；授权「辅助功能」可在网易云音乐等客户端开启状态栏歌词或窗口标题时读取歌名，并支持网页端远程发送系统媒体键。",
                buttonTitle: "打开辅助功能设置",
                settingsURL: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
            )

            HStack {
                Button("重新检测设备") {
                    Task { await vm.refreshEnvironment() }
                }
                .dormCastGlassButton()

                Spacer()

                Button("完成") {
                    dismiss()
                }
                .dormCastGlassProminentButton()
            }
        }
        .padding(24)
        .frame(width: 540)
    }

    private func permissionRow(
        icon: String,
        title: String,
        description: String,
        buttonTitle: String,
        settingsURL: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(title, systemImage: icon)
                .font(.system(size: 14, weight: .semibold))
            Text(description)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(buttonTitle) {
                if let url = URL(string: settingsURL) {
                    NSWorkspace.shared.open(url)
                }
            }
            .dormCastGlassButton()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dormCastGlassCard(cornerRadius: 16, tone: .clear)
    }
}
