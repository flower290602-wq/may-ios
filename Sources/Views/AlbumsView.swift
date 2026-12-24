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
    @State private var showCamera = false
    @State private var lightbox: LightboxSelection?

    private let gridColumns = Array(repeating: GridItem(.flexible(), spacing: 1.5), count: 3)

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
        Group {
            if items.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "photo")
                        .font(.system(size: 40, weight: .light))
                        .foregroundColor(.secondary)
                    Text("Album trống")
                        .font(.headline)
                    Button("Thêm ảnh") {
                        showPhotoPicker = true
                    }
                    .buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: 1.5) {
                        ForEach(items) { job in
                            Button {
                                lightbox = LightboxSelection(items: items, initialJobId: job.id)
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
        .background(Color(.systemBackground))
        .navigationTitle(albumName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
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
        }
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
