import SwiftUI
import UIKit

struct LibraryView: View {
    @EnvironmentObject private var store: MayStore

    @State private var showPhotoPicker = false
    @State private var showCreateAlbum = false
    @State private var showRenewalSheet = false
    @State private var lightbox: LightboxSelection?
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var showBulkDeleteConfirm = false
    @State private var isDeleting = false
    @State private var editingJob: PhotoJob? = nil
    @State private var singleDeleteJob: PhotoJob? = nil
    @State private var pdfStudioSeed: PDFStudioSeed? = nil

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 1.5), count: 3)

    private var selectedJobs: [PhotoJob] {
        store.jobs.filter { selectedIds.contains($0.id) }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                Group {
                    if store.jobs.isEmpty {
                        emptyState
                    } else {
                        ScrollView {
                            LazyVGrid(columns: columns, spacing: 1.5) {
                                ForEach(store.jobs) { job in
                                    Button {
                                        if isSelecting {
                                            toggleSelection(job.id)
                                        } else {
                                            lightbox = LightboxSelection(items: store.jobs, initialJobId: job.id)
                                        }
                                    } label: {
                                        PhotoThumbnailView(job: job, showStatusMark: !isSelecting)
                                            .overlay {
                                                if isSelecting {
                                                    SelectionCheckOverlay(isSelected: selectedIds.contains(job.id))
                                                }
                                            }
                                    }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        if !isSelecting {
                                            if job.isImage {
                                                Button {
                                                    editingJob = job
                                                } label: {
                                                    Label("Chỉnh sửa & ghi chú", systemImage: "pencil.tip.crop.circle")
                                                }
                                                Button {
                                                    pdfStudioSeed = PDFStudioSeed(albumName: job.album, initialJobs: [job])
                                                } label: {
                                                    Label("Tạo PDF", systemImage: "doc.richtext")
                                                }
                                            }
                                            Button {
                                                isSelecting = true
                                                selectedIds = [job.id]
                                            } label: {
                                                Label("Chọn nhiều", systemImage: "checkmark.circle")
                                            }
                                            Divider()
                                            Button(role: .destructive) {
                                                singleDeleteJob = job
                                            } label: {
                                                Label("Xóa", systemImage: "trash")
                                            }
                                        }
                                    }
                                }
                            }
                            .padding(.bottom, isSelecting ? 84 : 24)
                        }
                    }
                }
                .background(Color(.systemBackground))

                if isSelecting {
                    MultiSelectActionBar(
                        selectedCount: selectedJobs.count,
                        selectedImageCount: selectedJobs.filter(\.isImage).count,
                        isDeleting: isDeleting,
                        onCreatePDF: {
                            let images = selectedJobs.filter(\.isImage)
                            guard !images.isEmpty else { return }
                            exitSelectMode()
                            pdfStudioSeed = PDFStudioSeed(albumName: store.config.album, initialJobs: images)
                        },
                        onDelete: { showBulkDeleteConfirm = true }
                    )
                    .padding(.bottom, 16)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                } else {
                    VStack(spacing: 8) {
                        if let info = store.provisioningInfo, info.shouldShowBanner {
                            renewalWarningPill(info)
                        }
                        if !store.activeActivityText.isEmpty {
                            activePill
                        }
                    }
                    .padding(.bottom, 14)
                }
            }
            .navigationTitle("Thư viện")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if isSelecting {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(selectedJobs.count == store.jobs.count && !store.jobs.isEmpty ? "Bỏ chọn" : "Chọn hết") {
                            if selectedJobs.count == store.jobs.count {
                                selectedIds.removeAll()
                            } else {
                                selectedIds = Set(store.jobs.map(\.id))
                            }
                        }
                        .font(.subheadline)
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Xong") {
                            exitSelectMode()
                        }
                        .fontWeight(.semibold)
                    }
                } else {
                    ToolbarItem(placement: .navigationBarLeading) {
                        albumMenu
                    }
                    if !store.jobs.isEmpty {
                        ToolbarItem(placement: .navigationBarTrailing) {
                            Button("Chọn") {
                                withAnimation(.easeOut(duration: 0.18)) {
                                    isSelecting = true
                                    selectedIds.removeAll()
                                }
                            }
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color(.secondarySystemFill), in: Capsule())
                        }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        addMenu
                    }
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoLibraryPicker(
                    onProgress: { status in
                        store.setPickingStatus(status)
                    },
                    onItemReady: { item in
                        store.enqueuePickedLibraryItem(item, album: store.config.album)
                    },
                    onBatchDone: { ready, failed in
                        store.handlePickBatchCompleted(readyCount: ready, failedCount: failed)
                    }
                )
            }
            .sheet(isPresented: $showCreateAlbum) {
                CreateAlbumSheet()
            }
            .sheet(isPresented: $showRenewalSheet) {
                NavigationStack {
                    RenewalDetailView(isSheet: true)
                }
                .presentationDetents([.medium])
            }
            .fullScreenCover(item: $lightbox) { selection in
                LightboxView(selection: selection)
            }
            .fullScreenCover(item: $editingJob) { job in
                PhotoEditorView(sourceJob: job)
            }
            .fullScreenCover(item: $pdfStudioSeed) { seed in
                PDFStudioView(seed: seed)
            }
            .confirmationDialog(
                "Xóa \(selectedJobs.count) ảnh đã chọn?",
                isPresented: $showBulkDeleteConfirm,
                titleVisibility: .visible
            ) {
                Button("Xóa \(selectedJobs.count) ảnh", role: .destructive) {
                    performBulkDelete()
                }
                Button("Hủy", role: .cancel) {}
            } message: {
                Text("Ảnh đã sao lưu sẽ được chuyển vào Thùng rác trên Google Drive.")
            }
            .confirmationDialog(
                "Xóa ảnh này?",
                isPresented: Binding(
                    get: { singleDeleteJob != nil },
                    set: { if !$0 { singleDeleteJob = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let job = singleDeleteJob {
                    Button("Xóa ảnh", role: .destructive) {
                        singleDeleteJob = nil
                        Task { _ = await store.deleteJobs([job]) }
                    }
                }
                Button("Hủy", role: .cancel) { singleDeleteJob = nil }
            } message: {
                Text("Ảnh đã sao lưu sẽ được chuyển vào Thùng rác trên Google Drive.")
            }
        }
    }

    private func toggleSelection(_ id: String) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if selectedIds.contains(id) {
            selectedIds.remove(id)
        } else {
            selectedIds.insert(id)
        }
    }

    private func exitSelectMode() {
        withAnimation(.easeOut(duration: 0.18)) {
            isSelecting = false
            selectedIds.removeAll()
        }
    }

    private func performBulkDelete() {
        let targets = selectedJobs
        guard !targets.isEmpty, !isDeleting else { return }
        isDeleting = true
        Task {
            _ = await store.deleteJobs(targets)
            isDeleting = false
            exitSelectMode()
        }
    }

    private var albumMenu: some View {
        Menu {
            ForEach(store.config.albums, id: \.self) { name in
                Button {
                    store.selectAlbum(name)
                } label: {
                    if name == store.config.album {
                        Label(name, systemImage: "checkmark")
                    } else {
                        Text(name)
                    }
                }
            }
            Divider()
            Button {
                showCreateAlbum = true
            } label: {
                Label("Album mới", systemImage: "folder.badge.plus")
            }
        } label: {
            HStack(spacing: 4) {
                Text(store.config.album)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color(.secondarySystemFill), in: Capsule())
        }
    }

    private var addMenu: some View {
        Menu {
            Button {
                Task {
                    await PhotoLibraryPicker.ensurePhotoAccessIfNeeded()
                    showPhotoPicker = true
                }
            } label: {
                Label("Chọn ảnh & video", systemImage: "photo.on.rectangle")
            }

            Button {
                store.openCamera()
            } label: {
                Label("Chụp ảnh / Quay video", systemImage: "camera")
            }

            Button {
                pdfStudioSeed = PDFStudioSeed(
                    albumName: store.config.album,
                    autoLaunchScanner: DocumentCameraScannerView.isSupported
                )
            } label: {
                Label("Quét tài liệu (PDF)", systemImage: "doc.viewfinder")
            }

            Divider()

            Button {
                store.setTimemarkEnabled(!store.config.timemarkEnabled)
            } label: {
                Label(
                    "Dấu ngày giờ & vị trí",
                    systemImage: store.config.timemarkEnabled ? "checkmark.circle.fill" : "circle"
                )
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
        }
    }

    private func renewalWarningPill(_ info: ProvisioningInfo) -> some View {
        let tint: Color = info.urgency == .warning ? MayTheme.warning : MayTheme.danger
        return Button {
            showRenewalSheet = true
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(tint)
                    .frame(width: 8, height: 8)
                Text("Gia hạn Mây · \(info.compactRemainingText)")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.primary)
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.35), lineWidth: 1))
            .shadow(color: Color.black.opacity(0.1), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
    }

    private var activePill: some View {
        Button {
            store.selectedTab = .queue
        } label: {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text(store.activeActivityText)
                    .font(.caption.weight(.medium).monospacedDigit())
                    .foregroundColor(.primary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
            .shadow(color: Color.black.opacity(0.1), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.system(size: 46, weight: .light))
                .foregroundColor(.secondary)
            Text("Chưa có ảnh")
                .font(.headline)
            Button("Thêm ảnh") {
                Task {
                    await PhotoLibraryPicker.ensurePhotoAccessIfNeeded()
                    showPhotoPicker = true
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
