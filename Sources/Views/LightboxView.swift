import SwiftUI
import UIKit

struct LightboxView: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    let items: [PhotoJob]
    @State private var currentId: String

    init(selection: LightboxSelection) {
        self.items = selection.items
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
            Color(red: 6 / 255, green: 7 / 255, blue: 10 / 255)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                TabView(selection: $currentId) {
                    ForEach(items) { job in
                        LightboxPhotoPage(job: job, onDismiss: { dismiss() })
                            .tag(job.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .never))
                bottomBar
            }
        }
        .preferredColorScheme(.dark)
    }

    private var topBar: some View {
        HStack {
            Button("Xong") {
                dismiss()
            }
            .font(.body.weight(.semibold))
            .foregroundColor(Color(red: 137 / 255, green: 196 / 255, blue: 1.0))
            .frame(minWidth: 76, alignment: .leading)

            Spacer()

            Text("\(currentIndex + 1) / \(max(1, items.count))")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.white)

            Spacer()

            if let job = currentJob {
                if let url = job.driveFileURL {
                    Link("Mở Drive", destination: url)
                        .font(.body.weight(.semibold))
                        .foregroundColor(Color(red: 137 / 255, green: 196 / 255, blue: 1.0))
                        .frame(minWidth: 76, alignment: .trailing)
                } else {
                    Button("Hàng đợi") {
                        dismiss()
                        store.selectedTab = .queue
                    }
                    .font(.body.weight(.semibold))
                    .foregroundColor(Color(red: 137 / 255, green: 196 / 255, blue: 1.0))
                    .frame(minWidth: 76, alignment: .trailing)
                }
            } else {
                Spacer().frame(width: 76)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var bottomBar: some View {
        HStack {
            Button {
                step(-1)
            } label: {
                Image(systemName: "chevron.left")
                    .font(.title2.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .foregroundColor(.white)
            .disabled(currentIndex <= 0)
            .opacity(currentIndex <= 0 ? 0.2 : 1)

            Spacer()

            if let job = currentJob {
                VStack(spacing: 3) {
                    Text(job.album)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .lineLimit(1)
                    Text(statusText(for: job))
                        .font(.caption)
                        .foregroundColor(Color.white.opacity(0.72))
                        .lineLimit(1)
                }
            }

            Spacer()

            Button {
                step(1)
            } label: {
                Image(systemName: "chevron.right")
                    .font(.title2.weight(.semibold))
                    .frame(width: 44, height: 44)
            }
            .foregroundColor(.white)
            .disabled(currentIndex >= items.count - 1)
            .opacity(currentIndex >= items.count - 1 ? 0.2 : 1)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func step(_ delta: Int) {
        let next = currentIndex + delta
        guard next >= 0, next < items.count else { return }
        withAnimation(.easeInOut(duration: 0.2)) {
            currentId = items[next].id
        }
    }

    private func statusText(for job: PhotoJob) -> String {
        if job.isUploaded {
            return "Đã lưu · \(job.label ?? "Google Drive")"
        }
        if !job.error.isEmpty {
            return "Chưa tải lên"
        }
        if store.activeUploadJobId == job.id {
            return "Đang gửi…"
        }
        return "Đang chờ"
    }
}

private struct LightboxPhotoPage: View {
    @EnvironmentObject private var store: MayStore
    let job: PhotoJob
    let onDismiss: () -> Void

    @State private var displayImage: UIImage?
    @State private var hintText: String? = "Đang mở ảnh…"
    @State private var needsAuth = false

    var body: some View {
        ZStack {
            if let displayImage {
                ZoomableImageView(image: displayImage)
                    .ignoresSafeArea(edges: .horizontal)
            } else {
                ProgressView()
                    .tint(.white)
            }

            if needsAuth {
                VStack {
                    Spacer()
                    Button {
                        let acc = store.account(id: job.route)
                        onDismiss()
                        store.signIn(expected: acc)
                    } label: {
                        Text(displayImage != nil ? "Đăng nhập để xem ảnh gốc" : "Đăng nhập để xem ảnh")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(MayTheme.blue)
                            .clipShape(Capsule())
                    }
                    .padding(.bottom, 18)
                }
            } else if let hintText {
                VStack {
                    Spacer()
                    Text(hintText)
                        .font(.footnote.weight(.medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(Color.black.opacity(0.72))
                        .clipShape(Capsule())
                        .padding(.bottom, 18)
                }
            }
        }
        .task(id: job.id) {
            await loadFullPhoto()
        }
    }

    private func loadFullPhoto() async {
        needsAuth = false
        hintText = "Đang mở ảnh…"

        if let mini = await store.loadThumbnail(for: job) {
            displayImage = mini
        }

        do {
            let data = try await store.fetchOriginalData(for: job, cacheForViewing: true)
            if let decoded = UIImage(data: data) {
                displayImage = decoded
                hintText = nil
            } else {
                hintText = job.isUploaded ? "Mở Drive để xem ảnh này" : "Không thể hiển thị định dạng ảnh này."
            }
        } catch let err as MayError where err.code == .auth {
            needsAuth = true
            hintText = nil
        } catch {
            hintText = job.isUploaded ? "Mở Drive để xem ảnh này" : "Không thể hiển thị định dạng ảnh này."
        }
    }
}

private struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIView(context: Context) -> UIScrollView {
        let scrollView = UIScrollView()
        scrollView.delegate = context.coordinator
        scrollView.minimumZoomScale = 1.0
        scrollView.maximumZoomScale = 4.5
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
        scrollView.addGestureRecognizer(doubleTap)

        return scrollView
    }

    func updateUIView(_ uiView: UIScrollView, context: Context) {
        if context.coordinator.imageView?.image !== image {
            context.coordinator.imageView?.image = image
            uiView.setZoomScale(1.0, animated: false)
        }
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scrollView: UIScrollView?

        func viewForZooming(in scrollView: UIScrollView) -> UIView? {
            imageView
        }

        @objc func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
            guard let scrollView else { return }
            if scrollView.zoomScale > 1.05 {
                scrollView.setZoomScale(1.0, animated: true)
            } else {
                let point = recognizer.location(in: imageView)
                let size = CGSize(
                    width: scrollView.bounds.width / 2.5,
                    height: scrollView.bounds.height / 2.5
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
