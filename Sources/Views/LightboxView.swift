import AVFoundation
import AVKit
import PDFKit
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
    @State private var pagerRevision: Int = 0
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
            (showChrome && currentJob?.isVideo != true ? Color(.systemBackground) : Color.black)
                .ignoresSafeArea()
                .animation(.easeInOut(duration: 0.18), value: showChrome)

            // Native Apple Photos UIPageViewController pager (O(1) 3-page window, 16pt gap, locked 60fps!).
            LightboxPagerRepresentable(
                store: store,
                items: items,
                currentId: $currentId,
                revision: pagerRevision,
                onSingleTapPhoto: {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showChrome.toggle()
                    }
                },
                onRequestReauth: { job in
                    let acc = store.account(id: job.route)
                    dismiss()
                    store.signIn(expected: acc)
                }
            )
            .ignoresSafeArea()

            if showChrome {
                VStack(spacing: 0) {
                    topBar
                    Spacer()
                    bottomBar
                }
                .transition(.opacity)
            } else if currentJob?.isVideo == true {
                // Minimal top-center pill so AVPlayerViewController owns 100% edge-to-edge screen without corner overlap.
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
                            withAnimation(.easeInOut(duration: 0.18)) {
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
            if currentJob?.isVideo == true {
                showChrome = false
            }
        }
        .onChange(of: verticalSizeClass) { sizeClass in
            if sizeClass == .compact && currentJob?.isVideo == true {
                withAnimation(.easeInOut(duration: 0.18)) {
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
                pagerRevision += 1
            }
        }
        .confirmationDialog("Xóa mục này?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("Xóa", role: .destructive) {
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
                pagerRevision += 1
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
                        withAnimation(.easeInOut(duration: 0.18)) {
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
            } else if store.isUploading(job.id) {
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
                            store.notify("Chưa tải được tệp để chia sẻ.")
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
                    if let job = currentJob, job.isImage {
                        editingJob = job
                    }
                } label: {
                    Image(systemName: "pencil.tip.crop.circle")
                        .font(.system(size: 19))
                        .frame(width: 44, height: 36)
                        .opacity((currentJob?.isImage ?? false) ? 1.0 : 0.28)
                }
                .disabled(currentJob == nil || !(currentJob?.isImage ?? false))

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
                            if currentId != item.id {
                                currentId = item.id
                                pagerRevision += 1
                            }
                        } label: {
                            PhotoThumbnailView(job: item, cornerRadius: 3, showStatusMark: false)
                                .frame(width: 30, height: 34)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                                        .stroke(selected ? Color.primary : Color.clear, lineWidth: 1.5)
                                )
                                .scaleEffect(selected ? 1.08 : 0.88)
                                .opacity(selected ? 1.0 : 0.62)
                        }
                        .buttonStyle(.plain)
                        .id(item.id)
                    }
                }
                .padding(.horizontal, 16)
            }
            .frame(height: 38)
            .onChange(of: currentId) { newId in
                proxy.scrollTo(newId, anchor: .center)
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

// MARK: - Info Sheet

private struct PhotoInfoSheet: View {
    let job: PhotoJob
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                LabeledContent("Tệp", value: job.name)
                LabeledContent("Dung lượng", value: MayConstants.formatBytes(job.size))
                if job.isVideo, let dur = job.duration, dur > 0 {
                    LabeledContent("Thời lượng", value: MediaService.formatDuration(dur))
                }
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
        .presentationDetents([.height(320)])
    }
}

// MARK: - Native UIKit 60fps UIPageViewController Pager

private protocol LightboxItemPage: UIViewController {
    var jobId: String { get }
}

private struct LightboxPagerRepresentable: UIViewControllerRepresentable {
    let store: MayStore
    let items: [PhotoJob]
    @Binding var currentId: String
    let revision: Int
    let onSingleTapPhoto: () -> Void
    let onRequestReauth: (PhotoJob) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(
            store: store,
            items: items,
            currentId: $currentId,
            onSingleTapPhoto: onSingleTapPhoto,
            onRequestReauth: onRequestReauth
        )
    }

    func makeUIViewController(context: Context) -> UIPageViewController {
        let pager = UIPageViewController(
            transitionStyle: .scroll,
            navigationOrientation: .horizontal,
            options: [.interPageSpacing: 16]
        )
        pager.view.backgroundColor = .clear
        pager.dataSource = context.coordinator
        pager.delegate = context.coordinator
        context.coordinator.lastRevision = revision
        context.coordinator.lastAppliedId = currentId

        if let initialJob = items.first(where: { $0.id == currentId }) ?? items.first {
            let vc = context.coordinator.makePage(for: initialJob)
            pager.setViewControllers([vc], direction: .forward, animated: false)
        }
        return pager
    }

    func updateUIViewController(_ pager: UIPageViewController, context: Context) {
        let coord = context.coordinator
        coord.items = items
        coord.onSingleTapPhoto = onSingleTapPhoto
        coord.onRequestReauth = onRequestReauth

        // Only programmatically jump when filmstrip/delete/edit bumped revision (never interrupt interactive swipe!).
        guard revision != coord.lastRevision else { return }
        let oldIndex = items.firstIndex(where: { $0.id == coord.lastAppliedId }) ?? 0
        coord.lastRevision = revision
        coord.lastAppliedId = currentId

        guard let targetJob = items.first(where: { $0.id == currentId }) ?? items.first else { return }
        let newIndex = items.firstIndex(where: { $0.id == targetJob.id }) ?? 0
        let direction: UIPageViewController.NavigationDirection = newIndex >= oldIndex ? .forward : .reverse
        let vc = coord.makePage(for: targetJob)
        pager.setViewControllers([vc], direction: direction, animated: false)
    }

    @MainActor
    final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        let store: MayStore
        var items: [PhotoJob]
        @Binding var currentId: String
        var onSingleTapPhoto: () -> Void
        var onRequestReauth: (PhotoJob) -> Void
        var lastRevision: Int = -1
        var lastAppliedId: String = ""

        init(
            store: MayStore,
            items: [PhotoJob],
            currentId: Binding<String>,
            onSingleTapPhoto: @escaping () -> Void,
            onRequestReauth: @escaping (PhotoJob) -> Void
        ) {
            self.store = store
            self.items = items
            self._currentId = currentId
            self.onSingleTapPhoto = onSingleTapPhoto
            self.onRequestReauth = onRequestReauth
        }

        func makePage(for job: PhotoJob) -> UIViewController {
            if job.isVideo {
                return VideoPageViewController(job: job, store: store, onRequestReauth: onRequestReauth)
            }
            if job.isPDF {
                return PDFPageViewController(
                    job: job,
                    store: store,
                    onSingleTap: onSingleTapPhoto,
                    onRequestReauth: onRequestReauth
                )
            }
            return PhotoPageViewController(
                job: job,
                store: store,
                onSingleTap: onSingleTapPhoto,
                onRequestReauth: onRequestReauth
            )
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerBefore viewController: UIViewController
        ) -> UIViewController? {
            guard let page = viewController as? LightboxItemPage,
                  let idx = items.firstIndex(where: { $0.id == page.jobId }),
                  idx > 0 else { return nil }
            return makePage(for: items[idx - 1])
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            viewControllerAfter viewController: UIViewController
        ) -> UIViewController? {
            guard let page = viewController as? LightboxItemPage,
                  let idx = items.firstIndex(where: { $0.id == page.jobId }),
                  idx + 1 < items.count else { return nil }
            return makePage(for: items[idx + 1])
        }

        func pageViewController(
            _ pageViewController: UIPageViewController,
            didFinishAnimating finished: Bool,
            previousViewControllers: [UIViewController],
            transitionCompleted completed: Bool
        ) {
            guard completed,
                  let visible = pageViewController.viewControllers?.first as? LightboxItemPage else { return }
            lastAppliedId = visible.jobId
            if currentId != visible.jobId {
                currentId = visible.jobId
            }
        }
    }
}

// MARK: - Native UIKit Zoomable Photo Page (0ms RAM Frame-0!)

@MainActor
private final class PhotoPageViewController: UIViewController, UIScrollViewDelegate, LightboxItemPage {
    let job: PhotoJob
    var jobId: String { job.id }
    private let store: MayStore
    private let onSingleTap: () -> Void
    private let onRequestReauth: (PhotoJob) -> Void

    private let scrollView = UIScrollView()
    private let imageView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let reauthButton = UIButton(type: .system)
    private var loadTask: Task<Void, Never>?

    init(
        job: PhotoJob,
        store: MayStore,
        onSingleTap: @escaping () -> Void,
        onRequestReauth: @escaping (PhotoJob) -> Void
    ) {
        self.job = job
        self.store = store
        self.onSingleTap = onSingleTap
        self.onRequestReauth = onRequestReauth
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        scrollView.delegate = self
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 5.0
        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.bouncesZoom = true
        scrollView.backgroundColor = .clear
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(scrollView)

        imageView.contentMode = .scaleAspectFit
        imageView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(imageView)

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        var config = UIButton.Configuration.filled()
        config.title = "Đăng nhập lại"
        reauthButton.configuration = config
        reauthButton.isHidden = true
        reauthButton.translatesAutoresizingMaskIntoConstraints = false
        reauthButton.addTarget(self, action: #selector(handleReauth), for: .touchUpInside)
        view.addSubview(reauthButton)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            imageView.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            imageView.widthAnchor.constraint(equalTo: scrollView.frameLayoutGuide.widthAnchor),
            imageView.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            reauthButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            reauthButton.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap))
        singleTap.numberOfTapsRequired = 1
        singleTap.require(toFail: doubleTap)
        scrollView.addGestureRecognizer(doubleTap)
        scrollView.addGestureRecognizer(singleTap)

        // Frame 0 instant RAM hit (0.0 ms!).
        if let sharp = store.cachedDisplayImage(for: job.id) {
            imageView.image = sharp
            return
        }
        if let thumb = store.cachedThumbnail(for: job.id) {
            imageView.image = thumb
        } else {
            spinner.startAnimating()
        }

        loadTask = Task { [weak self] in
            guard let self else { return }
            do {
                let sharp = try await self.store.loadDisplayImage(for: self.job)
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.reauthButton.isHidden = true
                self.imageView.image = sharp
            } catch let err as MayError where err.code == .auth {
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.reauthButton.isHidden = false
            } catch {
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if scrollView.zoomScale > 1.01 {
            scrollView.setZoomScale(1.0, animated: false)
        }
    }

    deinit {
        loadTask?.cancel()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    @objc private func handleSingleTap() {
        onSingleTap()
    }

    @objc private func handleReauth() {
        onRequestReauth(job)
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        if scrollView.zoomScale > 1.05 {
            scrollView.setZoomScale(1.0, animated: true)
        } else {
            let point = recognizer.location(in: imageView)
            let size = CGSize(width: scrollView.bounds.width / 2.6, height: scrollView.bounds.height / 2.6)
            let rect = CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height)
            scrollView.zoom(to: rect, animated: true)
        }
    }
}

// MARK: - Native Edge-to-Edge Realtime Streaming Video Page

@MainActor
private final class VideoPageViewController: UIViewController, LightboxItemPage {
    let job: PhotoJob
    var jobId: String { job.id }
    private let store: MayStore
    private let onRequestReauth: (PhotoJob) -> Void

    private let playerVC = AVPlayerViewController()
    private let thumbView = UIImageView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private let reauthButton = UIButton(type: .system)

    private var player: AVPlayer?
    private var streamLoader: DriveVideoResourceLoader?
    private var tempURL: URL?
    private var statusObserver: NSKeyValueObservation?
    private var timeControlObserver: NSKeyValueObservation?
    private var prepareTask: Task<Void, Never>?
    private var hasPreparedStream = false

    init(job: PhotoJob, store: MayStore, onRequestReauth: @escaping (PhotoJob) -> Void) {
        self.job = job
        self.store = store
        self.onRequestReauth = onRequestReauth
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        thumbView.contentMode = .scaleAspectFit
        thumbView.image = store.cachedThumbnail(for: job.id)
        thumbView.alpha = 0.65
        thumbView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(thumbView)

        addChild(playerVC)
        playerVC.view.backgroundColor = .clear
        playerVC.showsPlaybackControls = true
        playerVC.videoGravity = .resizeAspect
        playerVC.view.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(playerVC.view)
        playerVC.didMove(toParent: self)

        spinner.color = .white
        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        var config = UIButton.Configuration.filled()
        config.title = "Đăng nhập lại"
        reauthButton.configuration = config
        reauthButton.isHidden = true
        reauthButton.translatesAutoresizingMaskIntoConstraints = false
        reauthButton.addTarget(self, action: #selector(handleReauth), for: .touchUpInside)
        view.addSubview(reauthButton)

        NSLayoutConstraint.activate([
            thumbView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            thumbView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            thumbView.topAnchor.constraint(equalTo: view.topAnchor),
            thumbView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            playerVC.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            playerVC.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            playerVC.view.topAnchor.constraint(equalTo: view.topAnchor),
            playerVC.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            reauthButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            reauthButton.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        prepareAndPlayIfNeeded()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        player?.pause()
    }

    deinit {
        prepareTask?.cancel()
        statusObserver?.invalidate()
        timeControlObserver?.invalidate()
        streamLoader?.invalidate()
        if let url = tempURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func prepareAndPlayIfNeeded() {
        if let existing = player {
            existing.play()
            return
        }
        guard !hasPreparedStream else { return }
        hasPreparedStream = true
        spinner.startAnimating()

        let currentJob = self.job
        prepareTask?.cancel()
        prepareTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
                try? AVAudioSession.sharedInstance().setActive(true)

                let prepared = try await self.store.makeRealtimeVideoPlayerItem(for: currentJob)
                guard !Task.isCancelled else {
                    prepared.loader?.invalidate()
                    if let url = prepared.tempURL {
                        try? FileManager.default.removeItem(at: url)
                    }
                    return
                }

                self.streamLoader = prepared.loader
                self.tempURL = prepared.tempURL

                let avPlayer = AVPlayer(playerItem: prepared.item)
                avPlayer.automaticallyWaitsToMinimizeStalling = true
                self.player = avPlayer
                self.playerVC.player = avPlayer

                self.statusObserver = prepared.item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if item.status == .failed {
                            self.spinner.stopAnimating()
                            self.hasPreparedStream = false
                        }
                    }
                }

                self.timeControlObserver = avPlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        if p.timeControlStatus == .playing {
                            self.spinner.stopAnimating()
                            self.thumbView.isHidden = true
                        } else if p.timeControlStatus == .waitingToPlayAtSpecifiedRate {
                            self.spinner.startAnimating()
                        } else {
                            self.spinner.stopAnimating()
                        }
                    }
                }

                // Let AVPlayer's stall-minimizer build a smooth buffer before starting (eliminates black flashes!).
                avPlayer.play()
            } catch let err as MayError where err.code == .auth {
                self.spinner.stopAnimating()
                self.reauthButton.isHidden = false
                self.hasPreparedStream = false
            } catch {
                self.spinner.stopAnimating()
                self.hasPreparedStream = false
            }
        }
    }

    @objc private func handleReauth() {
        onRequestReauth(job)
    }
}

// MARK: - Native PDFKit Continuous Document Viewer Page

@MainActor
private final class PDFPageViewController: UIViewController, LightboxItemPage {
    let job: PhotoJob
    var jobId: String { job.id }
    private let store: MayStore
    private let onSingleTap: () -> Void
    private let onRequestReauth: (PhotoJob) -> Void

    private let pdfView = PDFView()
    private let spinner = UIActivityIndicatorView(style: .medium)
    private let reauthButton = UIButton(type: .system)
    private var loadTask: Task<Void, Never>?

    init(
        job: PhotoJob,
        store: MayStore,
        onSingleTap: @escaping () -> Void,
        onRequestReauth: @escaping (PhotoJob) -> Void
    ) {
        self.job = job
        self.store = store
        self.onSingleTap = onSingleTap
        self.onRequestReauth = onRequestReauth
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground

        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.backgroundColor = .systemGroupedBackground
        pdfView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(pdfView)

        spinner.hidesWhenStopped = true
        spinner.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(spinner)

        var config = UIButton.Configuration.filled()
        config.title = "Đăng nhập lại"
        reauthButton.configuration = config
        reauthButton.isHidden = true
        reauthButton.translatesAutoresizingMaskIntoConstraints = false
        reauthButton.addTarget(self, action: #selector(handleReauth), for: .touchUpInside)
        view.addSubview(reauthButton)

        NSLayoutConstraint.activate([
            pdfView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pdfView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            pdfView.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 48),
            pdfView.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -60),

            spinner.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            spinner.centerYAnchor.constraint(equalTo: view.centerYAnchor),

            reauthButton.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            reauthButton.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap))
        tap.cancelsTouchesInView = false
        pdfView.addGestureRecognizer(tap)

        loadDocument()
    }

    private func loadDocument() {
        spinner.startAnimating()
        let currentJob = self.job
        loadTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let data = try await self.store.loadPDFData(for: currentJob)
                guard !Task.isCancelled else { return }
                let doc = await Task.detached(priority: .userInitiated) {
                    PDFDocument(data: data)
                }.value
                guard !Task.isCancelled else { return }
                self.pdfView.document = doc
                self.pdfView.autoScales = true
                self.spinner.stopAnimating()
            } catch let err as MayError where err.code == .auth {
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
                self.reauthButton.isHidden = false
            } catch {
                guard !Task.isCancelled else { return }
                self.spinner.stopAnimating()
            }
        }
    }

    deinit {
        loadTask?.cancel()
    }

    @objc private func handleTap() {
        onSingleTap()
    }

    @objc private func handleReauth() {
        onRequestReauth(job)
    }
}
