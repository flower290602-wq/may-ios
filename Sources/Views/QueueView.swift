import SwiftUI

private struct SharePayload: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct QueueView: View {
    @EnvironmentObject private var store: MayStore

    @State private var selectedPendingJob: PhotoJob?
    @State private var batchSharePayload: SharePayload?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !store.statusBannerText.isEmpty {
                        statusPill
                    }

                    Text("Hàng đợi")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(MayTheme.navy)

                    Text("Giữ Mây mở khi gửi nhiều ảnh nặng. Ảnh đang chờ chỉ lưu trên thiết bị này cho đến khi Drive xác nhận.")
                        .font(.subheadline)
                        .foregroundColor(MayTheme.gray)

                    let waiting = store.pendingJobs
                    if !waiting.isEmpty && !store.hasAnySignedInDrive {
                        Button {
                            if store.config.drives.isEmpty {
                                store.signIn()
                            } else {
                                store.selectedTab = .drive
                            }
                        } label: {
                            Text(store.config.drives.isEmpty ? "Đăng nhập Google" : "Đăng nhập lại Google")
                                .font(.body.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .frame(height: 48)
                                .background(MayTheme.blue)
                                .foregroundColor(.white)
                                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        }
                    }

                    if !waiting.isEmpty {
                        if store.activeUploadJobId == nil {
                            Button {
                                prepareBatchShare(from: waiting)
                            } label: {
                                Label("Chia sẻ nhóm ảnh (qua ứng dụng Drive)", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundColor(MayTheme.blue)
                                    .frame(maxWidth: .infinity)
                                    .frame(height: 42)
                            }
                        }

                        HStack {
                            Button(store.paused ? "Tiếp tục" : "Tạm dừng") {
                                store.togglePause()
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MayTheme.blue)

                            Spacer()

                            Button("Thử lại ảnh lỗi") {
                                store.retryFailed()
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MayTheme.blue)
                        }

                        jobCard(items: waiting, isPending: true)
                    }

                    let saved = store.uploadedJobs
                    Text("Đã lưu trên Drive · \(saved.count)")
                        .font(.title3.weight(.bold))
                        .foregroundColor(MayTheme.navy)
                        .padding(.top, 8)

                    if saved.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 34))
                                .foregroundColor(MayTheme.blue.opacity(0.55))
                            Text("Chưa có bản sao")
                                .font(.headline)
                                .foregroundColor(MayTheme.navy)
                            Text("Ảnh được Drive xác nhận sẽ hiện ở đây.")
                                .font(.subheadline)
                                .foregroundColor(MayTheme.gray)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 28)
                        .background(Color(.systemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 20, style: .continuous)
                                .stroke(MayTheme.edge, lineWidth: 1)
                        )
                    } else {
                        jobCard(items: saved, isPending: false)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Color(.systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 8) {
                        Image(systemName: "cloud.fill")
                            .foregroundColor(MayTheme.blue)
                        Text("Mây")
                            .font(.title3.weight(.bold))
                            .foregroundColor(MayTheme.navy)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    DriveStatusChip()
                }
            }
            .sheet(item: $selectedPendingJob) { job in
                PendingJobDetailSheet(job: job)
            }
            .sheet(item: $batchSharePayload) { payload in
                ActivityShareSheet(items: payload.urls) {
                    cleanupShareURLs(payload.urls)
                    batchSharePayload = nil
                }
            }
        }
    }

    private var statusPill: some View {
        let saved = store.uploadedJobs.count
        return Text("\(store.statusBannerText) · \(saved)/\(store.jobs.count) đã lưu")
            .font(.footnote.weight(.semibold))
            .foregroundColor(MayTheme.blue)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .padding(.horizontal, 14)
            .background(MayTheme.softBlue)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    private func jobCard(items: [PhotoJob], isPending: Bool) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, job in
                HStack(spacing: 12) {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(MayTheme.softBlue)
                        .frame(width: 44, height: 44)
                        .overlay {
                            Image(systemName: job.isUploaded ? "checkmark.icloud" : "photo")
                                .font(.system(size: 19, weight: .medium))
                                .foregroundColor(MayTheme.blue)
                        }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(job.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MayTheme.navy)
                            .lineLimit(1)

                        Text("\(job.album) · \(MayConstants.formatBytes(job.size))")
                            .font(.caption)
                            .foregroundColor(MayTheme.gray)

                        Text(rowStatusText(job))
                            .font(.caption)
                            .foregroundColor(rowStatusColor(job))
                            .lineLimit(2)
                    }

                    Spacer(minLength: 8)

                    if let url = job.driveFileURL {
                        Link("Mở", destination: url)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MayTheme.blue)
                    } else if isPending && store.activeUploadJobId != job.id {
                        Button("Chi tiết") {
                            selectedPendingJob = job
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MayTheme.blue)
                    } else if store.activeUploadJobId == job.id {
                        ProgressView()
                            .tint(MayTheme.blue)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                if index < items.count - 1 {
                    Divider().padding(.leading, 70)
                }
            }
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(MayTheme.edge, lineWidth: 1)
        )
    }

    private func rowStatusText(_ job: PhotoJob) -> String {
        if job.isUploaded {
            return "Đã lưu · \(job.label ?? "Google Drive")"
        }
        if store.activeUploadJobId == job.id {
            return "Đang gửi…"
        }
        if !job.error.isEmpty {
            return job.error
        }
        return "Đang chờ"
    }

    private func rowStatusColor(_ job: PhotoJob) -> Color {
        if !job.error.isEmpty { return MayTheme.error }
        if job.isUploaded { return MayTheme.green }
        return MayTheme.gray
    }

    private func prepareBatchShare(from waiting: [PhotoJob]) {
        if let old = batchSharePayload {
            cleanupShareURLs(old.urls)
            batchSharePayload = nil
        }
        var urls: [URL] = []
        var totalSize: Int64 = 0
        for item in waiting {
            if urls.count >= 25 || (!urls.isEmpty && totalSize + item.size > 100 * 1024 * 1024) {
                break
            }
            if let copy = LocalStore.shared.makeTemporaryCopyForSharing(job: item) {
                urls.append(copy)
                totalSize += item.size
            }
        }
        if urls.isEmpty {
            store.notify("Không tìm thấy tệp ảnh đang chờ trên máy.")
            return
        }
        batchSharePayload = SharePayload(urls: urls)
    }

    private func cleanupShareURLs(_ urls: [URL]) {
        for url in urls {
            try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
        }
    }
}

private struct PendingJobDetailSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    let job: PhotoJob

    @State private var showConfirmRemove = false
    @State private var sharePayload: SharePayload?

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("\(job.name) · \(MayConstants.formatBytes(job.size))")
                    .font(.body.weight(.semibold))
                    .foregroundColor(MayTheme.navy)

                Text("\(job.album) · \(store.destinationLabel(for: job.route ?? job.target))")
                    .font(.subheadline)
                    .foregroundColor(MayTheme.gray)

                if !job.error.isEmpty {
                    Text(job.error)
                        .font(.subheadline)
                        .foregroundColor(MayTheme.error)
                }

                if !job.error.isEmpty {
                    Button {
                        store.retryFailed(jobId: job.id)
                        dismiss()
                    } label: {
                        Text("Thử lại")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(MayTheme.blue)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }

                Button {
                    if let url = LocalStore.shared.makeTemporaryCopyForSharing(job: job) {
                        sharePayload = SharePayload(urls: [url])
                    } else {
                        store.notify("Thiếu bản trên máy.")
                    }
                } label: {
                    Label("Chia sẻ ảnh", systemImage: "square.and.arrow.up")
                        .font(.body.weight(.semibold))
                        .foregroundColor(MayTheme.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }

                Button(role: .destructive) {
                    showConfirmRemove = true
                } label: {
                    Text("Bỏ khỏi hàng đợi")
                        .font(.body.weight(.semibold))
                        .foregroundColor(MayTheme.error)
                        .frame(maxWidth: .infinity)
                        .frame(height: 44)
                }

                Spacer()
            }
            .padding(20)
            .navigationTitle("Ảnh đang chờ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .alert("Xóa bản đang chờ trên máy?", isPresented: $showConfirmRemove) {
                Button("Hủy", role: .cancel) {}
                Button("Xóa", role: .destructive) {
                    store.removePendingJob(job)
                    dismiss()
                }
            } message: {
                Text("Nếu chụp trực tiếp trong app, đây có thể là bản duy nhất.")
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
        .presentationDetents([.height(340)])
    }
}
