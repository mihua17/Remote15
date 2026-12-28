import SwiftUI
import UIKit

/// Identifiable wrapper so `.sheet(item:)` never hits iOS 16 first-open blank sheet race.
private struct ExportShareItem: Identifiable {
    let id = UUID()
    let text: String
}

/// UIKit share sheet wrapper for exporting plain-text diagnostic logs.
private struct ActivityShareSheet: UIViewControllerRepresentable {
    let text: String

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [text], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Diagnostic log viewer with live network summary, category filtering, one-tap copy,
/// and system share-sheet plain-text export. Pairing token is never logged.
struct DiagnosticLogView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var logStore: DiagnosticLogStore
    let liveWifi: LocalIPv4Interface?
    let lastDialedHost: String
    let lastDaemonLanIps: [String]
    let lastVerdictText: String

    @State private var selectedCategory: DiagnosticLogEntry.Category? = nil
    @State private var copiedBanner = false
    @State private var shareItem: ExportShareItem? = nil

    private static let displayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm:ss.SSS"
        return f
    }()

    private var filteredEntries: [DiagnosticLogEntry] {
        let base = logStore.entries
        guard let cat = selectedCategory else {
            return Array(base.reversed())
        }
        return base.filter { $0.category == cat }.reversed()
    }

    private var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.1"
    }

    var body: some View {
        NavigationStack {
            ZStack {
                YueYaoNightBackground()

                VStack(spacing: 10) {
                    summaryCard
                    filterBar

                    if copiedBanner {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.62))
                            Text("已复制全部诊断日志（纯文本，不含 Token）")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(YueYaoTheme.textPrimary)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(YueYaoTheme.cardElevated, in: Capsule())
                        .transition(.opacity)
                    }

                    actionBar

                    if filteredEntries.isEmpty {
                        Spacer()
                        VStack(spacing: 8) {
                            Image(systemName: "doc.text.magnifyingglass")
                                .font(.system(size: 32))
                                .foregroundStyle(YueYaoTheme.textSecondary.opacity(0.7))
                            Text("暂无日志记录")
                                .font(.subheadline)
                                .foregroundStyle(YueYaoTheme.textSecondary)
                            Text("连接设备后将自动记录 en0 子网、服务端 LAN IP、判定步骤、画质/帧率/音频、RTT 与伪熄屏事件。")
                                .font(.caption2)
                                .foregroundStyle(YueYaoTheme.textSecondary.opacity(0.8))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 32)
                        }
                        Spacer()
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 6) {
                                ForEach(filteredEntries) { entry in
                                    logRow(entry)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 20)
                        }
                    }
                }
                .padding(.top, 8)
            }
            .navigationTitle("诊断日志")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        dismiss()
                    }
                    .foregroundStyle(YueYaoTheme.warmGlow)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("清空") {
                        YueYaoHaptics.warning()
                        logStore.clear()
                    }
                    .foregroundStyle(YueYaoTheme.coralAccent)
                    .disabled(logStore.entries.isEmpty)
                }
            }
            .sheet(item: $shareItem) { item in
                ActivityShareSheet(text: item.text)
            }
        }
        .preferredColorScheme(.dark)
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Label("实时链路快照", systemImage: "stethoscope")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.moonCream)
                Spacer()
                Text("\(logStore.entries.count) / \(DiagnosticLogStore.defaultMaxEntries) 条")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(YueYaoTheme.textSecondary)
            }
            summaryRow(label: "iPhone en0", value: liveWifi?.displayText ?? "未连 Wi-Fi (none)")
            summaryRow(label: "拨号地址", value: lastDialedHost.isEmpty ? "—" : lastDialedHost)
            summaryRow(label: "设备 LAN IP", value: lastDaemonLanIps.isEmpty ? "—" : lastDaemonLanIps.joined(separator: ", "))
            summaryRow(label: "最新判定", value: lastVerdictText.isEmpty ? "—" : lastVerdictText)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(YueYaoTheme.cardSurface.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
                )
        )
        .padding(.horizontal, 14)
    }

    private func summaryRow(label: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(YueYaoTheme.textSecondary)
                .frame(width: 72, alignment: .leading)
            Text(value)
                .font(.caption2.monospaced())
                .foregroundStyle(YueYaoTheme.textPrimary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var filterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                filterChip(title: "全部", category: nil)
                ForEach(DiagnosticLogEntry.Category.allCases) { cat in
                    filterChip(title: cat.displayTitle, category: cat)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private func filterChip(title: String, category: DiagnosticLogEntry.Category?) -> some View {
        let active = selectedCategory == category
        return Button {
            YueYaoHaptics.light()
            selectedCategory = category
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(active ? YueYaoTheme.navyBottom : YueYaoTheme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    active ? AnyShapeStyle(YueYaoTheme.primaryGradient) : AnyShapeStyle(YueYaoTheme.cardSurface),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    private var actionBar: some View {
        HStack(spacing: 10) {
            Button {
                YueYaoHaptics.success()
                UIPasteboard.general.string = buildExportText()
                withAnimation(.easeInOut(duration: 0.2)) {
                    copiedBanner = true
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                    withAnimation(.easeOut(duration: 0.2)) {
                        copiedBanner = false
                    }
                }
            } label: {
                Label("一键复制", systemImage: "doc.on.doc")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.navyBottom)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(YueYaoTheme.primaryGradient, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
            }
            .buttonStyle(.plain)

            Button {
                YueYaoHaptics.light()
                shareItem = ExportShareItem(text: buildExportText())
            } label: {
                Label("分享导出 (.txt)", systemImage: "square.and.arrow.up")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 11, style: .continuous)
                            .fill(YueYaoTheme.cardElevated)
                            .overlay(
                                RoundedRectangle(cornerRadius: 11, style: .continuous)
                                    .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
                            )
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
    }

    private func logRow(_ entry: DiagnosticLogEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(Self.displayFormatter.string(from: entry.timestamp))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(YueYaoTheme.textSecondary)
                Text(entry.category.rawValue)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(categoryColor(entry.category))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(categoryColor(entry.category).opacity(0.18), in: Capsule())
                Spacer()
            }
            Text(entry.message)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(YueYaoTheme.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(YueYaoTheme.cardSurface.opacity(0.72))
        )
    }

    private func categoryColor(_ category: DiagnosticLogEntry.Category) -> Color {
        switch category {
        case .detect: return Color(red: 0.42, green: 0.90, blue: 0.62)
        case .session: return Color(red: 0.56, green: 0.76, blue: 1.0)
        case .settings: return YueYaoTheme.warmGlow
        case .rtt: return YueYaoTheme.moonCream
        case .screenOff: return Color(red: 0.78, green: 0.64, blue: 1.0)
        case .error: return YueYaoTheme.coralAccent
        }
    }

    private func buildExportText() -> String {
        logStore.exportPlainText(
            appVersion: appVersion,
            liveWifi: liveWifi,
            lastDialedHost: lastDialedHost,
            lastDaemonLanIps: lastDaemonLanIps,
            lastVerdict: lastVerdictText
        )
    }
}
