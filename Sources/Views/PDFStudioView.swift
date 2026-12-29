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

// MARK: - Interactive CamScanner 4-Corner Adjuster + Live 2.4x Magnifier Loupe

private struct CornerAdjustSession: Identifiable {
    let id = UUID()
    let pageIndex: Int
    let rawImage: UIImage
    let initialQuad: DocumentQuad
    let shouldAutoDetect: Bool
}

private enum DragHandle: Equatable {
    case topLeft, topRight, bottomRight, bottomLeft
    case topEdge, rightEdge, bottomEdge, leftEdge

    var isCorner: Bool {
        switch self {
        case .topLeft, .topRight, .bottomRight, .bottomLeft: return true
        default: return false
        }
    }
}

private struct DocumentCornerAdjusterView: View {
    let session: CornerAdjustSession
    let onApply: (DocumentQuad) -> Void
    let onCancel: () -> Void

    @State private var quad: DocumentQuad
    @State private var activeHandle: DragHandle? = nil
    @State private var dragStartQuad: DocumentQuad? = nil
    @State private var dragStartNorm: CGPoint = .zero
    @State private var isDetecting = false
    @State private var statusBanner: String? = nil

    init(
        session: CornerAdjustSession,
        onApply: @escaping (DocumentQuad) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.session = session
        self.onApply = onApply
        self.onCancel = onCancel
        self._quad = State(initialValue: session.initialQuad)
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                // Top minimal header
                HStack {
                    Button("Hủy") { onCancel() }
                        .foregroundColor(.white)

                    Spacer()

                    Text("Căn 4 góc giấy")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)

                    Spacer()

                    Button("Xong") {
                        onApply(DocumentQuad.ordered(from: quad.points))
                    }
                    .font(.subheadline.weight(.bold))
                    .foregroundColor(MayTheme.accent)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                // Interactive Canvas
                GeometryReader { geo in
                    let canvasPad: CGFloat = 22
                    let usable = CGRect(
                        x: canvasPad,
                        y: canvasPad,
                        width: max(80, geo.size.width - canvasPad * 2),
                        height: max(80, geo.size.height - canvasPad * 2)
                    )
                    let imgRect = aspectFitRect(imageSize: session.rawImage.size, inside: usable)

                    ZStack(alignment: .topLeading) {
                        Image(uiImage: session.rawImage)
                            .resizable()
                            .frame(width: imgRect.width, height: imgRect.height)
                            .position(x: imgRect.midX, y: imgRect.midY)

                        // Dimmed mask outside the selected quadrilateral
                        QuadDimOverlay(quad: quad, imageRect: imgRect)
                            .fill(Color.black.opacity(0.48), style: FillStyle(eoFill: true))
                            .allowsHitTesting(false)

                        // Crisp blue border + subtle 3x3 guide grid while dragging
                        QuadStrokeOverlay(quad: quad, imageRect: imgRect, showGrid: activeHandle != nil)
                            .allowsHitTesting(false)

                        // Edge midpoint pills + 4 corner circular handles
                        handlesOverlay(in: imgRect)
                            .allowsHitTesting(false)

                        // Live 2.4x Magnifier Loupe when dragging any corner
                        if let corner = activeHandle, corner.isCorner {
                            let normPt = point(for: corner, in: quad)
                            let loupeSize: CGFloat = 114
                            let placeOnRight = normPt.x < 0.45 && normPt.y < 0.45
                            let loupeX: CGFloat = placeOnRight ? (geo.size.width - loupeSize / 2 - 14) : (loupeSize / 2 + 14)
                            let loupeY: CGFloat = loupeSize / 2 + 12

                            CornerMagnifierLoupe(
                                image: session.rawImage,
                                imageRect: imgRect,
                                focusPoint: normPt,
                                size: loupeSize,
                                zoom: 2.4
                            )
                            .position(x: loupeX, y: loupeY)
                            .allowsHitTesting(false)
                        }

                        if isDetecting {
                            HStack(spacing: 8) {
                                ProgressView().tint(.white).controlSize(.small)
                                Text("Đang tìm viền giấy…")
                                    .font(.caption.weight(.medium))
                                    .foregroundColor(.white)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .position(x: geo.size.width / 2, y: geo.size.height / 2)
                        }

                        if let statusBanner {
                            Text(statusBanner)
                                .font(.caption.weight(.medium))
                                .foregroundColor(.white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 7)
                                .background(Color.black.opacity(0.78), in: Capsule())
                                .position(x: geo.size.width / 2, y: geo.size.height - 20)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 0, coordinateSpace: .local)
                            .onChanged { value in
                                handleDragChanged(value: value, in: imgRect)
                            }
                            .onEnded { _ in
                                activeHandle = nil
                                dragStartQuad = nil
                            }
                    )
                }

                // Bottom quick bar
                HStack(spacing: 12) {
                    Button {
                        runAutoDetect(announceNotFound: true)
                    } label: {
                        Label("Tự tìm", systemImage: "sparkles")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .disabled(isDetecting)

                    Button {
                        withAnimation(.easeOut(duration: 0.16)) {
                            quad = .fullImage
                        }
                    } label: {
                        Label("Toàn ảnh", systemImage: "arrow.up.left.and.arrow.down.right")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button {
                        onApply(DocumentQuad.ordered(from: quad.points))
                    } label: {
                        Text("Cắt & nắn")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 9)
                            .background(MayTheme.accent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 14)
            }
        }
        .task {
            if session.shouldAutoDetect {
                runAutoDetect(announceNotFound: true)
            }
        }
    }

    private func aspectFitRect(imageSize: CGSize, inside container: CGRect) -> CGRect {
        guard imageSize.width > 1, imageSize.height > 1 else { return container }
        let scale = min(container.width / imageSize.width, container.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(
            x: container.midX - w / 2,
            y: container.midY - h / 2,
            width: w,
            height: h
        )
    }

    private func screenPoint(_ norm: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(x: rect.minX + norm.x * rect.width, y: rect.minY + norm.y * rect.height)
    }

    private func normalizedPoint(_ screen: CGPoint, in rect: CGRect) -> CGPoint {
        CGPoint(
            x: min(1, max(0, (screen.x - rect.minX) / max(1, rect.width))),
            y: min(1, max(0, (screen.y - rect.minY) / max(1, rect.height)))
        )
    }

    private func point(for handle: DragHandle, in q: DocumentQuad) -> CGPoint {
        switch handle {
        case .topLeft: return q.topLeft
        case .topRight: return q.topRight
        case .bottomRight: return q.bottomRight
        case .bottomLeft: return q.bottomLeft
        case .topEdge: return midpoint(q.topLeft, q.topRight)
        case .rightEdge: return midpoint(q.topRight, q.bottomRight)
        case .bottomEdge: return midpoint(q.bottomRight, q.bottomLeft)
        case .leftEdge: return midpoint(q.bottomLeft, q.topLeft)
        }
    }

    private func midpoint(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
        CGPoint(x: (a.x + b.x) * 0.5, y: (a.y + b.y) * 0.5)
    }

    @ViewBuilder
    private func handlesOverlay(in rect: CGRect) -> some View {
        let edges: [(DragHandle, CGPoint, CGPoint)] = [
            (.topEdge, quad.topLeft, quad.topRight),
            (.rightEdge, quad.topRight, quad.bottomRight),
            (.bottomEdge, quad.bottomRight, quad.bottomLeft),
            (.leftEdge, quad.bottomLeft, quad.topLeft)
        ]

        ForEach(Array(edges.enumerated()), id: \.offset) { _, item in
            let p1 = screenPoint(item.1, in: rect)
            let p2 = screenPoint(item.2, in: rect)
            let mid = midpoint(p1, p2)
            let angle = atan2(p2.y - p1.y, p2.x - p1.x)
            let isActive = activeHandle == item.0

            Capsule()
                .fill(isActive ? MayTheme.accent : Color.white)
                .frame(width: 24, height: 6)
                .overlay(Capsule().stroke(MayTheme.accent, lineWidth: 1.5))
                .rotationEffect(Angle(radians: Double(angle)))
                .position(mid)
        }

        let corners: [(DragHandle, CGPoint)] = [
            (.topLeft, quad.topLeft),
            (.topRight, quad.topRight),
            (.bottomRight, quad.bottomRight),
            (.bottomLeft, quad.bottomLeft)
        ]

        ForEach(Array(corners.enumerated()), id: \.offset) { _, item in
            let pt = screenPoint(item.1, in: rect)
            let isActive = activeHandle == item.0
            Circle()
                .fill(isActive ? MayTheme.accent : Color.white)
                .frame(width: isActive ? 24 : 20, height: isActive ? 24 : 20)
                .overlay(Circle().stroke(MayTheme.accent, lineWidth: 2.5))
                .shadow(color: Color.black.opacity(0.45), radius: 3, y: 1)
                .position(pt)
        }
    }

    private func handleDragChanged(value: DragGesture.Value, in rect: CGRect) {
        if activeHandle == nil {
            let start = value.startLocation
            let cornerTargets: [(DragHandle, CGPoint)] = [
                (.topLeft, screenPoint(quad.topLeft, in: rect)),
                (.topRight, screenPoint(quad.topRight, in: rect)),
                (.bottomRight, screenPoint(quad.bottomRight, in: rect)),
                (.bottomLeft, screenPoint(quad.bottomLeft, in: rect))
            ]
            if let nearestCorner = cornerTargets
                .map({ ($0.0, hypot($0.1.x - start.x, $0.1.y - start.y)) })
                .filter({ $0.1 <= 46 })
                .min(by: { $0.1 < $1.1 }) {
                activeHandle = nearestCorner.0
                dragStartQuad = quad
                dragStartNorm = normalizedPoint(start, in: rect)
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else {
                let edgeTargets: [(DragHandle, CGPoint)] = [
                    (.topEdge, screenPoint(midpoint(quad.topLeft, quad.topRight), in: rect)),
                    (.rightEdge, screenPoint(midpoint(quad.topRight, quad.bottomRight), in: rect)),
                    (.bottomEdge, screenPoint(midpoint(quad.bottomRight, quad.bottomLeft), in: rect)),
                    (.leftEdge, screenPoint(midpoint(quad.bottomLeft, quad.topLeft), in: rect))
                ]
                if let nearestEdge = edgeTargets
                    .map({ ($0.0, hypot($0.1.x - start.x, $0.1.y - start.y)) })
                    .filter({ $0.1 <= 38 })
                    .min(by: { $0.1 < $1.1 }) {
                    activeHandle = nearestEdge.0
                    dragStartQuad = quad
                    dragStartNorm = normalizedPoint(start, in: rect)
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                }
            }
        }

        guard let handle = activeHandle, let base = dragStartQuad else { return }
        let curNorm = normalizedPoint(value.location, in: rect)
        let dx = curNorm.x - dragStartNorm.x
        let dy = curNorm.y - dragStartNorm.y

        func moved(_ p: CGPoint) -> CGPoint {
            CGPoint(x: min(1, max(0, p.x + dx)), y: min(1, max(0, p.y + dy)))
        }

        var candidate = base
        switch handle {
        case .topLeft: candidate.topLeft = curNorm
        case .topRight: candidate.topRight = curNorm
        case .bottomRight: candidate.bottomRight = curNorm
        case .bottomLeft: candidate.bottomLeft = curNorm
        case .topEdge:
            candidate.topLeft = moved(base.topLeft)
            candidate.topRight = moved(base.topRight)
        case .rightEdge:
            candidate.topRight = moved(base.topRight)
            candidate.bottomRight = moved(base.bottomRight)
        case .bottomEdge:
            candidate.bottomRight = moved(base.bottomRight)
            candidate.bottomLeft = moved(base.bottomLeft)
        case .leftEdge:
            candidate.bottomLeft = moved(base.bottomLeft)
            candidate.topLeft = moved(base.topLeft)
        }

        if candidate.isStrictlyConvex && candidate.normalizedArea >= 0.04 {
            quad = candidate
        }
    }

    private func runAutoDetect(announceNotFound: Bool) {
        guard !isDetecting else { return }
        isDetecting = true
        let img = session.rawImage
        Task {
            let detected = await Task.detached(priority: .userInitiated) {
                DocumentScannerService.detectDocumentQuad(in: img)
            }.value
            isDetecting = false
            if let detected {
                withAnimation(.easeOut(duration: 0.22)) {
                    quad = detected
                }
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
            } else if announceNotFound {
                if quad.isFullImage {
                    withAnimation(.easeOut(duration: 0.18)) {
                        quad = .defaultInset
                    }
                }
                showBanner("Không thấy viền giấy rõ — kéo 4 góc thủ công.")
            }
        }
    }

    private func showBanner(_ text: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            statusBanner = text
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            withAnimation(.easeIn(duration: 0.2)) {
                if statusBanner == text {
                    statusBanner = nil
                }
            }
        }
    }
}

private struct QuadDimOverlay: Shape {
    let quad: DocumentQuad
    let imageRect: CGRect

    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.addRect(imageRect)
        let tl = CGPoint(x: imageRect.minX + quad.topLeft.x * imageRect.width, y: imageRect.minY + quad.topLeft.y * imageRect.height)
        let tr = CGPoint(x: imageRect.minX + quad.topRight.x * imageRect.width, y: imageRect.minY + quad.topRight.y * imageRect.height)
        let br = CGPoint(x: imageRect.minX + quad.bottomRight.x * imageRect.width, y: imageRect.minY + quad.bottomRight.y * imageRect.height)
        let bl = CGPoint(x: imageRect.minX + quad.bottomLeft.x * imageRect.width, y: imageRect.minY + quad.bottomLeft.y * imageRect.height)
        path.move(to: tl)
        path.addLine(to: tr)
        path.addLine(to: br)
        path.addLine(to: bl)
        path.closeSubpath()
        return path
    }
}

private struct QuadStrokeOverlay: View {
    let quad: DocumentQuad
    let imageRect: CGRect
    let showGrid: Bool

    private func pt(_ norm: CGPoint) -> CGPoint {
        CGPoint(x: imageRect.minX + norm.x * imageRect.width, y: imageRect.minY + norm.y * imageRect.height)
    }

    private func lerp(_ a: CGPoint, _ b: CGPoint, _ t: CGFloat) -> CGPoint {
        CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
    }

    var body: some View {
        let tl = pt(quad.topLeft)
        let tr = pt(quad.topRight)
        let br = pt(quad.bottomRight)
        let bl = pt(quad.bottomLeft)

        ZStack {
            if showGrid {
                Path { p in
                    for step in [CGFloat(1.0 / 3.0), CGFloat(2.0 / 3.0)] {
                        p.move(to: lerp(tl, tr, step))
                        p.addLine(to: lerp(bl, br, step))
                        p.move(to: lerp(tl, bl, step))
                        p.addLine(to: lerp(tr, br, step))
                    }
                }
                .stroke(Color.white.opacity(0.42), lineWidth: 0.8)
            }

            Path { p in
                p.move(to: tl)
                p.addLine(to: tr)
                p.addLine(to: br)
                p.addLine(to: bl)
                p.closeSubpath()
            }
            .stroke(MayTheme.accent, lineWidth: 2.2)
        }
    }
}

private struct CornerMagnifierLoupe: View {
    let image: UIImage
    let imageRect: CGRect
    let focusPoint: CGPoint
    let size: CGFloat
    let zoom: CGFloat

    var body: some View {
        let lw = imageRect.width * zoom
        let lh = imageRect.height * zoom

        ZStack {
            Color.black
            Image(uiImage: image)
                .resizable()
                .frame(width: lw, height: lh)
                .offset(
                    x: (0.5 - focusPoint.x) * lw,
                    y: (0.5 - focusPoint.y) * lh
                )

            // Precision crosshair right over exact corner pixel
            Path { p in
                p.move(to: CGPoint(x: size / 2 - 14, y: size / 2))
                p.addLine(to: CGPoint(x: size / 2 + 14, y: size / 2))
                p.move(to: CGPoint(x: size / 2, y: size / 2 - 14))
                p.addLine(to: CGPoint(x: size / 2, y: size / 2 + 14))
            }
            .stroke(MayTheme.accent, lineWidth: 1.6)

            Circle()
                .stroke(Color.white, lineWidth: 2.5)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .shadow(color: Color.black.opacity(0.55), radius: 8, y: 3)
    }
}

// MARK: - Studio Page Model

private struct ScanPageItem: Identifiable {
    let id = UUID()
    let rawImage: UIImage
    var cropQuad: DocumentQuad
    let alreadyCameraScanned: Bool
    var filter: ScanFilterMode
    var quarterTurns: Int = 0
    var preview: UIImage

    var hasCustomCrop: Bool {
        !cropQuad.isFullImage
    }
}

private enum StudioFullScreenModal: Identifiable {
    case documentScanner
    case cornerAdjust(CornerAdjustSession)

    var id: String {
        switch self {
        case .documentScanner: return "scanner"
        case .cornerAdjust(let s): return "corner-\(s.id.uuidString)"
        }
    }
}

private enum StudioSheetModal: Identifiable {
    case addPhotos
    case share(UUID, URL)

    var id: String {
        switch self {
        case .addPhotos: return "addPhotos"
        case .share(let uid, _): return "share-\(uid.uuidString)"
        }
    }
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
    @State private var activeFullScreen: StudioFullScreenModal? = nil
    @State private var activeSheet: StudioSheetModal? = nil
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
                        if isExporting {
                            ProgressView().controlSize(.small)
                        } else {
                            Menu {
                                Button {
                                    savePDFToDrive()
                                } label: {
                                    Label("Lưu thành PDF (\(pages.count) trang)", systemImage: "doc.richtext")
                                }

                                Button {
                                    saveImagesToDrive()
                                } label: {
                                    Label("Lưu ảnh đã xóa nền (\(pages.count) ảnh)", systemImage: "photo.on.rectangle.angled")
                                }
                            } label: {
                                Text("Lưu Drive")
                                    .fontWeight(.semibold)
                            }
                            .disabled(isProcessing)
                        }
                    }
                }
            }
            .fullScreenCover(item: $activeFullScreen) { modal in
                switch modal {
                case .documentScanner:
                    DocumentCameraScannerView(
                        onScanned: { scannedImages in
                            activeFullScreen = nil
                            appendScannedImages(scannedImages, fromCameraScanner: true)
                        },
                        onCancel: {
                            activeFullScreen = nil
                            if pages.isEmpty && seed.autoLaunchScanner && seed.initialJobs.isEmpty {
                                dismiss()
                            }
                        }
                    )
                    .ignoresSafeArea()

                case .cornerAdjust(let session):
                    DocumentCornerAdjusterView(
                        session: session,
                        onApply: { newQuad in
                            activeFullScreen = nil
                            applyQuad(newQuad, toIndex: session.pageIndex)
                        },
                        onCancel: {
                            activeFullScreen = nil
                        }
                    )
                }
            }
            .sheet(item: $activeSheet) { modal in
                switch modal {
                case .addPhotos:
                    PDFAddPhotoPicker { pickedImages in
                        activeSheet = nil
                        appendScannedImages(pickedImages, fromCameraScanner: false)
                    }

                case .share(_, let url):
                    ActivityShareSheet(items: [url]) {
                        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
                        activeSheet = nil
                    }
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
                    let maxW = max(120, geo.size.width - 28)
                    let maxH = max(120, geo.size.height - 24)
                    Image(uiImage: page.preview)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .shadow(color: Color.black.opacity(0.28), radius: 10, y: 4)
                        .frame(maxWidth: maxW, maxHeight: maxH)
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
                        activeFullScreen = .documentScanner
                    } label: {
                        Label("Quét máy ảnh", systemImage: "doc.viewfinder")
                            .font(.subheadline.weight(.semibold))
                    }
                    .buttonStyle(.borderedProminent)
                }

                Button {
                    activeSheet = .addPhotos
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

            // 2. Page Filmstrip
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
                if let page = currentPage {
                    toolButton(
                        icon: page.hasCustomCrop ? "viewfinder.circle.fill" : "crop",
                        title: "Căn góc",
                        active: page.hasCustomCrop
                    ) {
                        openCornerAdjusterForCurrentPage()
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
                            activeFullScreen = .documentScanner
                        } label: {
                            Label("Quét thêm bằng máy ảnh", systemImage: "doc.viewfinder")
                        }
                    }
                    Button {
                        activeSheet = .addPhotos
                    } label: {
                        Label("Chọn thêm ảnh từ iPhone", systemImage: "photo.on.rectangle")
                    }
                    if pages.contains(where: { !$0.alreadyCameraScanned }) {
                        Divider()
                        Button {
                            autoScanAllPages()
                        } label: {
                            Label("Tự động nhận diện tất cả", systemImage: "sparkles")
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
            try? await Task.sleep(nanoseconds: 380_000_000)
            activeFullScreen = .documentScanner
        }
    }

    private func appendScannedImages(_ images: [UIImage], fromCameraScanner: Bool) {
        guard !images.isEmpty else { return }
        isProcessing = true
        let total = images.count
        processingText = fromCameraScanner
            ? "Đang tăng cường \(total) trang…"
            : (total > 1 ? "Đang tự căn giấy & xóa nền 1 / \(total)…" : "Đang tự căn giấy & xóa nền…")

        let defaultFilter: ScanFilterMode = .magicColor
        Task {
            var built: [ScanPageItem] = []
            built.reserveCapacity(total)

            for (idx, img) in images.enumerated() {
                if !fromCameraScanner && total > 1 {
                    processingText = "Đang tự căn giấy & xóa nền \(idx + 1) / \(total)…"
                }
                let item: ScanPageItem = await Task.detached(priority: .userInitiated) {
                    let normalized = DocumentScannerService.normalizeUpright(img, maxEdge: 2200)
                    let detectedQuad: DocumentQuad
                    if fromCameraScanner {
                        detectedQuad = .fullImage
                    } else {
                        detectedQuad = DocumentScannerService.detectDocumentQuad(in: normalized) ?? .fullImage
                    }
                    let warped = DocumentScannerService.warpDocument(normalized, quad: detectedQuad)
                    let preview = DocumentScannerService.processPage(warped, filter: defaultFilter, quarterTurns: 0)
                    return ScanPageItem(
                        rawImage: normalized,
                        cropQuad: detectedQuad,
                        alreadyCameraScanned: fromCameraScanner,
                        filter: defaultFilter,
                        quarterTurns: 0,
                        preview: preview
                    )
                }.value
                built.append(item)
            }

            let insertStart = pages.count
            pages.append(contentsOf: built)
            selectedIndex = min(pages.count - 1, insertStart)
            isProcessing = false
            processingText = ""
        }
    }

    private func openCornerAdjusterForCurrentPage() {
        guard !pages.isEmpty, !isProcessing else { return }
        let idx = min(max(0, selectedIndex), pages.count - 1)
        let page = pages[idx]
        let shouldAuto = page.cropQuad.isFullImage && !page.alreadyCameraScanned
        let session = CornerAdjustSession(
            pageIndex: idx,
            rawImage: page.rawImage,
            initialQuad: page.cropQuad,
            shouldAutoDetect: shouldAuto
        )
        activeFullScreen = .cornerAdjust(session)
    }

    private func applyQuad(_ newQuad: DocumentQuad, toIndex idx: Int) {
        guard idx >= 0 && idx < pages.count else { return }
        let raw = pages[idx].rawImage
        let currentFilter = pages[idx].filter
        let nextFilter: ScanFilterMode = (!newQuad.isFullImage && currentFilter == .original) ? .magicColor : currentFilter
        let turns = pages[idx].quarterTurns

        isProcessing = true
        processingText = "Đang nắn thẳng tài liệu…"
        Task {
            let rendered: UIImage = await Task.detached(priority: .userInitiated) {
                let warped = DocumentScannerService.warpDocument(raw, quad: newQuad)
                return DocumentScannerService.processPage(warped, filter: nextFilter, quarterTurns: turns)
            }.value

            if idx < pages.count {
                pages[idx].cropQuad = newQuad
                pages[idx].filter = nextFilter
                pages[idx].preview = rendered
            }
            isProcessing = false
            processingText = ""
        }
    }

    private func applyFilter(_ mode: ScanFilterMode, toAll: Bool) {
        guard !pages.isEmpty, !isProcessing else { return }
        let targetIndices = toAll ? Array(pages.indices) : [min(max(0, selectedIndex), pages.count - 1)]
        let snapshots: [(Int, UIImage, DocumentQuad, Int)] = targetIndices.map { idx in
            (idx, pages[idx].rawImage, pages[idx].cropQuad, pages[idx].quarterTurns)
        }

        isProcessing = true
        processingText = toAll ? "Đang áp bộ lọc \(mode.label)…" : ""
        Task {
            let rendered: [(Int, UIImage)] = await Task.detached(priority: .userInitiated) {
                snapshots.map { idx, raw, quad, turns in
                    let base = DocumentScannerService.warpDocument(raw, quad: quad)
                    return (idx, DocumentScannerService.processPage(base, filter: mode, quarterTurns: turns))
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

    private func autoScanAllPages() {
        guard !pages.isEmpty, !isProcessing else { return }
        let targets = pages.indices.filter { !pages[$0].alreadyCameraScanned }
        guard !targets.isEmpty else { return }

        let snapshots: [(Int, UIImage, ScanFilterMode, Int)] = targets.map { idx in
            let p = pages[idx]
            let nextFilter: ScanFilterMode = (p.filter == .original) ? .magicColor : p.filter
            return (idx, p.rawImage, nextFilter, p.quarterTurns)
        }

        isProcessing = true
        processingText = "Đang nhận diện \(snapshots.count) trang…"
        Task {
            let results: [(Int, DocumentQuad, ScanFilterMode, UIImage)] = await Task.detached(priority: .userInitiated) {
                var out: [(Int, DocumentQuad, ScanFilterMode, UIImage)] = []
                for (idx, raw, filter, turns) in snapshots {
                    guard let quad = DocumentScannerService.detectDocumentQuad(in: raw) else {
                        continue
                    }
                    let warped = DocumentScannerService.warpDocument(raw, quad: quad)
                    let rendered = DocumentScannerService.processPage(warped, filter: filter, quarterTurns: turns)
                    out.append((idx, quad, filter, rendered))
                }
                return out
            }.value

            for (idx, quad, filter, rendered) in results where idx < pages.count {
                pages[idx].cropQuad = quad
                pages[idx].filter = filter
                pages[idx].preview = rendered
            }
            isProcessing = false
            processingText = ""
            showHint(results.isEmpty ? "Chưa thấy viền giấy rõ — bấm Căn góc để chỉnh tay." : "Đã nhận diện \(results.count) / \(snapshots.count) trang.")
        }
    }

    private func rotateCurrentPage() {
        guard !pages.isEmpty, !isProcessing else { return }
        let idx = min(max(0, selectedIndex), pages.count - 1)
        let nextTurns = (pages[idx].quarterTurns + 1) % 4
        let raw = pages[idx].rawImage
        let quad = pages[idx].cropQuad
        let filter = pages[idx].filter

        isProcessing = true
        Task {
            let rendered = await Task.detached(priority: .userInitiated) {
                let base = DocumentScannerService.warpDocument(raw, quad: quad)
                return DocumentScannerService.processPage(base, filter: filter, quarterTurns: nextTurns)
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

    private func saveImagesToDrive() {
        guard !pages.isEmpty, !isExporting else { return }
        isExporting = true
        let finalPages = pages.map(\.preview)
        let baseName = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetAlbum = seed.albumName

        Task {
            do {
                _ = try await store.enqueueScannedImages(finalPages, baseName: baseName, album: targetAlbum)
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
                    activeSheet = .share(UUID(), wrapped)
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
