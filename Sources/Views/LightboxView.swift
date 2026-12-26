import AVFoundation
import AVKit
import SwiftUI
import UIKit

private struct LightboxSharePayload: Identifiable {
    let id = UUID()
    let url: URL
}

struct LightboxView: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    @State private var items: [PhotoJob]
    @State private var currentId: String
    @State private var showChrome = true
    @State private var showInfo = false
    @State private var sharePayload: LightboxSharePayload?
    @State private var isPreparingShare = false
    @State private var editingJob: PhotoJob? = nil
    @State private var showDeleteConfirm = false
    @State private var isDeleting = false

    init(selection: LightboxSelection) {
        self._items = State(initialValue: selection.items)
        self._currentId = State(initialValue: selection.initialJobId)
    }

    private var currentIndex: Int {
        items.firstIndex(where: { $0.id == currentId }) ?? 0
    }

    private var currentJob: PhotoJob? {
        items.first(where: { $0.id == currentId }) ?? items.first
    }

    var body: some View {
        ZStack {
            (showChrome ? Color(.systemBackground) : Color.black)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.2), value: showChrome)

            TabView(selection: $currentId) {
                ForEach(items) { job in
                    Group {
                        if job.isVideo {
                            LightboxVideoPage(
                                job: job,
                                isActive: job.id == currentId,
                                onDismiss: { dismiss() }
                            )
                        } else {
                            LightboxPhotoPage(
                                job: job,
                                onSingleTap: {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        showChrome.toggle()
                                    }
                                },
                                onDismiss: { dismiss() }
                            )
                        }
                    }
                    .tag(job.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

            if showChrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            } else if currentJob?.isVideo == true {
                // Minimal top-center pill so AVPlayerViewController owns 100% edge-to-edge screen without corner icon overlap.
                VStack {
                    HStack(spacing: 14) {
                        Button {
                            dismiss()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "chevron.left")
                                    .font(.system(size: 13, weight: .bold))
                                Text("Đóng")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundColor(.white)
                        }

                        Divider()
                            .frame(height: 14)
                            .background(Color.white.opacity(0.35))

                        Button {
                            withAnimation(.easeInOut(duration: 0.2)) {
                                showChrome = true
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundColor(.white)
                                .frame(width: 24, height: 22)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.5), in: Capsule())
                    .padding(.top, 8)
                    Spacer()
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showChrome)
        .onAppear {
            store.prefetchLightbox(items: items, around: currentIndex)
            if currentJob?.isVideo == true {
                showChrome = false
            }
        }
        .onChange(of: currentId) { _ in
            store.prefetchLightbox(items: items, around: currentIndex)
            if currentJob?.isVideo == true && verticalSizeClass == .compact {
                showChrome = false
            }
        }
        .onChange(of: verticalSizeClass) { sizeClass in
            if sizeClass == .compact && currentJob?.isVideo == true {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showChrome = false
                }
            }
        }
        .sheet(isPresented: $showInfo) {
            if let job = currentJob {
                PhotoInfoSheet(job: job)
            }
        }
        .sheet(item: $sharePayload) { payload in
            ActivityShareSheet(items: [payload.url]) {
                try? FileManager.default.removeItem(at: payload.url.deletingLastPathComponent())
                sharePayload = nil
            }
        }
        .fullScreenCover(item: $editingJob) { job in
            PhotoEditorView(sourceJob: job) { newJob, replaced in
                if replaced {
                    if let idx = items.firstIndex(where: { $0.id == job.id }) {
                        items[idx] = newJob
                    } else {
                        items.insert(newJob, at: 0)
                    }
                } else {
                    let insertIdx = min(items.count, currentIndex)
                    items.insert(newJob, at: insertIdx)
                }
                currentId = newJob.id
            }
        }
        .confirmationDialog("Xóa ảnh này?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Xóa ảnh", role: .destructive) {
                deleteCurrentPhoto()
            }
            Button("Hủy", role: .cancel) {}
        } message: {
            if let job = currentJob, job.isUploaded {
                Text("Mục này sẽ được chuyển vào Thùng rác trên Google Drive và xóa khỏi ứng dụng.")
            } else {
                Text("Mục đang chờ tải lên sẽ bị xóa khỏi máy.")
            }
        }
    }

    private func deleteCurrentPhoto() {
        guard let job = currentJob, !isDeleting else { return }
        isDeleting = true
        let deletedIndex = currentIndex
        Task {
            let res = await store.deleteJobs([job])
            isDeleting = false
            guard res.deleted > 0 else { return }
            items.removeAll { $0.id == job.id }
            if items.isEmpty {
                dismiss()
            } else {
                let nextIdx = min(deletedIndex, items.count - 1)
                currentId = items[nextIdx].id
            }
        }
    }

    private var topBar: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundColor(.primary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }

            Spacer()

            if let job = currentJob {
                VStack(spacing: 1) {
                    Text(job.album)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(formattedDate(job.created))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            HStack(spacing: 4) {
                if currentJob?.isVideo == true {
                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            showChrome = false
                        }
                    } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(.primary)
                            .frame(width: 34, height: 36)
                    }
                }
                statusIndicator
                    .frame(width: 36, height: 36)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial)
    }

    @ViewBuilder
    private var statusIndicator: some View {
        if let job = currentJob {
            if job.isUploaded {
                Image(systemName: "checkmark.icloud")
                    .font(.system(size: 16))
                    .foregroundColor(MayTheme.success)
            } else if !job.error.isEmpty {
                Button {
                    dismiss()
                    store.selectedTab = .queue
                } label: {
                    Image(systemName: "exclamationmark.icloud")
                        .font(.system(size: 16))
                        .foregroundColor(MayTheme.danger)
                }
            } else if store.activeUploadJobId == job.id {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.system(size: 16))
                    .foregroundColor(.secondary)
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if items.count > 1 && verticalSizeClass != .compact {
                filmstrip
            }

            HStack {
                Button {
                    guard let job = currentJob, !isPreparingShare else { return }
                    isPreparingShare = true
                    Task {
                        if let url = await store.prepareShareURL(for: job) {
                            sharePayload = LightboxSharePayload(url: url)
                        } else {
                            store.notify("Chưa tải được ảnh để chia sẻ.")
                        }
                        isPreparingShare = false
                    }
                } label: {
                    if isPreparingShare {
                        ProgressView().controlSize(.small)
                            .frame(width: 44, height: 36)
                    } else {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 19))
                            .frame(width: 44, height: 36)
                    }
                }

                Spacer()

                Button {
                    if let job = currentJob, !job.isVideo {
                        editingJob = job
                    }
                } label: {
                    Image(systemName: "pencil.tip.crop.circle")
                        .font(.system(size: 19))
                        .frame(width: 44, height: 36)
                        .opacity((currentJob?.isVideo ?? false) ? 0.28 : 1.0)
                }
                .disabled(currentJob == nil || (currentJob?.isVideo ?? false))

                Spacer()

                Button {
                    showInfo = true
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 19))
                        .frame(width: 44, height: 36)
                }

                Spacer()

                if let job = currentJob, let url = job.driveFileURL {
                    Link(destination: url) {
                        Image(systemName: "arrow.up.right.square")
                            .font(.system(size: 19))
                            .frame(width: 44, height: 36)
                    }
                } else {
                    Button {
                        dismiss()
                        store.selectedTab = .queue
                    } label: {
                        Image(systemName: "arrow.up.circle")
                            .font(.system(size: 19))
                            .frame(width: 44, height: 36)
                    }
                }

                Spacer()

                Button(role: .destructive) {
                    showDeleteConfirm = true
                } label: {
                    if isDeleting {
                        ProgressView().controlSize(.small)
                            .frame(width: 44, height: 36)
                    } else {
                        Image(systemName: "trash")
                            .font(.system(size: 18))
                            .foregroundColor(MayTheme.danger)
                            .frame(width: 44, height: 36)
                    }
                }
                .disabled(currentJob == nil || isDeleting)
            }
            .foregroundColor(.primary)
            .padding(.horizontal, 14)
        }
        .padding(.top, 8)
        .padding(.bottom, 8)
        .background(.ultraThinMaterial)
    }

    private static let headerDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private var filmstrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ForEach(items) { item in
                        let selected = item.id == currentId
                        Button {
                            currentId = item.id
                        } label: {
                            PhotoThumbnailView(job: item, cornerRadius: 3, showStatusMark: false)
                                .frame(width: 30, height: 34)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .stroke(selected ? Color.primary : Color.clear, lineWidth: 1.5)
                                )
                                .scaleEffect(selected ? 1.08 : 0.88)
                                .opacity(selected ? 1.0 : 0.62)
                                .animation(.easeOut(duration: 0.16), value: selected)
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(height: 38)
            .onChange(of: currentId) { newId in
                withAnimation(.easeOut(duration: 0.18)) {
                    proxy.scrollTo(newId, anchor: .center)
                }
            }
            .onAppear {
                proxy.scrollTo(currentId, anchor: .center)
            }
        }
    }

    private func formattedDate(_ ms: TimeInterval) -> String {
        guard ms > 0 else { return "" }
        return Self.headerDateFormatter.string(from: Date(timeIntervalSince1970: ms / 1000))
    }
}

private struct PhotoInfoSheet: View {
    let job: PhotoJob
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Tệp", value: job.name)
                LabeledContent("Dung lượng", value: MayConstants.formatBytes(job.size))
                LabeledContent("Album", value: job.album)
                if let label = job.label, job.isUploaded {
                    LabeledContent("Google Drive", value: label)
                } else {
                    LabeledContent("Trạng thái", value: job.error.isEmpty ? "Đang chờ tải lên" : job.error)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Thông tin")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
        .presentationDetents([.height(300)])
    }
}

private struct LightboxPhotoPage: View {
    @EnvironmentObject private var store: MayStore
    let job: PhotoJob
    let onSingleTap: () -> Void
    let onDismiss: () -> Void

    @State private var displayImage: UIImage?
    @State private var isLoading = false
    @State private var needsAuth = false
    @State private var loadError = false

    var body: some View {
        let activeImage = displayImage
            ?? store.cachedDisplayImage(for: job.id)
            ?? store.cachedThumbnail(for: job.id)

        ZStack {
            if let activeImage {
                ZoomableImageView(image: activeImage, onSingleTap: onSingleTap)
                    .ignoresSafeArea()
            } else if isLoading {
                ProgressView()
            }

            if needsAuth {
                Button("Đăng nhập lại") {
                    let acc = store.account(id: job.route)
                    onDismiss()
                    store.signIn(expected: acc)
                }
                .buttonStyle(.borderedProminent)
            } else if loadError && activeImage == nil {
                VStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.largeTitle)
                        .foregroundColor(.secondary)
                    if let url = job.driveFileURL {
                        Link("Mở trên Drive", destination: url)
                            .font(.subheadline.weight(.semibold))
                    }
                }
            }
        }
        .task(id: job.id) {
            await loadInstantPhoto()
        }
    }

    private func loadInstantPhoto() async {
        needsAuth = false
        loadError = false

        // 0ms RAM hit -> no spinner, no blurry placeholder!
        if let instant = store.cachedDisplayImage(for: job.id) {
            displayImage = instant
            isLoading = false
            return
        }

        // Show cached thumbnail only while waiting on network (if not yet cached on disk).
        if let thumb = store.cachedThumbnail(for: job.id) {
            displayImage = thumb
        }
        isLoading = displayImage == nil

        do {
            let sharp = try await store.loadDisplayImage(for: job)
            displayImage = sharp
            isLoading = false
        } catch let err as MayError where err.code == .auth {
            needsAuth = true
            isLoading = false
        } catch {
            loadError = true
            isLoading = false
        }
    }
}

private struct LightboxVideoPage: View {
    @EnvironmentObject private var store: MayStore
    let job: PhotoJob
    let isActive: Bool
    let onDismiss: () -> Void

    @State private var player: AVPlayer? = nil
    @State private var tempFileURL: URL? = nil
    @State private var isLoading = false
    @State private var needsAuth = false
    @State private var loadError = ""

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let player {
                NativeVideoPlayerView(player: player)
                    .ignoresSafeArea()
            } else {
                if let thumb = store.cachedThumbnail(for: job.id) {
                    Image(uiImage: thumb)
                        .resizable()
                        .scaledToFit()
                        .opacity(0.6)
                }

                if isLoading {
                    VStack(spacing: 10) {
                        ProgressView()
                            .tint(.white)
                        Text("Đang tải video từ Drive…")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.white.opacity(0.85))
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 12)
                    .background(.ultraThinMaterial, in: Capsule())
                } else if needsAuth {
                    Button("Đăng nhập lại") {
                        let acc = store.account(id: job.route)
                        onDismiss()
                        store.signIn(expected: acc)
                    }
                    .buttonStyle(.borderedProminent)
                } else if !loadError.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "video.slash")
                            .font(.largeTitle)
                            .foregroundColor(.secondary)
                        Text(loadError)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Button("Thử lại") {
                            Task { await loadVideo() }
                        }
                        .buttonStyle(.bordered)
                    }
                } else {
                    Button {
                        Task { await loadVideo() }
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 28))
                            .foregroundColor(.white)
                            .frame(width: 68, height: 68)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .task(id: job.id) {
            if isActive && player == nil {
                await loadVideo()
            }
        }
        .onChange(of: isActive) { active in
            if !active {
                player?.pause()
            } else if player == nil && !isLoading {
                Task { await loadVideo() }
            }
        }
        .onDisappear {
            cleanupPlayer()
        }
    }

    private func loadVideo() async {
        guard !isLoading, player == nil else { return }
        isLoading = true
        needsAuth = false
        loadError = ""

        do {
            let prepared = try await store.prepareVideoPlaybackURL(for: job)
            if prepared.isTemporary {
                tempFileURL = prepared.url
            }
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
            try? AVAudioSession.sharedInstance().setActive(true)
            let avPlayer = AVPlayer(url: prepared.url)
            player = avPlayer
            if isActive {
                avPlayer.play()
            }
        } catch let err as MayError where err.code == .auth {
            needsAuth = true
        } catch {
            loadError = "Không tải được video."
        }
        isLoading = false
    }

    private func cleanupPlayer() {
        player?.pause()
        player = nil
        if let url = tempFileURL {
            try? FileManager.default.removeItem(at: url)
            tempFileURL = nil
        }
    }
}

private struct NativeVideoPlayerView: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = true
        vc.videoGravity = .resizeAspect
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}

private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    let onSingleTap: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onSingleTap: onSingleTap)
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.backgroundColor = .clear

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor)
        ])

        context.coordinator.imageView = imageView
        context.coordinator.scrollView = scrollView

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2

        let singleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)

        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        context.coordinator.onSingleTap = onSingleTap
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1.0, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?
        var onSingleTap: () -> Void

        init(onSingleTap: @escaping () -> Void) {
            self.onSingleTap = onSingleTap
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleSingleTap() {
            onSingleTap()
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(
                    width: scrollView.bounds.width / 2.6,
                    height: scrollView.bounds.height / 2.6
                )
                let rect = CGRect(
                    x: point.x - size.width / 2,
                    y: point.y - size.height / 2,
                    width: size.width,
                    height: size.height
                )
                scrollView.zoom(to: rect, animated: true)
            }
        }
    }
}
