import SwiftUI
import UIKit

/// Full-screen 月遥 (YueYao) remote control session:
/// aspect-fit H.264 video, true multi-touch UIKit overlay, top-left stats capsule with route badge,
/// frosted-glass bottom capsule toolbar, quick text-commit & bidirectional clipboard bar,
/// unified control panel (quality/fps/audio/pseudo-off/stats/clipboard), haptics, and portrait/landscape adaptation.
struct RemoteControlView: View {
    @ObservedObject var connection: ConnectionManager
    var onManualQualitySelected: ((RemoteProtocol.VideoQuality) -> Void)?
    var onManualFpsSelected: ((RemoteProtocol.TargetFps) -> Void)?
    var onManualAudioSelected: ((Bool) -> Void)?
    let onClose: () -> Void

    @State private var toolbarCollapsed = false
    @State private var showingControlPanel = false
    @State private var showingTextBar = false
    @State private var draftText = ""
    @State private var pulseMoon = false
    @FocusState private var textFieldFocused: Bool
    @AppStorage("remote15.showStatsOverlay") private var showStatsOverlay = true

    private var androidWidth: CGFloat {
        CGFloat(connection.deviceInfo?.width ?? 1200)
    }

    private var androidHeight: CGFloat {
        CGFloat(connection.deviceInfo?.height ?? 2670)
    }

    var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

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

                // Dismiss backdrop when unified control panel or text bar is open
                if showingControlPanel || showingTextBar {
                    Color.black.opacity(0.32)
                        .ignoresSafeArea()
                        .onTapGesture {
                            withAnimation(.easeOut(duration: 0.2)) {
                                showingControlPanel = false
                                showingTextBar = false
                                textFieldFocused = false
                            }
                        }
                }

                VStack(spacing: 8) {
                    topOverlayBar
                    alertBanners
                    Spacer()

                    if showingTextBar {
                        textAndClipboardPanel(isLandscape: isLandscape)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    if showingControlPanel {
                        unifiedControlPanel(isLandscape: isLandscape, maxHeight: geo.size.height * 0.72)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    HStack {
                        if toolbarCollapsed {
                            Spacer()
                        }
                        frostedToolbar(isLandscape: isLandscape)
                    }
                }
                .padding(.horizontal, isLandscape ? 20 : 12)
                .padding(.bottom, isLandscape ? 6 : 10)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(false)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            withAnimation(.easeInOut(duration: 1.2).repeatForever(autoreverses: true)) {
                pulseMoon = true
            }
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
                    Text(connection.activeRoute.label)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(routeColor)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(routeColor.opacity(0.18), in: Capsule())
                    Text(statsOverlayText)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(YueYaoTheme.textPrimary.opacity(0.95))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(
                    Capsule().stroke(YueYaoTheme.cardBorder, lineWidth: 0.7)
                )
                .allowsHitTesting(false)
            }
            Spacer()
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var alertBanners: some View {
        VStack(spacing: 8) {
            if let feedback = connection.clipboardFeedback, !feedback.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "doc.on.clipboard.fill")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.warmGlow)
                    Text(feedback)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(YueYaoTheme.warmGlow.opacity(0.45), lineWidth: 0.8))
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if connection.deviceInfo?.locked == true {
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Text("手机已锁定，请在安卓端解锁后继续操作")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(YueYaoTheme.navyTop.opacity(0.88), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(YueYaoTheme.warmGlow.opacity(0.55), lineWidth: 1)
                )
            }

            if connection.state == .connecting || connection.state == .authenticating {
                HStack(spacing: 10) {
                    Image(systemName: "moon.stars.fill")
                        .foregroundStyle(YueYaoTheme.warmGlow)
                        .scaleEffect(pulseMoon ? 1.08 : 0.92)
                        .opacity(pulseMoon ? 1.0 : 0.65)
                    Text(connection.state.statusText)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                    ProgressView()
                        .tint(YueYaoTheme.warmGlow)
                        .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(YueYaoTheme.cardBorder, lineWidth: 0.9))
            }

            if case .reconnecting(let attempt, let delay) = connection.state {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Image(systemName: "moon.zzz.fill")
                            .foregroundStyle(YueYaoTheme.warmGlow)
                            .opacity(pulseMoon ? 1.0 : 0.5)
                        Text("连接中断，\(delay)s 后第 \(attempt) 次重连")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(YueYaoTheme.textPrimary)
                    }
                    if let err = connection.lastError, !err.isEmpty {
                        Text(err)
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.textSecondary)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 12) {
                        Button("立即重试") {
                            YueYaoHaptics.medium()
                            connection.retryNow()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.navyBottom)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(YueYaoTheme.primaryGradient, in: Capsule())

                        Button("返回设置") {
                            YueYaoHaptics.light()
                            connection.disconnect()
                            onClose()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.white.opacity(0.12), in: Capsule())
                    }
                }
                .padding(14)
                .frame(maxWidth: 320)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(YueYaoTheme.warmGlow.opacity(0.4), lineWidth: 1)
                )
            }

            if case .failed(let message) = connection.state {
                VStack(spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(YueYaoTheme.warmGlow)
                        Text(message)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(YueYaoTheme.textPrimary)
                            .multilineTextAlignment(.center)
                    }
                    HStack(spacing: 12) {
                        Button("重试") {
                            YueYaoHaptics.medium()
                            connection.retryNow()
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.navyBottom)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 7)
                        .background(YueYaoTheme.primaryGradient, in: Capsule())

                        Button("返回设置") {
                            YueYaoHaptics.light()
                            connection.disconnect()
                            onClose()
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.white.opacity(0.14), in: Capsule())
                    }
                }
                .padding(14)
                .frame(maxWidth: 320)
                .background(YueYaoTheme.navyTop.opacity(0.92), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(YueYaoTheme.coralAccent.opacity(0.75), lineWidth: 1)
                )
            }
        }
    }

    private func textAndClipboardPanel(isLandscape: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("文本输入与剪贴板", systemImage: "keyboard")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.moonCream)
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        showingTextBar = false
                        textFieldFocused = false
                    }
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.body)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }
            }

            HStack(spacing: 8) {
                TextField("输入文字（支持中文整段上屏）", text: $draftText)
                    .focused($textFieldFocused)
                    .submitLabel(.send)
                    .onSubmit {
                        commitDraftText()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .foregroundStyle(YueYaoTheme.textPrimary)

                Button {
                    commitDraftText()
                } label: {
                    Text("发送")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(YueYaoTheme.navyBottom)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(
                            YueYaoTheme.primaryGradient,
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .opacity(draftText.isEmpty ? 0.45 : 1.0)
                }
                .buttonStyle(.plain)
                .disabled(draftText.isEmpty)
            }

            HStack(spacing: 8) {
                Button {
                    YueYaoHaptics.light()
                    let text = UIPasteboard.general.string ?? ""
                    connection.pushClipboardToAndroid(text)
                } label: {
                    Label("iPhone → 安卓剪贴板", systemImage: "arrow.up.doc")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    YueYaoHaptics.light()
                    connection.pullClipboardFromAndroid()
                } label: {
                    Label("安卓 → iPhone剪贴板", systemImage: "arrow.down.doc")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.textPrimary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(maxWidth: isLandscape ? 460 : 380)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 16, y: 6)
    }

    private func commitDraftText() {
        guard !draftText.isEmpty else { return }
        YueYaoHaptics.medium()
        connection.sendText(draftText)
        draftText = ""
    }

    private func unifiedControlPanel(isLandscape: Bool, maxHeight: CGFloat) -> some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 8) {
                    Label("月遥控制面板", systemImage: "moon.stars.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Text(connection.activeRoute.label)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(routeColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(routeColor.opacity(0.18), in: Capsule())
                    Spacer()
                    Button {
                        withAnimation(.easeOut(duration: 0.18)) {
                            showingControlPanel = false
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(YueYaoTheme.textSecondary)
                    }
                }

                if connection.sameLanCrossCheckHint {
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.warmGlow)
                        Text("检测到安卓设备与本机在同一 Wi-Fi 子网，改用局域网 IP 直连可获得原画 120fps 低延迟。")
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.textSecondary)
                    }
                    .padding(8)
                    .background(YueYaoTheme.warmGlow.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // Quality tier pills
                VStack(alignment: .leading, spacing: 6) {
                    Text("画面清晰度（仅记忆当前「\(connection.activeRoute.label)」偏好）")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                    HStack(spacing: 8) {
                        ForEach(RemoteProtocol.VideoQuality.allCases) { tier in
                            let selected = connection.activeQuality == tier
                            Button {
                                YueYaoHaptics.medium()
                                connection.setQuality(tier)
                                onManualQualitySelected?(tier)
                            } label: {
                                Text(tier.title)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(selected ? YueYaoTheme.navyBottom : YueYaoTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        selected
                                            ? AnyShapeStyle(YueYaoTheme.primaryGradient)
                                            : AnyShapeStyle(Color.white.opacity(0.10)),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // FPS tier pills (30 / 60 / 90 / 120)
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("目标帧率")
                            .font(.caption)
                            .foregroundStyle(YueYaoTheme.textSecondary)
                        Spacer()
                        Text("静止画面自动降频省流量")
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.textSecondary.opacity(0.8))
                    }
                    HStack(spacing: 8) {
                        ForEach(RemoteProtocol.TargetFps.allCases) { tier in
                            let selected = connection.activeFps == tier
                            Button {
                                YueYaoHaptics.medium()
                                connection.setFps(tier)
                                onManualFpsSelected?(tier)
                            } label: {
                                Text("\(tier.shortTitle) fps")
                                    .font(.caption.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(selected ? YueYaoTheme.navyBottom : YueYaoTheme.textPrimary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .background(
                                        selected
                                            ? AnyShapeStyle(YueYaoTheme.primaryGradient)
                                            : AnyShapeStyle(Color.white.opacity(0.10)),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Clipboard quick actions
                VStack(alignment: .leading, spacing: 6) {
                    Text("文本与双向剪贴板")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                    HStack(spacing: 8) {
                        Button {
                            YueYaoHaptics.light()
                            let text = UIPasteboard.general.string ?? ""
                            connection.pushClipboardToAndroid(text)
                        } label: {
                            Label("推到安卓", systemImage: "arrow.up.doc")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(YueYaoTheme.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            YueYaoHaptics.light()
                            connection.pullClipboardFromAndroid()
                        } label: {
                            Label("从安卓读", systemImage: "arrow.down.doc")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(YueYaoTheme.textPrimary)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)

                        Button {
                            YueYaoHaptics.light()
                            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                                showingControlPanel = false
                                showingTextBar = true
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                                textFieldFocused = true
                            }
                        } label: {
                            Label("发文字", systemImage: "keyboard")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(YueYaoTheme.navyBottom)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                                .background(YueYaoTheme.primaryGradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Unified Toggles: Audio, Pseudo-off, Stats Overlay
                VStack(spacing: 10) {
                    panelToggleRow(
                        icon: connection.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill",
                        title: "系统音频",
                        subtitle: connection.audioStatusNote ?? (connection.audioEnabled ? "48kHz AAC-LC 实时回传" : "已静音"),
                        isOn: Binding(
                            get: { connection.audioEnabled },
                            set: { newVal in
                                YueYaoHaptics.light()
                                connection.setAudioEnabled(newVal)
                                onManualAudioSelected?(newVal)
                            }
                        )
                    )

                    panelToggleRow(
                        icon: connection.screenOff ? "moon.fill" : "moon",
                        title: "手机伪熄屏",
                        subtitle: connection.screenOff ? "已熄屏（\(connection.screenOffMethod ?? "已生效")）" : "关闭手机背光继续操控",
                        isOn: Binding(
                            get: { connection.screenOff },
                            set: { newVal in
                                YueYaoHaptics.medium()
                                connection.setScreenOff(newVal)
                            }
                        )
                    )

                    panelToggleRow(
                        icon: "chart.bar.fill",
                        title: "性能统计浮层",
                        subtitle: "左上角显示链路、帧率、码率与延迟",
                        isOn: Binding(
                            get: { showStatsOverlay },
                            set: { newVal in
                                YueYaoHaptics.light()
                                showStatsOverlay = newVal
                            }
                        )
                    )
                }

                // Quick Actions
                HStack(spacing: 10) {
                    Button {
                        YueYaoHaptics.light()
                        connection.requestKeyframe()
                    } label: {
                        Label("刷新关键帧", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(YueYaoTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        YueYaoHaptics.warning()
                        showingControlPanel = false
                        showingTextBar = false
                        connection.disconnect()
                        onClose()
                    } label: {
                        Label("断开连接", systemImage: "power")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(YueYaoTheme.coralAccent.opacity(0.85), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(16)
        }
        .frame(maxWidth: isLandscape ? 440 : 370)
        .frame(maxHeight: maxHeight)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
    }

    private func panelToggleRow(
        icon: String,
        title: String,
        subtitle: String,
        isOn: Binding<Bool>
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isOn.wrappedValue ? YueYaoTheme.warmGlow : YueYaoTheme.textSecondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(YueYaoTheme.textPrimary)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(YueYaoTheme.textSecondary)
                    .lineLimit(1)
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .tint(YueYaoTheme.warmOrange)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func frostedToolbar(isLandscape: Bool) -> some View {
        HStack(spacing: isLandscape ? 12 : 9) {
            if !toolbarCollapsed {
                toolbarButton(systemImage: "chevron.backward", label: "返回") {
                    YueYaoHaptics.light()
                    connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.back)
                }
                toolbarButton(systemImage: "circle", label: "主页") {
                    YueYaoHaptics.light()
                    connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.home)
                }
                toolbarButton(systemImage: "square.on.square", label: "任务") {
                    YueYaoHaptics.light()
                    connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.appSwitch)
                }
                toolbarButton(
                    systemImage: "keyboard",
                    label: "输入",
                    tint: showingTextBar ? YueYaoTheme.warmGlow : YueYaoTheme.textPrimary
                ) {
                    YueYaoHaptics.light()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        showingControlPanel = false
                        showingTextBar.toggle()
                    }
                    if showingTextBar {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                            textFieldFocused = true
                        }
                    } else {
                        textFieldFocused = false
                    }
                }
                toolbarButton(
                    systemImage: connection.audioEnabled ? "speaker.wave.2.fill" : "speaker.slash",
                    label: connection.audioEnabled ? "有声" : "静音",
                    tint: connection.audioEnabled ? YueYaoTheme.warmGlow : YueYaoTheme.textSecondary
                ) {
                    YueYaoHaptics.light()
                    let next = !connection.audioEnabled
                    connection.setAudioEnabled(next)
                    onManualAudioSelected?(next)
                }
                toolbarButton(
                    systemImage: "slider.horizontal.3",
                    label: "控制",
                    tint: showingControlPanel ? YueYaoTheme.warmGlow : YueYaoTheme.textPrimary
                ) {
                    YueYaoHaptics.medium()
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                        showingTextBar = false
                        textFieldFocused = false
                        showingControlPanel.toggle()
                    }
                }
                toolbarButton(systemImage: "xmark.circle", label: "断开", tint: YueYaoTheme.coralAccent) {
                    YueYaoHaptics.warning()
                    showingControlPanel = false
                    showingTextBar = false
                    connection.disconnect()
                    onClose()
                }
            }

            Button {
                YueYaoHaptics.light()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    if !toolbarCollapsed {
                        showingControlPanel = false
                        showingTextBar = false
                        textFieldFocused = false
                    }
                    toolbarCollapsed.toggle()
                }
            } label: {
                Image(systemName: toolbarCollapsed ? "moon.fill" : "chevron.down")
                    .font(.system(size: toolbarCollapsed ? 15 : 13, weight: .semibold))
                    .foregroundStyle(toolbarCollapsed ? YueYaoTheme.warmGlow : YueYaoTheme.textPrimary.opacity(0.85))
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel(toolbarCollapsed ? "展开工具栏" : "收起工具栏")
        }
        .padding(.horizontal, toolbarCollapsed ? 10 : 13)
        .padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(YueYaoTheme.cardBorder, lineWidth: 0.9)
        )
        .shadow(color: .black.opacity(0.35), radius: 12, y: 4)
    }

    private func toolbarButton(
        systemImage: String,
        label: String,
        tint: Color = YueYaoTheme.textPrimary,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: 15, weight: .medium))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
            }
            .foregroundStyle(tint)
            .frame(minWidth: 31)
        }
        .buttonStyle(.plain)
    }

    private var routeColor: Color {
        switch connection.activeRoute {
        case .sameLan:
            return Color(red: 0.42, green: 0.90, blue: 0.62)
        case .remote:
            return Color(red: 0.56, green: 0.76, blue: 1.0)
        }
    }

    private var statusColor: Color {
        switch connection.state {
        case .connected:
            return Color(red: 0.35, green: 0.88, blue: 0.58)
        case .connecting, .authenticating, .reconnecting:
            return YueYaoTheme.warmGlow
        case .failed:
            return YueYaoTheme.coralAccent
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
            parts.append(String(format: "%.0f/%dfps", connection.currentFps, connection.activeFps.rawValue))
            parts.append(String(format: "%.1f Mbps", connection.currentBitrateMbps))
            if let rtt = connection.pingRttMs {
                parts.append("\(rtt) ms")
            }
            if connection.audioEnabled {
                parts.append("AAC")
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
