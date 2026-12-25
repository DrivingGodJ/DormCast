import SwiftUI

public struct MainShellView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var vm: AppViewModel
    @Namespace private var navNamespace

    public init(vm: AppViewModel) {
        self.vm = vm
    }

    public var body: some View {
        let palette = vm.activeThemePalette
        let accent = palette.accentColor(for: colorScheme)

        GeometryReader { geo in
            let compactRail = geo.size.width < 920
            HStack(spacing: 14) {
                sidebarRail(palette: palette, accent: accent, width: compactRail ? 168 : 196)

                VStack(spacing: 12) {
                    tabContent(palette: palette, accent: accent)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)

                    bottomStatusBar(accent: accent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.top, 38)
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .background {
            AmbientArtworkBackdrop(
                palette: palette,
                coverImage: vm.activeBackdropCover,
                isLive: vm.isBroadcasting || vm.isReceiving
            )
        }
        .frame(minWidth: 780, minHeight: 580)
        .onAppear {
            vm.updateColorScheme(colorScheme)
            vm.startIfNeeded()
        }
        .onChange(of: colorScheme) { _, newScheme in
            vm.updateColorScheme(newScheme)
        }
        .sheet(isPresented: $vm.showPermissionGuide) {
            PermissionGuideSheet(vm: vm)
        }
        .sheet(isPresented: $vm.showUpdateSheet) {
            UpdateReleaseSheet(vm: vm)
        }
    }

    private func sidebarRail(palette: DormCastThemePalette, accent: Color, width: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                ZStack {
                    Circle()
                        .fill(palette.accentSoft)
                        .frame(width: 34, height: 34)
                    Image(systemName: "dot.radiowaves.left.and.right")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(accent)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text("宿舍之音")
                        .font(.system(size: 15, weight: .semibold))
                    Text("DormCast")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.top, 4)

            DormCastGlassContainer(spacing: 8) {
                VStack(spacing: 6) {
                    ForEach(DormCastTab.allCases) { tab in
                        let isSelected = vm.selectedTab == tab
                        Button {
                            withAnimation(.spring(response: 0.34, dampingFraction: 0.82)) {
                                vm.selectTab(tab)
                            }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: tab.symbol)
                                    .font(.system(size: 14, weight: .semibold))
                                    .frame(width: 20)
                                Text(tab.title)
                                    .font(.system(size: 14, weight: isSelected ? .semibold : .medium))
                                Spacer(minLength: 0)
                                if tab == .broadcast && vm.isBroadcasting {
                                    Circle()
                                        .fill(accent)
                                        .frame(width: 7, height: 7)
                                } else if tab == .receive && vm.isReceiving {
                                    Circle()
                                        .fill(accent)
                                        .frame(width: 7, height: 7)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
                            .foregroundStyle(isSelected ? Color.primary : Color.secondary)
                            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .background {
                            if isSelected {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.accentSoft)
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(palette.accentBorder, lineWidth: 1)
                                    }
                                    .dormCastGlassID("activeNavPill", in: navNamespace)
                                    .dormCastGlassTransitionMatched()
                            }
                        }
                    }
                }
            }

            Spacer()

            liveRailStatusCard(palette: palette, accent: accent)
        }
        .padding(12)
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .dormCastGlassCard(cornerRadius: 24)
    }

    private func liveRailStatusCard(palette: DormCastThemePalette, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Circle()
                    .fill((vm.isBroadcasting || vm.isReceiving) ? accent : Color.secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Text(vm.isBroadcasting ? "正在广播" : (vm.isReceiving ? "正在收听" : "待机就绪"))
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                if vm.isBroadcasting {
                    Text(vm.elapsedText)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }

            if vm.isBroadcasting {
                Text(vm.connectedCount == 0 ? "已连接 0 台 · 低延迟直出" : "已连接 \(vm.connectedCount) 台 · \(Int(vm.syncState.targetMs.rounded())) ms")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else if vm.isReceiving {
                Text(vm.receiverSnapshot.state)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                Text("v\(vm.appVersion) · 局域网同步")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .dormCastGlassCard(cornerRadius: 14, tone: .clear, tint: (vm.isBroadcasting || vm.isReceiving) ? accent : nil)
    }

    @ViewBuilder
    private func tabContent(palette: DormCastThemePalette, accent: Color) -> some View {
        switch vm.selectedTab {
        case .broadcast:
            BroadcastView(vm: vm, palette: palette, accent: accent)
        case .receive:
            ReceiveView(vm: vm, palette: palette, accent: accent)
        case .settings:
            SettingsView(vm: vm, palette: palette, accent: accent)
        }
    }

    private func bottomStatusBar(accent: Color) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(vm.isBroadcasting || vm.isReceiving ? accent : Color.secondary.opacity(0.45))
                .frame(width: 7, height: 7)
            Text(vm.statusDetail)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            if vm.isBroadcasting {
                Text(vm.addressStatus)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .dormCastGlassCard(cornerRadius: 14, tone: .clear)
    }
}
