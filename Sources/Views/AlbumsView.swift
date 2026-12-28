import SwiftUI
import UIKit

struct AlbumsView: View {
    @EnvironmentObject private var store: MayStore

    @State private var showCreateAlbum = false
    @State private var navigationPath: [String] = []

    private let albumColumns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 2)

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView {
                LazyVGrid(columns: albumColumns, spacing: 20) {
                    ForEach(store.config.albums, id: \.self) { albumName in
                        let items = store.jobs(in: albumName)
                        Button {
                            store.selectAlbum(albumName)
                            navigationPath.append(albumName)
                        } label: {
                            VStack(alignment: .leading, spacing: 5) {
                                if let coverJob = items.first {
                                    PhotoThumbnailView(job: coverJob, cornerRadius: 12, showStatusMark: false)
                                } else {
                                    Color.clear
                                        .aspectRatio(1, contentMode: .fit)
                                        .background(MayTheme.tileBg)
                                        .overlay {
                                            Image(systemName: "photo")
                                                .font(.system(size: 26, weight: .light))
                                                .foregroundColor(.secondary)
                                        }
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }

                                Text(albumName)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundColor(.primary)
                                    .lineLimit(1)
                                    .padding(.top, 2)

                                Text("\(items.count)")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .background(Color(.systemBackground))
            .navigationTitle("Album")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        showCreateAlbum = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 17, weight: .semibold))
                    }
                }
            }
            .navigationDestination(for: String.self) { albumName in
                AlbumDetailView(albumName: albumName)
            }
            .sheet(isPresented: $showCreateAlbum) {
                CreateAlbumSheet { created in
                    navigationPath.append(created)
                }
            }
        }
    }
}

private struct DriveFolderLink: Identifiable {
    let id: String
    let label: String
}

struct AlbumDetailView: View {
    @EnvironmentObject private var store: MayStore
    let albumName: String

    @State private var showPhotoPicker = false
    @State private var lightbox: LightboxSelection?
    @State private var isSelecting = false
    @State private var selectedIds: Set<String> = []
    @State private var showBulkDeleteConfirm = false
    @State private var isDeleting = false
    @State private var editingJob: PhotoJob? = nil
    @State private var singleDeleteJob: PhotoJob? = nil
    @State private var pdfStudioSeed: PDFStudioSeed? = nil

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 1.5), count: 3)

    private var items: [PhotoJob] {
        store.jobs(in: albumName)
    }

    private var selectedJobs: [PhotoJob] {
        items.filter { selectedIds.contains($0.id) }
    }

    private var driveFolderLinks: [DriveFolderLink] {
        var seen: Set<String> = []
        var ordered: [DriveFolderLink] = []
        for item in items {
            if let folder = item.folder, !folder.isEmpty, !seen.contains(folder) {
                seen.insert(folder)
                ordered.append(DriveFolderLink(id: folder, label: item.label ?? "Google Drive"))
            }
        }
        return ordered
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            Group {
                if items.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "photo")
                            .font(.system(size: 40, weight: .light))
                            .foregroundColor(.secondary)
                        Text("Album trống")
                            .font(.headline)
                        Button("Thêm ảnh") {
                            Task {
                                await PhotoLibraryPicker.ensurePhotoAccessIfNeeded()
                                showPhotoPicker = true
                            }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 1.5) {
                            ForEach(items) { job in
                                Button {
                                    if isSelecting {
                                        toggleSelection(job.id)
                                    } else {
                                        lightbox = LightboxSelection(items: items, initialJobId: job.id)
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
                                                pdfStudioSeed = PDFStudioSeed(albumName: albumName, initialJobs: [job])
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
                        pdfStudioSeed = PDFStudioSeed(albumName: albumName, initialJobs: images)
                    },
                    onDelete: { showBulkDeleteConfirm = true }
                )
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if !store.activeActivityText.isEmpty {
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
                .padding(.bottom, 14)
            }
        }
        .navigationTitle(albumName)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(isSelecting)
        .toolbar {
            if isSelecting {
                ToolbarItem(placement: .navigationBarLeading) {
                    Button(selectedJobs.count == items.count && !items.isEmpty ? "Bỏ chọn" : "Chọn hết") {
                        if selectedJobs.count == items.count {
                            selectedIds.removeAll()
                        } else {
                            selectedIds = Set(items.map(\.id))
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
                if !items.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Chọn") {
                            withAnimation(.easeOut(duration: 0.18)) {
                                isSelecting = true
                                selectedIds.removeAll()
                            }
                        }
                        .font(.subheadline.weight(.medium))
                    }
                }
                if !driveFolderLinks.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Menu {
                            ForEach(driveFolderLinks) { link in
                                if let url = MayConstants.driveFolderURL(id: link.id) {
                                    Link(link.label, destination: url)
                                }
                            }
                        } label: {
                            Image(systemName: "arrow.up.right.square")
                        }
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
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
                            store.openCamera(forAlbum: albumName)
                        } label: {
                            Label("Chụp ảnh / Quay video", systemImage: "camera")
                        }
                        Button {
                            pdfStudioSeed = PDFStudioSeed(
                                albumName: albumName,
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
            }
        }
        .onAppear {
            store.selectAlbum(albumName)
        }
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryPicker(
                onProgress: { status in
                    store.setPickingStatus(status)
                },
                onItemReady: { item in
                    store.enqueuePickedLibraryItem(item, album: albumName)
                },
                onBatchDone: { ready, failed in
                    store.handlePickBatchCompleted(readyCount: ready, failedCount: failed)
                }
            )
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
}
