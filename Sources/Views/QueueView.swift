import SwiftUI

private struct SharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct QueueView: View {
    @EnvironmentObject private var store: MayStore

    @State private var selectedPendingJob: PhotoJob?
    @State private var sharePayload: SharePayload?

    private var waiting: [PhotoJob] { store.pendingJobs }
    private var saved: [PhotoJob] { store.uploadedJobs }
    private var hasErrors: Bool { waiting.contains { !$0.error.isEmpty } }

    var body: some View {
        NavigationStack {
            Group {
                if waiting.isEmpty && saved.isEmpty && store.pickingStatus.isEmpty && store.importingStatus.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "checkmark.icloud")
                            .font(.system(size: 44, weight: .light))
                            .foregroundColor(.secondary)
                        Text("Không có ảnh chờ")
                            .font(.headline)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(.systemGroupedBackground))
                } else {
                    List {
                        if !store.pickingStatus.isEmpty || !store.importingStatus.isEmpty {
                            Section {
                                HStack(spacing: 10) {
                                    ProgressView().controlSize(.small)
                                    Text(!store.pickingStatus.isEmpty ? store.pickingStatus : store.importingStatus)
                                        .font(.subheadline.weight(.medium).monospacedDigit())
                                }
                            }
                        }
                        if !waiting.isEmpty && !store.hasAnySignedInDrive {
                            Section {
                                Button {
                                    if store.config.drives.isEmpty {
                                        store.signIn()
                                    } else {
                                        store.selectedTab = .drive
                                    }
                                } label: {
                                    Label(
                                        store.config.drives.isEmpty ? "Đăng nhập Google Drive" : "Đăng nhập lại Drive",
                                        systemImage: "icloud.and.arrow.up"
                                    )
                                    .fontWeight(.semibold)
                                }
                            }
                        }

                        if !waiting.isEmpty, let thermalText = store.thermalBannerText {
                            Section {
                                HStack(spacing: 10) {
                                    Image(systemName: store.isThermalPaused ? "thermometer.high" : (store.thermalState == .serious ? "thermometer.medium" : "battery.25"))
                                        .foregroundColor(store.isThermalPaused ? MayTheme.danger : .orange)
                                    Text(thermalText)
                                        .font(.caption.weight(.medium))
                                        .foregroundColor(.primary)
                                }
                            }
                        }

                        if !waiting.isEmpty {
                            Section {
                                ForEach(waiting) { job in
                                    Button {
                                        selectedPendingJob = job
                                    } label: {
                                        queueRow(job: job)
                                    }
                                    .buttonStyle(.plain)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                        if !store.isUploading(job.id) {
                                            Button("Xóa", role: .destructive) {
                                                store.removePendingJob(job)
                                            }
                                        }
                                        if !job.error.isEmpty {
                                            Button("Thử lại") {
                                                store.retryFailed(jobId: job.id)
                                            }
                                            .tint(MayTheme.accent)
                                        }
                                    }
                                }
                            } header: {
                                Text("Đang chờ (\(waiting.count))")
                            } footer: {
                                Text("Tự động đẩy ngầm lên Drive cả khi khóa màn hình.")
                            }
                        }

                        if !saved.isEmpty {
                            Section("Đã lưu (\(saved.count))") {
                                ForEach(saved) { job in
                                    if let url = job.driveFileURL {
                                        Link(destination: url) {
                                            queueRow(job: job)
                                        }
                                        .buttonStyle(.plain)
                                    } else {
                                        queueRow(job: job)
                                    }
                                }
                            }
                        }
                    }
                    .listStyle(.insetGrouped)
                }
            }
            .navigationTitle("Tải lên")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if hasErrors {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            store.retryFailed()
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                }
                if !waiting.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            store.togglePause()
                        } label: {
                            Image(systemName: store.paused ? "play.fill" : "pause.fill")
                        }
                    }
                }
            }
            .confirmationDialog(
                selectedPendingJob?.name ?? "",
                isPresented: Binding(
                    get: { selectedPendingJob != nil },
                    set: { if !$0 { selectedPendingJob = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let job = selectedPendingJob {
                    if !job.error.isEmpty {
                        Button("Thử lại") {
                            store.retryFailed(jobId: job.id)
                        }
                    }
                    Button("Chia sẻ") {
                        Task {
                            if let url = await store.prepareShareURL(for: job) {
                                sharePayload = SharePayload(urls: [url])
                            }
                        }
                    }
                    if !store.isUploading(job.id) {
                        Button("Bỏ khỏi hàng đợi", role: .destructive) {
                            store.removePendingJob(job)
                        }
                    }
                    Button("Hủy", role: .cancel) {}
                }
            } message: {
                if let job = selectedPendingJob, !job.error.isEmpty {
                    Text(job.error)
                }
            }
            .sheet(item: $sharePayload) { payload in
                ActivityShareSheet(items: payload.urls) {
                    for url in payload.urls {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                    }
                    sharePayload = nil
                }
            }
        }
    }

    private func queueRow(job: PhotoJob) -> some View {
        HStack(spacing: 12) {
            PhotoThumbnailView(job: job, cornerRadius: 8, showStatusMark: false)
                .frame(width: 44, height: 44)

            VStack(alignment: .leading, spacing: 3) {
                Text(job.name)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)

                if !job.error.isEmpty {
                    Text(job.error)
                        .font(.caption)
                        .foregroundColor(MayTheme.danger)
                        .lineLimit(1)
                } else if store.isUploading(job.id) {
                    let info = store.uploadInfo(for: job.id)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(uploadSubtitle(for: job, info: info))
                            .font(.caption.monospacedDigit())
                            .foregroundColor(MayTheme.accent)
                            .lineLimit(1)
                        ProgressView(value: max(0.02, info?.fraction ?? 0.02))
                            .tint(MayTheme.accent)
                    }
                } else {
                    Text("\(job.album) · \(MayConstants.formatBytes(job.size))")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            if job.isUploaded {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundColor(MayTheme.success)
            } else if store.isUploading(job.id) {
                ProgressView()
                    .controlSize(.small)
            } else if !job.error.isEmpty {
                Image(systemName: "exclamationmark.circle.fill")
                    .foregroundColor(MayTheme.danger)
            } else {
                Image(systemName: "clock")
                    .foregroundColor(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    private func uploadSubtitle(for job: PhotoJob, info: UploadProgressInfo?) -> String {
        guard let info else {
            return job.size > 0 ? "Đang tải lên · \(MayConstants.formatBytes(job.size))" : "Đang tải lên…"
        }
        if !info.stage.isEmpty {
            return info.stage
        }
        let total = info.totalBytes > 0 ? info.totalBytes : job.size
        let speed = MayConstants.formatSpeed(info.bytesPerSecond)
        if info.percent > 0 && total > 0 {
            let progressBytes = "\(MayConstants.formatBytes(info.bytesSent)) / \(MayConstants.formatBytes(total))"
            if !speed.isEmpty {
                return "\(info.percent)% · \(progressBytes) · \(speed)"
            }
            return "\(info.percent)% · \(progressBytes)"
        }
        return total > 0 ? "Đang kết nối Drive · \(MayConstants.formatBytes(total))" : "Đang kết nối Drive…"
    }
}
