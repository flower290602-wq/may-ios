import PhotosUI
import SwiftUI
import UIKit
import VisionKit

// MARK: - Launch Payload

struct PDFStudioSeed: Identifiable {
    let id = UUID()
    let albumName: String
    let initialJobs: [PhotoJob]
    let initialScannedImages: [UIImage]
    let autoLaunchScanner: Bool

    init(
        albumName: String,
        initialJobs: [PhotoJob] = [],
        initialScannedImages: [UIImage] = [],
        autoLaunchScanner: Bool = false
    ) {
        self.albumName = albumName
        self.initialJobs = initialJobs
        self.initialScannedImages = initialScannedImages
        self.autoLaunchScanner = autoLaunchScanner
    }
}

// MARK: - Native Apple VisionKit Document Camera (CamScanner Engine)

struct DocumentCameraScannerView: UIViewControllerRepresentable {
    var onScanned: ([UIImage]) -> Void
    var onCancel: () -> Void

    static var isSupported: Bool {
        VNDocumentCameraViewController.isSupported
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onScanned: onScanned, onCancel: onCancel)
    }

    func makeUIViewController(context: Context) -> VNDocumentCameraViewController {
        let controller = VNDocumentCameraViewController()
        controller.delegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: VNDocumentCameraViewController, context: Context) {}

    final class Coordinator: NSObject, VNDocumentCameraViewControllerDelegate {
        private let onScanned: ([UIImage]) -> Void
        private let onCancel: () -> Void

        init(onScanned: @escaping ([UIImage]) -> Void, onCancel: @escaping () -> Void) {
            self.onScanned = onScanned
            self.onCancel = onCancel
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFinishWith scan: VNDocumentCameraScan
        ) {
            var images: [UIImage] = []
            images.reserveCapacity(scan.pageCount)
            for idx in 0..<scan.pageCount {
                images.append(scan.imageOfPage(at: idx))
            }
            controller.dismiss(animated: true) {
                self.onScanned(images)
            }
        }

        func documentCameraViewControllerDidCancel(_ controller: VNDocumentCameraViewController) {
            controller.dismiss(animated: true) {
                self.onCancel()
            }
        }

        func documentCameraViewController(
            _ controller: VNDocumentCameraViewController,
            didFailWithError error: Error
        ) {
            controller.dismiss(animated: true) {
                self.onCancel()
            }
        }
    }
}

// MARK: - Lightweight Image-Only Picker for Adding Pages to PDF

private struct PDFAddPhotoPicker: UIViewControllerRepresentable {
    var onPicked: ([UIImage]) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPicked: onPicked)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        private let onPicked: ([UIImage]) -> Void

        init(onPicked: @escaping ([UIImage]) -> Void) {
            self.onPicked = onPicked
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard !results.isEmpty else { return }

            let group = DispatchGroup()
            let lock = NSLock()
            var collected: [(Int, UIImage)] = []

            for (index, result) in results.enumerated() {
                let provider = result.itemProvider
                guard provider.canLoadObject(ofClass: UIImage.self) else { continue }
                group.enter()
                provider.loadObject(ofClass: UIImage.self) { object, _ in
                    if let img = object as? UIImage {
                        lock.lock()
                        collected.append((index, img))
                        lock.unlock()
                    }
                    group.leave()
                }
            }

            group.notify(queue: .main) {
                let ordered = collected.sorted { $0.0 < $1.0 }.map { $0.1 }
                if !ordered.isEmpty {
                    self.onPicked(ordered)
                }
            }
        }
    }
}

// MARK: - Studio Page Model

private struct ScanPageItem: Identifiable {
    let id = UUID()
    let rawImage: UIImage
    var warpedImage: UIImage?
    let alreadyCameraScanned: Bool
    var useAutoScan: Bool
    var filter: ScanFilterMode
    var quarterTurns: Int = 0
    var preview: UIImage

    var activeBaseImage: UIImage {
        if useAutoScan, let warpedImage {
            return warpedImage
        }
        return rawImage
    }
}

private struct PDFSharePayload: Identifiable {
    let id = UUID()
    let url: URL
}

// MARK: - Minimal Apple-Style CamScanner & PDF Studio

struct PDFStudioView: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    let seed: PDFStudioSeed

    @State private var pages: [ScanPageItem] = []
    @State private var selectedIndex: Int = 0
    @State private var fileName: String = DocumentScannerService.defaultPDFFileName()
    @State private var pageLayout: PDFPageLayout = .a4
    @State private var isLoadingInitial = false
    @State private var isProcessing = false
    @State private var processingText = ""
    @State private var isExporting = false
    @State private var showDocumentScanner = false
    @State private var showPhotoAdder = false
    @State private var sharePayload: PDFSharePayload? = nil
    @State private var inlineHint: String? = nil
    @State private var didBootstrap = false

    private var currentPage: ScanPageItem? {
        guard !pages.isEmpty else { return nil }
        return pages[min(max(0, selectedIndex), pages.count - 1)]
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                fileControlBar

                Divider()

                previewStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !pages.isEmpty {
                    Divider()
                    bottomControls
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle(pages.isEmpty ? "Quét PDF" : "PDF · \(pages.count) trang")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                        .disabled(isExporting)
                }

                if !pages.isEmpty {
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button {
                            exportForSharing()
                        } label: {
                            Image(systemName: "square.and.arrow.up")
                                .font(.system(size: 16, weight: .medium))
                        }
                        .disabled(isExporting || isProcessing)
                    }

                    ToolbarItem(placement: .confirmationAction) {
                        Button {
                            savePDFToDrive()
                        } label: {
                            if isExporting {
                                ProgressView().controlSize(.small)
                            } else {
                                Text("Lưu Drive")
                                    .fontWeight(.semibold)
                            }
                        }
                        .disabled(isExporting || isProcessing)
                    }
                }
            }
            .fullScreenCover(isPresented: $showDocumentScanner) {
                DocumentCameraScannerView(
                    onScanned: { scannedImages in
                        showDocumentScanner = false
                        appendScannedImages(scannedImages, fromCameraScanner: true)
                    },
                    onCancel: {
                        showDocumentScanner = false
                        if pages.isEmpty && seed.autoLaunchScanner && seed.initialJobs.isEmpty {
                            dismiss()
                        }
                    }
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $showPhotoAdder) {
                PDFAddPhotoPicker { pickedImages in
                    appendScannedImages(pickedImages, fromCameraScanner: false)
                }
            }
            .sheet(item: $sharePayload) { payload in
                ActivityShareSheet(items: [payload.url]) {
                    try? FileManager.default.removeItem(at: payload.url.deletingLastPathComponent())
                    sharePayload = nil
                }
            }
            .task {
                guard !didBootstrap else { return }
                didBootstrap = true
                await bootstrapSeed()
            }
        }
    }

    // MARK: - Top Compact File Name & Layout Bar

    private var fileControlBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "doc.richtext")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(MayTheme.accent)
                TextField("Tên tệp PDF", text: $fileName)
                    .font(.subheadline.weight(.medium))
                    .submitLabel(.done)
                Text(".pdf")
                    .font(.caption.weight(.medium))
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            Picker("", selection: $pageLayout) {
                ForEach(PDFPageLayout.allCases) { layout in
                    Text(layout.label).tag(layout)
                }
            }
            .pickerStyle(.segmented)
            .frame(width: 132)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color(.systemBackground))
    }

    // MARK: - Center Page Preview Stage

    private var previewStage: some View {
        ZStack {
            if isLoadingInitial {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(processingText.isEmpty ? "Đang tải ảnh…" : processingText)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            } else if let page = currentPage {
                GeometryReader { geo in
                    let maxW = max(120, geo.size.width - 32)
                    let maxH = max(120, geo.size.height - 28)
                    Image(uiImage: page.preview)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: maxW, maxHeight: maxH)
                        .background(Color.white)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .shadow(color: Color.black.opacity(0.14), radius: 10, y: 4)
                        .frame(width: geo.size.width, height: geo.size.height)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 36)
                        .onEnded { value in
                            guard pages.count > 1 else { return }
                            if value.translation.width < -40, selectedIndex + 1 < pages.count {
                                withAnimation(.easeOut(duration: 0.16)) { selectedIndex += 1 }
                            } else if value.translation.width > 40, selectedIndex > 0 {
                                withAnimation(.easeOut(duration: 0.16)) { selectedIndex -= 1 }
                            }
                        }
                )
            } else {
                emptyStage
            }

            if isProcessing {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(processingText.isEmpty ? "Đang xử lý…" : processingText)
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: Color.black.opacity(0.12), radius: 8, y: 2)
            }

            if let hint = inlineHint {
                VStack {
                    Spacer()
                    Text(hint)
                        .font(.caption.weight(.medium))
                        .foregroundColor(.primary)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(color: Color.black.opacity(0.10), radius: 6, y: 2)
                        .padding(.bottom, 12)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
    }

    private var emptyStage: some View {
        VStack(spacing: 16) {
            Image(systemName: "doc.viewfinder")
                .font(.system(size: 46, weight: .light))
                .foregroundColor(.secondary)

            Text("Quét hoặc chọn ảnh thành PDF")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.secondary)

            HStack(spacing: 12) {
                if DocumentCameraScannerView.isSupported {
                    Button {
                        showDocumentScanner = true
                    } label: {
                        Label("Quét máy ảnh", systemImage: "doc.viewfinder")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    showPhotoAdder = true
                } label: {
                    Label("Chọn ảnh", systemImage: "photo.on.rectangle")
                        .font(.subheadline.weight(.semibold))
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(24)
    }

    // MARK: - Bottom Filters, Tools & Thumbnail Filmstrip

    private var bottomControls: some View {
        VStack(spacing: 10) {
            // 1. CamScanner Filter Presets
            if let page = currentPage {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(ScanFilterMode.allCases) { mode in
                            let selected = page.filter == mode
                            Button {
                                applyFilter(mode, toAll: false)
                            } label: {
                                Text(mode.label)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundColor(selected ? .white : .primary)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .background(
                                        selected ? MayTheme.accent : Color(.secondarySystemFill),
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                        }

                        if pages.count > 1 {
                            Button {
                                applyFilter(page.filter, toAll: true)
                            } label: {
                                Text("Áp tất cả")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(MayTheme.accent)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(MayTheme.accent.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            // 2. Page Filmstrip + Quick Reorder
            if pages.count > 1 {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(Array(pages.enumerated()), id: \.element.id) { idx, item in
                                Button {
                                    withAnimation(.easeOut(duration: 0.15)) {
                                        selectedIndex = idx
                                    }
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        Image(uiImage: item.preview)
                                            .resizable()
                                            .scaledToFill()
                                            .frame(width: 44, height: 56)
                                            .clipped()
                                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                                        Text("\(idx + 1)")
                                            .font(.system(size: 10, weight: .bold).monospacedDigit())
                                            .foregroundColor(.white)
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Color.black.opacity(0.65), in: Capsule())
                                            .padding(3)
                                    }
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .stroke(idx == selectedIndex ? MayTheme.accent : Color.clear, lineWidth: 2)
                                    )
                                }
                                .buttonStyle(.plain)
                                .id(item.id)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                    .onChange(of: selectedIndex) { newIdx in
                        if newIdx >= 0 && newIdx < pages.count {
                            withAnimation(.easeOut(duration: 0.18)) {
                                proxy.scrollTo(pages[newIdx].id, anchor: .center)
                            }
                        }
                    }
                }
            }

            // 3. Minimal Action Bar
            HStack(spacing: 0) {
                if let page = currentPage, !page.alreadyCameraScanned {
                    toolButton(
                        icon: page.useAutoScan ? "viewfinder.circle.fill" : "viewfinder",
                        title: "Tự căn",
                        active: page.useAutoScan
                    ) {
                        toggleAutoScanCurrentPage()
                    }
                }

                toolButton(icon: "rotate.right", title: "Xoay") {
                    rotateCurrentPage()
                }

                if pages.count > 1 {
                    toolButton(icon: "arrow.left", title: "Lên", disabled: selectedIndex == 0) {
                        moveCurrentPage(delta: -1)
                    }
                    toolButton(icon: "arrow.right", title: "Xuống", disabled: selectedIndex >= pages.count - 1) {
                        moveCurrentPage(delta: 1)
                    }
                }

                Menu {
                    if DocumentCameraScannerView.isSupported {
                        Button {
                            showDocumentScanner = true
                        } label: {
                            Label("Quét thêm bằng máy ảnh", systemImage: "doc.viewfinder")
                        }
                    }
                    Button {
                        showPhotoAdder = true
                    } label: {
                        Label("Chọn thêm ảnh từ iPhone", systemImage: "photo.on.rectangle")
                    }
                    if pages.contains(where: { !$0.alreadyCameraScanned && !$0.useAutoScan }) {
                        Divider()
                        Button {
                            autoScanAllPages()
                        } label: {
                            Label("Tự động scan tất cả ảnh", systemImage: "sparkles")
                        }
                    }
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "plus.circle")
                            .font(.system(size: 19, weight: .medium))
                        Text("Thêm")
                            .font(.caption2.weight(.medium))
                    }
                    .foregroundColor(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 4)
                }

                toolButton(icon: "trash", title: "Xóa", destructive: true) {
                    deleteCurrentPage()
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 6)
        }
        .padding(.top, 10)
        .background(Color(.systemBackground))
    }

    private func toolButton(
        icon: String,
        title: String,
        active: Bool = false,
        destructive: Bool = false,
        disabled: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 19, weight: .medium))
                Text(title)
                    .font(.caption2.weight(.medium))
            }
            .foregroundColor(
                disabled ? Color(.tertiaryLabel) :
                destructive ? MayTheme.danger :
                active ? MayTheme.accent : .primary
            )
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
        }
        .buttonStyle(.plain)
        .disabled(disabled || isProcessing || isExporting)
    }

    // MARK: - Actions & Background Processing

    private func showHint(_ text: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            inlineHint = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            withAnimation(.easeIn(duration: 0.2)) {
                if inlineHint == text {
                    inlineHint = nil
                }
            }
        }
    }

    private func bootstrapSeed() async {
        if !seed.initialScannedImages.isEmpty {
            appendScannedImages(seed.initialScannedImages, fromCameraScanner: true)
            return
        }

        if !seed.initialJobs.isEmpty {
            let imageJobs = seed.initialJobs.filter { $0.isImage }
            guard !imageJobs.isEmpty else {
                showHint("Chọn ít nhất 1 ảnh để tạo PDF.")
                return
            }
            isLoadingInitial = true
            processingText = "Đang chuẩn bị \(imageJobs.count) ảnh…"
            var loaded: [UIImage] = []
            for (idx, job) in imageJobs.enumerated() {
                if imageJobs.count > 1 {
                    processingText = "Đang chuẩn bị \(idx + 1) / \(imageJobs.count)…"
                }
                if let img = try? await store.loadEditableImage(for: job) {
                    loaded.append(img)
                }
            }
            isLoadingInitial = false
            processingText = ""
            if loaded.isEmpty {
                showHint("Không tải được ảnh đã chọn.")
            } else {
                appendScannedImages(loaded, fromCameraScanner: false)
            }
            return
        }

        if seed.autoLaunchScanner && DocumentCameraScannerView.isSupported {
            // Wait for parent fullScreenCover presentation animation to finish before presenting camera scanner.
            try? await Task.sleep(nanoseconds: 380_000_000)
            showDocumentScanner = true
        }
    }

    private func appendScannedImages(_ images: [UIImage], fromCameraScanner: Bool) {
        guard !images.isEmpty else { return }
        isProcessing = true
        processingText = fromCameraScanner ? "Đang làm nét tài liệu…" : "Đang thêm \(images.count) trang…"

        let defaultFilter: ScanFilterMode = fromCameraScanner ? .magicColor : .original
        Task {
            let built: [ScanPageItem] = await Task.detached(priority: .userInitiated) {
                images.map { img in
                    let normalized = DocumentScannerService.normalizeUpright(img, maxEdge: 2200)
                    let preview = DocumentScannerService.processPage(normalized, filter: defaultFilter, quarterTurns: 0)
                    return ScanPageItem(
                        rawImage: normalized,
                        warpedImage: nil,
                        alreadyCameraScanned: fromCameraScanner,
                        useAutoScan: fromCameraScanner,
                        filter: defaultFilter,
                        quarterTurns: 0,
                        preview: preview
                    )
                }
            }.value

            let insertStart = pages.count
            pages.append(contentsOf: built)
            selectedIndex = min(pages.count - 1, insertStart)
            isProcessing = false
            processingText = ""
        }
    }

    private func applyFilter(_ mode: ScanFilterMode, toAll: Bool) {
        guard !pages.isEmpty, !isProcessing else { return }
        let targetIndices = toAll ? Array(pages.indices) : [min(max(0, selectedIndex), pages.count - 1)]
        let snapshots: [(Int, UIImage, Int)] = targetIndices.map { idx in
            (idx, pages[idx].activeBaseImage, pages[idx].quarterTurns)
        }

        isProcessing = true
        processingText = toAll ? "Đang áp bộ lọc \(mode.label)…" : ""
        Task {
            let rendered: [(Int, UIImage)] = await Task.detached(priority: .userInitiated) {
                snapshots.map { idx, base, turns in
                    (idx, DocumentScannerService.processPage(base, filter: mode, quarterTurns: turns))
                }
            }.value

            for (idx, img) in rendered where idx < pages.count {
                pages[idx].filter = mode
                pages[idx].preview = img
            }
            isProcessing = false
            processingText = ""
        }
    }

    private func toggleAutoScanCurrentPage() {
        guard !pages.isEmpty, !isProcessing else { return }
        let idx = min(max(0, selectedIndex), pages.count - 1)
        let current = pages[idx]

        if current.useAutoScan {
            // Revert to uncropped original image.
            let base = current.rawImage
            let filter = current.filter
            let turns = current.quarterTurns
            isProcessing = true
            Task {
                let rendered = await Task.detached(priority: .userInitiated) {
                    DocumentScannerService.processPage(base, filter: filter, quarterTurns: turns)
                }.value
                if idx < pages.count {
                    pages[idx].useAutoScan = false
                    pages[idx].preview = rendered
                }
                isProcessing = false
            }
            return
        }

        // Run Apple Vision ML document detection + perspective correction.
        let raw = current.rawImage
        let existingWarp = current.warpedImage
        let nextFilter: ScanFilterMode = (current.filter == .original) ? .magicColor : current.filter
        let turns = current.quarterTurns

        isProcessing = true
        processingText = "Đang nhận diện tài liệu…"
        Task {
            let result: (UIImage?, UIImage?) = await Task.detached(priority: .userInitiated) {
                let warped = existingWarp ?? DocumentScannerService.autoDetectAndWarpDocument(in: raw)
                guard let warped else { return (nil, nil) }
                let processed = DocumentScannerService.processPage(warped, filter: nextFilter, quarterTurns: turns)
                return (warped, processed)
            }.value

            isProcessing = false
            processingText = ""
            if let warped = result.0, let processed = result.1, idx < pages.count {
                pages[idx].warpedImage = warped
                pages[idx].useAutoScan = true
                pages[idx].filter = nextFilter
                pages[idx].preview = processed
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                showHint("Không thấy viền giấy rõ trong ảnh này.")
            }
        }
    }

    private func autoScanAllPages() {
        guard !pages.isEmpty, !isProcessing else { return }
        let targets = pages.indices.filter { !pages[$0].alreadyCameraScanned && !pages[$0].useAutoScan }
        guard !targets.isEmpty else { return }

        let snapshots: [(Int, UIImage, UIImage?, ScanFilterMode, Int)] = targets.map { idx in
            let p = pages[idx]
            let nextFilter: ScanFilterMode = (p.filter == .original) ? .magicColor : p.filter
            return (idx, p.rawImage, p.warpedImage, nextFilter, p.quarterTurns)
        }

        isProcessing = true
        processingText = "Đang tự căn \(snapshots.count) trang…"
        Task {
            let results: [(Int, UIImage, ScanFilterMode, UIImage)] = await Task.detached(priority: .userInitiated) {
                var out: [(Int, UIImage, ScanFilterMode, UIImage)] = []
                for (idx, raw, cachedWarp, filter, turns) in snapshots {
                    guard let warped = cachedWarp ?? DocumentScannerService.autoDetectAndWarpDocument(in: raw) else {
                        continue
                    }
                    let rendered = DocumentScannerService.processPage(warped, filter: filter, quarterTurns: turns)
                    out.append((idx, warped, filter, rendered))
                }
                return out
            }.value

            for (idx, warped, filter, rendered) in results where idx < pages.count {
                pages[idx].warpedImage = warped
                pages[idx].useAutoScan = true
                pages[idx].filter = filter
                pages[idx].preview = rendered
            }
            isProcessing = false
            processingText = ""
            showHint(results.isEmpty ? "Không nhận diện được viền giấy." : "Đã tự căn \(results.count) / \(snapshots.count) trang.")
        }
    }

    private func rotateCurrentPage() {
        guard !pages.isEmpty, !isProcessing else { return }
        let idx = min(max(0, selectedIndex), pages.count - 1)
        let nextTurns = (pages[idx].quarterTurns + 1) % 4
        let base = pages[idx].activeBaseImage
        let filter = pages[idx].filter

        isProcessing = true
        Task {
            let rendered = await Task.detached(priority: .userInitiated) {
                DocumentScannerService.processPage(base, filter: filter, quarterTurns: nextTurns)
            }.value
            if idx < pages.count {
                pages[idx].quarterTurns = nextTurns
                pages[idx].preview = rendered
            }
            isProcessing = false
        }
    }

    private func moveCurrentPage(delta: Int) {
        let from = min(max(0, selectedIndex), pages.count - 1)
        let to = from + delta
        guard to >= 0 && to < pages.count else { return }
        withAnimation(.easeOut(duration: 0.18)) {
            pages.swapAt(from, to)
            selectedIndex = to
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    private func deleteCurrentPage() {
        guard !pages.isEmpty else { return }
        let idx = min(max(0, selectedIndex), pages.count - 1)
        withAnimation(.easeOut(duration: 0.16)) {
            pages.remove(at: idx)
            selectedIndex = max(0, min(selectedIndex, pages.count - 1))
        }
    }

    private func normalizedOutputName() -> String {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmed.isEmpty ? DocumentScannerService.defaultPDFFileName() : trimmed
        return base.lowercased().hasSuffix(".pdf") ? base : "\(base).pdf"
    }

    private func savePDFToDrive() {
        guard !pages.isEmpty, !isExporting else { return }
        isExporting = true
        let finalPages = pages.map(\.preview)
        let layout = pageLayout
        let outputName = normalizedOutputName()
        let targetAlbum = seed.albumName

        Task {
            do {
                let pdfURL = try await Task.detached(priority: .userInitiated) {
                    try DocumentScannerService.renderPDF(pages: finalPages, layout: layout, title: outputName)
                }.value
                _ = try await store.enqueueGeneratedPDF(tempURL: pdfURL, fileName: outputName, album: targetAlbum)
                isExporting = false
                dismiss()
            } catch {
                isExporting = false
                showHint(error.localizedDescription)
            }
        }
    }

    private func exportForSharing() {
        guard !pages.isEmpty, !isExporting else { return }
        isExporting = true
        let finalPages = pages.map(\.preview)
        let layout = pageLayout
        let outputName = normalizedOutputName()

        Task {
            do {
                let pdfURL = try await Task.detached(priority: .userInitiated) {
                    try DocumentScannerService.renderPDF(pages: finalPages, layout: layout, title: outputName)
                }.value
                let wrapped = LocalStore.shared.makeTemporaryCopyForSharing(from: pdfURL, name: outputName)
                try? FileManager.default.removeItem(at: pdfURL)
                isExporting = false
                if let wrapped {
                    sharePayload = PDFSharePayload(url: wrapped)
                } else {
                    showHint("Không xuất được tệp để chia sẻ.")
                }
            } catch {
                isExporting = false
                showHint(error.localizedDescription)
            }
        }
    }
}
