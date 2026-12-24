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
                VStack(alignment: .leading, spacing: 14) {
                    if !store.statusBannerText.isEmpty {
                        statusPill
                    }

                    HStack(alignment: .firstTextBaseline) {
                        Text("Album")
                            .font(.system(size: 30, weight: .bold))
                            .foregroundColor(MayTheme.navy)
                        Spacer()
                        Button {
                            showCreateAlbum = true
                        } label: {
                            Label("Tạo album", systemImage: "plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(MayTheme.blue)
                        }
                    }

                    LazyVGrid(columns: albumColumns, spacing: 18) {
                        ForEach(store.config.albums, id: \.self) { albumName in
                            let items = store.jobs(in: albumName)
                            Button {
                                store.selectAlbum(albumName)
                                navigationPath.append(albumName)
                            } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    if let coverJob = items.first {
                                        PhotoThumbnailView(job: coverJob, cornerRadius: 16, showStatusMark: false)
                                    } else {
                                        Color.clear
                                            .aspectRatio(1, contentMode: .fit)
                                            .background(MayTheme.tileBg)
                                            .overlay {
                                                Image(systemName: "photo")
                                                    .font(.system(size: 28))
                                                    .foregroundColor(MayTheme.gray.opacity(0.6))
                                            }
                                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                    }

                                    Text(albumName)
                                        .font(.body.weight(.semibold))
                                        .foregroundColor(MayTheme.navy)
                                        .lineLimit(1)

                                    Text("\(items.count) ảnh")
                                        .font(.footnote)
                                        .foregroundColor(MayTheme.gray)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.bottom, 24)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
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

    private var statusPill: some View {
        let saved = store.uploadedJobs.count
        return Button {
            store.selectedTab = .queue
        } label: {
            Text("\(store.statusBannerText) · \(saved)/\(store.jobs.count) đã lưu")
                .font(.footnote.weight(.semibold))
                .foregroundColor(MayTheme.blue)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .padding(.horizontal, 14)
                .background(MayTheme.softBlue)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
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
    @State private var showCamera = false
    @State private var lightbox: LightboxSelection?

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 3)

    private var items: [PhotoJob] {
        store.jobs(in: albumName)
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
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .firstTextBaseline) {
                    Text(albumName)
                        .font(.system(size: 28, weight: .bold))
                        .foregroundColor(MayTheme.navy)
                    Spacer()
                    Text("\(items.count) ảnh")
                        .font(.subheadline)
                        .foregroundColor(MayTheme.gray)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)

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
                .padding(.vertical, 14)

                if items.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 46, weight: .light))
                            .foregroundColor(MayTheme.blue.opacity(0.6))
                        Text("Chưa có ảnh")
                            .font(.title3.weight(.bold))
                            .foregroundColor(MayTheme.navy)
                        Text("Thêm ảnh từ thư viện hoặc chụp ảnh mới vào album này.")
                            .font(.subheadline)
                            .foregroundColor(MayTheme.gray)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 52)
                    .padding(.horizontal, 24)
                } else {
                    LazyVGrid(columns: gridColumns, spacing: 2) {
                        ForEach(items) { job in
                            Button {
                                lightbox = LightboxSelection(items: items, initialJobId: job.id)
                            } label: {
                                PhotoThumbnailView(job: job)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                if !driveFolderLinks.isEmpty {
                    VStack(spacing: 10) {
                        ForEach(driveFolderLinks) { link in
                            if let url = MayConstants.driveFolderURL(id: link.id) {
                                Link(destination: url) {
                                    Label("Mở trên \(link.label)", systemImage: "arrow.up.right.square")
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundColor(MayTheme.blue)
                                        .frame(maxWidth: .infinity)
                                        .frame(height: 44)
                                }
                            }
                        }
                    }
                    .padding(.top, 14)
                    .padding(.horizontal, 16)
                }
            }
            .padding(.bottom, 24)
        }
        .background(Color(.systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            store.selectAlbum(albumName)
        }
        .sheet(isPresented: $showPhotoPicker) {
            PhotoLibraryPicker { files in
                store.importPickedFiles(files, album: albumName)
            }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraCapturePicker(
                onCaptured: { file in
                    store.importPickedFiles([file], album: albumName)
                },
                onError: { msg in
                    store.notify(msg)
                }
            )
            .ignoresSafeArea()
        }
        .fullScreenCover(item: $lightbox) { selection in
            LightboxView(selection: selection)
        }
    }
}
