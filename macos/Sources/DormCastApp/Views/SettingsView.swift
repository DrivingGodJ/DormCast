import AppKit
import DormCastCore
import SwiftUI

public struct SettingsView: View {
    @ObservedObject var vm: AppViewModel

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                HStack(spacing: 16) {
                    Image(nsImage: NSApp.applicationIconImage).resizable()
                        .frame(width: 72, height: 72)
                        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text("宿舍之音 · DormCast").font(.title2.bold())
                        Text("版本 v\(vm.appVersion)").foregroundStyle(.secondary)
                    }
                }
                Divider()
                HStack(spacing: 20) {
                    Link("GitHub 仓库", destination: URL(string: "https://github.com/DrivingGodJ/DormCast")!)
                    Link("发布页面", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/releases")!)
                    Link("反馈问题", destination: URL(string: "https://github.com/DrivingGodJ/DormCast/issues")!)
                }
                Divider()
                updatesAndAbout
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(26)
            .frame(maxWidth: .infinity)
        }
    }

    private var updatesAndAbout: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("软件更新").font(.system(size: 16, weight: .semibold))
            Toggle("启动时静默检查 GitHub 更新", isOn: $vm.silentUpdateCheckEnabled).toggleStyle(.switch)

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
                .buttonStyle(.bordered)

                if case .available(let release) = vm.updateStatus {
                    Button(release.isImportant ? "查看重要更新" : "查看更新详情") {
                        vm.showUpdateSheet = true
                    }
                    .buttonStyle(.bordered)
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
                        .buttonStyle(.bordered)
                        Spacer()
                    }
                }
                .padding(12)
            }

            Divider()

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
                .buttonStyle(.bordered)
            }
        }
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
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("打开下载链接") {
                        NSWorkspace.shared.open(release.downloadURL)
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                }
            } else {
                Text("暂无待处理的更新。")
                    .font(.system(size: 14))
                Button("关闭") { dismiss() }
                    .buttonStyle(.bordered)
            }
        }
        .padding(22)
        .frame(width: 480)
    }
}
