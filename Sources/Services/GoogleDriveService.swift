import Foundation

struct DriveUploadReceipt: Sendable {
    let fileId: String
    let folderId: String
}

struct SyncedDrivePhoto: Sendable {
    let fileId: String
    let folderId: String
    let album: String
    let name: String
    let hash: String
    let size: Int64
    let duration: Double?
    let created: TimeInterval
    let mimeType: String
}

struct DriveGallerySnapshot: Sendable {
    let discoveredAlbums: [String]
    let photos: [SyncedDrivePhoto]
}

private struct DriveErrorEnvelope: Decodable {
    struct Inner: Decodable {
        struct ReasonItem: Decodable {
            let reason: String?
        }
        let errors: [ReasonItem]?
    }
    let error: Inner?
}

private struct DriveAboutResponse: Decodable {
    struct User: Decodable {
        let permissionId: String?
        let emailAddress: String?
        let displayName: String?
    }
    struct StorageQuota: Decodable {
        let limit: String?
        let usage: String?
    }
    let user: User?
    let storageQuota: StorageQuota?
}

private struct DriveFileMetadata: Decodable {
    struct VideoMetadata: Decodable {
        let durationMillis: String?
    }
    let id: String?
    let name: String?
    let size: String?
    let sha256Checksum: String?
    let parents: [String]?
    let trashed: Bool?
    let mimeType: String?
    let createdTime: String?
    let thumbnailLink: String?
    let videoMediaMetadata: VideoMetadata?
    let appProperties: [String: String]?

    var sizeInt64: Int64 {
        Int64(size ?? "") ?? 0
    }

    var durationSeconds: Double? {
        guard let raw = videoMediaMetadata?.durationMillis, let ms = Double(raw), ms > 0 else { return nil }
        return ms / 1000.0
    }
}

private struct DriveFilesListResponse: Decodable {
    let nextPageToken: String?
    let files: [DriveFileMetadata]?
}

private struct DriveGenerateIdsResponse: Decodable {
    let ids: [String]?
}

private final class UploadProgressDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: (@Sendable (Int64, Int64) -> Void)?

    init(onProgress: (@Sendable (Int64, Int64) -> Void)? = nil) {
        self.onProgress = onProgress
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        onProgress?(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Never treat Google Drive's HTTP 308 Resume Incomplete as a redirect.
        completionHandler(nil)
    }
}

actor GoogleDriveService {
    static let shared = GoogleDriveService()

    private let apiBase = "https://www.googleapis.com/drive/v3"
    private let uploadBase = "https://www.googleapis.com/upload/drive/v3/files"
    private let fileFields = "id,size,sha256Checksum,parents,trashed"
    static let resumableChunkSize: Int64 = 16 * 1024 * 1024 // 16 MB (exact multiple of 256 KiB)
    static let thermalChunkSize: Int64 = 8 * 1024 * 1024 // 8 MB when device is hot or in Low Power Mode

    private let session: URLSession
    private let uploadSession: URLSession
    private var grants: [String: AccessGrant] = [:]
    private var renewingTasks: [String: Task<AccessGrant, Error>] = [:]
    private var folderTasks: [String: Task<String, Error>] = [:]
    private var thumbnailLinks: [String: String] = [:]
    private var idPoolByAccount: [String: [String]] = [:]

    private let isoWithFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private let isoPlain: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 1800
        cfg.httpMaximumConnectionsPerHost = 6
        cfg.waitsForConnectivity = true
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: cfg)

        let upCfg = URLSessionConfiguration.default
        upCfg.timeoutIntervalForRequest = 120
        upCfg.timeoutIntervalForResource = 3600
        upCfg.httpMaximumConnectionsPerHost = 6
        upCfg.waitsForConnectivity = true
        upCfg.allowsExpensiveNetworkAccess = true
        upCfg.allowsConstrainedNetworkAccess = true
        upCfg.urlCache = nil
        upCfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.uploadSession = URLSession(configuration: upCfg)
    }

    func primeGrant(_ grant: AccessGrant) {
        grants[grant.accountId] = grant
        KeychainStore.shared.saveGrant(grant)
    }

    func cachedGrant(for accountId: String) -> AccessGrant? {
        if let mem = grants[accountId] {
            return mem
        }
        if let stored = KeychainStore.shared.loadGrant(for: accountId) {
            grants[accountId] = stored
            return stored
        }
        return nil
    }

    func isSignedIn(_ account: DriveAccount) -> Bool {
        if account.remembered, KeychainStore.shared.loadRefreshToken(for: account.id) != nil {
            return true
        }
        if let grant = cachedGrant(for: account.id), grant.isUsable {
            return true
        }
        return false
    }

    func expire(accountId: String) {
        grants.removeValue(forKey: accountId)
        KeychainStore.shared.deleteGrant(for: accountId)
        idPoolByAccount.removeValue(forKey: accountId)
        let prefix = "\(accountId):"
        folderTasks = folderTasks.filter { !$0.key.hasPrefix(prefix) }
    }

    func clearFolders() {
        folderTasks.removeAll()
    }

    func disconnect(accountId: String) async {
        let refresh = KeychainStore.shared.loadRefreshToken(for: accountId)
        expire(accountId: accountId)
        KeychainStore.shared.clearAccount(accountId)
        if let refresh, !refresh.isEmpty {
            await GoogleAuthService.shared.revokeToken(refresh)
        }
    }

    func renew(accountId: String, clientID: String) async throws -> AccessGrant {
        if let existing = renewingTasks[accountId] {
            return try await existing.value
        }

        let task = Task<AccessGrant, Error> {
            guard let refreshToken = KeychainStore.shared.loadRefreshToken(for: accountId), !refreshToken.isEmpty else {
                throw MayError(.auth)
            }
            let result = try await GoogleAuthService.shared.refreshAccessToken(
                refreshToken: refreshToken,
                clientID: clientID
            )
            if let rotated = result.refreshToken, !rotated.isEmpty {
                KeychainStore.shared.saveRefreshToken(rotated, for: accountId)
            }
            let grant = AccessGrant(
                accountId: accountId,
                token: result.accessToken,
                expiresAt: Date().addingTimeInterval(TimeInterval(result.expiresIn))
            )
            self.primeGrant(grant)
            return grant
        }

        renewingTasks[accountId] = task
        defer { renewingTasks.removeValue(forKey: accountId) }

        do {
            return try await task.value
        } catch let err as MayError where err.code == .auth {
            expire(accountId: accountId)
            KeychainStore.shared.deleteRefreshToken(for: accountId)
            throw err
        }
    }

    private func freshGrant(for account: DriveAccount, clientID: String) async throws -> AccessGrant {
        if let grant = cachedGrant(for: account.id), grant.isUsable {
            return grant
        }
        guard account.remembered else {
            throw MayError(.auth)
        }
        return try await renew(accountId: account.id, clientID: clientID)
    }

    func freshAccessToken(for account: DriveAccount, clientID: String, forceRefresh: Bool = false) async throws -> String {
        if forceRefresh && account.remembered {
            let renewed = try await renew(accountId: account.id, clientID: clientID)
            return renewed.token
        }
        let grant = try await freshGrant(for: account, clientID: clientID)
        return grant.token
    }

    func fetchProfile(using grant: AccessGrant) async throws -> DriveAccount {
        let url = URL(string: "\(apiBase)/about?fields=user(permissionId,emailAddress,displayName),storageQuota(limit,usage)")!
        let (data, _) = try await googleRequest(grant: grant, url: url)
        let decoded = try JSONDecoder().decode(DriveAboutResponse.self, from: data)
        guard let user = decoded.user, let pid = user.permissionId, !pid.isEmpty,
              let quota = decoded.storageQuota else {
            throw MayError(.drive)
        }
        let label = (user.emailAddress?.isEmpty == false ? user.emailAddress : nil)
            ?? (user.displayName?.isEmpty == false ? user.displayName : nil)
            ?? "Google Drive"
        return DriveAccount(
            id: pid,
            label: label,
            total: Int64(quota.limit ?? "") ?? 0,
            used: Int64(quota.usage ?? "") ?? 0,
            offline: false,
            remembered: KeychainStore.shared.loadRefreshToken(for: pid) != nil
        )
    }

    func refreshInfo(for account: DriveAccount, clientID: String) async throws -> DriveAccount {
        let grant = try await freshGrant(for: account, clientID: clientID)
        let profile = try await fetchProfile(using: grant)
        guard profile.id == account.id else {
            throw MayError(.auth)
        }
        return profile
    }

    private func callDrive(
        account: DriveAccount,
        clientID: String,
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let grant = try await freshGrant(for: account, clientID: clientID)
            return try await googleRequest(grant: grant, url: url, method: method, headers: headers, body: body)
        } catch let err as MayError where err.code == .auth && account.remembered {
            let grant = try await renew(accountId: account.id, clientID: clientID)
            return try await googleRequest(grant: grant, url: url, method: method, headers: headers, body: body)
        }
    }

    private func callDriveUploadFile(
        account: DriveAccount,
        clientID: String,
        url: URL,
        mimeType: String,
        fileURL: URL,
        jobId: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> (Data, HTTPURLResponse) {
        do {
            let grant = try await freshGrant(for: account, clientID: clientID)
            return try await googleUploadFile(
                grant: grant,
                url: url,
                mimeType: mimeType,
                fileURL: fileURL,
                jobId: jobId,
                onProgress: onProgress
            )
        } catch let err as MayError where err.code == .auth && account.remembered {
            let grant = try await renew(accountId: account.id, clientID: clientID)
            return try await googleUploadFile(
                grant: grant,
                url: url,
                mimeType: mimeType,
                fileURL: fileURL,
                jobId: jobId,
                onProgress: onProgress
            )
        }
    }

    private func googleRequest(
        grant: AccessGrant,
        url: URL,
        method: String = "GET",
        headers: [String: String] = [:],
        body: Data? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        request.httpBody = body

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw MayError(.drive)
        }

        guard let http = response as? HTTPURLResponse else {
            throw MayError(.drive)
        }
        try handleHTTPStatus(http.statusCode, data: data, grant: grant)
        return (data, http)
    }

    private func googleUploadFile(
        grant: AccessGrant,
        url: URL,
        mimeType: String,
        fileURL: URL,
        jobId: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")
        request.setValue(mimeType, forHTTPHeaderField: "Content-Type")

        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await BackgroundUploadCoordinator.shared.uploadWholeFile(
                request: request,
                fileURL: fileURL,
                taskDescription: jobId,
                onProgress: onProgress
            )
        } catch is CancellationError {
            throw CancellationError()
        } catch let err as MayError {
            throw err
        } catch {
            throw MayError(.drive)
        }

        try handleHTTPStatus(http.statusCode, data: data, grant: grant)
        return (data, http)
    }

    private func handleHTTPStatus(_ status: Int, data: Data, grant: AccessGrant) throws {
        if (200...299).contains(status) { return }
        let env = try? JSONDecoder().decode(DriveErrorEnvelope.self, from: data)
        let reason = env?.error?.errors?.first?.reason ?? ""

        if status == 401 {
            if grants[grant.accountId] == grant {
                expire(accountId: grant.accountId)
            }
            throw MayError(.auth, status: 401)
        }
        if reason == "storageQuotaExceeded" {
            throw MayError(.full, status: status)
        }
        if status == 429 || reason == "userRateLimitExceeded" || reason == "rateLimitExceeded" {
            throw MayError(.drive, "Drive đang giới hạn tốc độ. Thử lại sau ít phút.", status: status)
        }
        if status == 403 {
            throw MayError(.drive, "Google từ chối truy cập. Kiểm tra quyền Drive của Mây.", status: 403)
        }
        throw MayError(.drive, status: status)
    }

    private func driveQuoted(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return "'\(escaped)'"
    }

    private func findDriveFile(
        account: DriveAccount,
        clientID: String,
        query: String,
        fields: String
    ) async throws -> DriveFileMetadata? {
        var pageToken: String? = nil
        repeat {
            var components = URLComponents(string: "\(apiBase)/files")!
            var items = [
                URLQueryItem(name: "q", value: "trashed = false and \(query)"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(\(fields))"),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "pageSize", value: "10")
            ]
            if let pageToken {
                items.append(URLQueryItem(name: "pageToken", value: pageToken))
            }
            components.queryItems = items

            let (data, _) = try await callDrive(account: account, clientID: clientID, url: components.url!)
            let decoded = try JSONDecoder().decode(DriveFilesListResponse.self, from: data)
            if let first = decoded.files?.first {
                return first
            }
            pageToken = decoded.nextPageToken
        } while pageToken != nil
        return nil
    }

    func folderId(account: DriveAccount, clientID: String, parent: String, name: String) async throws -> String {
        let key = "\(account.id):\(parent):\(name)"
        if let existing = folderTasks[key] {
            return try await existing.value
        }

        let task = Task<String, Error> {
            let folderMime = "application/vnd.google-apps.folder"
            let query = "\(self.driveQuoted(parent)) in parents and name = \(self.driveQuoted(name)) and mimeType = \(self.driveQuoted(folderMime))"
            if let found = try await self.findDriveFile(account: account, clientID: clientID, query: query, fields: "id"),
               let id = found.id, !id.isEmpty {
                return id
            }

            let url = URL(string: "\(self.apiBase)/files?fields=id")!
            let payload: [String: Any] = [
                "name": name,
                "mimeType": folderMime,
                "parents": [parent]
            ]
            let body = try JSONSerialization.data(withJSONObject: payload)
            let (data, _) = try await self.callDrive(
                account: account,
                clientID: clientID,
                url: url,
                method: "POST",
                headers: ["Content-Type": "application/json"],
                body: body
            )
            let created = try JSONDecoder().decode(DriveFileMetadata.self, from: data)
            guard let id = created.id, !id.isEmpty else {
                throw MayError(.drive)
            }
            return id
        }

        folderTasks[key] = task
        do {
            return try await task.value
        } catch {
            folderTasks.removeValue(forKey: key)
            throw error
        }
    }

    func albumFolderId(account: DriveAccount, clientID: String, albumName: String) async throws -> String {
        let rootId = try await folderId(
            account: account,
            clientID: clientID,
            parent: "root",
            name: MayConstants.rootDriveFolderName
        )
        return try await folderId(account: account, clientID: clientID, parent: rootId, name: albumName)
    }

    private func verifyReceipt(job: PhotoJob, file: DriveFileMetadata, folder: String) throws -> DriveUploadReceipt {
        guard let fileId = file.id, !fileId.isEmpty,
              file.trashed != true,
              file.parents?.contains(folder) == true,
              file.sizeInt64 == job.size,
              file.sha256Checksum?.lowercased() == job.hash.lowercased() else {
            throw MayError(.file)
        }
        return DriveUploadReceipt(fileId: fileId, folderId: folder)
    }

    private func nextRemoteFileId(account: DriveAccount, clientID: String) async throws -> String {
        if var pool = idPoolByAccount[account.id], let reused = pool.popLast() {
            idPoolByAccount[account.id] = pool
            return reused
        }
        let genURL = URL(string: "\(apiBase)/files/generateIds?count=50&space=drive")!
        let (data, _) = try await callDrive(account: account, clientID: clientID, url: genURL)
        let decoded = try JSONDecoder().decode(DriveGenerateIdsResponse.self, from: data)
        guard var ids = decoded.ids, let first = ids.popLast(), !first.isEmpty else {
            throw MayError(.drive)
        }
        idPoolByAccount[account.id] = ids
        return first
    }

    private enum ResumableProbeResult {
        case incomplete(nextOffset: Int64)
        case completed(DriveFileMetadata)
        case expired
    }

    private func queryResumableStatus(
        account: DriveAccount,
        clientID: String,
        uploadURL: URL,
        totalSize: Int64
    ) async throws -> ResumableProbeResult {
        var retriedAuth = false
        while true {
            let grant = try await freshGrant(for: account, clientID: clientID)
            var req = URLRequest(url: uploadURL)
            req.httpMethod = "PUT"
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")
            req.setValue("bytes */\(totalSize)", forHTTPHeaderField: "Content-Range")

            let delegate = UploadProgressDelegate(onProgress: nil)
            let (data, response): (Data, URLResponse)
            do {
                (data, response) = try await uploadSession.upload(for: req, from: Data(), delegate: delegate)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw MayError(.drive)
            }

            guard let http = response as? HTTPURLResponse else {
                throw MayError(.drive)
            }

            if http.statusCode == 308 {
                let next = parseUploadedRangeEnd(from: http).map { $0 + 1 } ?? 0
                return .incomplete(nextOffset: max(0, min(totalSize, next)))
            }
            if (200...299).contains(http.statusCode) {
                let meta = try JSONDecoder().decode(DriveFileMetadata.self, from: data)
                return .completed(meta)
            }
            if http.statusCode == 404 || http.statusCode == 410 {
                return .expired
            }
            if http.statusCode == 401 && !retriedAuth && account.remembered {
                retriedAuth = true
                _ = try await renew(accountId: account.id, clientID: clientID)
                continue
            }
            try handleHTTPStatus(http.statusCode, data: data, grant: grant)
            return .expired
        }
    }

    private func parseUploadedRangeEnd(from response: HTTPURLResponse) -> Int64? {
        guard let raw = response.value(forHTTPHeaderField: "Range") else { return nil }
        guard let dash = raw.lastIndex(of: "-") else { return nil }
        let tail = String(raw[raw.index(after: dash)...]).trimmingCharacters(in: .whitespaces)
        return Int64(tail)
    }

    private func uploadFileInChunks(
        account: DriveAccount,
        clientID: String,
        uploadURL: URL,
        mimeType: String,
        fileURL: URL,
        jobId: String,
        totalSize: Int64,
        startOffset: Int64,
        chunkSize: Int64,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> DriveFileMetadata {
        // Google Drive resumable chunks must be exact multiples of 256 KiB (except final chunk).
        let granularity: Int64 = 256 * 1024
        let effectiveChunk = max(granularity, (chunkSize / granularity) * granularity)
        var offset = startOffset
        var transientRetries = 0
        onProgress?(offset, totalSize)

        while offset < totalSize {
            try Task.checkCancellation()
            let remaining = totalSize - offset
            let chunkLen = Int(min(effectiveChunk, remaining))
            let chunkOffset = offset
            let chunkEnd = chunkOffset + Int64(chunkLen) - 1
            let grant = try await freshGrant(for: account, clientID: clientID)

            var req = URLRequest(url: uploadURL)
            req.httpMethod = "PUT"
            req.cachePolicy = .reloadIgnoringLocalCacheData
            req.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")
            req.setValue(mimeType, forHTTPHeaderField: "Content-Type")
            req.setValue("bytes \(chunkOffset)-\(chunkEnd)/\(totalSize)", forHTTPHeaderField: "Content-Range")

            let data: Data
            let http: HTTPURLResponse
            do {
                (data, http) = try await BackgroundUploadCoordinator.shared.uploadChunkSlice(
                    request: req,
                    sourceFileURL: fileURL,
                    offset: chunkOffset,
                    length: chunkLen,
                    taskDescription: "\(jobId)#\(chunkOffset)",
                    onProgress: { sent, _ in
                        let totalSent = min(totalSize, chunkOffset + sent)
                        onProgress?(totalSent, totalSize)
                    }
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch let err as MayError where err.code == .file {
                throw err
            } catch {
                transientRetries += 1
                guard transientRetries <= 3 else {
                    throw MayError(.drive)
                }
                try? await Task.sleep(nanoseconds: UInt64(transientRetries) * 1_500_000_000)
                if let probe = try? await queryResumableStatus(
                    account: account,
                    clientID: clientID,
                    uploadURL: uploadURL,
                    totalSize: totalSize
                ) {
                    switch probe {
                    case .incomplete(let nextOffset):
                        offset = nextOffset
                        onProgress?(offset, totalSize)
                    case .completed(let meta):
                        onProgress?(totalSize, totalSize)
                        return meta
                    case .expired:
                        throw MayError(.drive, status: 410)
                    }
                }
                continue
            }

            if http.statusCode == 308 {
                transientRetries = 0
                if let lastByte = parseUploadedRangeEnd(from: http) {
                    offset = max(chunkOffset, min(totalSize, lastByte + 1))
                } else {
                    offset = chunkEnd + 1
                }
                onProgress?(offset, totalSize)
                continue
            }

            if (200...299).contains(http.statusCode) {
                onProgress?(totalSize, totalSize)
                return try JSONDecoder().decode(DriveFileMetadata.self, from: data)
            }

            if http.statusCode == 401 && account.remembered {
                _ = try await renew(accountId: account.id, clientID: clientID)
                let probe = try await queryResumableStatus(
                    account: account,
                    clientID: clientID,
                    uploadURL: uploadURL,
                    totalSize: totalSize
                )
                switch probe {
                case .incomplete(let nextOffset):
                    offset = nextOffset
                    continue
                case .completed(let meta):
                    onProgress?(totalSize, totalSize)
                    return meta
                case .expired:
                    throw MayError(.drive, status: 410)
                }
            }

            if http.statusCode == 404 || http.statusCode == 410 {
                throw MayError(.drive, status: http.statusCode)
            }

            if (http.statusCode == 429 || (500...599).contains(http.statusCode)) && transientRetries < 3 {
                transientRetries += 1
                try? await Task.sleep(nanoseconds: UInt64(transientRetries) * 2_000_000_000)
                let probe = try await queryResumableStatus(
                    account: account,
                    clientID: clientID,
                    uploadURL: uploadURL,
                    totalSize: totalSize
                )
                switch probe {
                case .incomplete(let nextOffset):
                    offset = nextOffset
                    continue
                case .completed(let meta):
                    onProgress?(totalSize, totalSize)
                    return meta
                case .expired:
                    throw MayError(.drive, status: 410)
                }
            }

            try handleHTTPStatus(http.statusCode, data: data, grant: grant)
        }

        // Edge case: loop exited because offset == totalSize without 200 (verify via status probe).
        let finalProbe = try await queryResumableStatus(
            account: account,
            clientID: clientID,
            uploadURL: uploadURL,
            totalSize: totalSize
        )
        if case .completed(let meta) = finalProbe {
            return meta
        }
        throw MayError(.drive)
    }

    func sendImage(
        account: DriveAccount,
        clientID: String,
        job: PhotoJob,
        fileURL: URL,
        chunkSize: Int64 = GoogleDriveService.resumableChunkSize,
        onRemoteAllocated: @Sendable (String, String) async -> Void,
        onUploadSessionChanged: @Sendable (String?) async -> Void = { _ in },
        onProgress: (@Sendable (Int64, Int64) -> Void)? = nil
    ) async throws -> DriveUploadReceipt {
        let totalSize = job.size
        var uploadURL: URL? = nil
        var resumeOffset: Int64 = 0
        var resolvedFolder: String? = job.remoteFolder
        var resolvedRemoteId: String? = job.remoteId

        // 1. Resume an existing chunked upload session from the exact saved byte offset!
        if let savedRaw = job.uploadURL, !savedRaw.isEmpty,
           let savedURL = URL(string: savedRaw),
           savedURL.scheme?.lowercased() == "https",
           savedURL.host?.lowercased() == "www.googleapis.com",
           let existingFolder = job.remoteFolder, !existingFolder.isEmpty,
           let existingRemoteId = job.remoteId, !existingRemoteId.isEmpty {
            if let probe = try? await queryResumableStatus(
                account: account,
                clientID: clientID,
                uploadURL: savedURL,
                totalSize: totalSize
            ) {
                switch probe {
                case .completed(let meta):
                    await onUploadSessionChanged(nil)
                    return try verifyReceipt(job: job, file: meta, folder: existingFolder)
                case .incomplete(let nextOffset):
                    uploadURL = savedURL
                    resumeOffset = nextOffset
                    resolvedFolder = existingFolder
                    resolvedRemoteId = existingRemoteId
                case .expired:
                    await onUploadSessionChanged(nil)
                }
            }
        }

        // 2. If no active resumable session, recover lost ack / dedup / initiate fresh resumable session.
        if uploadURL == nil {
            if let remoteId = job.remoteId, !remoteId.isEmpty,
               let remoteFolder = job.remoteFolder, !remoteFolder.isEmpty,
               let encodedId = remoteId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
               let checkURL = URL(string: "\(apiBase)/files/\(encodedId)?fields=\(fileFields)") {
                do {
                    let (data, _) = try await callDrive(account: account, clientID: clientID, url: checkURL)
                    let meta = try JSONDecoder().decode(DriveFileMetadata.self, from: data)
                    return try verifyReceipt(job: job, file: meta, folder: remoteFolder)
                } catch let err as MayError where err.status == 404 {
                    // File was never finalized on Drive, proceed with upload.
                }
            }

            let folder = try await albumFolderId(account: account, clientID: clientID, albumName: job.album)
            let dupQuery = "\(driveQuoted(folder)) in parents and appProperties has { key='mayHash' and value=\(driveQuoted(job.hash)) }"
            if let previous = try await findDriveFile(account: account, clientID: clientID, query: dupQuery, fields: fileFields) {
                return try verifyReceipt(job: job, file: previous, folder: folder)
            }

            let remoteId: String
            if let existingId = job.remoteId, !existingId.isEmpty {
                remoteId = existingId
            } else {
                remoteId = try await nextRemoteFileId(account: account, clientID: clientID)
            }

            resolvedFolder = folder
            resolvedRemoteId = remoteId
            await onRemoteAllocated(remoteId, folder)

            let startURL = URL(string: "\(uploadBase)?uploadType=resumable&fields=\(fileFields)")!
            let metadata: [String: Any] = [
                "id": remoteId,
                "name": job.name,
                "parents": [folder],
                "mimeType": job.type,
                "appProperties": ["mayHash": job.hash]
            ]
            let metaBody = try JSONSerialization.data(withJSONObject: metadata)
            let (_, startResp) = try await callDrive(
                account: account,
                clientID: clientID,
                url: startURL,
                method: "POST",
                headers: [
                    "Content-Type": "application/json; charset=UTF-8",
                    "X-Upload-Content-Type": job.type,
                    "X-Upload-Content-Length": String(totalSize)
                ],
                body: metaBody
            )

            guard let location = startResp.value(forHTTPHeaderField: "Location"),
                  let freshURL = URL(string: location),
                  freshURL.scheme?.lowercased() == "https",
                  freshURL.host?.lowercased() == "www.googleapis.com" else {
                throw MayError(.drive)
            }
            uploadURL = freshURL
            resumeOffset = 0
            // Save resumable session URL for any file > 4 MB so background wakes / screen locks always resume via HTTP 308!
            if totalSize > 4 * 1024 * 1024 {
                await onUploadSessionChanged(freshURL.absoluteString)
            }
        }

        guard let finalUploadURL = uploadURL,
              let folder = resolvedFolder,
              let remoteId = resolvedRemoteId else {
            throw MayError(.drive)
        }

        // 3. Single-shot background PUT for files <= chunkSize; resilient background chunked resume for large videos!
        let uploaded: DriveFileMetadata
        do {
            if totalSize <= chunkSize && resumeOffset == 0 {
                let (resultData, _) = try await callDriveUploadFile(
                    account: account,
                    clientID: clientID,
                    url: finalUploadURL,
                    mimeType: job.type,
                    fileURL: fileURL,
                    jobId: job.id,
                    onProgress: onProgress
                )
                uploaded = try JSONDecoder().decode(DriveFileMetadata.self, from: resultData)
            } else {
                uploaded = try await uploadFileInChunks(
                    account: account,
                    clientID: clientID,
                    uploadURL: finalUploadURL,
                    mimeType: job.type,
                    fileURL: fileURL,
                    jobId: job.id,
                    totalSize: totalSize,
                    startOffset: resumeOffset,
                    chunkSize: chunkSize,
                    onProgress: onProgress
                )
            }
        } catch let err as MayError where err.status == 404 || err.status == 410 || err.code == .full {
            await onUploadSessionChanged(nil)
            throw err
        }

        await onUploadSessionChanged(nil)
        guard uploaded.id == remoteId else {
            throw MayError(.file)
        }
        return try verifyReceipt(job: job, file: uploaded, folder: folder)
    }

    func downloadFileData(account: DriveAccount, clientID: String, fileId: String) async throws -> Data {
        guard let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(apiBase)/files/\(encoded)?alt=media") else {
            throw MayError(.drive)
        }
        let (data, _) = try await callDrive(account: account, clientID: clientID, url: url)
        return data
    }

    /// Streams a Drive file directly to a local file URL without loading large videos into RAM.
    func downloadFileToURL(account: DriveAccount, clientID: String, fileId: String, destinationURL: URL) async throws {
        guard let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(apiBase)/files/\(encoded)?alt=media") else {
            throw MayError(.drive)
        }

        let grant: AccessGrant
        do {
            grant = try await freshGrant(for: account, clientID: clientID)
        } catch let err as MayError where err.code == .auth && account.remembered {
            grant = try await renew(accountId: account.id, clientID: clientID)
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(grant.token)", forHTTPHeaderField: "Authorization")

        let (tempURL, response) = try await session.download(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: tempURL)
            throw MayError(.drive)
        }
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try? FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
    }

    /// Fetches a fast Drive-generated Retina preview (~150-250 KB at 1600px) for near-instant Lightbox loading.
    /// Uses cached thumbnailLink when available (1 CDN hop ~120ms!), refreshing metadata if expired.
    func downloadDisplayPreviewData(account: DriveAccount, clientID: String, fileId: String, maxEdge: Int = 1600) async throws -> Data? {
        if let cached = thumbnailLinks[fileId], let data = try? await fetchThumbnailLink(cached, account: account, clientID: clientID, maxEdge: maxEdge) {
            return data
        }
        guard let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let metaURL = URL(string: "\(apiBase)/files/\(encoded)?fields=thumbnailLink") else {
            return nil
        }
        let (metaData, _) = try await callDrive(account: account, clientID: clientID, url: metaURL)
        let meta = try JSONDecoder().decode(DriveFileMetadata.self, from: metaData)
        guard let rawLink = meta.thumbnailLink, !rawLink.isEmpty else {
            return nil
        }
        thumbnailLinks[fileId] = rawLink
        return try await fetchThumbnailLink(rawLink, account: account, clientID: clientID, maxEdge: maxEdge)
    }

    private func fetchThumbnailLink(_ rawLink: String, account: DriveAccount, clientID: String, maxEdge: Int) async throws -> Data? {
        let upgraded: String
        if let range = rawLink.range(of: #"=s\d+$"#, options: .regularExpression) {
            upgraded = rawLink.replacingCharacters(in: range, with: "=s\(maxEdge)")
        } else {
            upgraded = rawLink
        }
        guard let previewURL = URL(string: upgraded) else { return nil }
        let (previewData, _) = try await callDrive(account: account, clientID: clientID, url: previewURL)
        return previewData.count > 1024 ? previewData : nil
    }

    /// Fetches a lightweight Drive-generated thumbnail (~15-30 KB) without downloading full photos or videos.
    func downloadThumbnailData(account: DriveAccount, clientID: String, fileId: String) async throws -> Data? {
        if let cached = thumbnailLinks[fileId], let thumbURL = URL(string: cached),
           let (data, _) = try? await callDrive(account: account, clientID: clientID, url: thumbURL), !data.isEmpty {
            return data
        }
        guard let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let metaURL = URL(string: "\(apiBase)/files/\(encoded)?fields=thumbnailLink") else {
            return nil
        }
        let (metaData, _) = try await callDrive(account: account, clientID: clientID, url: metaURL)
        let meta = try JSONDecoder().decode(DriveFileMetadata.self, from: metaData)
        guard let rawLink = meta.thumbnailLink, !rawLink.isEmpty,
              let thumbURL = URL(string: rawLink) else {
            return nil
        }
        thumbnailLinks[fileId] = rawLink
        let (thumbData, _) = try await callDrive(account: account, clientID: clientID, url: thumbURL)
        return thumbData.isEmpty ? nil : thumbData
    }

    /// Moves a Drive file created by Mây to Google Drive Trash (recoverable for 30 days, removed from app sync).
    func trashFile(account: DriveAccount, clientID: String, fileId: String) async throws {
        guard let encoded = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "\(apiBase)/files/\(encoded)") else {
            throw MayError(.drive)
        }
        let body = try JSONSerialization.data(withJSONObject: ["trashed": true])
        do {
            _ = try await callDrive(
                account: account,
                clientID: clientID,
                url: url,
                method: "PATCH",
                headers: ["Content-Type": "application/json"],
                body: body
            )
        } catch let err as MayError where err.status == 404 {
            // Already deleted on Drive.
        }
    }

    func fetchGallerySnapshot(account: DriveAccount, clientID: String) async throws -> DriveGallerySnapshot {
        let folderMime = "application/vnd.google-apps.folder"
        let rootQuery = "'root' in parents and name = \(driveQuoted(MayConstants.rootDriveFolderName)) and mimeType = \(driveQuoted(folderMime))"
        guard let root = try await findDriveFile(account: account, clientID: clientID, query: rootQuery, fields: "id"),
              let rootId = root.id else {
            return DriveGallerySnapshot(discoveredAlbums: [], photos: [])
        }

        // List all album subfolders.
        var byFolder: [String: String] = [:]
        var discoveredAlbums: [String] = []
        var folderPageToken: String? = nil
        repeat {
            var components = URLComponents(string: "\(apiBase)/files")!
            var items = [
                URLQueryItem(name: "q", value: "trashed = false and \(driveQuoted(rootId)) in parents and mimeType = \(driveQuoted(folderMime))"),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "pageSize", value: "200"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name)")
            ]
            if let folderPageToken {
                items.append(URLQueryItem(name: "pageToken", value: folderPageToken))
            }
            components.queryItems = items

            let (data, _) = try await callDrive(account: account, clientID: clientID, url: components.url!)
            let page = try JSONDecoder().decode(DriveFilesListResponse.self, from: data)
            for dir in page.files ?? [] {
                if let id = dir.id, let name = dir.name, !id.isEmpty, !name.isEmpty {
                    byFolder[id] = name
                    if !discoveredAlbums.contains(name) {
                        discoveredAlbums.append(name)
                    }
                }
            }
            folderPageToken = page.nextPageToken
        } while folderPageToken != nil

        guard !byFolder.isEmpty else {
            return DriveGallerySnapshot(discoveredAlbums: discoveredAlbums, photos: [])
        }

        // List all image, video & PDF files accessible to Mây and keep those belonging to discovered album folders.
        var photos: [SyncedDrivePhoto] = []
        var filePageToken: String? = nil
        repeat {
            var components = URLComponents(string: "\(apiBase)/files")!
            var items = [
                URLQueryItem(name: "q", value: "trashed = false and (mimeType contains 'image/' or mimeType contains 'video/' or mimeType = 'application/pdf')"),
                URLQueryItem(name: "spaces", value: "drive"),
                URLQueryItem(name: "pageSize", value: "200"),
                URLQueryItem(name: "fields", value: "nextPageToken,files(id,name,parents,size,mimeType,createdTime,sha256Checksum,thumbnailLink,videoMediaMetadata(durationMillis),appProperties)")
            ]
            if let filePageToken {
                items.append(URLQueryItem(name: "pageToken", value: filePageToken))
            }
            components.queryItems = items

            let (data, _) = try await callDrive(account: account, clientID: clientID, url: components.url!)
            let page = try JSONDecoder().decode(DriveFilesListResponse.self, from: data)
            for file in page.files ?? [] {
                guard let fileId = file.id,
                      let folderId = file.parents?.first(where: { byFolder[$0] != nil }),
                      let album = byFolder[folderId] else {
                    continue
                }
                if let link = file.thumbnailLink, !link.isEmpty {
                    thumbnailLinks[fileId] = link
                }
                let hash = file.sha256Checksum ?? file.appProperties?["mayHash"] ?? ""
                let created = parseDate(file.createdTime)
                photos.append(SyncedDrivePhoto(
                    fileId: fileId,
                    folderId: folderId,
                    album: album,
                    name: file.name ?? "IMG.jpg",
                    hash: hash,
                    size: file.sizeInt64,
                    duration: file.durationSeconds,
                    created: created,
                    mimeType: file.mimeType ?? "image/jpeg"
                ))
            }
            filePageToken = page.nextPageToken
        } while filePageToken != nil

        return DriveGallerySnapshot(discoveredAlbums: discoveredAlbums, photos: photos)
    }

    private func parseDate(_ raw: String?) -> TimeInterval {
        guard let raw, !raw.isEmpty else { return 0 }
        if let date = isoWithFraction.date(from: raw) {
            return date.timeIntervalSince1970 * 1000
        }
        if let date = isoPlain.date(from: raw) {
            return date.timeIntervalSince1970 * 1000
        }
        return 0
    }
}
