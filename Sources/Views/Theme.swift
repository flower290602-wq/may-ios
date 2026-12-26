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
        if store.activeUploadJobId == job.id { return ("arrow.up", MayTheme.accent) }
        return ("clock", Color.black.opacity(0.55))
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
