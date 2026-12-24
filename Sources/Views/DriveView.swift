import SwiftUI

struct DriveView: View {
    @EnvironmentObject private var store: MayStore

    @State private var managingAccount: DriveAccount?

    private var autoSwitchBinding: Binding<Bool> {
        Binding(
            get: { store.config.target == "auto" },
            set: { isOn in
                if isOn {
                    store.setUploadTarget("auto")
                } else if let first = store.config.drives.first {
                    store.setUploadTarget(first.id)
                }
            }
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Tài khoản") {
                    ForEach(store.config.drives) { acc in
                        Button {
                            managingAccount = acc
                        } label: {
                            accountRow(acc)
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        store.signIn()
                    } label: {
                        Label(
                            store.config.drives.isEmpty ? "Đăng nhập Google" : "Thêm tài khoản",
                            systemImage: "plus.circle.fill"
                        )
                    }
                }

                if !store.config.drives.isEmpty {
                    Section("Đích lưu") {
                        Toggle("Tự chuyển khi đầy", isOn: autoSwitchBinding)

                        if store.config.target != "auto" {
                            ForEach(store.config.drives) { acc in
                                Button {
                                    store.setUploadTarget(acc.id)
                                } label: {
                                    HStack {
                                        Text(acc.label)
                                            .foregroundColor(.primary)
                                            .lineLimit(1)
                                        Spacer()
                                        if store.config.target == acc.id {
                                            Image(systemName: "checkmark")
                                                .foregroundColor(MayTheme.accent)
                                                .fontWeight(.semibold)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                Section {
                    if !store.config.drives.isEmpty {
                        Button {
                            Task { await store.refreshAllDrives() }
                        } label: {
                            HStack {
                                Label("Đồng bộ Drive", systemImage: "arrow.triangle.2.circlepath")
                                Spacer()
                                if store.isRefreshingDrives {
                                    ProgressView().controlSize(.small)
                                }
                            }
                        }
                        .disabled(store.isRefreshingDrives)
                    }

                    NavigationLink {
                        AdvancedSettingsView()
                    } label: {
                        Label("Cấu hình", systemImage: "gearshape")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Drive")
            .navigationBarTitleDisplayMode(.large)
            .sheet(item: $managingAccount) { acc in
                ManageDriveAccountSheet(account: acc)
            }
        }
    }

    private func accountRow(_ acc: DriveAccount) -> some View {
        let ready = store.isSignedIn(acc)
        let ratio: Double = acc.total > 0 ? min(1, max(0, Double(acc.used) / Double(acc.total))) : 0
        let barColor: Color = ratio > 0.92 ? MayTheme.danger : ratio > 0.8 ? MayTheme.warning : MayTheme.accent

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "icloud.fill")
                    .font(.system(size: 18))
                    .foregroundColor(ready ? MayTheme.accent : MayTheme.danger)
                    .frame(width: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(acc.label)
                        .font(.subheadline.weight(.medium))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                    Text(quotaSubtitle(acc, ready: ready))
                        .font(.caption)
                        .foregroundColor(ready ? .secondary : MayTheme.danger)
                }

                Spacer()

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(Color(.tertiaryLabel))
            }

            if ready && acc.total > 0 {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color(.systemFill))
                        Capsule()
                            .fill(barColor)
                            .frame(width: max(4, geo.size.width * ratio))
                    }
                }
                .frame(height: 4)
            }
        }
        .padding(.vertical, 4)
    }

    private func quotaSubtitle(_ acc: DriveAccount, ready: Bool) -> String {
        if !ready { return "Cần đăng nhập lại" }
        if acc.offline { return "Không phản hồi" }
        if acc.total > 0 {
            return "Còn \(MayConstants.formatBytes(acc.remaining)) / \(MayConstants.formatBytes(acc.total))"
        }
        return "Đã dùng \(MayConstants.formatBytes(acc.used))"
    }
}

private struct AdvancedSettingsView: View {
    @EnvironmentObject private var store: MayStore

    var body: some View {
        List {
            Section("Google OAuth") {
                Button {
                    store.showClientIDSheet = true
                } label: {
                    HStack {
                        Text("iOS Client ID")
                            .foregroundColor(.primary)
                        Spacer()
                        Text(store.effectiveClientID.isEmpty ? "Chưa có" : "Đã cài")
                            .foregroundColor(store.effectiveClientID.isEmpty ? MayTheme.danger : .secondary)
                    }
                }
            }

            Section {
                NavigationLink("Quyền riêng tư") {
                    PrivacyInfoView()
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Cấu hình")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ManageDriveAccountSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    let account: DriveAccount
    @State private var showConfirmDisconnect = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Tài khoản", value: account.label)
                    LabeledContent("Thư mục", value: MayConstants.rootDriveFolderName)
                    if account.total > 0 {
                        LabeledContent("Còn trống", value: "\(MayConstants.formatBytes(account.remaining)) / \(MayConstants.formatBytes(account.total))")
                    }
                }

                if !store.isSignedIn(account) {
                    Section {
                        Button("Đăng nhập lại") {
                            dismiss()
                            store.signIn(expected: account)
                        }
                    }
                }

                Section {
                    Button("Ngắt kết nối", role: .destructive) {
                        showConfirmDisconnect = true
                    }
                    .disabled(!store.canDisconnect(accountId: account.id))
                } footer: {
                    if !store.canDisconnect(accountId: account.id) {
                        Text("Còn ảnh đang chờ gửi tới tài khoản này.")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Tài khoản")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
            .alert("Ngắt kết nối?", isPresented: $showConfirmDisconnect) {
                Button("Hủy", role: .cancel) {}
                Button("Ngắt kết nối", role: .destructive) {
                    Task {
                        await store.disconnect(accountId: account.id)
                        dismiss()
                    }
                }
            } message: {
                Text("Ảnh trên Google Drive vẫn được giữ nguyên.")
            }
        }
        .presentationDetents([.medium])
    }
}
