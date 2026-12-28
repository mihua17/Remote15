import SwiftUI
import UIKit

private struct ToolbarSizePreferenceKey: PreferenceKey {
    static var defaultValue: CGSize = .zero
    static func reduce(value: inout CGSize, nextValue: () -> CGSize) {
        let next = nextValue()
        if next.width > 1 && next.height > 1 {
            value = next
        }
    }
}

/// Full-screen 月遥 (YueYao) remote control session:
/// aspect-fit H.264 video, true multi-touch UIKit overlay, top-left stats capsule with real post-connect
/// route verdict badge, draggable edge-snapping frosted toolbar & collapsed moon ball (remembered per
/// orientation), quick text-commit & bidirectional clipboard bar, unified control panel (quality/fps/audio/
/// persistent pseudo-off/stats/diagnostic log/clipboard), haptics, and portrait/landscape adaptation.
struct RemoteControlView: View {
    @ObservedObject var connection: ConnectionManager
    @ObservedObject var fileTransfer: FileTransferManager
    var onManualQualitySelected: ((RemoteProtocol.VideoQuality) -> Void)?
    var onManualFpsSelected: ((RemoteProtocol.TargetFps) -> Void)?
    var onManualAudioSelected: ((Bool) -> Void)?
    let onClose: () -> Void

    @State private var toolbarCollapsed = false
    @State private var showingControlPanel = false
    @State private var showingTextBar = false
    @State private var showingDiagnosticLog = false
    @State private var showingFileTransfer = false
    @State private var draftText = ""
    @State private var pulseMoon = false
    @FocusState private var textFieldFocused: Bool
    @AppStorage("remote15.showStatsOverlay") private var showStatsOverlay = true

    // Draggable toolbar & moon-ball state (persisted per orientation)
    @State private var savedToolbarPosition: SavedToolbarPosition = .defaultPortrait
    @State private var toolbarDragOffset: CGSize = .zero
    @State private var isDraggingToolbar = false
    @State private var toolbarMeasuredSize: CGSize = .zero
    @State private var loadedOrientationLandscape: Bool? = nil

    private var displayGeometry: ResolvedDisplayGeometry {
        DisplayLayoutMath.resolveDisplayGeometry(
            deviceInfoWidth: connection.deviceInfo?.width,
            deviceInfoHeight: connection.deviceInfo?.height,
            deviceInfoRotation: connection.deviceInfo?.rotation,
            videoConfigWidth: connection.videoConfig?.width,
            videoConfigHeight: connection.videoConfig?.height
        )
    }

    var body: some View {
        let geometry = displayGeometry
        ZStack {
            // Layer 1: Truly edge-to-edge full screen (ignores ALL safe areas so Android status bar
            // and landscape video fill the physical display and top-edge touches map accurately).
            Color.black
                .ignoresSafeArea()

            VideoDisplayView(
                decoder: connection.videoDecoder,
                rotationDegrees: geometry.videoLayerRotationDegrees
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            TouchCaptureView(
                androidDisplaySize: geometry.androidDisplaySize,
                videoFrameSize: geometry.videoFrameSize
            ) { action, pointerId, x, y in
                let locked = connection.deviceInfo?.isKeyguardActive ?? false
                let allowLocked = connection.deviceInfo?.supportsLockScreenInput ?? false
                guard connection.state == .connected, (!locked || allowLocked) else {
                    return
                }
                connection.sendTouch(action: action, pointerId: pointerId, x: x, y: y)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()

            // Layer 2: Dismiss backdrop when unified control panel or text bar is open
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

            // Layer 3: Safe-area-aware HUD, rotate hint, alert banners, modal panels, and floating toolbar
            GeometryReader { geo in
                let isLandscape = geo.size.width > geo.size.height
                let containerSize = ToolbarSize(width: Double(geo.size.width), height: Double(geo.size.height))
                let safeInsets = ToolbarInsets(top: 4, leading: 6, bottom: 4, trailing: 6)
                let itemSize = resolvedToolbarSize(isLandscape: isLandscape)
                let dockedCenter = ToolbarLayoutMath.center(
                    for: savedToolbarPosition,
                    container: containerSize,
                    insets: safeInsets,
                    itemSize: itemSize,
                    margin: 6
                )
                let liveCenter = isDraggingToolbar
                    ? ToolbarLayoutMath.clampPoint(
                        ToolbarPoint(
                            x: dockedCenter.x + Double(toolbarDragOffset.width),
                            y: dockedCenter.y + Double(toolbarDragOffset.height)
                        ),
                        container: containerSize,
                        insets: safeInsets,
                        itemSize: itemSize,
                        margin: 6
                    )
                    : dockedCenter
                let showRotateHint = connection.state == .connected
                    && DisplayLayoutMath.shouldShowRotateToLandscapeHint(
                        androidDisplay: geometry.androidDisplaySize,
                        container: DisplaySize(width: Double(geo.size.width), height: Double(geo.size.height))
                    )
                let bottomClearance: CGFloat = savedToolbarPosition.edge == .bottom ? 62 : 12

                ZStack {
                    VStack(spacing: 8) {
                        topOverlayBar
                        if showRotateHint {
                            rotateToLandscapeHintPill
                        }
                        alertBanners
                        Spacer()

                        if showingTextBar {
                            textAndClipboardPanel(isLandscape: isLandscape)
                                .transition(.move(edge: .bottom).combined(with: .opacity))
                                .padding(.bottom, bottomClearance)
                        }

                        if showingControlPanel {
                            unifiedControlPanel(isLandscape: isLandscape, maxHeight: geo.size.height * 0.70)
                                .transition(.scale(scale: 0.95).combined(with: .opacity))
                                .padding(.bottom, bottomClearance)
                        }
                    }
                    .padding(.horizontal, isLandscape ? 16 : 12)
                    .padding(.bottom, isLandscape ? 6 : 10)

                    // Draggable & edge-snapping floating toolbar / collapsed moon ball
                    floatingToolbarOverlay(
                        isLandscape: isLandscape,
                        containerSize: containerSize,
                        safeInsets: safeInsets,
                        itemSize: itemSize,
                        dockedCenter: dockedCenter
                    )
                    .background(
                        GeometryReader { proxy in
                            Color.clear.preference(key: ToolbarSizePreferenceKey.self, value: proxy.size)
                        }
                    )
                    .scaleEffect(isDraggingToolbar ? (toolbarCollapsed ? 1.08 : 1.025) : 1.0)
                    .position(x: CGFloat(liveCenter.x), y: CGFloat(liveCenter.y))
                    .animation(.interactiveSpring(response: 0.28, dampingFraction: 0.82), value: isDraggingToolbar)
                }
                .coordinateSpace(name: "remoteRoot")
                .onPreferenceChange(ToolbarSizePreferenceKey.self) { newSize in
                    if newSize.width > 1 && newSize.height > 1 {
                        toolbarMeasuredSize = newSize
                    }
                }
                .onAppear {
                    syncToolbarOrientation(isLandscape: isLandscape)
                }
                .onChange(of: isLandscape) { newIsLandscape in
                    syncToolbarOrientation(isLandscape: newIsLandscape)
                    if connection.state == .connected {
                        connection.syncDisplayOrientation()
                    }
                }
                .onChange(of: toolbarCollapsed) { _ in
                    toolbarMeasuredSize = .zero
                }
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .defersSystemGestures(on: .all)
        .sheet(isPresented: $showingDiagnosticLog) {
            DiagnosticLogView(
                logStore: connection.diagnosticLog,
                liveWifi: NetworkClassifier.currentWifiInterface(),
                lastDialedHost: connection.lastDialedHost,
                lastDaemonLanIps: connection.lastDaemonLanIps,
                lastVerdictText: connection.lastRouteEvaluation?.summary ?? connection.activeRoute.label
            )
        }
        .sheet(isPresented: $showingFileTransfer) {
            FileTransferView(
                connection: connection,
                fileTransfer: fileTransfer
            )
        }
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

    private func syncToolbarOrientation(isLandscape: Bool) {
        if loadedOrientationLandscape != isLandscape {
            loadedOrientationLandscape = isLandscape
            isDraggingToolbar = false
            toolbarDragOffset = .zero
            toolbarMeasuredSize = .zero
            savedToolbarPosition = ToolbarPositionStore.load(isLandscape: isLandscape)
        }
    }

    private func resolvedToolbarSize(isLandscape: Bool) -> ToolbarSize {
        if toolbarMeasuredSize.width > 10 && toolbarMeasuredSize.height > 10 {
            return ToolbarSize(width: Double(toolbarMeasuredSize.width), height: Double(toolbarMeasuredSize.height))
        }
        if toolbarCollapsed {
            return ToolbarSize(width: 48, height: 48)
        }
        return ToolbarSize(width: isLandscape ? 378 : 344, height: 46)
    }

    private func finishToolbarDrag(
        translation: CGSize,
        isLandscape: Bool,
        containerSize: ToolbarSize,
        safeInsets: ToolbarInsets,
        itemSize: ToolbarSize,
        dockedCenter: ToolbarPoint
    ) {
        let released = ToolbarPoint(
            x: dockedCenter.x + Double(translation.width),
            y: dockedCenter.y + Double(translation.height)
        )
        let (snappedPos, _) = ToolbarLayoutMath.snapToNearestEdge(
            center: released,
            container: containerSize,
            insets: safeInsets,
            itemSize: itemSize,
            margin: 6
        )
        ToolbarPositionStore.save(snappedPos, isLandscape: isLandscape)
        YueYaoHaptics.light()
        withAnimation(.spring(response: 0.32, dampingFraction: 0.78)) {
            savedToolbarPosition = snappedPos
            toolbarDragOffset = .zero
            isDraggingToolbar = false
        }
    }

    @ViewBuilder
    private func floatingToolbarOverlay(
        isLandscape: Bool,
        containerSize: ToolbarSize,
        safeInsets: ToolbarInsets,
        itemSize: ToolbarSize,
        dockedCenter: ToolbarPoint
    ) -> some View {
        if toolbarCollapsed {
            // Collapsed moon ball: unified DragGesture(minimumDistance: 0) with 12pt movement threshold
            // guarantees crisp tap-to-expand (< 12pt) and conflict-free drag-to-any-edge (>= 12pt).
            ZStack {
                Circle()
                    .fill(.ultraThinMaterial)
                    .frame(width: 46, height: 46)
                    .overlay(
                        Circle().stroke(
                            isDraggingToolbar ? YueYaoTheme.warmGlow : YueYaoTheme.cardBorder,
                            lineWidth: isDraggingToolbar ? 1.5 : 0.9
                        )
                    )
                    .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
                Image(systemName: "moon.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(YueYaoTheme.warmGlow)
            }
            .contentShape(Circle())
            .accessibilityLabel("展开工具栏（拖动可停靠任意边缘）")
            .accessibilityAddTraits(.isButton)
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .named("remoteRoot"))
                    .onChanged { value in
                        if !isDraggingToolbar {
                            if ToolbarLayoutMath.isDragTriggered(
                                dx: Double(value.translation.width),
                                dy: Double(value.translation.height),
                                threshold: ToolbarLayoutMath.moonDragThreshold
                            ) {
                                isDraggingToolbar = true
                                YueYaoHaptics.light()
                                toolbarDragOffset = value.translation
                            }
                        } else {
                            toolbarDragOffset = value.translation
                        }
                    }
                    .onEnded { value in
                        if isDraggingToolbar {
                            finishToolbarDrag(
                                translation: value.translation,
                                isLandscape: isLandscape,
                                containerSize: containerSize,
                                safeInsets: safeInsets,
                                itemSize: itemSize,
                                dockedCenter: dockedCenter
                            )
                        } else {
                            // Movement stayed below drag threshold -> crisp tap to expand
                            YueYaoHaptics.light()
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.84)) {
                                toolbarCollapsed = false
                            }
                        }
                    }
            )
        } else {
            expandedFrostedToolbar(
                isLandscape: isLandscape,
                containerSize: containerSize,
                safeInsets: safeInsets,
                itemSize: itemSize,
                dockedCenter: dockedCenter
            )
        }
    }

    private func expandedFrostedToolbar(
        isLandscape: Bool,
        containerSize: ToolbarSize,
        safeInsets: ToolbarInsets,
        itemSize: ToolbarSize,
        dockedCenter: ToolbarPoint
    ) -> some View {
        let longPressThenDrag = LongPressGesture(minimumDuration: 0.28)
            .sequenced(before: DragGesture(minimumDistance: 10, coordinateSpace: .named("remoteRoot")))
            .onChanged { value in
                switch value {
                case .second(true, let drag):
                    if !isDraggingToolbar {
                        isDraggingToolbar = true
                        YueYaoHaptics.light()
                    }
                    if let drag = drag {
                        toolbarDragOffset = drag.translation
                    }
                default:
                    break
                }
            }
            .onEnded { value in
                if case .second(true, let drag?) = value, isDraggingToolbar {
                    finishToolbarDrag(
                        translation: drag.translation,
                        isLandscape: isLandscape,
                        containerSize: containerSize,
                        safeInsets: safeInsets,
                        itemSize: itemSize,
                        dockedCenter: dockedCenter
                    )
                } else if isDraggingToolbar {
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.82)) {
                        toolbarDragOffset = .zero
                        isDraggingToolbar = false
                    }
                }
            }

        return HStack(spacing: isLandscape ? 11 : 7) {
            // Dedicated drag handle: immediate drag (>= 8pt threshold), zero tap conflict with buttons
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isDraggingToolbar ? YueYaoTheme.warmGlow : YueYaoTheme.textSecondary)
                .frame(width: 24, height: 32)
                .contentShape(Rectangle())
                .accessibilityLabel("拖动工具栏")
                .gesture(
                    DragGesture(minimumDistance: ToolbarLayoutMath.handleDragThreshold, coordinateSpace: .named("remoteRoot"))
                        .onChanged { value in
                            if !isDraggingToolbar {
                                isDraggingToolbar = true
                                YueYaoHaptics.light()
                            }
                            toolbarDragOffset = value.translation
                        }
                        .onEnded { value in
                            finishToolbarDrag(
                                translation: value.translation,
                                isLandscape: isLandscape,
                                containerSize: containerSize,
                                safeInsets: safeInsets,
                                itemSize: itemSize,
                                dockedCenter: dockedCenter
                            )
                        }
                )

            toolbarButton(systemImage: "chevron.backward", label: "返回", compact: !isLandscape) {
                YueYaoHaptics.light()
                connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.back)
            }
            toolbarButton(systemImage: "circle", label: "主页", compact: !isLandscape) {
                YueYaoHaptics.light()
                connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.home)
            }
            toolbarButton(systemImage: "square.on.square", label: "任务", compact: !isLandscape) {
                YueYaoHaptics.light()
                connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.appSwitch)
            }
            toolbarButton(
                systemImage: "keyboard",
                label: "输入",
                tint: showingTextBar ? YueYaoTheme.warmGlow : YueYaoTheme.textPrimary,
                compact: !isLandscape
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
                tint: connection.audioEnabled ? YueYaoTheme.warmGlow : YueYaoTheme.textSecondary,
                compact: !isLandscape
            ) {
                YueYaoHaptics.light()
                let next = !connection.audioEnabled
                connection.setAudioEnabled(next)
                onManualAudioSelected?(next)
            }
            toolbarButton(
                systemImage: "slider.horizontal.3",
                label: "控制",
                tint: showingControlPanel ? YueYaoTheme.warmGlow : YueYaoTheme.textPrimary,
                compact: !isLandscape
            ) {
                YueYaoHaptics.medium()
                withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) {
                    showingTextBar = false
                    textFieldFocused = false
                    showingControlPanel.toggle()
                }
            }
            toolbarButton(systemImage: "xmark.circle", label: "断开", tint: YueYaoTheme.coralAccent, compact: !isLandscape) {
                YueYaoHaptics.warning()
                showingControlPanel = false
                showingTextBar = false
                connection.disconnect()
                onClose()
            }

            Button {
                YueYaoHaptics.light()
                withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                    showingControlPanel = false
                    showingTextBar = false
                    textFieldFocused = false
                    toolbarCollapsed = true
                }
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(YueYaoTheme.textPrimary.opacity(0.85))
                    .frame(width: 26, height: 28)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("收起工具栏")
        }
        .padding(.horizontal, isLandscape ? 12 : 9)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(
            Capsule().stroke(
                isDraggingToolbar ? YueYaoTheme.warmGlow : YueYaoTheme.cardBorder,
                lineWidth: isDraggingToolbar ? 1.4 : 0.9
            )
        )
        .shadow(color: .black.opacity(0.38), radius: 12, y: 4)
        .simultaneousGesture(longPressThenDrag)
    }

    @ViewBuilder
    private var topOverlayBar: some View {
        HStack {
            if showStatsOverlay || connection.state != .connected {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 7, height: 7)
                    Text(connection.routeIsPreliminary ? "预判·\(connection.activeRoute.label)" : connection.activeRoute.label)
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

    private var rotateToLandscapeHintPill: some View {
        HStack(spacing: 6) {
            Image(systemName: "rotate.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(YueYaoTheme.warmGlow)
            Text("安卓已横屏 · 旋转 iPhone 可全屏操控")
                .font(.caption2.weight(.medium))
                .foregroundStyle(YueYaoTheme.textPrimary.opacity(0.92))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(YueYaoTheme.cardBorder, lineWidth: 0.7))
        .allowsHitTesting(false)
        .transition(.opacity)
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

            if connection.deviceInfo?.isKeyguardActive == true {
                let allowLocked = connection.deviceInfo?.supportsLockScreenInput ?? false
                HStack(spacing: 8) {
                    Image(systemName: "lock.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.warmGlow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(allowLocked ? "设备处于锁屏状态" : "手机已锁定")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(YueYaoTheme.moonCream)
                        Text(allowLocked
                             ? "向上滑动呼出密码界面并自行输入 PIN 解锁（不绕过锁屏、不记录 PIN）"
                             : "请在安卓端解锁后继续操作（升级服务端至 v1.1.0 支持远程输 PIN）")
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.textPrimary.opacity(0.92))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if allowLocked {
                        Spacer(minLength: 4)
                        Button {
                            YueYaoHaptics.light()
                            connection.sendKeyPress(keyCode: RemoteProtocol.AndroidKeyCode.wakeup)
                        } label: {
                            Text("唤醒")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(YueYaoTheme.navyBottom)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(YueYaoTheme.primaryGradient, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(YueYaoTheme.navyTop.opacity(0.90), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(YueYaoTheme.warmGlow.opacity(0.55), lineWidth: 1)
                )
            }

            if let activeTx = fileTransfer.activeTransfer {
                HStack(spacing: 8) {
                    Image(systemName: activeTx.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.warmGlow)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(activeTx.direction.rawValue)：\(activeTx.fileName)")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(YueYaoTheme.textPrimary)
                            .lineLimit(1)
                        ProgressView(value: activeTx.progress)
                            .tint(YueYaoTheme.warmGlow)
                    }
                    Text(String(format: "%.0f%%", activeTx.progress * 100.0))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Button("详情") {
                        YueYaoHaptics.light()
                        showingControlPanel = false
                        showingFileTransfer = true
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.navyBottom)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(YueYaoTheme.primaryGradient, in: Capsule())
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(YueYaoTheme.warmGlow.opacity(0.45), lineWidth: 0.9)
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
                    Text(connection.routeIsPreliminary ? "预判·\(connection.activeRoute.label)" : connection.activeRoute.label)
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

                if connection.sameLanUpgradedFromNonLanDial {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.seal.fill")
                            .font(.caption2)
                            .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.62))
                        Text("已核验双方在同一 Wi-Fi 子网，自动按「同局域网」策略生效。")
                            .font(.caption2)
                            .foregroundStyle(YueYaoTheme.textSecondary)
                    }
                    .padding(8)
                    .background(Color(red: 0.42, green: 0.90, blue: 0.62).opacity(0.10), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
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

                // Bidirectional File Transfer entry
                VStack(alignment: .leading, spacing: 6) {
                    Text("双向文件传输（/sdcard/Download/YueYao）")
                        .font(.caption)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                    Button {
                        YueYaoHaptics.medium()
                        showingControlPanel = false
                        showingFileTransfer = true
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "folder.fill.badge.gearshape")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(YueYaoTheme.warmGlow)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(fileTransfer.activeTransfer != nil ? "查看传输进度" : "发送 / 浏览下载手机文件")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(YueYaoTheme.textPrimary)
                                Text(fileTransfer.activeTransfer.map {
                                    String(format: "%@ · %.0f%% · %.1f MB/s", $0.fileName, $0.progress * 100.0, $0.speedMBps)
                                } ?? "SHA-256 校验 · 低优先队列不卡控屏与心跳")
                                    .font(.caption2)
                                    .foregroundStyle(YueYaoTheme.textSecondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(YueYaoTheme.textSecondary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }

                // Unified Toggles: Audio, Persistent Pseudo-off, Stats Overlay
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
                        title: "手机伪熄屏（持久保持）",
                        subtitle: connection.screenOff
                            ? "已熄屏（\(connection.screenOffMethod ?? "已生效") · 断开后保持）"
                            : "关闭手机背光，断开重连后仍保持熄屏",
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

                // Quick Actions: Keyframe, Diagnostic Log, Disconnect
                HStack(spacing: 8) {
                    Button {
                        YueYaoHaptics.light()
                        connection.syncDisplayOrientation()
                    } label: {
                        Label("刷新画面", systemImage: "arrow.clockwise")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(YueYaoTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)

                    Button {
                        YueYaoHaptics.light()
                        showingControlPanel = false
                        showingDiagnosticLog = true
                    } label: {
                        Label("诊断日志", systemImage: "doc.text.magnifyingglass")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(YueYaoTheme.warmGlow)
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
                        Label("断开", systemImage: "power")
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

    private func toolbarButton(
        systemImage: String,
        label: String,
        tint: Color = YueYaoTheme.textPrimary,
        compact: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: systemImage)
                    .font(.system(size: compact ? 14 : 15, weight: .medium))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
            }
            .foregroundStyle(tint)
            .frame(minWidth: compact ? 28 : 31)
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
