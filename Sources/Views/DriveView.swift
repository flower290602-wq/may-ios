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

                    if let info = store.provisioningInfo {
                        NavigationLink {
                            RenewalDetailView()
                        } label: {
                            HStack {
                                Label("Gia hạn", systemImage: info.shouldShowBanner ? "exclamationmark.triangle.fill" : "clock")
                                    .foregroundColor(info.shouldShowBanner ? renewalColor(info.urgency) : .primary)
                                Spacer()
                                Text(info.compactRemainingText)
                                    .font(.subheadline)
                                    .foregroundColor(renewalColor(info.urgency))
                            }
                        }
                    }

                    NavigationLink {
                        StorageDetailView()
                    } label: {
                        Label("Bộ nhớ trên máy", systemImage: "internaldrive")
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

    private func renewalColor(_ urgency: RenewalUrgency) -> Color {
        switch urgency {
        case .healthy: return .secondary
        case .warning: return MayTheme.warning
        case .urgent, .expired: return MayTheme.danger
        }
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

struct RenewalDetailView: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss
    var isSheet: Bool = false

    private var reminderBinding: Binding<Bool> {
        Binding(
            get: { store.config.renewalReminderEnabled },
            set: { newValue in
                Task { await store.setRenewalReminderEnabled(newValue) }
            }
        )
    }

    var body: some View {
        List {
            if let info = store.provisioningInfo {
                let tint = statusColor(info.urgency)
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(info.detailedRemainingText)
                                .font(.title3.weight(.semibold))
                                .foregroundColor(info.shouldShowBanner ? tint : .primary)
                            Spacer()
                            Text(statusTag(info.urgency))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(tint)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                .background(tint.opacity(0.14), in: Capsule())
                        }

                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Color(.systemFill))
                                Capsule()
                                    .fill(tint)
                                    .frame(width: max(4, geo.size.width * info.remainingFraction))
                            }
                        }
                        .frame(height: 6)
                    }
                    .padding(.vertical, 4)

                    LabeledContent("Hết hạn", value: formatDate(info.expirationDate))
                    if let created = info.creationDate {
                        LabeledContent("Đã ký lúc", value: formatDate(created))
                    }
                }

                Section {
                    Toggle("Nhắc trước 24g & 6g", isOn: reminderBinding)
                } footer: {
                    Text("Bật máy tính chung Wi-Fi để Sideloadly tự gia hạn mà không cần cắm cáp.")
                }
            } else {
                Section {
                    Text("Không đọc được hạn chứng chỉ trên thiết bị này.")
                        .foregroundColor(.secondary)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Gia hạn")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSheet {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") { dismiss() }
                }
            }
        }
        .onAppear {
            Task { await store.refreshProvisioningStatus() }
        }
    }

    private func statusColor(_ urgency: RenewalUrgency) -> Color {
        switch urgency {
        case .healthy: return MayTheme.success
        case .warning: return MayTheme.warning
        case .urgent, .expired: return MayTheme.danger
        }
    }

    private func statusTag(_ urgency: RenewalUrgency) -> String {
        switch urgency {
        case .healthy: return "Còn hạn"
        case .warning: return "Nên gia hạn"
        case .urgent: return "Sắp hết hạn"
        case .expired: return "Hết hạn"
        }
    }

    private static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private func formatDate(_ date: Date) -> String {
        Self.dateFormatter.string(from: date)
    }
}

private struct StorageDetailView: View {
    @EnvironmentObject private var store: MayStore

    @State private var breakdown: LocalStorageBreakdown? = nil
    @State private var isClearing = false

    var body: some View {
        List {
            Section {
                if let b = breakdown {
                    LabeledContent("Tổng dung lượng trên máy", value: MayConstants.formatBytes(b.totalBytes))
                        .fontWeight(.semibold)
                    LabeledContent("Đang chờ tải lên Drive", value: MayConstants.formatBytes(b.pendingBytes))
                    LabeledContent("Bộ nhớ đệm & file tạm", value: MayConstants.formatBytes(b.clearableBytes))
                    LabeledContent("Ảnh thu nhỏ (Thumbnail)", value: MayConstants.formatBytes(b.thumbnailBytes))
                } else {
                    HStack {
                        Text("Đang kiểm tra…")
                            .foregroundColor(.secondary)
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
            } footer: {
                Text("Ảnh và video gốc sẽ tự xóa khỏi iPhone ngay sau khi tải lên Google Drive thành công.")
            }

            Section {
                Toggle("Chế độ siêu nhẹ (chỉ lưu trên Drive)", isOn: Binding(
                    get: { store.config.lightStorageMode },
                    set: { enabled in
                        store.setLightStorageMode(enabled)
                        Task { breakdown = await store.storageBreakdown() }
                    }
                ))
            } footer: {
                Text("Khi bật, app không lưu bản ảnh nét trên bộ nhớ máy sau khi đã sao lưu lên Drive (chỉ giữ ảnh thu nhỏ rất nhẹ).")
            }

            Section {
                Button(role: .destructive) {
                    guard !isClearing else { return }
                    isClearing = true
                    Task {
                        breakdown = await store.clearLocalCache()
                        isClearing = false
                    }
                } label: {
                    HStack {
                        Text("Dọn bộ nhớ đệm ngay")
                        Spacer()
                        if isClearing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(isClearing || (breakdown?.clearableBytes ?? 0) == 0)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Bộ nhớ trên máy")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            breakdown = await store.storageBreakdown()
        }
    }
}

private struct AdvancedSettingsView: View {
    @EnvironmentObject private var store: MayStore
    @State private var showTimemarkConfig = false

    var body: some View {
        List {
            Section("Máy ảnh & Timemark") {
                Toggle("Dấu ngày giờ & vị trí", isOn: Binding(
                    get: { store.config.timemarkEnabled },
                    set: { store.setTimemarkEnabled($0, silent: true) }
                ))

                Button {
                    showTimemarkConfig = true
                } label: {
                    HStack {
                        Text("Địa chỉ, tầng & căn")
                            .foregroundColor(.primary)
                        Spacer()
                        Text(timemarkSummary)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }
            }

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
        .sheet(isPresented: $showTimemarkConfig) {
            TimemarkConfigSheet()
        }
    }

    private var timemarkSummary: String {
        var parts: [String] = []
        let floor = store.config.timemarkFloor.trimmingCharacters(in: .whitespacesAndNewlines)
        if !floor.isEmpty { parts.append(floor) }
        let unit = store.config.timemarkUnit.trimmingCharacters(in: .whitespacesAndNewlines)
        if !unit.isEmpty { parts.append(unit) }
        if store.config.timemarkUseCustomAddress && !store.config.timemarkCustomAddress.isEmpty {
            parts.append(store.config.timemarkCustomAddress)
        } else {
            parts.append("GPS")
        }
        return parts.joined(separator: " · ")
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
