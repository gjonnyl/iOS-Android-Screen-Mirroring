import SwiftUI
import AVKit
import ScrcpyKit
#if canImport(Photos)
import Photos
#endif

public struct RecordingItem: Identifiable, Equatable {
    public var id: String { url.path }
    public let url: URL
    public let name: String
    public let date: Date
    public let sizeBytes: Int64
    public var duration: TimeInterval = 0

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    public var formattedDuration: String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    public var formattedDate: String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}

public struct RecordingsListView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var recordings: [RecordingItem] = []
    @State private var selectedVideoURL: URL?
    @State private var shareURL: URL?
    @State private var toastMessage: String?
    @State private var showDeleteConfirmation: Bool = false
    @State private var itemToDelete: RecordingItem?

    public init() {}

    public var body: some View {
        NavigationStack {
            ZStack {
                #if canImport(UIKit)
                Color(uiColor: .systemGroupedBackground).ignoresSafeArea()
                #else
                Color.clear
                #endif

                if recordings.isEmpty {
                    emptyStateView
                } else {
                    List {
                        Section {
                            ForEach(recordings) { item in
                                recordingRow(item)
                            }
                            .onDelete(perform: deleteRows)
                        } header: {
                            Text("保存路径：文件 App > 我的 iPhone > Scrcpy > Recordings")
                        }
                    }
                    #if os(iOS)
                    .listStyle(.insetGrouped)
                    #endif
                }

                if let message = toastMessage {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text(message)
                                .font(.subheadline.bold())
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.ultraThinMaterial)
                        .cornerRadius(20)
                        .shadow(radius: 5)
                        .padding(.bottom, 20)
                    }
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .zIndex(10)
                }
            }
            .navigationTitle("本地录制文件")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") { dismiss() }
                }
                #if os(iOS)
                ToolbarItem(placement: .primaryAction) {
                    if !recordings.isEmpty {
                        EditButton()
                    }
                }
                #endif
            }
            .onAppear { loadRecordings() }
            .sheet(item: $selectedVideoURL) { url in
                VideoPlayerSheet(url: url)
            }
            #if canImport(UIKit)
            .sheet(item: $shareURL) { url in
                ActivityViewWrapper(activityItems: [url])
            }
            #endif
            .alert("删除录制文件？", isPresented: $showDeleteConfirmation, presenting: itemToDelete) { item in
                Button("删除", role: .destructive) { deleteItem(item) }
                Button("取消", role: .cancel) {}
            } message: { item in
                Text("确认要永久删除“\(item.name)”吗？")
            }
        }
    }

    private var emptyStateView: some View {
        VStack(spacing: 16) {
            Image(systemName: "video.badge.plus")
                .font(.system(size: 56))
                .foregroundColor(.secondary)

            Text("暂无录制文件")
                .font(.title3.bold())

            Text("连接安卓设备后，在悬浮工具栏点击录制按钮即可直接封装原始 H.264/H.265 码流为 MP4。")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            VStack(alignment: .leading, spacing: 8) {
                Label("直通封装 H.264 / H.265，无二次转码开销", systemImage: "bolt.fill")
                Label("支持在系统“文件”App 中导出与共享", systemImage: "folder.fill")
                Label("可选一键保存至系统相册", systemImage: "photo.on.rectangle")
            }
            .font(.caption)
            .foregroundColor(.secondary)
            .padding(.top, 8)
        }
        .padding()
    }

    private func recordingRow(_ item: RecordingItem) -> some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.accentColor.opacity(0.15))
                    .frame(width: 48, height: 48)
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundColor(.accentColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(item.name)
                    .font(.subheadline.bold())
                    .lineLimit(1)

                HStack(spacing: 6) {
                    Text(item.formattedDate)
                    Text("·")
                    Text(item.formattedSize)
                    if item.duration > 0 {
                        Text("·")
                        Text(item.formattedDuration)
                    }
                }
                .font(.caption)
                .foregroundColor(.secondary)
            }

            Spacer()

            Menu {
                Button(action: { selectedVideoURL = item.url }) {
                    Label("播放视频", systemImage: "play.fill")
                }

                #if canImport(Photos)
                Button(action: { saveToPhotos(item: item) }) {
                    Label("保存到相册", systemImage: "photo")
                }
                #endif

                Button(action: { shareURL = item.url }) {
                    Label("分享 / 导出", systemImage: "square.and.arrow.up")
                }

                Divider()

                Button(role: .destructive, action: {
                    itemToDelete = item
                    showDeleteConfirmation = true
                }) {
                    Label("删除", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.title3)
                    .foregroundColor(.secondary)
                    .frame(width: 32, height: 32)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            selectedVideoURL = item.url
        }
    }

    private func loadRecordings() {
        let dir = StreamRecorder.recordingsDirectory
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .creationDateKey],
            options: .skipsHiddenFiles
        ) else {
            recordings = []
            return
        }

        var items: [RecordingItem] = []
        for file in files where file.pathExtension.lowercased() == "mp4" || file.pathExtension.lowercased() == "mov" {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey, .creationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.creationDate ?? Date()

            let asset = AVURLAsset(url: file)
            let durationSec = CMTimeGetSeconds(asset.duration)
            let validDuration = durationSec.isFinite ? durationSec : 0

            items.append(RecordingItem(
                url: file,
                name: file.lastPathComponent,
                date: date,
                sizeBytes: size,
                duration: validDuration
            ))
        }
        recordings = items.sorted { $0.date > $1.date }
    }

    private func deleteRows(at offsets: IndexSet) {
        for index in offsets {
            try? FileManager.default.removeItem(at: recordings[index].url)
        }
        recordings.remove(atOffsets: offsets)
    }

    private func deleteItem(_ item: RecordingItem) {
        try? FileManager.default.removeItem(at: item.url)
        recordings.removeAll { $0.id == item.id }
    }

    #if canImport(Photos)
    private func saveToPhotos(item: RecordingItem) {
        Task {
            do {
                try await StreamRecorder.saveToPhotos(fileURL: item.url)
                showToast("已保存至系统相册")
            } catch {
                showToast("保存相册失败：\(error.localizedDescription)")
            }
        }
    }
    #endif

    private func showToast(_ message: String) {
        withAnimation { toastMessage = message }
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            await MainActor.run {
                withAnimation {
                    if self.toastMessage == message { self.toastMessage = nil }
                }
            }
        }
    }
}

private struct VideoPlayerSheet: View {
    @Environment(\.dismiss) private var dismiss
    let url: URL
    @State private var player: AVPlayer?

    var body: some View {
        NavigationStack {
            Group {
                if let player {
                    VideoPlayer(player: player).ignoresSafeArea()
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(url.lastPathComponent)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        player?.pause()
                        dismiss()
                    }
                }
            }
            .onAppear {
                let p = AVPlayer(url: url)
                self.player = p
                p.play()
            }
            .onDisappear { player?.pause() }
        }
    }
}

#if canImport(UIKit)
import UIKit

private struct ActivityViewWrapper: UIViewControllerRepresentable {
    let activityItems: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: activityItems, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif

extension URL: @retroactive Identifiable {
    public var id: String { absoluteString }
}
