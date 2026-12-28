import SwiftUI
import UIKit

enum MayTheme {
    static let accent = Color(red: 0 / 255, green: 122 / 255, blue: 255 / 255)
    static let tileBg = Color(.secondarySystemFill)
    static let success = Color(.systemGreen)
    static let warning = Color(.systemOrange)
    static let danger = Color(.systemRed)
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

    var body: some View {
        let activeImage = image ?? store.cachedThumbnail(for: job.id)

        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .background(MayTheme.tileBg)
            .overlay {
                if let activeImage {
                    Image(uiImage: activeImage)
                        .resizable()
                        .scaledToFill()
                } else if job.isVideo {
                    Image(systemName: "video.fill")
                        .font(.system(size: 20))
                        .foregroundColor(.secondary)
                } else if job.isPDF {
                    Image(systemName: "doc.richtext.fill")
                        .font(.system(size: 22))
                        .foregroundColor(MayTheme.danger.opacity(0.85))
                }
            }
            .overlay(alignment: .bottomLeading) {
                if job.isVideo && showStatusMark {
                    HStack(spacing: 3) {
                        Image(systemName: "play.fill")
                            .font(.system(size: 8, weight: .bold))
                        let dur = MediaService.formatDuration(job.duration)
                        if !dur.isEmpty {
                            Text(dur)
                                .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        }
                    }
                    .foregroundColor(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.black.opacity(0.55), in: Capsule())
                    .padding(5)
                } else if job.isPDF && showStatusMark {
                    Text("PDF")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(MayTheme.danger.opacity(0.88), in: Capsule())
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if showStatusMark, let symbol = statusSymbol {
                    Image(systemName: symbol.name)
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 20, height: 20)
                        .background(symbol.bg)
                        .clipShape(Circle())
                        .padding(5)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .contentShape(Rectangle())
            .task(id: job.id) {
                if image == nil && store.cachedThumbnail(for: job.id) == nil {
                    if let loaded = await store.loadThumbnail(for: job) {
                        image = loaded
                    }
                }
            }
    }

    private var statusSymbol: (name: String, bg: Color)? {
        if job.isUploaded { return nil }
        if !job.error.isEmpty { return ("exclamationmark", MayTheme.danger) }
        if store.isUploading(job.id) { return ("arrow.up", MayTheme.accent) }
        return ("clock", Color.black.opacity(0.55))
    }
}

struct SelectionCheckOverlay: View {
    let isSelected: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if isSelected {
                Color.black.opacity(0.22)
            }
            Group {
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(.white, MayTheme.accent)
                } else {
                    Circle()
                        .fill(Color.black.opacity(0.22))
                        .frame(width: 22, height: 22)
                        .overlay(Circle().stroke(Color.white.opacity(0.9), lineWidth: 1.5))
                }
            }
            .padding(6)
        }
    }
}

struct MultiSelectActionBar: View {
    let selectedCount: Int
    var selectedImageCount: Int = 0
    let isDeleting: Bool
    var onCreatePDF: (() -> Void)? = nil
    let onDelete: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Text(selectedCount == 0 ? "Chọn mục" : "Đã chọn \(selectedCount)")
                .font(.subheadline.weight(.medium))
                .foregroundColor(.primary)
                .lineLimit(1)

            Spacer(minLength: 6)

            if let onCreatePDF {
                Button {
                    onCreatePDF()
                } label: {
                    Label("PDF", systemImage: "doc.richtext")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(selectedImageCount > 0 ? MayTheme.accent : Color(.tertiaryLabel), in: Capsule())
                }
                .buttonStyle(.plain)
                .disabled(selectedImageCount == 0 || isDeleting)
            }

            Button(role: .destructive) {
                onDelete()
            } label: {
                if isDeleting {
                    ProgressView()
                        .controlSize(.small)
                        .frame(width: 56, height: 28)
                } else {
                    Label("Xóa", systemImage: "trash")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 13)
                        .padding(.vertical, 7)
                        .background(selectedCount > 0 ? MayTheme.danger : Color(.tertiaryLabel), in: Capsule())
                }
            }
            .buttonStyle(.plain)
            .disabled(selectedCount == 0 || isDeleting)
        }
        .padding(.horizontal, 15)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .shadow(color: Color.black.opacity(0.14), radius: 10, y: 3)
        .padding(.horizontal, 16)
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
            Form {
                Section {
                    TextField("Tên album", text: $name)
                        .submitLabel(.done)
                        .onSubmit { submit() }
                }
                if !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(MayTheme.danger)
                    }
                }
            }
            .navigationTitle("Album mới")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Tạo") { submit() }
                        .fontWeight(.semibold)
                        .disabled(isSubmitting || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.height(220)])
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

struct GoogleClientIDSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    @State private var inputID = ""
    @State private var errorMessage = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Google iOS OAuth Client ID") {
                    TextField("xxxx.apps.googleusercontent.com", text: $inputID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled(true)
                        .font(.system(.footnote, design: .monospaced))
                }
                if !errorMessage.isEmpty {
                    Section {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(MayTheme.danger)
                    }
                }
            }
            .navigationTitle("Google iOS Client ID")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Hủy") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Lưu") {
                        if let err = store.saveGoogleClientID(inputID) {
                            errorMessage = err
                        } else {
                            dismiss()
                        }
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                inputID = store.effectiveClientID
            }
        }
        .presentationDetents([.height(240)])
    }
}

struct PrivacyInfoView: View {
    var body: some View {
        List {
            Section("Quyền Google Drive") {
                Text("Chỉ dùng quyền drive.file trong thư mục “Mây - Ảnh iPhone”. Không đọc các tệp khác trên Drive.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            Section("Dữ liệu & Bảo mật") {
                Text("Ảnh gửi trực tiếp từ iPhone tới Google Drive qua HTTPS, xác nhận SHA-256 trước khi xóa bản tạm. Refresh token lưu trong iOS Keychain.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }
            if let url = URL(string: "https://myaccount.google.com/connections") {
                Section {
                    Link("Quản lý quyền trên Google", destination: url)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Quyền riêng tư")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct ToastOverlay: View {
    let message: String?

    var body: some View {
        VStack {
            Spacer()
            if let message {
                Text(message)
                    .font(.footnote.weight(.medium))
                    .foregroundColor(.primary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.regularMaterial, in: Capsule())
                    .shadow(color: Color.black.opacity(0.12), radius: 10, y: 3)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 64)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .allowsHitTesting(false)
    }
}
