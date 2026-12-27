import SwiftUI
import UIKit

/// Full-screen remote control session: aspect-fit H.264 display, touch overlay,
/// unobtrusive corner stats overlay (default on, toggleable), live quality switcher,
/// pseudo screen-off toggle, and collapsible bottom floating toolbar.
struct RemoteControlView: View {
    @ObservedObject var connection: ConnectionManager
    var onManualQualitySelected: ((RemoteProtocol.VideoQuality) -> Void)?
    let onClose: () -> Void

    @State private var toolbarCollapsed = false
    @AppStorage("remote15.showStatsOverlay") private var showStatsOverlay = true

    private var androidWidth: CGFloat {
        CGFloat(connection.deviceInfo?.width ?? 1200)
    }

    private var androidHeight: CGFloat {
        CGFloat(connection.deviceInfo?.height ?? 2670)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VideoDisplayView(decoder: connection.videoDecoder)
                .ignoresSafeArea()

            TouchCaptureView(
                androidWidth: androidWidth,
                androidHeight: androidHeight
            ) { action, pointerId, x, y in
                guard connection.state == .connected, !(connection.deviceInfo?.locked ?? false) else {
                    return
                }
                connection.sendTouch(action: action, pointerId: pointerId, x: x, y: y)
            }
            .ignoresSafeArea()

            VStack(spacing: 8) {
                topOverlayBar
                alertBanners
                Spacer()
                floatingToolbar
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .statusBarHidden(false)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
        }
    }

    @ViewBuilder
    private var topOverlayBar: some View {
        HStack {
            if showStatsOverlay || connection.state != .connected {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(statsOverlayText)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.92))
                        .lineLimit(1)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(.black.opacity(0.48), in: Capsule())
                .allowsHitTesting(false)
            }
            Spacer()
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var alertBanners: some View {
        VStack(spacing: 8) {
            if connection.deviceInfo?.locked == true {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                    Text("手机已锁定，请在小米 15 上解锁后继续操作")
                        .font(.footnote)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.orange.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
            }

            if case .reconnecting = connection.state, let err = connection.lastError, !err.isEmpty {
                VStack(spacing: 6) {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("立即重试") {
                            connection.retryNow()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.mini)

                        Button("返回设置") {
                            connection.disconnect()
                            onClose()
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .controlSize(.mini)
                    }
                }
                .padding(10)
                .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
            }

            if case .failed(let message) = connection.state {
                VStack(spacing: 8) {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重试") {
                            connection.retryNow()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        Button("返回设置") {
                            connection.disconnect()
                            onClose()
                        }
                        .buttonStyle(.bordered)
                        .tint(.white)
                        .controlSize(.small)
                    }
                }
                .padding(12)
                .background(.red.opacity(0.85), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var floatingToolbar: some View {
        HStack(spacing: 11) {
            if !toolbarCollapsed {
                toolbarButton(systemImage: "chevron.backward", label: "返回") {
                    connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.back)
                }
                toolbarButton(systemImage: "circle", label: "主页") {
                    connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.home)
                }
                toolbarButton(systemImage: "square.on.square", label: "任务") {
                    connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.appSwitch)
                }

                Menu {
                    Section("画质切换") {
                        ForEach(RemoteProtocol.VideoQuality.allCases) { tier in
                            Button {
                                connection.setQuality(tier)
                                onManualQualitySelected?(tier)
                            } label: {
                                if connection.activeQuality == tier {
                                    Label(tier.detailLabel, systemImage: "checkmark")
                                } else {
                                    Text(tier.detailLabel)
                                }
                            }
                        }
                    }
                    Section("显示与调试") {
                        Button {
                            showStatsOverlay.toggle()
                        } label: {
                            Label(
                                showStatsOverlay ? "隐藏性能统计" : "显示性能统计",
                                systemImage: showStatsOverlay ? "eye.slash" : "chart.bar"
                            )
                        }
                        Button {
                            connection.requestKeyframe()
                        } label: {
                            Label("请求关键帧", systemImage: "arrow.clockwise")
                        }
                    }
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 16, weight: .medium))
                        Text(connection.activeQuality.title)
                            .font(.system(size: 9))
                    }
                    .foregroundStyle(.white)
                    .frame(minWidth: 34)
                }

                toolbarButton(
                    systemImage: connection.screenOff ? "moon.fill" : "moon",
                    label: connection.screenOff ? "已熄屏" : "伪熄屏",
                    tint: connection.screenOff ? .yellow : .white
                ) {
                    connection.toggleScreenOff()
                }

                toolbarButton(systemImage: "xmark.circle", label: "断开", tint: .red) {
                    connection.disconnect()
                    onClose()
                }
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    toolbarCollapsed.toggle()
                }
            } label: {
                Image(systemName: toolbarCollapsed ? "chevron.up" : "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .frame(width: 26, height: 28)
            }
            .accessibilityLabel(toolbarCollapsed ? "展开工具栏" : "收起工具栏")
        }
        .padding(.horizontal, toolbarCollapsed ? 10 : 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial.opacity(0.85), in: Capsule())
        .environment(\.colorScheme, .dark)
    }

    private func toolbarButton(
        systemImage: String,
        label: String,
        tint: Color = .white,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 16, weight: .medium))
                Text(label)
                    .font(.system(size: 9))
            }
            .foregroundStyle(tint)
            .frame(minWidth: 34)
        }
    }

    private var statusColor: Color {
        switch connection.state {
        case .connected:
            return .green
        case .connecting, .authenticating, .reconnecting:
            return .yellow
        case .failed:
            return .red
        case .disconnected:
            return .gray
        }
    }

    private var statsOverlayText: String {
        switch connection.state {
        case .connected:
            var parts: [String] = []
            if let cfg = connection.videoConfig {
                parts.append("\(cfg.width)×\(cfg.height)")
            }
            parts.append(String(format: "%.0f fps", connection.currentFps))
            parts.append(String(format: "%.1f Mbps", connection.currentBitrateMbps))
            if let rtt = connection.pingRttMs {
                parts.append("\(rtt) ms")
            }
            if connection.screenOff {
                parts.append("熄屏")
            }
            return parts.joined(separator: " · ")
        default:
            return connection.state.statusText
        }
    }
}
