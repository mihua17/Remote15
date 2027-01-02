import SwiftUI
import UIKit
import UniformTypeIdentifiers

private struct FileShareItem: Identifiable {
    let id = UUID()
    let url: URL
}

private struct FileActivityShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

/// Bidirectional file transfer sheet (YueYao v1.1.0+):
/// - Pick any file from iPhone Files app and upload to Android `/sdcard/Download/YueYao/`.
/// - Browse files in Android `/sdcard/Download/YueYao/` (name, size, modified time) and download
///   with streaming SHA-256 verification, live progress/speed, cancel, and Save/Share sheet.
struct FileTransferView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var connection: ConnectionManager
    @ObservedObject var fileTransfer: FileTransferManager

    @State private var showingFileImporter = false
    @State private var shareItem: FileShareItem? = nil

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    var body: some View {
        NavigationStack {
            ZStack {
                YueYaoNightBackground()

                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if connection.deviceInfo?.isKeyguardActive == true {
                            HStack(spacing: 8) {
                                Image(systemName: "lock.fill")
                                    .foregroundStyle(YueYaoTheme.warmGlow)
                                Text("手机当前处于锁屏状态，请先在画面中解锁后再浏览或传输文件。")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(YueYaoTheme.textPrimary)
                                Spacer(minLength: 0)
                            }
                            .padding(11)
                            .background(YueYaoTheme.warmGlow.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        } else if connection.deviceInfo != nil && connection.deviceInfo?.fileTransferSupported != true {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(YueYaoTheme.warmGlow)
                                Text("手机端守护进程版本暂不支持文件传输，请升级安卓端至 v1.1.0 或更高版本。")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(YueYaoTheme.textPrimary)
                                Spacer(minLength: 0)
                            }
                            .padding(11)
                            .background(YueYaoTheme.warmGlow.opacity(0.18), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        uploadActionCard

                        if let active = fileTransfer.activeTransfer {
                            activeTransferCard(active)
                        }

                        if let banner = fileTransfer.statusBanner, !banner.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.62))
                                Text(banner)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(YueYaoTheme.textPrimary)
                                Spacer(minLength: 0)
                            }
                            .padding(11)
                            .background(Color(red: 0.42, green: 0.90, blue: 0.62).opacity(0.14), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if let err = fileTransfer.errorMessage, !err.isEmpty {
                            HStack(spacing: 8) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(YueYaoTheme.warmGlow)
                                Text(err)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(YueYaoTheme.textPrimary)
                                Spacer(minLength: 0)
                            }
                            .padding(11)
                            .background(YueYaoTheme.coralAccent.opacity(0.24), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }

                        if !fileTransfer.completedDownloads.isEmpty {
                            completedDownloadsSection
                        }

                        remoteFilesSection
                    }
                    .padding(16)
                }
            }
            .navigationTitle("双向文件传输")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") {
                        dismiss()
                    }
                    .foregroundStyle(YueYaoTheme.warmGlow)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        YueYaoHaptics.light()
                        fileTransfer.refreshRemoteList()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .foregroundStyle(YueYaoTheme.warmGlow)
                    }
                    .disabled(fileTransfer.isLoadingList || connection.state != .connected)
                }
            }
            .fileImporter(
                isPresented: $showingFileImporter,
                allowedContentTypes: [.item],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let url = urls.first {
                        fileTransfer.startUpload(pickedURL: url)
                    }
                case .failure(let error):
                    fileTransfer.reportPickerError(error)
                }
            }
            .sheet(item: $shareItem) { item in
                FileActivityShareSheet(url: item.url)
            }
            .onAppear {
                if connection.state == .connected {
                    fileTransfer.refreshRemoteList()
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private var uploadActionCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "folder.badge.plus")
                    .foregroundStyle(YueYaoTheme.warmGlow)
                VStack(alignment: .leading, spacing: 2) {
                    Text("发送到安卓手机")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(YueYaoTheme.moonCream)
                    Text("保存目录：\(fileTransfer.remoteDirectory)（同名自动重命名，低优先队列不卡控屏）")
                        .font(.caption2)
                        .foregroundStyle(YueYaoTheme.textSecondary)
                }
                Spacer()
            }

            Button {
                YueYaoHaptics.medium()
                showingFileImporter = true
            } label: {
                Label("选择 iPhone 文件发送", systemImage: "square.and.arrow.up")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.navyBottom)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 11)
                    .background(YueYaoTheme.primaryGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .opacity(canStartTransfer ? 1.0 : 0.45)
            }
            .buttonStyle(.plain)
            .disabled(!canStartTransfer)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(YueYaoTheme.cardSurface.opacity(0.92))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(YueYaoTheme.cardBorder, lineWidth: 1)
                )
        )
    }

    private func activeTransferCard(_ active: FileTransferManager.ActiveTransfer) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: active.direction == .upload ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                    .foregroundStyle(YueYaoTheme.warmGlow)
                Text(active.direction.rawValue)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(YueYaoTheme.warmGlow)
                if active.resumed {
                    Text("断点续传")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.62))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color(red: 0.42, green: 0.90, blue: 0.62).opacity(0.16), in: Capsule())
                }
                Spacer()
                Button("取消") {
                    YueYaoHaptics.warning()
                    fileTransfer.cancelActiveTransfer()
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(YueYaoTheme.coralAccent.opacity(0.85), in: Capsule())
            }

            Text(active.fileName)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(YueYaoTheme.textPrimary)
                .lineLimit(1)

            ProgressView(value: active.progress)
                .tint(YueYaoTheme.warmGlow)

            HStack {
                Text("\(FileTransferManager.formatByteCount(active.transferredBytes)) / \(FileTransferManager.formatByteCount(active.totalBytes))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(YueYaoTheme.textSecondary)
                Spacer()
                if active.speedMBps > 0.01 {
                    Text(String(format: "%.2f MB/s · %.0f%%", active.speedMBps, active.progress * 100.0))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(YueYaoTheme.moonCream)
                } else {
                    Text(active.phaseText)
                        .font(.caption2)
                        .foregroundStyle(YueYaoTheme.moonCream)
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(YueYaoTheme.cardElevated.opacity(0.95))
                .overlay(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .stroke(YueYaoTheme.warmGlow.opacity(0.45), lineWidth: 1)
                )
        )
    }

    private var completedDownloadsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("已接收（SHA-256 已校验）", systemImage: "checkmark.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color(red: 0.42, green: 0.90, blue: 0.62))

            ForEach(fileTransfer.completedDownloads) { item in
                HStack(spacing: 10) {
                    Image(systemName: "doc.fill")
                        .foregroundStyle(YueYaoTheme.moonCream)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.fileName)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(YueYaoTheme.textPrimary)
                            .lineLimit(1)
                        Text("\(FileTransferManager.formatByteCount(item.size)) · SHA256 \(item.sha256.prefix(12))…")
                            .font(.caption2.monospaced())
                            .foregroundStyle(YueYaoTheme.textSecondary)
                    }
                    Spacer()
                    Button {
                        YueYaoHaptics.light()
                        shareItem = FileShareItem(url: item.localURL)
                    } label: {
                        Label("保存/分享", systemImage: "square.and.arrow.up")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(YueYaoTheme.navyBottom)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(YueYaoTheme.primaryGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(10)
                .background(YueYaoTheme.cardSurface.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        }
    }

    private var remoteFilesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("安卓端文件（\(fileTransfer.remoteDirectory)）", systemImage: "internaldrive")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(YueYaoTheme.moonCream)
                Spacer()
                if fileTransfer.isLoadingList {
                    ProgressView()
                        .tint(YueYaoTheme.warmGlow)
                        .controlSize(.small)
                }
            }

            if let err = fileTransfer.listError {
                Text(err)
                    .font(.caption)
                    .foregroundStyle(YueYaoTheme.warmGlow)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(YueYaoTheme.cardSurface.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else if fileTransfer.remoteFiles.isEmpty && !fileTransfer.isLoadingList {
                Text("目录暂无文件。点击上方按钮从 iPhone 发送，或在安卓端把文件放入 /sdcard/Download/YueYao/ 后点右上角刷新。")
                    .font(.caption)
                    .foregroundStyle(YueYaoTheme.textSecondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(YueYaoTheme.cardSurface.opacity(0.75), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            } else {
                ForEach(fileTransfer.remoteFiles) { entry in
                    HStack(spacing: 10) {
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(YueYaoTheme.warmGlow.opacity(0.9))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(YueYaoTheme.textPrimary)
                                .lineLimit(1)
                            Text("\(FileTransferManager.formatByteCount(entry.size)) · \(formatMtime(entry.mtimeMs))")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(YueYaoTheme.textSecondary)
                        }
                        Spacer()
                        Button {
                            YueYaoHaptics.medium()
                            fileTransfer.startDownload(entry: entry)
                        } label: {
                            Label("下载", systemImage: "arrow.down.circle")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(YueYaoTheme.textPrimary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.14), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(!canStartTransfer)
                    }
                    .padding(10)
                    .background(YueYaoTheme.cardSurface.opacity(0.85), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
            }
        }
    }

    private var canStartTransfer: Bool {
        connection.state == .connected
            && fileTransfer.activeTransfer == nil
            && (connection.deviceInfo?.fileTransferSupported ?? false)
            && !(connection.deviceInfo?.isKeyguardActive ?? false)
    }

    private func formatMtime(_ mtimeMs: Int64) -> String {
        guard mtimeMs > 0 else { return "—" }
        let date = Date(timeIntervalSince1970: TimeInterval(mtimeMs) / 1000.0)
        return Self.dateFormatter.string(from: date)
    }
}
