import SwiftUI

struct DriveView: View {
    @EnvironmentObject private var store: MayStore

    @State private var managingAccount: DriveAccount?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !store.statusBannerText.isEmpty {
                        statusPill
                    }

                    Text("Google Drive")
                        .font(.system(size: 30, weight: .bold))
                        .foregroundColor(MayTheme.navy)

                    Text(store.config.drives.isEmpty
                         ? "Chọn tài khoản Google để lưu ảnh vào thư mục “Mây - Ảnh iPhone”."
                         : "Chọn tài khoản lưu ảnh mới hoặc tự chuyển giữa các tài khoản đã đăng nhập.")
                        .font(.subheadline)
                        .foregroundColor(MayTheme.gray)

                    if !store.config.drives.isEmpty {
                        drivesCard

                        Button {
                            Task { await store.refreshAllDrives() }
                        } label: {
                            HStack(spacing: 8) {
                                if store.isRefreshingDrives {
                                    ProgressView().tint(MayTheme.blue)
                                }
                                Text("Cập nhật ảnh và dung lượng")
                                    .font(.subheadline.weight(.semibold))
                            }
                            .foregroundColor(MayTheme.blue)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                        }
                        .disabled(store.isRefreshingDrives)
                    }

                    Button {
                        store.signIn()
                    } label: {
                        Text(store.config.drives.isEmpty ? "Đăng nhập Google" : "Thêm tài khoản Google")
                            .font(.body.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .frame(height: 48)
                            .background(MayTheme.blue)
                            .foregroundColor(.white)
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }

                    Text("Ảnh đang chờ sẽ được gửi khi đăng nhập, trừ khi đã tạm dừng. Phiên đăng nhập được lưu bảo mật trong iOS Keychain trên iPhone này.")
                        .font(.footnote)
                        .foregroundColor(MayTheme.gray)

                    settingsCard

                    NavigationLink {
                        PrivacyInfoView()
                    } label: {
                        Text("Quyền riêng tư")
                            .font(.subheadline.weight(.medium))
                            .foregroundColor(MayTheme.gray)
                            .frame(maxWidth: .infinity)
                            .frame(height: 44)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 28)
            }
            .background(Color(.systemBackground))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarLeading) {
                    HStack(spacing: 8) {
                        Image(systemName: "cloud.fill")
                            .foregroundColor(MayTheme.blue)
                        Text("Mây")
                            .font(.title3.weight(.bold))
                            .foregroundColor(MayTheme.navy)
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    DriveStatusChip()
                }
            }
            .sheet(item: $managingAccount) { acc in
                ManageDriveAccountSheet(account: acc)
            }
        }
    }

    private var statusPill: some View {
        let saved = store.uploadedJobs.count
        return Button {
            store.selectedTab = .queue
        } label: {
            Text("\(store.statusBannerText) · \(saved)/\(store.jobs.count) đã lưu")
                .font(.footnote.weight(.semibold))
                .foregroundColor(MayTheme.blue)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .padding(.horizontal, 14)
                .background(MayTheme.softBlue)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private var drivesCard: some View {
        VStack(spacing: 0) {
            Button {
                store.setUploadTarget("auto")
            } label: {
                HStack {
                    Text("Tự chuyển khi đầy")
                        .font(.body.weight(.semibold))
                        .foregroundColor(MayTheme.navy)
                    Spacer()
                    if store.config.target == "auto" {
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
                .padding(.vertical, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            ForEach(store.config.drives) { acc in
                Divider()
                let ready = store.isSignedIn(acc)
                HStack(spacing: 10) {
                    Button {
                        store.setUploadTarget(acc.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(acc.label + (store.config.target == acc.id ? " ✓" : ""))
                                .font(.subheadline.weight(.semibold))
                                .foregroundColor(MayTheme.navy)
                                .lineLimit(1)
                            Text(quotaText(acc, ready: ready))
                                .font(.caption)
                                .foregroundColor(ready ? MayTheme.gray : MayTheme.error)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    if !ready {
                        Button("Đăng nhập lại") {
                            store.signIn(expected: acc)
                        }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(MayTheme.blue)
                    }

                    Button("Quản lý") {
                        managingAccount = acc
                    }
                    .font(.footnote.weight(.semibold))
                    .foregroundColor(MayTheme.blue)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
        }
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(MayTheme.edge, lineWidth: 1)
        )
    }

    private var settingsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Google iOS Client ID")
                        .font(.subheadline.weight(.semibold))
                        .foregroundColor(MayTheme.navy)
                    Text(store.effectiveClientID.isEmpty ? "Chưa thiết lập" : store.effectiveClientID)
                        .font(.caption)
                        .foregroundColor(store.effectiveClientID.isEmpty ? MayTheme.error : MayTheme.gray)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button(store.effectiveClientID.isEmpty ? "Cài đặt" : "Đổi mã") {
                    store.showClientIDSheet = true
                }
                .font(.footnote.weight(.semibold))
                .foregroundColor(MayTheme.blue)
            }
        }
        .padding(16)
        .background(Color(.systemBackground))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .stroke(MayTheme.edge, lineWidth: 1)
        )
        .padding(.top, 6)
    }

    private func quotaText(_ acc: DriveAccount, ready: Bool) -> String {
        if !ready { return "Cần đăng nhập lại" }
        if acc.offline { return "Không phản hồi" }
        if acc.total > 0 {
            return "Còn \(MayConstants.formatBytes(acc.remaining)) / \(MayConstants.formatBytes(acc.total))"
        }
        return "Đã dùng \(MayConstants.formatBytes(acc.used))"
    }
}

private struct ManageDriveAccountSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    let account: DriveAccount
    @State private var showConfirmDisconnect = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Thư mục gốc trên Drive là “\(MayConstants.rootDriveFolderName)”.")
                    .font(.subheadline)
                    .foregroundColor(MayTheme.gray)

                if !store.canDisconnect(accountId: account.id) {
                    Text("Vẫn còn ảnh đang chờ gửi tới tài khoản này. Gửi xong hoặc xóa khỏi hàng đợi trước khi ngắt kết nối.")
                        .font(.footnote)
                        .foregroundColor(MayTheme.error)
                        .padding(12)
                        .background(MayTheme.error.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                }

                Button(role: .destructive) {
                    showConfirmDisconnect = true
                } label: {
                    Text("Ngắt kết nối trên máy này")
                        .font(.body.weight(.semibold))
                        .foregroundColor(MayTheme.error)
                        .frame(maxWidth: .infinity)
                        .frame(height: 46)
                        .background(MayTheme.error.opacity(0.08))
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .disabled(!store.canDisconnect(accountId: account.id))

                Spacer()
            }
            .padding(20)
            .navigationTitle(account.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { dismiss() }
                }
            }
            .alert("Ngắt kết nối tài khoản này?", isPresented: $showConfirmDisconnect) {
                Button("Hủy", role: .cancel) {}
                Button("Ngắt kết nối", role: .destructive) {
                    Task {
                        await store.disconnect(accountId: account.id)
                        dismiss()
                    }
                }
            } message: {
                Text("Ảnh đã lưu trên Google Drive vẫn được giữ nguyên.")
            }
        }
        .presentationDetents([.height(260)])
    }
}
