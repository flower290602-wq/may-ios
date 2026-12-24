import SwiftUI
import UIKit

enum MayTheme {
    static let blue = Color(red: 35 / 255, green: 92 / 255, blue: 230 / 255)
    static let softBlue = Color(red: 234 / 255, green: 241 / 255, blue: 255 / 255)
    static let secondaryFill = Color(red: 237 / 255, green: 243 / 255, blue: 255 / 255)
    static let pillBg = Color(red: 241 / 255, green: 244 / 255, blue: 250 / 255)
    static let tileBg = Color(red: 233 / 255, green: 237 / 255, blue: 244 / 255)
    static let navy = Color(red: 19 / 255, green: 41 / 255, blue: 71 / 255)
    static let gray = Color(red: 88 / 255, green: 107 / 255, blue: 133 / 255)
    static let edge = Color(red: 229 / 255, green: 235 / 255, blue: 244 / 255)
    static let green = Color(red: 4 / 255, green: 116 / 255, blue: 88 / 255)
    static let error = Color(red: 182 / 255, green: 39 / 255, blue: 49 / 255)
    static let errorBadge = Color(red: 204 / 255, green: 56 / 255, blue: 42 / 255)

    static let badgePalettes: [(bg: Color, fg: Color)] = [
        (Color(red: 1.0, green: 242 / 255, blue: 215 / 255), Color(red: 223 / 255, green: 147 / 255, blue: 17 / 255)),
        (Color(red: 214 / 255, green: 248 / 255, blue: 237 / 255), Color(red: 4 / 255, green: 135 / 255, blue: 104 / 255)),
        (softBlue, blue),
        (Color(red: 238 / 255, green: 229 / 255, blue: 1.0), Color(red: 118 / 255, green: 69 / 255, blue: 216 / 255))
    ]
}

struct LightboxSelection: Identifiable {
    let id = UUID()
    let items: [PhotoJob]
    let initialJobId: String
}

struct PhotoThumbnailView: View {
    @EnvironmentObject private var store: MayStore
    let job: PhotoJob
    var cornerRadius: CGFloat = 0
    var showStatusMark: Bool = true

    @State private var image: UIImage?
    @State private var loadFailed = false

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(MayTheme.tileBg)
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    VStack(spacing: 4) {
                        Image(systemName: "photo")
                            .font(.system(size: 22, weight: .regular))
                            .foregroundColor(MayTheme.gray.opacity(0.6))
                        if loadFailed {
                            Text("Xem ảnh")
                                .font(.caption2)
                                .foregroundColor(MayTheme.gray)
                        }
                    }
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if showStatusMark, let mark = statusMark {
                    Text(mark.text)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 6)
                        .frame(minWidth: 22, minHeight: 22)
                        .background(mark.isFailed ? MayTheme.errorBadge : Color.black.opacity(0.62))
                        .clipShape(Capsule())
                        .padding(6)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(Rectangle())
            .task(id: job.id) {
                if let cached = store.cachedThumbnail(for: job.id) {
                    image = cached
                    loadFailed = false
                    return
                }
                loadFailed = false
                let loaded = await store.loadThumbnail(for: job)
                if let loaded {
                    image = loaded
                } else {
                    loadFailed = true
                }
            }
    }

    private var statusMark: (text: String, isFailed: Bool)? {
        if job.isUploaded { return nil }
        if !job.error.isEmpty { return ("!", true) }
        if store.activeUploadJobId == job.id { return ("↑", false) }
        return ("•••", false)
    }
}

struct DriveStatusChip: View {
    @EnvironmentObject private var store: MayStore

    var body: some View {
        let count = store.config.drives.count
        Button {
            if count > 0 {
                store.selectedTab = .drive
            } else {
                store.signIn()
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "externaldrive.badge.icloud")
                    .font(.system(size: 14, weight: .semibold))
                Text(count > 0 ? "\(count) Drive" : "Đăng nhập Google")
                    .font(.system(size: 14, weight: .semibold))
            }
            .foregroundColor(MayTheme.blue)
            .padding(.horizontal, 12)
            .frame(height: 34)
            .background(MayTheme.pillBg)
            .clipShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

struct CreateAlbumSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss
    var onCreated: ((String) -> Void)?

    @State private var name = ""
    @State private var errorMessage = ""
    @State private var isSubmitting = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 14) {
                Text("Tên album")
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(MayTheme.navy)

                TextField("Ví dụ, Đà Lạt", text: $name)
                    .textFieldStyle(.plain)
                    .padding(12)
                    .background(Color(.systemBackground))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .stroke(MayTheme.edge, lineWidth: 1.5)
                    )
                    .submitLabel(.done)
                    .onSubmit { submit() }

                if !errorMessage.isEmpty {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundColor(MayTheme.error)
                }

                Button(action: submit) {
                    HStack {
                        if isSubmitting {
                            ProgressView().tint(.white)
                        }
                        Text("Tạo album")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
                    .background(MayTheme.blue)
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(isSubmitting || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                Spacer()
            }
            .padding(20)
            .navigationTitle("Tạo album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
        .presentationDetents([.height(270)])
    }

    private func submit() {
        guard !isSubmitting else { return }
        isSubmitting = true
        errorMessage = ""
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            do {
                let created = try await store.createAlbum(trimmed)
                isSubmitting = false
                dismiss()
                onCreated?(created)
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }
}

struct ChooseAlbumSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss
    var onRequestCreate: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(Array(store.config.albums.enumerated()), id: \.element) { index, albumName in
                        let items = store.jobs(in: albumName)
                        let saved = items.filter { $0.isUploaded }.count
                        let palette = MayTheme.badgePalettes[index % MayTheme.badgePalettes.count]

                        Button {
                            store.selectAlbum(albumName)
                            dismiss()
                        } label: {
                            HStack(spacing: 12) {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .fill(palette.bg)
                                    .frame(width: 44, height: 44)
                                    .overlay {
                                        Image(systemName: "folder.fill")
                                            .font(.system(size: 19))
                                            .foregroundColor(palette.fg)
                                    }

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(albumName)
                                        .font(.body.weight(.semibold))
                                        .foregroundColor(MayTheme.navy)
                                        .lineLimit(1)
                                    Text("\(items.count) ảnh · \(saved) đã lưu")
                                        .font(.footnote)
                                        .foregroundColor(MayTheme.gray)
                                }

                                Spacer()

                                if store.config.album == albumName {
                                    Text("Đang chọn")
                                        .font(.caption.weight(.semibold))
                                        .foregroundColor(MayTheme.blue)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .background(MayTheme.softBlue)
                                        .clipShape(Capsule())
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        if index < store.config.albums.count - 1 {
                            Divider().padding(.leading, 72)
                        }
                    }
                }
                .background(Color(.systemBackground))
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .stroke(MayTheme.edge, lineWidth: 1)
                )
                .padding(16)

                Button {
                    dismiss()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                        onRequestCreate()
                    }
                } label: {
                    Label("Tạo album mới", systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .foregroundColor(MayTheme.blue)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                }
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Lưu vào album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

struct GoogleClientIDSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    @State private var inputID = ""
    @State private var errorMessage = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Để đăng nhập Google Drive trên ứng dụng iPhone gốc, bạn cần 1 mã **iOS OAuth Client ID** từ Google Cloud Console (không dùng Web Client ID của bản web).")
                        .font(.subheadline)
                        .foregroundColor(MayTheme.gray)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Cách lấy nhanh (2 phút):")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(MayTheme.navy)
                        Text("1. Mở Google Cloud Console → dự án Mây của bạn.")
                        Text("2. Vào APIs & Services → Credentials → Create Credentials → OAuth client ID.")
                        Text("3. Chọn Application type: iOS, điền Bundle ID: `com.may.saoluuanh` rồi bấm Create.")
                        Text("4. Dán mã có dạng `xxxx.apps.googleusercontent.com` vào ô dưới.")
                    }
                    .font(.footnote)
                    .foregroundColor(MayTheme.gray)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(MayTheme.pillBg)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                    Text("Google iOS Client ID")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MayTheme.navy)

                    TextField("132924969625-xxxx.apps.googleusercontent.com", text: $inputID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(.footnote, design: .monospaced))
                        .padding(12)
                        .background(Color(.systemBackground))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .stroke(MayTheme.edge, lineWidth: 1.5)
                        )

                    if !errorMessage.isEmpty {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(MayTheme.error)
                    }

                    Button {
                        if let err = store.saveGoogleClientID(inputID) {
                            errorMessage = err
                        } else {
                            dismiss()
                        }
                    } label: {
                        Text("Lưu Client ID")
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(MayTheme.blue)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                }
                .padding(20)
            }
            .navigationTitle("Cấu hình Google iOS")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .onAppear {
                inputID = store.effectiveClientID
            }
        }
    }
}

struct PrivacyInfoView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text("Mây giúp bạn chụp, chọn và sao lưu ảnh vào Google Drive. Bạn có thể dùng các chức năng trên thiết bị mà không cần kết nối Google.")
                    .foregroundColor(MayTheme.gray)

                sectionTitle("Quyền truy cập Google Drive")
                Text("Bạn chọn từng tài khoản và cấp quyền drive.file để Mây tạo thư mục, tìm ảnh đã tải và lưu ảnh trong thư mục “Mây - Ảnh iPhone”. Ứng dụng chỉ đọc mã tài khoản Drive, email/tên hiển thị và dung lượng còn trống để bạn chọn nơi lưu hoặc tự chuyển khi đầy.")
                    .foregroundColor(MayTheme.gray)

                sectionTitle("Ảnh của bạn")
                Text("Mây chỉ xử lý ảnh bạn chủ động chọn hoặc chụp. Ảnh được gửi trực tiếp từ iPhone tới Google Drive qua HTTPS mà không đi qua máy chủ trung gian nào. Ảnh đang chờ trên máy được xóa khỏi bộ nhớ tạm ngay sau khi Google Drive xác nhận đúng dung lượng và mã SHA-256.")
                    .foregroundColor(MayTheme.gray)

                sectionTitle("Lưu trữ bảo mật trên iPhone")
                Text("Phiên đăng nhập Google (Refresh Token) được lưu trực tiếp trong iOS Keychain trên thiết bị này. Khi ngắt kết nối một tài khoản trong mục Drive, token của tài khoản đó được thu hồi và xóa khỏi Keychain cùng các ảnh thu nhỏ tương ứng.")
                    .foregroundColor(MayTheme.gray)

                if let url = URL(string: "https://myaccount.google.com/connections") {
                    Link("Quản lý kết nối tại tài khoản Google", destination: url)
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MayTheme.blue)
                        .padding(.top, 4)
                }
            }
            .font(.subheadline)
            .padding(20)
        }
        .navigationTitle("Quyền riêng tư")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(.headline)
            .foregroundColor(MayTheme.navy)
            .padding(.top, 6)
    }
}

struct ToastOverlay: View {
    let message: String?

    var body: some View {
        VStack {
            Spacer()
            if let message {
                Text(message)
                    .font(.subheadline.weight(.medium))
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .background(MayTheme.navy)
                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: Color.black.opacity(0.2), radius: 12, y: 4)
                    .padding(.horizontal, 20)
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
    }
}
