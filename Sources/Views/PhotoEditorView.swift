import CoreImage
import SwiftUI
import UIKit

// MARK: - Markup Models

private enum EditorMode: String, CaseIterable {
    case markup = "Đánh dấu"
    case crop = "Cắt · Xoay"
    case light = "Ánh sáng"

    var icon: String {
        switch self {
        case .markup: return "pencil.tip"
        case .crop: return "crop.rotate"
        case .light: return "sun.max"
        }
    }
}

private enum MarkupTool: String, CaseIterable {
    case pen = "Bút"
    case arrow = "Mũi tên"
    case oval = "Khoanh"
    case rect = "Khung"
    case note = "Ghi chú"

    var icon: String {
        switch self {
        case .pen: return "scribble.variable"
        case .arrow: return "arrow.up.right"
        case .oval: return "circle"
        case .rect: return "rectangle"
        case .note: return "textformat"
        }
    }
}

private enum MarkupColor: String, CaseIterable, Equatable, Sendable {
    case red
    case yellow
    case green
    case blue
    case white

    var swiftUI: Color {
        switch self {
        case .red: return Color(red: 1.0, green: 59 / 255, blue: 48 / 255)
        case .yellow: return Color(red: 1.0, green: 204 / 255, blue: 0 / 255)
        case .green: return Color(red: 52 / 255, green: 199 / 255, blue: 89 / 255)
        case .blue: return Color(red: 10 / 255, green: 132 / 255, blue: 1.0)
        case .white: return .white
        }
    }

    var uiColor: UIColor {
        switch self {
        case .red: return UIColor(red: 1.0, green: 59 / 255, blue: 48 / 255, alpha: 1.0)
        case .yellow: return UIColor(red: 1.0, green: 204 / 255, blue: 0 / 255, alpha: 1.0)
        case .green: return UIColor(red: 52 / 255, green: 199 / 255, blue: 89 / 255, alpha: 1.0)
        case .blue: return UIColor(red: 10 / 255, green: 132 / 255, blue: 1.0, alpha: 1.0)
        case .white: return .white
        }
    }
}

private enum StrokeWeight: Int, CaseIterable {
    case thin = 0
    case medium = 1
    case thick = 2

    var label: String {
        switch self {
        case .thin: return "Mảnh"
        case .medium: return "Vừa"
        case .thick: return "Đậm"
        }
    }

    /// Relative to the image's short edge for resolution-independent rendering.
    var factor: CGFloat {
        switch self {
        case .thin: return 0.0055
        case .medium: return 0.0095
        case .thick: return 0.0145
        }
    }
}

private enum CropAspect: String, CaseIterable {
    case free = "Tự do"
    case ratio4x3 = "4:3"
    case square = "1:1"
    case ratio16x9 = "16:9"

    var ratio: CGFloat? {
        switch self {
        case .free: return nil
        case .ratio4x3: return 4.0 / 3.0
        case .square: return 1.0
        case .ratio16x9: return 16.0 / 9.0
        }
    }
}

private struct MarkupStroke: Identifiable, Equatable, Sendable {
    let id: UUID
    let tool: String // "pen", "arrow", "oval", "rect"
    var points: [CGPoint] // normalized [0...1]
    let color: MarkupColor
    let widthFactor: CGFloat
}

private struct TextNote: Identifiable, Equatable, Sendable {
    let id: UUID
    var text: String
    var position: CGPoint // normalized center [0...1]
    var color: MarkupColor
}

private struct MarkupSnapshot: Equatable {
    var strokes: [MarkupStroke]
    var notes: [TextNote]
}

private struct NoteDraft: Identifiable {
    let id = UUID()
    let editingNoteId: UUID?
    let normalizedPosition: CGPoint
    var text: String
    var color: MarkupColor
}

// MARK: - Off-main-thread Image Rendering Engine

private enum PhotoRenderEngine {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Normalizes EXIF orientation to `.up` once so crop/rotate/markup coordinates are always exact.
    static func normalizeOrientation(_ image: UIImage) -> UIImage {
        if image.imageOrientation == .up, image.scale == 1.0 {
            return image
        }
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        guard pixelSize.width > 1, pixelSize.height > 1 else { return image }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: pixelSize))
        }
    }

    static func makePreview(_ image: UIImage, maxEdge: CGFloat = 1500) -> UIImage {
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        let longest = max(w, h)
        guard longest > maxEdge else { return image }
        let ratio = maxEdge / longest
        let target = CGSize(width: round(w * ratio), height: round(h * ratio))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    static func rotate90Clockwise(_ image: UIImage) -> UIImage {
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        let newSize = CGSize(width: h, height: w)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        return UIGraphicsImageRenderer(size: newSize, format: format).image { ctx in
            ctx.cgContext.translateBy(x: newSize.width / 2, y: newSize.height / 2)
            ctx.cgContext.rotate(by: .pi / 2)
            image.draw(in: CGRect(x: -w / 2, y: -h / 2, width: w, height: h))
        }
    }

    static func crop(_ image: UIImage, normalizedRect: CGRect) -> UIImage {
        let w = image.size.width * image.scale
        let h = image.size.height * image.scale
        let cropPx = CGRect(
            x: max(0, min(w - 2, round(normalizedRect.minX * w))),
            y: max(0, min(h - 2, round(normalizedRect.minY * h))),
            width: max(2, round(normalizedRect.width * w)),
            height: max(2, round(normalizedRect.height * h))
        )
        let clampedW = min(cropPx.width, w - cropPx.minX)
        let clampedH = min(cropPx.height, h - cropPx.minY)
        guard clampedW > 10, clampedH > 10 else { return image }

        if let cg = image.cgImage,
           let cropped = cg.cropping(to: CGRect(x: cropPx.minX, y: cropPx.minY, width: clampedW, height: clampedH)) {
            return UIImage(cgImage: cropped, scale: 1.0, orientation: .up)
        }
        return image
    }

    static func renderFinal(
        image: UIImage,
        brightness: Double,
        contrast: Double,
        strokes: [MarkupStroke],
        notes: [TextNote]
    ) -> UIImage {
        var base = image

        // 1. Apply brightness / contrast via CoreImage only when adjusted.
        if abs(brightness) > 0.005 || abs(contrast - 1.0) > 0.005,
           let ciInput = CIImage(image: base),
           let filter = CIFilter(name: "CIColorControls") {
            filter.setValue(ciInput, forKey: kCIInputImageKey)
            filter.setValue(brightness * 0.75, forKey: kCIInputBrightnessKey)
            filter.setValue(contrast, forKey: kCIInputContrastKey)
            if let output = filter.outputImage,
               let cg = ciContext.createCGImage(output, from: ciInput.extent) {
                base = UIImage(cgImage: cg, scale: 1.0, orientation: .up)
            }
        }

        guard !strokes.isEmpty || !notes.isEmpty else {
            return base
        }

        let pixelSize = CGSize(width: base.size.width * base.scale, height: base.size.height * base.scale)
        let shortEdge = min(pixelSize.width, pixelSize.height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true

        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { ctx in
            base.draw(in: CGRect(origin: .zero, size: pixelSize))
            let cg = ctx.cgContext

            // 2. Render vector strokes cleanly at full image resolution.
            for stroke in strokes {
                drawStroke(stroke, in: cg, canvasSize: pixelSize, shortEdge: shortEdge)
            }

            // 3. Render high-contrast construction text notes cleanly at full resolution.
            for note in notes {
                drawNote(note, in: cg, canvasSize: pixelSize, shortEdge: shortEdge)
            }
        }
    }

    private static func drawStroke(_ stroke: MarkupStroke, in cg: CGContext, canvasSize: CGSize, shortEdge: CGFloat) {
        guard !stroke.points.isEmpty else { return }
        let lw = max(2.0, shortEdge * stroke.widthFactor)
        cg.saveGState()
        cg.setStrokeColor(stroke.color.uiColor.cgColor)
        cg.setFillColor(stroke.color.uiColor.cgColor)
        cg.setLineWidth(lw)
        cg.setLineCap(.round)
        cg.setLineJoin(.round)
        cg.setShadow(offset: CGSize(width: 0, height: max(1, lw * 0.15)), blur: max(2, lw * 0.4), color: UIColor.black.withAlphaComponent(0.45).cgColor)

        let pts = stroke.points.map { CGPoint(x: $0.x * canvasSize.width, y: $0.y * canvasSize.height) }

        switch stroke.tool {
        case "pen":
            if pts.count == 1 {
                cg.fillEllipse(in: CGRect(x: pts[0].x - lw / 2, y: pts[0].y - lw / 2, width: lw, height: lw))
            } else {
                let path = UIBezierPath()
                path.move(to: pts[0])
                for i in 1..<pts.count {
                    let prev = pts[i - 1]
                    let curr = pts[i]
                    let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
                    path.addQuadCurve(to: mid, controlPoint: prev)
                }
                if let last = pts.last {
                    path.addLine(to: last)
                }
                cg.addPath(path.cgPath)
                cg.strokePath()
            }

        case "arrow":
            guard let start = pts.first, let end = pts.last else { break }
            let dx = end.x - start.x
            let dy = end.y - start.y
            let dist = hypot(dx, dy)
            guard dist > 2 else { break }
            let angle = atan2(dy, dx)
            let headLen = min(dist * 0.45, max(lw * 3.8, shortEdge * 0.036))
            let headAngle: CGFloat = .pi / 6.2
            let shaftEnd = CGPoint(
                x: end.x - cos(angle) * headLen * 0.65,
                y: end.y - sin(angle) * headLen * 0.65
            )
            cg.move(to: start)
            cg.addLine(to: shaftEnd)
            cg.strokePath()

            let p1 = CGPoint(x: end.x - headLen * cos(angle - headAngle), y: end.y - headLen * sin(angle - headAngle))
            let p2 = CGPoint(x: end.x - headLen * cos(angle + headAngle), y: end.y - headLen * sin(angle + headAngle))
            cg.move(to: end)
            cg.addLine(to: p1)
            cg.addLine(to: p2)
            cg.closePath()
            cg.fillPath()

        case "oval":
            guard let start = pts.first, let end = pts.last else { break }
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            cg.strokeEllipse(in: rect)

        case "rect":
            guard let start = pts.first, let end = pts.last else { break }
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            let path = UIBezierPath(roundedRect: rect, cornerRadius: max(4, lw * 0.8))
            cg.addPath(path.cgPath)
            cg.strokePath()

        default:
            break
        }
        cg.restoreGState()
    }

    private static func drawNote(_ note: TextNote, in cg: CGContext, canvasSize: CGSize, shortEdge: CGFloat) {
        let trimmed = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let font = UIFont.systemFont(ofSize: max(18, shortEdge * 0.032), weight: .bold)
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        para.lineBreakMode = .byWordWrapping

        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.white,
            .paragraphStyle: para
        ]

        let maxW = canvasSize.width * 0.72
        let textRect = (trimmed as NSString).boundingRect(
            with: CGSize(width: maxW, height: canvasSize.height * 0.4),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: attrs,
            context: nil
        )
        let padH = shortEdge * 0.022
        let padV = shortEdge * 0.013
        let boxW = ceil(textRect.width) + padH * 2
        let boxH = ceil(textRect.height) + padV * 2

        let cx = note.position.x * canvasSize.width
        let cy = note.position.y * canvasSize.height
        let boxX = max(8, min(canvasSize.width - boxW - 8, cx - boxW / 2))
        let boxY = max(8, min(canvasSize.height - boxH - 8, cy - boxH / 2))
        let boxRect = CGRect(x: boxX, y: boxY, width: boxW, height: boxH)

        cg.saveGState()
        let corner = max(8, shortEdge * 0.016)
        let bgPath = UIBezierPath(roundedRect: boxRect, cornerRadius: corner)
        UIColor.black.withAlphaComponent(0.74).setFill()
        bgPath.fill()

        note.color.uiColor.setStroke()
        bgPath.lineWidth = max(2, shortEdge * 0.004)
        bgPath.stroke()

        // Left accent stripe inside the note pill for instant visual clarity.
        let textDrawRect = CGRect(
            x: boxX + padH,
            y: boxY + padV,
            width: ceil(textRect.width) + 2,
            height: ceil(textRect.height) + 2
        )
        (trimmed as NSString).draw(in: textDrawRect, withAttributes: attrs)
        cg.restoreGState()
    }
}

// MARK: - Main Photo Editor View

struct PhotoEditorView: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    let sourceJob: PhotoJob
    var onSaved: ((PhotoJob, Bool) -> Void)? = nil

    @State private var originalImage: UIImage? = nil
    @State private var workingImage: UIImage? = nil
    @State private var previewImage: UIImage? = nil
    @State private var loadError: String = ""

    @State private var mode: EditorMode = .markup
    @State private var tool: MarkupTool = .pen
    @State private var color: MarkupColor = .red
    @State private var weight: StrokeWeight = .medium

    @State private var strokes: [MarkupStroke] = []
    @State private var notes: [TextNote] = []
    @State private var activeStroke: MarkupStroke? = nil
    @State private var undoStack: [MarkupSnapshot] = []
    @State private var redoStack: [MarkupSnapshot] = []

    @State private var brightness: Double = 0.0
    @State private var contrast: Double = 1.0
    @State private var cropRect: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1)
    @State private var cropAspect: CropAspect = .free
    @State private var hasGeometryChange: Bool = false

    @State private var noteDraft: NoteDraft? = nil
    @State private var draggingNoteId: UUID? = nil
    @State private var draggingNoteOrigin: CGPoint? = nil

    @State private var showSaveChoice = false
    @State private var isSaving = false

    private var hasAnyEdits: Bool {
        !strokes.isEmpty
            || !notes.isEmpty
            || hasGeometryChange
            || abs(brightness) > 0.005
            || abs(contrast - 1.0) > 0.005
            || isCropModified
    }

    private var isCropModified: Bool {
        abs(cropRect.minX) > 0.004
            || abs(cropRect.minY) > 0.004
            || abs(cropRect.width - 1.0) > 0.004
            || abs(cropRect.height - 1.0) > 0.004
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 8)

                canvasStage
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                bottomToolbar
                    .padding(.top, 10)
                    .padding(.bottom, 10)
                    .background(Color(white: 0.08))
            }

            if isSaving {
                Color.black.opacity(0.55)
                    .ignoresSafeArea()
                VStack(spacing: 12) {
                    ProgressView()
                        .tint(.white)
                    Text("Đang lưu ảnh…")
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 18)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            }
        }
        .preferredColorScheme(.dark)
        .task {
            await loadSource()
        }
        .sheet(item: $noteDraft) { draft in
            NoteInputSheet(
                initialText: draft.text,
                initialColor: draft.color,
                isEditing: draft.editingNoteId != nil,
                onSave: { newText, newColor in
                    commitNote(draft: draft, text: newText, color: newColor)
                },
                onDelete: draft.editingNoteId == nil ? nil : {
                    if let targetId = draft.editingNoteId {
                        pushUndo()
                        notes.removeAll { $0.id == targetId }
                    }
                }
            )
        }
        .confirmationDialog("Lưu ảnh đã chỉnh sửa", isPresented: $showSaveChoice, titleVisibility: .visible) {
            Button("Lưu thành ảnh mới") {
                performSave(replaceOriginal: false)
            }
            Button("Thay thế ảnh gốc", role: .destructive) {
                performSave(replaceOriginal: true)
            }
            Button("Hủy", role: .cancel) {}
        } message: {
            Text("Chọn giữ cả ảnh gốc hoặc thay trực tiếp bằng bản đã đánh dấu.")
        }
    }

    // MARK: Top Bar

    private var topBar: some View {
        HStack {
            Button("Hủy") {
                dismiss()
            }
            .font(.subheadline.weight(.medium))
            .foregroundColor(.white.opacity(0.85))
            .disabled(isSaving)

            Spacer()

            if mode == .markup {
                HStack(spacing: 14) {
                    Button {
                        undo()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(undoStack.isEmpty ? .white.opacity(0.28) : .white)
                    }
                    .disabled(undoStack.isEmpty)

                    Button {
                        redo()
                    } label: {
                        Image(systemName: "arrow.uturn.forward")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundColor(redoStack.isEmpty ? .white.opacity(0.28) : .white)
                    }
                    .disabled(redoStack.isEmpty)

                    if !strokes.isEmpty || !notes.isEmpty {
                        Button {
                            pushUndo()
                            strokes.removeAll()
                            notes.removeAll()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundColor(.white.opacity(0.75))
                        }
                    }
                }
            }

            Spacer()

            Button("Lưu") {
                if mode == .crop && isCropModified {
                    applyCropNow {
                        showSaveChoice = true
                    }
                } else {
                    showSaveChoice = true
                }
            }
            .font(.subheadline.weight(.bold))
            .foregroundColor(hasAnyEdits ? Color(red: 1.0, green: 204 / 255, blue: 0) : .white.opacity(0.35))
            .disabled(!hasAnyEdits || previewImage == nil || isSaving)
        }
    }

    // MARK: Center Stage (Image + Vector Canvas + Draggable Notes + Crop Box)

    private var canvasStage: some View {
        GeometryReader { geo in
            ZStack {
                if let img = previewImage {
                    let fitted = fittedSize(for: img.size, in: CGSize(width: max(40, geo.size.width - 16), height: max(40, geo.size.height - 16)))

                    ZStack {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .brightness(brightness * 0.65)
                            .contrast(contrast)

                        // Vector strokes layer (60fps Canvas)
                        Canvas { context, size in
                            let shortEdge = min(size.width, size.height)
                            for stroke in strokes {
                                drawCanvasStroke(stroke, in: &context, size: size, shortEdge: shortEdge)
                            }
                            if let active = activeStroke {
                                drawCanvasStroke(active, in: &context, size: size, shortEdge: shortEdge)
                            }
                        }
                        .allowsHitTesting(false)

                        // Drawing / Tap-to-Note Gesture Surface (underneath notes so dragging/tapping notes wins hit-testing)
                        if mode == .markup {
                            Color.clear
                                .contentShape(Rectangle())
                                .gesture(markupGesture(in: fitted))
                        }

                        // Interactive construction text notes
                        ForEach(notes) { note in
                            notePillView(note, in: fitted)
                        }

                        // Interactive 4-corner Crop Overlay
                        if mode == .crop {
                            CropOverlayView(cropRect: $cropRect, aspect: cropAspect, canvasSize: fitted)
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .clipped()
                } else if !loadError.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.title2)
                            .foregroundColor(.secondary)
                        Text(loadError)
                            .font(.subheadline)
                            .foregroundColor(.secondary)
                    }
                } else {
                    ProgressView()
                        .tint(.white)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func notePillView(_ note: TextNote, in size: CGSize) -> some View {
        let shortEdge = min(size.width, size.height)
        let fontSize = max(12, shortEdge * 0.032)
        let pos = CGPoint(x: note.position.x * size.width, y: note.position.y * size.height)

        return Text(note.text)
            .font(.system(size: fontSize, weight: .bold))
            .foregroundColor(.white)
            .multilineTextAlignment(.center)
            .padding(.horizontal, max(8, shortEdge * 0.022))
            .padding(.vertical, max(5, shortEdge * 0.013))
            .background(Color.black.opacity(0.74), in: RoundedRectangle(cornerRadius: max(6, shortEdge * 0.016), style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: max(6, shortEdge * 0.016), style: .continuous)
                    .stroke(note.color.swiftUI, lineWidth: max(1.5, shortEdge * 0.004))
            )
            .frame(maxWidth: size.width * 0.76)
            .position(pos)
            .allowsHitTesting(mode == .markup)
            .onTapGesture {
                noteDraft = NoteDraft(
                    editingNoteId: note.id,
                    normalizedPosition: note.position,
                    text: note.text,
                    color: note.color
                )
            }
            .gesture(
                DragGesture(minimumDistance: 3)
                    .onChanged { value in
                        if draggingNoteId != note.id {
                            pushUndo()
                            draggingNoteId = note.id
                            draggingNoteOrigin = note.position
                        }
                        guard let origin = draggingNoteOrigin,
                              let idx = notes.firstIndex(where: { $0.id == note.id }) else { return }
                        let nx = max(0.06, min(0.94, origin.x + value.translation.width / max(1, size.width)))
                        let ny = max(0.05, min(0.95, origin.y + value.translation.height / max(1, size.height)))
                        notes[idx].position = CGPoint(x: nx, y: ny)
                    }
                    .onEnded { _ in
                        draggingNoteId = nil
                        draggingNoteOrigin = nil
                    }
            )
    }

    private func markupGesture(in size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                let pt = CGPoint(
                    x: max(0, min(1, value.location.x / max(1, size.width))),
                    y: max(0, min(1, value.location.y / max(1, size.height)))
                )
                if tool == .note {
                    return
                }
                if activeStroke == nil {
                    let kind: String
                    switch tool {
                    case .pen: kind = "pen"
                    case .arrow: kind = "arrow"
                    case .oval: kind = "oval"
                    case .rect: kind = "rect"
                    case .note: kind = "pen"
                    }
                    activeStroke = MarkupStroke(
                        id: UUID(),
                        tool: kind,
                        points: [pt],
                        color: color,
                        widthFactor: weight.factor
                    )
                } else {
                    if tool == .pen {
                        if let last = activeStroke?.points.last {
                            let d = hypot(pt.x - last.x, pt.y - last.y)
                            if d > 0.003 {
                                activeStroke?.points.append(pt)
                            }
                        }
                    } else {
                        if activeStroke?.points.count == 1 {
                            activeStroke?.points.append(pt)
                        } else {
                            activeStroke?.points[1] = pt
                        }
                    }
                }
            }
            .onEnded { value in
                let pt = CGPoint(
                    x: max(0.1, min(0.9, value.location.x / max(1, size.width))),
                    y: max(0.08, min(0.92, value.location.y / max(1, size.height)))
                )
                if tool == .note {
                    noteDraft = NoteDraft(editingNoteId: nil, normalizedPosition: pt, text: "", color: color)
                    return
                }
                if let finished = activeStroke {
                    pushUndo()
                    strokes.append(finished)
                    activeStroke = nil
                }
            }
    }

    private func drawCanvasStroke(_ stroke: MarkupStroke, in context: inout GraphicsContext, size: CGSize, shortEdge: CGFloat) {
        guard !stroke.points.isEmpty else { return }
        let lw = max(2.0, shortEdge * stroke.widthFactor)
        let pts = stroke.points.map { CGPoint(x: $0.x * size.width, y: $0.y * size.height) }
        let style = StrokeStyle(lineWidth: lw, lineCap: .round, lineJoin: .round)

        switch stroke.tool {
        case "pen":
            if pts.count == 1 {
                let dot = Path(ellipseIn: CGRect(x: pts[0].x - lw / 2, y: pts[0].y - lw / 2, width: lw, height: lw))
                context.fill(dot, with: .color(stroke.color.swiftUI))
            } else {
                var path = Path()
                path.move(to: pts[0])
                for i in 1..<pts.count {
                    let prev = pts[i - 1]
                    let curr = pts[i]
                    let mid = CGPoint(x: (prev.x + curr.x) / 2, y: (prev.y + curr.y) / 2)
                    path.addQuadCurve(to: mid, control: prev)
                }
                if let last = pts.last {
                    path.addLine(to: last)
                }
                context.stroke(path, with: .color(stroke.color.swiftUI), style: style)
            }

        case "arrow":
            guard let start = pts.first, let end = pts.last else { return }
            let dx = end.x - start.x
            let dy = end.y - start.y
            let dist = hypot(dx, dy)
            guard dist > 2 else { return }
            let angle = atan2(dy, dx)
            let headLen = min(dist * 0.45, max(lw * 3.8, shortEdge * 0.036))
            let headAngle: CGFloat = .pi / 6.2
            let shaftEnd = CGPoint(
                x: end.x - cos(angle) * headLen * 0.65,
                y: end.y - sin(angle) * headLen * 0.65
            )
            var shaft = Path()
            shaft.move(to: start)
            shaft.addLine(to: shaftEnd)
            context.stroke(shaft, with: .color(stroke.color.swiftUI), style: style)

            var head = Path()
            head.move(to: end)
            head.addLine(to: CGPoint(x: end.x - headLen * cos(angle - headAngle), y: end.y - headLen * sin(angle - headAngle)))
            head.addLine(to: CGPoint(x: end.x - headLen * cos(angle + headAngle), y: end.y - headLen * sin(angle + headAngle)))
            head.closeSubpath()
            context.fill(head, with: .color(stroke.color.swiftUI))

        case "oval":
            guard let start = pts.first, let end = pts.last else { return }
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            context.stroke(Path(ellipseIn: rect), with: .color(stroke.color.swiftUI), style: style)

        case "rect":
            guard let start = pts.first, let end = pts.last else { return }
            let rect = CGRect(
                x: min(start.x, end.x),
                y: min(start.y, end.y),
                width: abs(end.x - start.x),
                height: abs(end.y - start.y)
            )
            context.stroke(Path(roundedRect: rect, cornerRadius: max(4, lw * 0.8)), with: .color(stroke.color.swiftUI), style: style)

        default:
            break
        }
    }

    // MARK: Bottom Toolbars

    private var bottomToolbar: some View {
        VStack(spacing: 12) {
            switch mode {
            case .markup:
                markupControls
            case .crop:
                cropControls
            case .light:
                lightControls
            }

            // Ultra-clean 3-mode switcher
            HStack(spacing: 0) {
                ForEach(EditorMode.allCases, id: \.self) { item in
                    let active = mode == item
                    Button {
                        if mode == .crop && item != .crop && isCropModified {
                            applyCropNow {
                                mode = item
                            }
                        } else {
                            mode = item
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: item.icon)
                                .font(.system(size: 13, weight: .semibold))
                            Text(item.rawValue)
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundColor(active ? .white : .white.opacity(0.55))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(active ? Color.white.opacity(0.14) : Color.clear, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
    }

    private var markupControls: some View {
        VStack(spacing: 10) {
            // Color palette + Stroke thickness
            HStack(spacing: 12) {
                HStack(spacing: 10) {
                    ForEach(MarkupColor.allCases, id: \.self) { c in
                        Button {
                            color = c
                        } label: {
                            Circle()
                                .fill(c.swiftUI)
                                .frame(width: 24, height: 24)
                                .overlay(
                                    Circle()
                                        .stroke(Color.white, lineWidth: color == c ? 2.5 : 0.6)
                                        .padding(color == c ? -3 : 0)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }

                Spacer()

                if tool != .note {
                    HStack(spacing: 4) {
                        ForEach(StrokeWeight.allCases, id: \.self) { w in
                            Button {
                                weight = w
                            } label: {
                                Text(w.label)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundColor(weight == w ? .black : .white.opacity(0.8))
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(weight == w ? Color.white : Color.white.opacity(0.12), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Button {
                        noteDraft = NoteDraft(
                            editingNoteId: nil,
                            normalizedPosition: CGPoint(x: 0.5, y: 0.5),
                            text: "",
                            color: color
                        )
                    } label: {
                        Label("Thêm ghi chú", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color(red: 1.0, green: 204 / 255, blue: 0), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 16)

            // 5 Drawing / Note Tools
            HStack(spacing: 6) {
                ForEach(MarkupTool.allCases, id: \.self) { t in
                    let active = tool == t
                    Button {
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        tool = t
                        if t == .note && notes.isEmpty {
                            noteDraft = NoteDraft(
                                editingNoteId: nil,
                                normalizedPosition: CGPoint(x: 0.5, y: 0.45),
                                text: "",
                                color: color
                            )
                        }
                    } label: {
                        VStack(spacing: 4) {
                            Image(systemName: t.icon)
                                .font(.system(size: 16, weight: .semibold))
                            Text(t.rawValue)
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundColor(active ? Color(red: 1.0, green: 204 / 255, blue: 0) : .white.opacity(0.75))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(active ? Color.white.opacity(0.12) : Color.clear, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
        }
    }

    private var cropControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                ForEach(CropAspect.allCases, id: \.self) { aspect in
                    let active = cropAspect == aspect
                    Button {
                        cropAspect = aspect
                        applyAspectToCropRect(aspect)
                    } label: {
                        Text(aspect.rawValue)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(active ? .black : .white)
                            .padding(.horizontal, 11)
                            .padding(.vertical, 6)
                            .background(active ? Color.white : Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            HStack(spacing: 12) {
                Button {
                    rotate90Now()
                } label: {
                    Label("Xoay 90°", systemImage: "rotate.right")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Color.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)

                if isCropModified {
                    Button {
                        applyCropNow(completion: nil)
                    } label: {
                        Label("Áp dụng cắt", systemImage: "checkmark")
                            .font(.caption.weight(.semibold))
                            .foregroundColor(.black)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color(red: 1.0, green: 204 / 255, blue: 0), in: Capsule())
                    }
                    .buttonStyle(.plain)
                }

                if hasGeometryChange || isCropModified {
                    Button("Đặt lại") {
                        resetGeometry()
                    }
                    .font(.caption.weight(.medium))
                    .foregroundColor(.white.opacity(0.75))
                }
            }
        }
        .padding(.horizontal, 14)
    }

    private var lightControls: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "sun.max")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 20)
                Text("Sáng")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 68, alignment: .leading)
                Slider(value: $brightness, in: -0.35...0.35)
                    .tint(Color(red: 1.0, green: 204 / 255, blue: 0))
            }

            HStack(spacing: 12) {
                Image(systemName: "circle.lefthalf.filled")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
                    .frame(width: 20)
                Text("Tương phản")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.8))
                    .frame(width: 68, alignment: .leading)
                Slider(value: $contrast, in: 0.65...1.45)
                    .tint(Color(red: 1.0, green: 204 / 255, blue: 0))
            }

            if abs(brightness) > 0.005 || abs(contrast - 1.0) > 0.005 {
                Button("Đặt lại ánh sáng") {
                    brightness = 0.0
                    contrast = 1.0
                }
                .font(.caption.weight(.medium))
                .foregroundColor(.white.opacity(0.75))
            }
        }
        .padding(.horizontal, 18)
    }

    // MARK: Actions & Geometry Helpers

    private func loadSource() async {
        do {
            let loaded = try await store.loadEditableImage(for: sourceJob)
            let pair: (UIImage, UIImage) = await Task.detached(priority: .userInitiated) {
                let norm = PhotoRenderEngine.normalizeOrientation(loaded)
                let prev = PhotoRenderEngine.makePreview(norm)
                return (norm, prev)
            }.value
            originalImage = pair.0
            workingImage = pair.0
            previewImage = pair.1
        } catch {
            loadError = "Không tải được ảnh để chỉnh sửa."
        }
    }

    private func pushUndo() {
        undoStack.append(MarkupSnapshot(strokes: strokes, notes: notes))
        if undoStack.count > 40 {
            undoStack.removeFirst()
        }
        redoStack.removeAll()
    }

    private func undo() {
        guard let prev = undoStack.popLast() else { return }
        redoStack.append(MarkupSnapshot(strokes: strokes, notes: notes))
        strokes = prev.strokes
        notes = prev.notes
    }

    private func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(MarkupSnapshot(strokes: strokes, notes: notes))
        strokes = next.strokes
        notes = next.notes
    }

    private func commitNote(draft: NoteDraft, text: String, color: MarkupColor) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        pushUndo()
        if let editId = draft.editingNoteId, let idx = notes.firstIndex(where: { $0.id == editId }) {
            notes[idx].text = trimmed
            notes[idx].color = color
        } else {
            notes.append(TextNote(id: UUID(), text: trimmed, position: draft.normalizedPosition, color: color))
        }
    }

    private func rotate90Now() {
        guard let current = workingImage else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        Task {
            let pair: (UIImage, UIImage) = await Task.detached(priority: .userInitiated) {
                let rotated = PhotoRenderEngine.rotate90Clockwise(current)
                return (rotated, PhotoRenderEngine.makePreview(rotated))
            }.value
            workingImage = pair.0
            previewImage = pair.1
            cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            cropAspect = .free
            hasGeometryChange = true
            // Rotate existing normalized coordinates 90° clockwise: (x, y) -> (1 - y, x)
            strokes = strokes.map { s in
                var copy = s
                copy.points = s.points.map { CGPoint(x: 1.0 - $0.y, y: $0.x) }
                return copy
            }
            notes = notes.map { n in
                var copy = n
                copy.position = CGPoint(x: 1.0 - n.position.y, y: n.position.x)
                return copy
            }
        }
    }

    private func applyAspectToCropRect(_ aspect: CropAspect) {
        guard let targetRatio = aspect.ratio, let img = previewImage else {
            cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            return
        }
        let imgRatio = img.size.width / max(1, img.size.height)
        // targetRatio = (wNorm * imgW) / (hNorm * imgH) = (wNorm / hNorm) * imgRatio
        let normRatio = targetRatio / imgRatio
        let wNorm: CGFloat
        let hNorm: CGFloat
        if normRatio >= 1.0 {
            wNorm = 0.92
            hNorm = min(0.92, wNorm / normRatio)
        } else {
            hNorm = 0.92
            wNorm = min(0.92, hNorm * normRatio)
        }
        cropRect = CGRect(x: (1 - wNorm) / 2, y: (1 - hNorm) / 2, width: wNorm, height: hNorm)
    }

    private func applyCropNow(completion: (() -> Void)?) {
        guard let current = workingImage, isCropModified else {
            completion?()
            return
        }
        let rect = cropRect
        Task {
            let pair: (UIImage, UIImage) = await Task.detached(priority: .userInitiated) {
                let cropped = PhotoRenderEngine.crop(current, normalizedRect: rect)
                return (cropped, PhotoRenderEngine.makePreview(cropped))
            }.value
            workingImage = pair.0
            previewImage = pair.1
            // Remap existing markup coordinates into the cropped frame cleanly.
            strokes = strokes.map { s in
                var copy = s
                copy.points = s.points.map { pt in
                    CGPoint(
                        x: (pt.x - rect.minX) / max(0.01, rect.width),
                        y: (pt.y - rect.minY) / max(0.01, rect.height)
                    )
                }
                return copy
            }
            notes = notes.compactMap { n in
                let nx = (n.position.x - rect.minX) / max(0.01, rect.width)
                let ny = (n.position.y - rect.minY) / max(0.01, rect.height)
                guard nx >= -0.05 && nx <= 1.05 && ny >= -0.05 && ny <= 1.05 else { return nil }
                var copy = n
                copy.position = CGPoint(x: max(0.05, min(0.95, nx)), y: max(0.05, min(0.95, ny)))
                return copy
            }
            cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
            cropAspect = .free
            hasGeometryChange = true
            completion?()
        }
    }

    private func resetGeometry() {
        guard let orig = originalImage else { return }
        workingImage = orig
        previewImage = PhotoRenderEngine.makePreview(orig)
        cropRect = CGRect(x: 0, y: 0, width: 1, height: 1)
        cropAspect = .free
        hasGeometryChange = false
    }

    private func performSave(replaceOriginal: Bool) {
        guard let base = workingImage, !isSaving else { return }
        isSaving = true
        let b = brightness
        let c = contrast
        let s = strokes
        let n = notes

        Task {
            do {
                let finalImage: UIImage = await Task.detached(priority: .userInitiated) {
                    autoreleasepool {
                        PhotoRenderEngine.renderFinal(image: base, brightness: b, contrast: c, strokes: s, notes: n)
                    }
                }.value

                let newJob = try await store.saveEditedImage(finalImage, from: sourceJob, replaceOriginal: replaceOriginal)
                isSaving = false
                onSaved?(newJob, replaceOriginal)
                dismiss()
            } catch {
                isSaving = false
                store.notify(error.localizedDescription)
            }
        }
    }

    private func fittedSize(for imageSize: CGSize, in bounds: CGSize) -> CGSize {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return bounds
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        return CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
    }
}

// MARK: - Interactive 4-Corner Crop Overlay

private struct CropOverlayView: View {
    @Binding var cropRect: CGRect
    let aspect: CropAspect
    let canvasSize: CGSize

    @State private var dragStartRect: CGRect? = nil

    private let minSpan: CGFloat = 0.16

    var body: some View {
        let pxRect = CGRect(
            x: cropRect.minX * canvasSize.width,
            y: cropRect.minY * canvasSize.height,
            width: cropRect.width * canvasSize.width,
            height: cropRect.height * canvasSize.height
        )

        ZStack(alignment: .topLeading) {
            // Dimmed outer mask
            Canvas { ctx, size in
                var outer = Path()
                outer.addRect(CGRect(origin: .zero, size: size))
                outer.addRect(pxRect)
                ctx.fill(outer, with: .color(.black.opacity(0.56)), style: FillStyle(eoFill: true))
            }
            .allowsHitTesting(false)

            // Moveable interior + crisp rule-of-thirds grid
            Rectangle()
                .fill(Color.clear)
                .contentShape(Rectangle())
                .overlay(
                    ZStack {
                        Rectangle().stroke(Color.white, lineWidth: 1.5)
                        HStack {
                            Spacer(); Rectangle().fill(Color.white.opacity(0.3)).frame(width: 0.7)
                            Spacer(); Rectangle().fill(Color.white.opacity(0.3)).frame(width: 0.7)
                            Spacer()
                        }
                        VStack {
                            Spacer(); Rectangle().fill(Color.white.opacity(0.3)).frame(height: 0.7)
                            Spacer(); Rectangle().fill(Color.white.opacity(0.3)).frame(height: 0.7)
                            Spacer()
                        }
                    }
                )
                .frame(width: max(20, pxRect.width), height: max(20, pxRect.height))
                .offset(x: pxRect.minX, y: pxRect.minY)
                .gesture(
                    DragGesture()
                        .onChanged { value in
                            if dragStartRect == nil { dragStartRect = cropRect }
                            guard let start = dragStartRect else { return }
                            let dx = value.translation.width / max(1, canvasSize.width)
                            let dy = value.translation.height / max(1, canvasSize.height)
                            let nx = max(0, min(1 - start.width, start.minX + dx))
                            let ny = max(0, min(1 - start.height, start.minY + dy))
                            cropRect = CGRect(x: nx, y: ny, width: start.width, height: start.height)
                        }
                        .onEnded { _ in dragStartRect = nil }
                )

            // 4 Corner Handles
            cornerHandle(at: CGPoint(x: pxRect.minX, y: pxRect.minY), isLeft: true, isTop: true)
            cornerHandle(at: CGPoint(x: pxRect.maxX, y: pxRect.minY), isLeft: false, isTop: true)
            cornerHandle(at: CGPoint(x: pxRect.minX, y: pxRect.maxY), isLeft: true, isTop: false)
            cornerHandle(at: CGPoint(x: pxRect.maxX, y: pxRect.maxY), isLeft: false, isTop: false)
        }
        .frame(width: canvasSize.width, height: canvasSize.height)
    }

    private func cornerHandle(at point: CGPoint, isLeft: Bool, isTop: Bool) -> some View {
        Circle()
            .fill(Color.white)
            .frame(width: 22, height: 22)
            .shadow(color: .black.opacity(0.45), radius: 3)
            .padding(10)
            .contentShape(Rectangle())
            .position(point)
            .gesture(
                DragGesture()
                    .onChanged { value in
                        if dragStartRect == nil { dragStartRect = cropRect }
                        guard let start = dragStartRect else { return }
                        let dx = value.translation.width / max(1, canvasSize.width)
                        let dy = value.translation.height / max(1, canvasSize.height)

                        var minX = start.minX
                        var maxX = start.maxX
                        var minY = start.minY
                        var maxY = start.maxY

                        if isLeft {
                            minX = max(0, min(maxX - minSpan, start.minX + dx))
                        } else {
                            maxX = min(1, max(minX + minSpan, start.maxX + dx))
                        }

                        if isTop {
                            minY = max(0, min(maxY - minSpan, start.minY + dy))
                        } else {
                            maxY = min(1, max(minY + minSpan, start.maxY + dy))
                        }

                        if let targetRatio = aspect.ratio {
                            let imgRatio = canvasSize.width / max(1, canvasSize.height)
                            let normRatio = targetRatio / imgRatio
                            let w = maxX - minX
                            var h = w / normRatio
                            if isTop {
                                if maxY - h < 0 {
                                    h = maxY
                                    let clampedW = h * normRatio
                                    if isLeft { minX = maxX - clampedW } else { maxX = minX + clampedW }
                                }
                                minY = maxY - h
                            } else {
                                if minY + h > 1 {
                                    h = 1 - minY
                                    let clampedW = h * normRatio
                                    if isLeft { minX = maxX - clampedW } else { maxX = minX + clampedW }
                                }
                                maxY = minY + h
                            }
                        }

                        cropRect = CGRect(
                            x: max(0, minX),
                            y: max(0, minY),
                            width: max(minSpan, min(1 - minX, maxX - minX)),
                            height: max(minSpan, min(1 - minY, maxY - minY))
                        )
                    }
                    .onEnded { _ in dragStartRect = nil }
            )
    }
}

// MARK: - Clean Construction Note Input Sheet

private struct NoteInputSheet: View {
    @Environment(\.dismiss) private var dismiss

    @State private var text: String
    @State private var color: MarkupColor
    let isEditing: Bool
    let onSave: (String, MarkupColor) -> Void
    let onDelete: (() -> Void)?

    init(
        initialText: String,
        initialColor: MarkupColor,
        isEditing: Bool,
        onSave: @escaping (String, MarkupColor) -> Void,
        onDelete: (() -> Void)?
    ) {
        self._text = State(initialValue: initialText)
        self._color = State(initialValue: initialColor)
        self.isEditing = isEditing
        self.onSave = onSave
        self.onDelete = onDelete
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Nội dung ghi chú") {
                    TextField("Vd: Nứt tường trục B2, cần xử lý…", text: $text, axis: .vertical)
                        .lineLimit(2...4)
                }

                Section("Màu viền") {
                    HStack(spacing: 16) {
                        ForEach(MarkupColor.allCases, id: \.self) { c in
                            Button {
                                color = c
                            } label: {
                                Circle()
                                    .fill(c.swiftUI)
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.primary, lineWidth: color == c ? 2.5 : 0.6)
                                            .padding(color == c ? -3 : 0)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }

                if let onDelete {
                    Section {
                        Button("Xóa ghi chú này", role: .destructive) {
                            onDelete()
                            dismiss()
                        }
                    }
                }
            }
            .navigationTitle(isEditing ? "Sửa ghi chú" : "Ghi chú trên ảnh")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isEditing ? "Cập nhật" : "Thêm") {
                        onSave(text, color)
                        dismiss()
                    }
                    .fontWeight(.semibold)
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.height(320)])
    }
}
