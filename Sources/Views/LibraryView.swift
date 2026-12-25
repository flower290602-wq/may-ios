import SwiftUI
import UIKit

struct LibraryView: View {
    @EnvironmentObject private var store: MayStore

    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var showCreateAlbum = false
    @State private var showRenewalSheet = false
    @State private var lightbox: LightboxSelection?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 1.5), count: 3)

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
                                        lightbox = LightboxSelection(items: store.jobs, initialJobId: job.id)
                                    } label: {
                                        PhotoThumbnailView(job: job)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.bottom, 20)
                        }
                    }
                }
                .background(Color(.systemBackground))

                VStack(spacing: 8) {
                    if let info = store.provisioningInfo, info.shouldShowBanner {
                        renewalWarningPill(info)
                    }
                    if !store.importingStatus.isEmpty || store.activeUploadJobId != nil {
                        activePill
                    }
                }
                .padding(.bottom, 12)
            }
            .navigationTitle("Thư viện")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    albumMenu
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    addMenu
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoLibraryPicker { files in
                    store.importPickedFiles(files, album: store.config.album)
                }
            }
            .fullScreenCover(isPresented: $showCamera) {
                CameraCapturePicker(
                    onCaptured: { file in
                        store.importPickedFiles([file], album: store.config.album)
                    },
                    onError: { msg in
                        store.notify(msg)
                    }
                )
                .ignoresSafeArea()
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
                showPhotoPicker = true
            } label: {
                Label("Chọn từ thư viện", systemImage: "photo.on.rectangle")
            }

            Button {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    showCamera = true
                } else {
                    store.notify("Thiết bị không hỗ trợ máy ảnh.")
                }
            } label: {
                Label("Chụp ảnh", systemImage: "camera")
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
                Text(store.importingStatus.isEmpty ? "Đang tải lên · còn \(store.pendingJobs.count)" : store.importingStatus)
                    .font(.caption.weight(.medium))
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
                showPhotoPicker = true
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
