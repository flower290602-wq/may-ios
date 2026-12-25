import Foundation
import Network
import SwiftUI
import UIKit

@MainActor
final class MayStore: ObservableObject {
    @Published var config: AppConfig
    @Published var jobs: [PhotoJob]
    @Published var selectedTab: AppTab = .home
    @Published var activeUploadJobId: String? = nil
    @Published var importingStatus: String = ""
    @Published var paused: Bool = false
    @Published var isOnline: Bool = true
    @Published var toastMessage: String? = nil
    @Published var showClientIDSheet: Bool = false
    @Published var isRefreshingDrives: Bool = false
    @Published var provisioningInfo: ProvisioningInfo? = nil

    private let store = LocalStore.shared
    private let drive = GoogleDriveService.shared
    private let auth = GoogleAuthService.shared
    private let pathMonitor = NWPathMonitor()
    private let monitorQueue = DispatchQueue(label: "com.may.network.monitor")

    private var isPumping = false
    private var uploadBgTask: UIBackgroundTaskIdentifier = .invalid
    private var scanningAccounts: Set<String> = []
    private var toastTask: Task<Void, Never>?
    private var signedInIds: Set<String> = []

    // Thumbnail in-memory cache + deduplication.
    private let thumbCache = NSCache<NSString, UIImage>()
    private var loadingThumbs: [String: Task<UIImage?, Never>] = [:]

    // Decoded Retina full-screen image cache (instant 0ms swipe!) + deduplication.
    private let displayImageCache = NSCache<NSString, UIImage>()
    private var loadingDisplay: [String: Task<UIImage, Error>] = [:]
    private var prefetchTask: Task<Void, Never>?

    // Recent full-resolution originals in RAM (max 8 photos / 48 MB), never saved to disk after upload.
    private var recentOriginals: [String: Data] = [:]
    private var recentOrder: [String] = []
    private var recentBytes: Int = 0
    private var loadingOriginals: [String: Task<Data, Error>] = [:]

    init() {
        var loadedConfig = LocalStore.shared.loadConfig()
        if loadedConfig.googleClientID.isEmpty {
            let bundled = GoogleAuthService.shared.bundledClientID()
            if !bundled.isEmpty {
                loadedConfig.googleClientID = bundled
            }
        }
        self.config = loadedConfig
        self.jobs = LocalStore.shared.loadJobs()
        self.thumbCache.countLimit = 260
        self.displayImageCache.countLimit = 24
        self.provisioningInfo = ProvisioningService.readEmbeddedProfile()

        startNetworkMonitoring()
        Task {
            await refreshProvisioningStatus()
            await refreshSignedInCache()
            await resumeGoogle()
            pump()
        }
    }

    func refreshProvisioningStatus() async {
        let info = ProvisioningService.readEmbeddedProfile()
        provisioningInfo = info
        if let info, config.renewalReminderEnabled {
            await ProvisioningService.scheduleRemindersIfAuthorized(for: info)
        }
    }

    func setRenewalReminderEnabled(_ enabled: Bool) async {
        guard enabled else {
            config.renewalReminderEnabled = false
            persistConfig()
            ProvisioningService.cancelReminders()
            return
        }
        guard let info = provisioningInfo ?? ProvisioningService.readEmbeddedProfile() else {
            config.renewalReminderEnabled = false
            persistConfig()
            return
        }
        provisioningInfo = info
        let granted = await ProvisioningService.requestAndScheduleReminders(for: info)
        config.renewalReminderEnabled = granted
        persistConfig()
        notify(granted ? "Sẽ nhắc trước khi hết hạn 24 giờ & 6 giờ." : "Hãy bật Thông báo cho Mây trong Cài đặt iPhone.")
    }

    var effectiveClientID: String {
        let manual = config.googleClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !manual.isEmpty { return manual }
        return auth.bundledClientID()
    }

    var pendingJobs: [PhotoJob] {
        jobs.filter { !$0.isUploaded }
    }

    var uploadedJobs: [PhotoJob] {
        jobs.filter { $0.isUploaded }
    }

    var hasAnySignedInDrive: Bool {
        config.drives.contains { isSignedIn($0) }
    }

    var statusBannerText: String {
        if !importingStatus.isEmpty { return importingStatus }
        if !isOnline { return "Đang ngoại tuyến" }
        if paused { return "Đã tạm dừng" }
        if activeUploadJobId != nil { return "Đang tải lên" }
        let n = pendingJobs.count
        if n > 0 { return "\(n) ảnh đang chờ" }
        return ""
    }

    func isSignedIn(_ account: DriveAccount) -> Bool {
        signedInIds.contains(account.id)
    }

    func account(id: String?) -> DriveAccount? {
        guard let id else { return nil }
        return config.drives.first(where: { $0.id == id })
    }

    func destinationLabel(for id: String) -> String {
        if id == "auto" { return "Tự chuyển khi đầy" }
        return account(id: id)?.label ?? "Drive đã ngắt"
    }

    func jobs(in album: String?) -> [PhotoJob] {
        guard let album, !album.isEmpty else { return jobs }
        return jobs.filter { $0.album == album }
    }

    func notify(_ message: String) {
        toastTask?.cancel()
        withAnimation(.easeOut(duration: 0.2)) {
            toastMessage = message
        }
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 4_200_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeIn(duration: 0.2)) {
                self?.toastMessage = nil
            }
        }
    }

    private func persistConfig() {
        store.saveConfig(config)
    }

    private func persistJobs() {
        store.saveJobs(jobs)
    }

    private func refreshSignedInCache() async {
        var valid: Set<String> = []
        for acc in config.drives {
            if await drive.isSignedIn(acc) {
                valid.insert(acc.id)
            }
        }
        signedInIds = valid
    }

    private func startNetworkMonitoring() {
        pathMonitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self else { return }
                let wasOffline = !self.isOnline
                self.isOnline = online
                if online && wasOffline {
                    await self.resumeGoogle()
                    self.pump()
                }
            }
        }
        pathMonitor.start(queue: monitorQueue)
    }

    // MARK: - Client ID & Google Sign-In

    func saveGoogleClientID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == MayConstants.webClientIDWarning {
            return "Đây là Web Client ID của bản web cũ. Hãy tạo và dán iOS OAuth Client ID từ Google Cloud Console."
        }
        if !trimmed.isEmpty && MayConstants.reversedClientID(from: trimmed) == nil {
            return "Mã Client ID phải kết thúc bằng .apps.googleusercontent.com"
        }
        config.googleClientID = trimmed
        persistConfig()
        notify(trimmed.isEmpty ? "Đã xóa Client ID tuỳ chỉnh." : "Đã lưu Google iOS Client ID.")
        return nil
    }

    func signIn(expected: DriveAccount? = nil) {
        let clientID = effectiveClientID
        if clientID.isEmpty {
            showClientIDSheet = true
            return
        }

        Task {
            do {
                let result = try await auth.signIn(clientID: clientID, loginHint: expected?.label)
                let tempGrant = AccessGrant(
                    accountId: expected?.id ?? "",
                    token: result.accessToken,
                    expiresAt: Date().addingTimeInterval(TimeInterval(result.expiresIn))
                )
                var profile = try await drive.fetchProfile(using: tempGrant)

                if let expected, profile.id != expected.id {
                    throw MayError(.auth, "Vui lòng chọn đúng tài khoản \(expected.label).")
                }

                if let refreshToken = result.refreshToken, !refreshToken.isEmpty {
                    KeychainStore.shared.saveRefreshToken(refreshToken, for: profile.id)
                    profile.remembered = true
                } else {
                    profile.remembered = KeychainStore.shared.loadRefreshToken(for: profile.id) != nil
                }

                let finalGrant = AccessGrant(
                    accountId: profile.id,
                    token: result.accessToken,
                    expiresAt: Date().addingTimeInterval(TimeInterval(result.expiresIn))
                )
                await drive.primeGrant(finalGrant)

                if let idx = config.drives.firstIndex(where: { $0.id == profile.id }) {
                    config.drives[idx] = profile
                } else {
                    config.drives.append(profile)
                }
                persistConfig()
                await refreshSignedInCache()

                // Clear auth/full errors on waiting jobs routed to this account.
                var changed = false
                for i in jobs.indices {
                    guard !jobs[i].isUploaded else { continue }
                    let dest = jobs[i].route ?? jobs[i].target
                    if jobs[i].issue == "full" || (jobs[i].issue == "auth" && (dest == profile.id || dest == "auto")) {
                        jobs[i].issue = ""
                        jobs[i].error = ""
                        changed = true
                    }
                }
                if changed { persistJobs() }

                notify(profile.remembered ? "Đã ghi nhớ \(profile.label)" : "Đã đăng nhập \(profile.label) (phiên tạm)")
                pump()
                await syncGallery(for: profile)
            } catch let err as MayError {
                if err.code == .config {
                    showClientIDSheet = true
                }
                notify(err.message)
            } catch {
                notify(error.localizedDescription)
            }
        }
    }

    func resumeGoogle() async {
        guard isOnline else { return }
        let clientID = effectiveClientID
        guard !clientID.isEmpty else {
            await refreshSignedInCache()
            return
        }

        let accounts = config.drives.filter { $0.remembered }
        for acc in accounts {
            let cached = await drive.cachedGrant(for: acc.id)
            if cached == nil || cached!.needsProactiveRefresh {
                do {
                    _ = try await drive.renew(accountId: acc.id, clientID: clientID)
                    await refreshSignedInCache()
                    clearAuthErrors(for: acc.id)
                    if let updated = try? await drive.refreshInfo(for: acc, clientID: clientID) {
                        updateDriveAccount(updated)
                    }
                    Task { await syncGallery(for: acc) }
                } catch let err as MayError where err.code == .auth {
                    if let idx = config.drives.firstIndex(where: { $0.id == acc.id }) {
                        config.drives[idx].remembered = false
                        persistConfig()
                    }
                    await refreshSignedInCache()
                } catch {
                    // Transient network failure; keep remembered state.
                }
            }
        }
        await refreshSignedInCache()
        pump()
    }

    private func clearAuthErrors(for accountId: String) {
        var changed = false
        for i in jobs.indices {
            guard !jobs[i].isUploaded else { continue }
            let dest = jobs[i].route ?? jobs[i].target
            if jobs[i].issue == "auth" && (dest == accountId || dest == "auto") {
                jobs[i].issue = ""
                jobs[i].error = ""
                changed = true
            }
        }
        if changed { persistJobs() }
    }

    private func updateDriveAccount(_ updated: DriveAccount) {
        if let idx = config.drives.firstIndex(where: { $0.id == updated.id }) {
            config.drives[idx] = updated
            persistConfig()
        }
    }

    func refreshAllDrives() async {
        guard !isRefreshingDrives else { return }
        isRefreshingDrives = true
        notify("Đang kiểm tra dung lượng…")
        defer { isRefreshingDrives = false }

        let clientID = effectiveClientID
        for acc in config.drives {
            do {
                let refreshed = try await drive.refreshInfo(for: acc, clientID: clientID)
                updateDriveAccount(refreshed)
                await syncGallery(for: refreshed)
            } catch let err as MayError where err.code == .auth {
                if let idx = config.drives.firstIndex(where: { $0.id == acc.id }) {
                    config.drives[idx].offline = false
                    config.drives[idx].remembered = KeychainStore.shared.loadRefreshToken(for: acc.id) != nil
                }
            } catch {
                if let idx = config.drives.firstIndex(where: { $0.id == acc.id }) {
                    config.drives[idx].offline = true
                }
            }
        }
        persistConfig()
        await refreshSignedInCache()
        notify(config.drives.contains(where: { $0.offline }) ? "Có Drive chưa phản hồi." : "Đã cập nhật ảnh và dung lượng.")
    }

    func setUploadTarget(_ targetId: String) {
        config.target = targetId
        persistConfig()
        notify("Ảnh mới · \(destinationLabel(for: targetId))")
    }

    func canDisconnect(accountId: String) -> Bool {
        !pendingJobs.contains { $0.target == accountId || $0.route == accountId }
    }

    func disconnect(accountId: String) async {
        guard canDisconnect(accountId: accountId) else {
            notify("Gửi xong hoặc bỏ ảnh đang chờ trước khi ngắt kết nối.")
            return
        }
        await drive.disconnect(accountId: accountId)
        let removed = jobs.filter { $0.isUploaded && $0.route == accountId }
        for item in removed {
            store.deleteThumbnail(for: item.id)
            store.deleteDisplayImage(for: item.id)
            forgetCachedMedia(jobId: item.id)
        }
        jobs.removeAll { $0.isUploaded && $0.route == accountId }
        config.drives.removeAll { $0.id == accountId }
        if config.target == accountId {
            config.target = "auto"
        }
        persistConfig()
        persistJobs()
        await refreshSignedInCache()
        notify("Đã ngắt kết nối tài khoản trên máy này.")
    }

    // MARK: - Albums

    func selectAlbum(_ name: String) {
        guard config.albums.contains(name) else { return }
        config.album = name
        persistConfig()
    }

    func createAlbum(_ rawName: String) async throws -> String {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty,
              !name.contains("/"),
              !name.contains("\\"),
              !name.unicodeScalars.contains(where: { $0.value <= 0x1F }) else {
            throw MayError(.name)
        }
        if !config.albums.contains(name) {
            config.albums.insert(name, at: 0)
        }
        config.album = name
        persistConfig()

        let preferred: DriveAccount?
        if config.target == "auto" {
            preferred = config.drives.first { isSignedIn($0) && ($0.total == 0 || $0.total > $0.used) }
        } else {
            preferred = account(id: config.target)
        }

        if let preferred, isSignedIn(preferred), !effectiveClientID.isEmpty {
            do {
                _ = try await drive.albumFolderId(account: preferred, clientID: effectiveClientID, albumName: name)
                notify("Đã tạo thư mục trên \(preferred.label)")
            } catch {
                notify("Đã lưu trên máy. Sẽ tạo thư mục trên Drive khi gửi ảnh.")
            }
        } else {
            notify("Thư mục trên máy sẽ được tạo trên Drive khi gửi ảnh.")
        }
        return name
    }

    // MARK: - Import & Queue

    func importPickedFiles(_ files: [PickedMediaFile], album: String? = nil) {
        guard !files.isEmpty else { return }
        guard importingStatus.isEmpty else {
            notify("Chờ nhận hết đợt ảnh hiện tại.")
            for file in files {
                try? FileManager.default.removeItem(at: file.tempURL)
            }
            return
        }

        let targetAlbum = album ?? config.album
        let targetDrive = config.target

        Task {
            var count = 0
            var skipped = 0
            let total = files.count

            defer {
                importingStatus = ""
                pump()
            }

            for picked in files {
                count += 1
                if count == 1 || count % 3 == 0 || count == total {
                    importingStatus = "Đang nhận \(count) / \(total)"
                }

                let sanitizedName = MediaService.sanitizeFilename(
                    picked.suggestedName,
                    fallbackExt: MediaService.preferredExtension(for: picked.mimeType)
                )
                guard let mimeType = MediaService.resolveMimeType(filename: sanitizedName, fallback: picked.mimeType) else {
                    try? FileManager.default.removeItem(at: picked.tempURL)
                    skipped += 1
                    continue
                }

                do {
                    let result = try await Task.detached(priority: .userInitiated) {
                        let (hash, size) = try MediaService.hashAndSize(of: picked.tempURL)
                        let thumbData = MediaService.makeThumbnailData(from: picked.tempURL)
                        let displayData = MediaService.makeDisplayData(from: picked.tempURL)
                        return (hash, size, thumbData, displayData)
                    }.value

                    let hash = result.0
                    let size = result.1
                    let thumbData = result.2
                    let displayData = result.3

                    guard size > 0 else {
                        try? FileManager.default.removeItem(at: picked.tempURL)
                        skipped += 1
                        continue
                    }

                    let jobId = "\(hash)@\(targetAlbum)@\(targetDrive)"
                    let isDuplicate = jobs.contains { existing in
                        existing.id == jobId ||
                        (existing.isUploaded &&
                         existing.hash.lowercased() == hash.lowercased() &&
                         existing.album == targetAlbum &&
                         (targetDrive == "auto" || existing.route == targetDrive))
                    }

                    if isDuplicate {
                        try? FileManager.default.removeItem(at: picked.tempURL)
                        skipped += 1
                        continue
                    }

                    _ = try store.storePendingFile(from: picked.tempURL, for: jobId)
                    if let thumbData {
                        store.saveThumbnailData(thumbData, for: jobId)
                        if let img = UIImage(data: thumbData) {
                            thumbCache.setObject(img, forKey: jobId as NSString)
                        }
                    }
                    if let displayData {
                        store.saveDisplayData(displayData, for: jobId)
                    }

                    let newJob = PhotoJob(
                        id: jobId,
                        name: sanitizedName,
                        type: mimeType,
                        hash: hash,
                        album: targetAlbum,
                        target: targetDrive,
                        route: nil,
                        created: Date().timeIntervalSince1970 * 1000,
                        size: size,
                        file: nil,
                        folder: nil,
                        label: nil,
                        remoteId: nil,
                        remoteFolder: nil,
                        error: "",
                        issue: ""
                    )

                    jobs.insert(newJob, at: 0)
                    persistJobs()
                    pump()
                } catch {
                    try? FileManager.default.removeItem(at: picked.tempURL)
                    skipped += 1
                }
            }

            if skipped > 0 {
                notify("Đã bỏ qua \(skipped) ảnh trùng, rỗng hoặc sai định dạng.")
            } else if !hasAnySignedInDrive {
                notify("Ảnh đang chờ trên máy. Kết nối Drive để sao lưu.")
            } else {
                notify("Đã thêm \(total) ảnh vào hàng đợi.")
            }
        }
    }

    func togglePause() {
        paused.toggle()
        if !paused {
            pump()
        }
    }

    func retryFailed(jobId: String? = nil) {
        var changed = false
        for i in jobs.indices {
            guard !jobs[i].isUploaded, !jobs[i].error.isEmpty else { continue }
            if let jobId, jobs[i].id != jobId { continue }
            jobs[i].error = ""
            jobs[i].issue = ""
            changed = true
        }
        if changed {
            persistJobs()
        }
        paused = false
        pump()
    }

    func removePendingJob(_ job: PhotoJob) {
        guard activeUploadJobId != job.id, !job.isUploaded else { return }
        store.deletePendingFile(for: job.id)
        store.deleteThumbnail(for: job.id)
        store.deleteDisplayImage(for: job.id)
        forgetCachedMedia(jobId: job.id)
        jobs.removeAll { $0.id == job.id }
        persistJobs()
    }

    private func beginUploadBackgroundTask() {
        endUploadBackgroundTask()
        uploadBgTask = UIApplication.shared.beginBackgroundTask(withName: "MayPhotoUpload") { [weak self] in
            Task { @MainActor [weak self] in
                self?.endUploadBackgroundTask()
            }
        }
    }

    private func endUploadBackgroundTask() {
        guard uploadBgTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(uploadBgTask)
        uploadBgTask = .invalid
    }

    func pump() {
        guard !isPumping, !paused, isOnline, hasAnySignedInDrive else { return }
        let clientID = effectiveClientID
        guard !clientID.isEmpty else { return }

        isPumping = true
        beginUploadBackgroundTask()
        Task {
            defer {
                self.isPumping = false
                self.activeUploadJobId = nil
                self.endUploadBackgroundTask()
            }

            while !self.paused && self.isOnline && self.hasAnySignedInDrive {
                // Upload oldest pending job without error first (same FIFO order as web Mây).
                guard let nextJob = self.jobs.reversed().first(where: { !$0.isUploaded && $0.error.isEmpty }) else {
                    break
                }
                self.activeUploadJobId = nextJob.id
                do {
                    try await self.uploadJob(nextJob, clientID: clientID, fullAccounts: [])
                } catch let err as MayError {
                    self.markJobError(jobId: nextJob.id, code: err.code.rawValue, message: err.message)
                } catch {
                    self.markJobError(jobId: nextJob.id, code: "drive", message: MayError.defaultMessage(for: .drive))
                }
                self.activeUploadJobId = nil
                await self.refreshSignedInCache()
            }
        }
    }

    private func markJobError(jobId: String, code: String, message: String) {
        guard let idx = jobs.firstIndex(where: { $0.id == jobId }) else { return }
        jobs[idx].issue = code
        jobs[idx].error = message
        persistJobs()
    }

    private func uploadJob(_ initialJob: PhotoJob, clientID: String, fullAccounts: Set<String>) async throws {
        var full = fullAccounts
        guard let jobIndex = jobs.firstIndex(where: { $0.id == initialJob.id }) else { return }
        var job = jobs[jobIndex]

        let fileURL = store.pendingFileURL(for: job.id)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw MayError(.file, "Thiếu bản trên máy. Chọn lại ảnh gốc.")
        }

        if job.hash.count != 64 {
            let (hash, size) = try await Task.detached(priority: .utility) {
                try MediaService.hashAndSize(of: fileURL)
            }.value
            job.hash = hash
            job.size = size
            updateJob(job)
        }

        let fixedId: String? = job.route ?? (job.target != "auto" ? job.target : nil)
        let candidates: [DriveAccount]
        if let fixedId {
            if let acc = account(id: fixedId) {
                candidates = [acc]
            } else {
                candidates = []
            }
        } else {
            candidates = config.drives.filter { isSignedIn($0) }
        }

        guard !candidates.isEmpty else {
            throw MayError(.auth)
        }

        for acc in candidates {
            guard isSignedIn(acc) else {
                throw MayError(.auth)
            }
            if full.contains(acc.id) || (job.route == nil && acc.total > 0 && acc.used + job.size > acc.total) {
                continue
            }

            job.route = acc.id
            updateJob(job)

            let currentJobId = job.id
            let jobSnapshot = job
            let receipt: DriveUploadReceipt
            do {
                receipt = try await drive.sendImage(
                    account: acc,
                    clientID: clientID,
                    job: jobSnapshot,
                    fileURL: fileURL
                ) { [weak self] remoteId, remoteFolder in
                    await MainActor.run {
                        guard let self, let idx = self.jobs.firstIndex(where: { $0.id == currentJobId }) else { return }
                        self.jobs[idx].remoteId = remoteId
                        self.jobs[idx].remoteFolder = remoteFolder
                        self.persistJobs()
                    }
                }
            } catch let err as MayError {
                if err.status == 404 {
                    await drive.clearFolders()
                }
                if err.code != .full {
                    throw err
                }
                if let accIdx = config.drives.firstIndex(where: { $0.id == acc.id }) {
                    config.drives[accIdx].used = config.drives[accIdx].total
                    persistConfig()
                }
                job.route = nil
                job.remoteId = nil
                job.remoteFolder = nil
                updateJob(job)
                full.insert(acc.id)

                if job.target == "auto" {
                    try await uploadJob(job, clientID: clientID, fullAccounts: full)
                    return
                }
                throw err
            }

            // Upload verified! Update account usage, finalize job, and remove queued full-size file.
            if let accIdx = config.drives.firstIndex(where: { $0.id == acc.id }) {
                config.drives[accIdx].used += job.size
                persistConfig()
            }

            job.file = receipt.fileId
            job.folder = receipt.folderId
            job.remoteId = receipt.fileId
            job.remoteFolder = receipt.folderId
            job.label = acc.label
            job.error = ""
            job.issue = ""
            updateJob(job)
            store.deletePendingFile(for: job.id)
            return
        }

        if fixedId == nil && config.drives.contains(where: { !isSignedIn($0) }) {
            throw MayError(.auth)
        }
        throw MayError(.full)
    }

    private func updateJob(_ job: PhotoJob) {
        if let idx = jobs.firstIndex(where: { $0.id == job.id }) {
            jobs[idx] = job
            persistJobs()
        }
    }

    // MARK: - Sync Gallery from Drive

    func syncGallery(for account: DriveAccount) async {
        guard isSignedIn(account), !scanningAccounts.contains(account.id) else { return }
        let clientID = effectiveClientID
        guard !clientID.isEmpty else { return }

        scanningAccounts.insert(account.id)
        defer { scanningAccounts.remove(account.id) }

        do {
            let snapshot = try await drive.fetchGallerySnapshot(account: account, clientID: clientID)

            var configChanged = false
            for albumName in snapshot.discoveredAlbums {
                if !config.albums.contains(albumName) {
                    config.albums.append(albumName)
                    configChanged = true
                }
            }
            if configChanged { persistConfig() }

            let knownIds = Set(jobs.flatMap { [$0.file, $0.remoteId] }.compactMap { $0 })
            var newJobs: [PhotoJob] = []

            for photo in snapshot.photos {
                if knownIds.contains(photo.fileId) { continue }
                if !photo.hash.isEmpty {
                    let pendingMatch = jobs.contains { existing in
                        !existing.isUploaded &&
                        existing.album == photo.album &&
                        existing.hash.lowercased() == photo.hash.lowercased() &&
                        (existing.route == nil || existing.route == account.id)
                    }
                    if pendingMatch { continue }
                }

                let synced = PhotoJob(
                    id: "drive:\(account.id):\(photo.fileId)",
                    name: photo.name,
                    type: photo.mimeType,
                    hash: photo.hash,
                    album: photo.album,
                    target: account.id,
                    route: account.id,
                    created: photo.created,
                    size: photo.size,
                    file: photo.fileId,
                    folder: photo.folderId,
                    label: account.label,
                    remoteId: nil,
                    remoteFolder: nil,
                    error: "",
                    issue: ""
                )
                newJobs.append(synced)
            }

            if !newJobs.isEmpty {
                jobs.append(contentsOf: newJobs)
                jobs.sort { $0.created > $1.created }
                persistJobs()
            }
        } catch {
            notify("Chưa đọc hết album từ Drive. Thử cập nhật trong mục Drive.")
        }
    }

    // MARK: - Thumbnails, Instant Retina Display Cache & Prefetch

    func cachedThumbnail(for jobId: String) -> UIImage? {
        thumbCache.object(forKey: jobId as NSString)
    }

    func cachedDisplayImage(for jobId: String) -> UIImage? {
        displayImageCache.object(forKey: jobId as NSString)
    }

    /// Preloads decoded full-screen Retina images for adjacent photos (i±1, i±2) so swiping is instantaneous.
    func prefetchLightbox(items: [PhotoJob], around index: Int) {
        prefetchTask?.cancel()
        let offsets = [0, 1, -1, 2, -2]
        var targets: [PhotoJob] = []
        for offset in offsets {
            let idx = index + offset
            if idx >= 0 && idx < items.count {
                targets.append(items[idx])
            }
        }
        prefetchTask = Task { [weak self] in
            guard let self else { return }
            for job in targets {
                if Task.isCancelled { return }
                if self.displayImageCache.object(forKey: job.id as NSString) != nil { continue }
                _ = try? await self.loadDisplayImage(for: job)
            }
        }
    }

    func loadDisplayImage(for job: PhotoJob) async throws -> UIImage {
        if let cached = displayImageCache.object(forKey: job.id as NSString) {
            return cached
        }
        if let existing = loadingDisplay[job.id] {
            return try await existing.value
        }

        let jobId = job.id
        let isUploaded = job.isUploaded
        let storeRef = self.store

        let task = Task<UIImage, Error> { [weak self] in
            guard let self else { throw MayError(.drive) }

            // 1. Pending photo on local flash: decode crisp 2048px Retina directly off main thread.
            if !isUploaded {
                let pendingURL = storeRef.pendingFileURL(for: jobId)
                if FileManager.default.fileExists(atPath: pendingURL.path) {
                    let decoded: (UIImage?, Data?) = await Task.detached(priority: .userInitiated) {
                        let img = MediaService.decodeForDisplay(fileURL: pendingURL, maxPixelSize: 2048)
                        let disp = storeRef.loadDisplayData(for: jobId) == nil
                            ? MediaService.makeDisplayData(from: pendingURL)
                            : nil
                        return (img, disp)
                    }.value
                    if let disp = decoded.1 {
                        storeRef.saveDisplayData(disp, for: jobId)
                    }
                    if let img = decoded.0 {
                        self.displayImageCache.setObject(img, forKey: jobId as NSString)
                        return img
                    }
                }
            }

            // 2. Cached 1600px Retina display copy on flash (~3-5ms load, razor sharp on iPhone!).
            let diskImage: UIImage? = await Task.detached(priority: .userInitiated) {
                guard let data = storeRef.loadDisplayData(for: jobId) else { return nil }
                return MediaService.decodeForDisplay(data: data)
            }.value
            if let diskImage {
                self.displayImageCache.setObject(diskImage, forKey: jobId as NSString)
                return diskImage
            }

            // 3. Download full original from Drive, persist 1600px Retina copy + thumb for instant future opens.
            let originalData = try await self.fetchOriginalData(for: job, cacheForViewing: true)
            let decoded: (UIImage?, Data?, Data?) = await Task.detached(priority: .userInitiated) {
                let img = MediaService.decodeForDisplay(data: originalData)
                let disp = MediaService.makeDisplayData(from: originalData)
                let thumb = storeRef.loadThumbnailData(for: jobId) == nil
                    ? MediaService.makeThumbnailData(from: originalData)
                    : nil
                return (img, disp, thumb)
            }.value

            if let disp = decoded.1 {
                storeRef.saveDisplayData(disp, for: jobId)
            }
            if let thumb = decoded.2 {
                storeRef.saveThumbnailData(thumb, for: jobId)
                if let thumbImg = UIImage(data: thumb) {
                    self.thumbCache.setObject(thumbImg, forKey: jobId as NSString)
                }
            }
            guard let img = decoded.0 else {
                throw MayError(.file, "Không thể hiển thị định dạng ảnh này.")
            }
            self.displayImageCache.setObject(img, forKey: jobId as NSString)
            return img
        }

        loadingDisplay[jobId] = task
        defer { loadingDisplay.removeValue(forKey: jobId) }
        return try await task.value
    }

    func prepareShareURL(for job: PhotoJob) async -> URL? {
        if !job.isUploaded {
            return store.makeTemporaryCopyForSharing(job: job)
        }
        if let data = try? await fetchOriginalData(for: job, cacheForViewing: true) {
            return store.writeTemporaryFileForSharing(data: data, name: job.name)
        }
        if let disp = store.loadDisplayData(for: job.id) {
            return store.writeTemporaryFileForSharing(data: disp, name: job.name)
        }
        return nil
    }

    func loadThumbnail(for job: PhotoJob) async -> UIImage? {
        if let cached = thumbCache.object(forKey: job.id as NSString) {
            return cached
        }
        if let existingTask = loadingThumbs[job.id] {
            return await existingTask.value
        }

        let task = Task<UIImage?, Never> { [weak self] in
            guard let self else { return nil }
            if let diskData = self.store.loadThumbnailData(for: job.id),
               let img = UIImage(data: diskData) {
                self.thumbCache.setObject(img, forKey: job.id as NSString)
                return img
            }

            if !job.isUploaded {
                let pendingURL = self.store.pendingFileURL(for: job.id)
                let thumbData = await Task.detached(priority: .utility) {
                    MediaService.makeThumbnailData(from: pendingURL)
                }.value
                if let thumbData, let img = UIImage(data: thumbData) {
                    self.store.saveThumbnailData(thumbData, for: job.id)
                    self.thumbCache.setObject(img, forKey: job.id as NSString)
                    return img
                }
                return nil
            }

            // Uploaded photo without a local thumbnail yet: fetch original from Drive, save BOTH thumb & Retina display copy.
            guard let data = try? await self.fetchOriginalData(for: job, cacheForViewing: false) else {
                return nil
            }
            let generated: (Data?, Data?) = await Task.detached(priority: .utility) {
                let thumb = MediaService.makeThumbnailData(from: data)
                let disp = MediaService.makeDisplayData(from: data)
                return (thumb, disp)
            }.value
            guard let thumbData = generated.0, let img = UIImage(data: thumbData) else { return nil }

            if self.jobs.contains(where: { $0.id == job.id }) && self.account(id: job.route) != nil {
                self.store.saveThumbnailData(thumbData, for: job.id)
                if let disp = generated.1 {
                    self.store.saveDisplayData(disp, for: job.id)
                }
            }
            self.thumbCache.setObject(img, forKey: job.id as NSString)
            return img
        }

        loadingThumbs[job.id] = task
        let image = await task.value
        loadingThumbs.removeValue(forKey: job.id)
        return image
    }

    func fetchOriginalData(for job: PhotoJob, cacheForViewing: Bool) async throws -> Data {
        if let cached = recentOriginals[job.id] {
            recentOrder.removeAll { $0 == job.id }
            recentOrder.append(job.id)
            return cached
        }

        if let existing = loadingOriginals[job.id] {
            let data = try await existing.value
            if cacheForViewing {
                rememberOriginal(data, for: job.id)
            }
            return data
        }

        let clientID = effectiveClientID
        let task = Task<Data, Error> { [weak self] in
            guard let self else { throw MayError(.drive) }
            if !job.isUploaded {
                let url = self.store.pendingFileURL(for: job.id)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw MayError(.file, "Ảnh không còn trong hàng đợi.")
                }
                return try Data(contentsOf: url)
            }

            guard let fileId = job.file,
                  let acc = self.account(id: job.route),
                  self.isSignedIn(acc) else {
                throw MayError(.auth)
            }
            return try await self.drive.downloadFileData(account: acc, clientID: clientID, fileId: fileId)
        }

        loadingOriginals[job.id] = task
        defer { loadingOriginals.removeValue(forKey: job.id) }

        let data = try await task.value
        if cacheForViewing {
            rememberOriginal(data, for: job.id)
        }
        return data
    }

    private func rememberOriginal(_ data: Data, for jobId: String) {
        let maxBytes = 48 * 1024 * 1024
        guard data.count <= maxBytes else { return }
        if let old = recentOriginals[jobId] {
            recentBytes -= old.count
            recentOrder.removeAll { $0 == jobId }
        }
        recentOriginals[jobId] = data
        recentOrder.append(jobId)
        recentBytes += data.count

        while recentOrder.count > 8 || recentBytes > maxBytes {
            let oldest = recentOrder.removeFirst()
            if let removed = recentOriginals.removeValue(forKey: oldest) {
                recentBytes -= removed.count
            }
        }
    }

    private func forgetCachedMedia(jobId: String) {
        thumbCache.removeObject(forKey: jobId as NSString)
        displayImageCache.removeObject(forKey: jobId as NSString)
        if let removed = recentOriginals.removeValue(forKey: jobId) {
            recentBytes -= removed.count
        }
        recentOrder.removeAll { $0 == jobId }
    }
}
