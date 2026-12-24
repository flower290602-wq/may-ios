import SwiftUI
import UIKit

struct LibraryView: View {
    @EnvironmentObject private var store: MayStore

    @State private var showPhotoPicker = false
    @State private var showCamera = false
    @State private var showChooseAlbum = false
    @State private var showCreateAlbum = false
    @State private var lightbox: LightboxSelection?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    headerSummary
                    albumToolbar
                    actionButtons
                    photoGrid
                }
            }
            .background(Color(.systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    Text("Thư viện")
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(MayTheme.navy)
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    DriveStatusChip()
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
            .sheet(isPresented: $showChooseAlbum) {
                ChooseAlbumSheet {
                    showCreateAlbum = true
                }
            }
            .sheet(isPresented: $showCreateAlbum) {
                CreateAlbumSheet()
            }
            .fullScreenCover(item: $lightbox) { selection in
                LightboxView(selection: selection)
            }
        }
    }

    private var headerSummary: some View {
        let status = store.statusBannerText
        return Button {
            store.selectedTab = .queue
        } label: {
            Text("\(store.jobs.count) ảnh" + (status.isEmpty ? "" : " · \(status)"))
                .font(.subheadline.weight(.medium))
                .foregroundColor(MayTheme.gray)
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)
        }
        .buttonStyle(.plain)
    }

    private var albumToolbar: some View {
        HStack {
            Button {
                showChooseAlbum = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "folder")
                        .font(.system(size: 15, weight: .semibold))
                    Text(store.config.album)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .bold))
                }
                .foregroundColor(MayTheme.navy)
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(MayTheme.pillBg)
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                showCreateAlbum = true
            } label: {
                Label("Album", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MayTheme.blue)
            }
        }
        .padding(.horizontal, 16)
    }

    private var actionButtons: some View {
        HStack(spacing: 10) {
            Button {
                showPhotoPicker = true
            } label: {
                Label("Thêm ảnh", systemImage: "plus")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(MayTheme.secondaryFill)
                    .foregroundColor(MayTheme.blue)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }

            Button {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    showCamera = true
                } else {
                    store.notify("Thiết bị này không hỗ trợ chụp ảnh.")
                }
            } label: {
                Label("Chụp ảnh", systemImage: "camera")
                    .font(.body.weight(.semibold))
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(MayTheme.blue)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 16)
    }

    @ViewBuilder
    private var photoGrid: some View {
        if store.jobs.isEmpty {
            VStack(spacing: 10) {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.system(size: 56, weight: .light))
                    .foregroundColor(MayTheme.blue.opacity(0.65))
                    .padding(.bottom, 4)
                Text("Chưa có ảnh")
                    .font(.title3.weight(.bold))
                    .foregroundColor(MayTheme.navy)
                Text("Thêm ảnh từ thư viện hoặc chụp ảnh mới.")
                    .font(.subheadline)
                    .foregroundColor(MayTheme.gray)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 64)
            .padding(.horizontal, 24)
        } else {
            LazyVGrid(columns: columns, spacing: 2) {
                ForEach(store.jobs) { job in
                    Button {
                        lightbox = LightboxSelection(items: store.jobs, initialJobId: job.id)
                    } label: {
                        PhotoThumbnailView(job: job)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.bottom, 24)
        }
    }
}
