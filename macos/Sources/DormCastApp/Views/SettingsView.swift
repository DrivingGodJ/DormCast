import AppKit
import DormCastCore
import SwiftUI

public struct SettingsView: View {
    @ObservedObject var vm: AppViewModel
    let palette: DormCastThemePalette
    let accent: Color

    public var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    Text("宿舍之音 · DormCast").font(.system(size: 22, weight: .semibold))
                    Text("版本 v\(vm.appVersion)").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .dormCastGlassCard(cornerRadius: 14)

                VStack(alignment: .leading, spacing: 12) {
                    Text("项目链接").font(.system(size: 16, weight: .semibold))
                    HStack(spacing: 20) {
                        Link("GitHub 仓库", destination: URL(string: "https://github.com/DrivingGodJ/DormCast")!)
                        Link("发布页面", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases")!)
                        Link("反馈问题", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/issues")!)
                    }
                    .foregroundStyle(accent)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(20)
                .dormCastGlassCard(cornerRadius: 14)
                updatesAndAboutCard
            }
            .frame(maxWidth: .infinity)
            .padding(6)
        }
        .scrollIndicators(.automatic)
    }

    private var updatesAndAboutCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("软件更新").font(.system(size: 16, weight: .semibold))
            Toggle("启动时静默检查 GitHub 更新", isOn: $vm.silentUpdateCheckEnabled)

            HStack(spacing: 12) {
                Text(vm.updateStatus.summaryText)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await vm.checkForUpdates(userInitiated: true) }
                } label: {
                    if case .checking = vm.updateStatus {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("检查更新")
                    }
                }
                .dormCastGlassButton()

                if case .available(let release) = vm.updateStatus {
                    Button(release.isImportant ? "查看重要更新" : "查看更新详情") {
                        vm.showUpdateSheet = true
                    }
                    .dormCastGlassProminentButton(tint: accent)
                }
            }

            if case .available(let release) = vm.updateStatus {
                VStack(alignment: .leading, spacing: 8) {
                    if !release.notes.isEmpty {
                        Text(release.notes)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                    }
                    if !release.sha256.isEmpty {
                        Text("SHA-256: \(release.sha256)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    HStack {
                        Button("前往下载") {
                            NSWorkspace.shared.open(release.downloadURL)
                        }
                        .dormCastGlassButton(tint: accent)
                        Spacer()
                    }
                }
                .padding(12)
                .dormCastGlassCard(cornerRadius: 14, tone: .clear)
            }

            Divider().opacity(0.3)

            HStack {
                Text("关闭窗口会保留菜单栏图标，选择「退出程序」可结束运行。")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("退出程序") {
                    Task {
                        await vm.shutdown()
                        NSApp.terminate(nil)
                    }
                }
                .dormCastGlassButton(tint: .red)
            }
        }
        .padding(20)
        .dormCastGlassCard(cornerRadius: 14)
    }
}

public struct UpdateReleaseSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var vm: AppViewModel

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if case .available(let release) = vm.updateStatus {
                HStack {
                    Image(systemName: release.isImportant ? "exclamationmark.circle.fill" : "arrow.down.circle.fill")
                        .font(.system(size: 24))
                        .foregroundStyle(release.isImportant ? Color.orange : Color.accentColor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(release.isImportant ? "发现重要更新 v\(release.version)" : "发现新版本 v\(release.version)")
                            .font(.system(size: 17, weight: .semibold))
                        Text("当前版本 v\(vm.appVersion)")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                ScrollView {
                    Text(release.notes.isEmpty ? "暂无更新说明。" : release.notes)
                        .font(.system(size: 13))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
                .padding(12)
                .dormCastGlassCard(cornerRadius: 14, tone: .clear)

                if !release.sha256.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("SHA-256 校验值")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text(release.sha256)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }

                HStack {
                    Button("稍后") {
                        dismiss()
                    }
                    .dormCastGlassButton()

                    Spacer()

                    Button("打开下载链接") {
                        NSWorkspace.shared.open(release.downloadURL)
                        dismiss()
                    }
                    .dormCastGlassProminentButton()
                }
            } else {
                Text("暂无待处理的更新。")
                    .font(.system(size: 14))
                Button("关闭") { dismiss() }
                    .dormCastGlassButton()
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
