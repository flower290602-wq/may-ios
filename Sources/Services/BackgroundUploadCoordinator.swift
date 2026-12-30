import Foundation
import UIKit

extension Notification.Name {
    static let mayBackgroundUploadsDidFinish = Notification.Name("com.may.backgroundUploadsDidFinish")
}

/// Manages an iOS system-level `URLSessionConfiguration.background` upload session (`nsurlsessiond`)
/// so photo, PDF, and chunked video uploads continue reliably even after the user locks the iPhone screen
/// or switches to another app.
final class BackgroundUploadCoordinator: NSObject, URLSessionDataDelegate, URLSessionTaskDelegate, URLSessionDelegate, @unchecked Sendable {
    static let shared = BackgroundUploadCoordinator()

    static var sessionIdentifier: String {
        let bundle = Bundle.main.bundleIdentifier ?? "com.may.saoluuanh"
        return "\(bundle).bg-upload"
    }

    private let lock = NSLock()
    private let stagingDirectory: URL
    private var continuations: [Int: CheckedContinuation<(Data, HTTPURLResponse), Error>] = [:]
    private var progressHandlers: [Int: @Sendable (Int64, Int64) -> Void] = [:]
    private var responseBuffers: [Int: Data] = [:]
    private var stagedFilesToDelete: [Int: URL] = [:]
    private var backgroundCompletionHandlers: [String: () -> Void] = [:]

    private lazy var bgSession: URLSession = {
        let cfg = URLSessionConfiguration.background(withIdentifier: Self.sessionIdentifier)
        cfg.isDiscretionary = false
        cfg.sessionSendsLaunchEvents = true
        cfg.allowsExpensiveNetworkAccess = true
        cfg.allowsConstrainedNetworkAccess = true
        cfg.waitsForConnectivity = true
        cfg.shouldUseExtendedBackgroundIdleMode = true
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 180
        cfg.timeoutIntervalForResource = 7200
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData

        let queue = OperationQueue()
        queue.name = "com.may.bgupload.delegate"
        queue.maxConcurrentOperationCount = 1
        return URLSession(configuration: cfg, delegate: self, delegateQueue: queue)
    }()

    private override init() {
        let fm = FileManager.default
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? fm.temporaryDirectory
        stagingDirectory = caches.appendingPathComponent("MayBgUploads", isDirectory: true)
        super.init()
        ensureStagingDirectory()
    }

    private func ensureStagingDirectory() {
        let fm = FileManager.default
        if !fm.fileExists(atPath: stagingDirectory.path) {
            try? fm.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        }
        var rv = URLResourceValues()
        rv.isExcludedFromBackup = true
        var dir = stagingDirectory
        try? dir.setResourceValues(rv)
    }

    /// Eagerly attaches to the iOS background upload daemon on launch and safely prunes stale chunk files when idle.
    func activateAndPruneIfIdle() {
        let session = bgSession
        session.getAllTasks { [weak self] tasks in
            guard let self, tasks.isEmpty else { return }
            self.pruneStaleStagedFiles()
        }
    }

    func registerBackgroundCompletion(identifier: String, handler: @escaping () -> Void) {
        // Touch bgSession immediately so iOS binds delegate events for this identifier.
        _ = bgSession
        lock.lock()
        backgroundCompletionHandlers[identifier] = handler
        lock.unlock()
    }

    /// Stages a whole file (zero-copy if already inside our container; streamed copy if external PHAsset)
    /// and uploads it via `nsurlsessiond` so the transfer survives screen lock.
    func uploadWholeFile(
        request: URLRequest,
        fileURL: URL,
        taskDescription: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> (Data, HTTPURLResponse) {
        let baseDirPath = LocalStore.shared.baseDirectory.standardizedFileURL.path
        let standardized = fileURL.standardizedFileURL
        let uploadSourceURL: URL
        let shouldDeleteAfter: Bool

        if standardized.path.hasPrefix(baseDirPath) {
            uploadSourceURL = standardized
            shouldDeleteAfter = false
        } else {
            uploadSourceURL = try await Task.detached(priority: .userInitiated) { [stagingDirectory] in
                try Self.copyToStaging(sourceURL: standardized, stagingDir: stagingDirectory)
            }.value
            shouldDeleteAfter = true
        }

        return try await executeBackgroundUpload(
            request: request,
            stagedFileURL: uploadSourceURL,
            deleteAfterComplete: shouldDeleteAfter,
            taskDescription: taskDescription,
            onProgress: onProgress
        )
    }

    /// Streams a bounded byte range `[offset ..< offset + length]` to a temporary staging file (~1 MB RAM)
    /// and uploads that file via `nsurlsessiond` so large video chunks keep uploading even with screen locked.
    func uploadChunkSlice(
        request: URLRequest,
        sourceFileURL: URL,
        offset: Int64,
        length: Int,
        taskDescription: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> (Data, HTTPURLResponse) {
        let chunkFileURL = try await Task.detached(priority: .userInitiated) { [stagingDirectory] in
            try Self.writeSliceToStaging(
                sourceURL: sourceFileURL,
                offset: offset,
                length: length,
                stagingDir: stagingDirectory
            )
        }.value

        return try await executeBackgroundUpload(
            request: request,
            stagedFileURL: chunkFileURL,
            deleteAfterComplete: true,
            taskDescription: taskDescription,
            onProgress: onProgress
        )
    }

    private func executeBackgroundUpload(
        request: URLRequest,
        stagedFileURL: URL,
        deleteAfterComplete: Bool,
        taskDescription: String,
        onProgress: (@Sendable (Int64, Int64) -> Void)?
    ) async throws -> (Data, HTTPURLResponse) {
        let taskHolder = LockedTaskBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<(Data, HTTPURLResponse), Error>) in
                let task = bgSession.uploadTask(with: request, fromFile: stagedFileURL)
                task.taskDescription = taskDescription
                let taskId = task.taskIdentifier

                lock.lock()
                continuations[taskId] = continuation
                if let onProgress {
                    progressHandlers[taskId] = onProgress
                }
                responseBuffers[taskId] = Data()
                if deleteAfterComplete {
                    stagedFilesToDelete[taskId] = stagedFileURL
                }
                lock.unlock()

                taskHolder.set(task)
                task.resume()
            }
        } onCancel: {
            taskHolder.cancel()
        }
    }

    // MARK: - URLSessionDelegate & URLSessionTaskDelegate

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

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didSendBodyData bytesSent: Int64,
        totalBytesSent: Int64,
        totalBytesExpectedToSend: Int64
    ) {
        lock.lock()
        let handler = progressHandlers[task.taskIdentifier]
        lock.unlock()
        handler?(totalBytesSent, totalBytesExpectedToSend)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let id = dataTask.taskIdentifier
        lock.lock()
        if responseBuffers[id] != nil {
            responseBuffers[id]?.append(data)
        } else {
            responseBuffers[id] = data
        }
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        lock.lock()
        let continuation = continuations.removeValue(forKey: id)
        progressHandlers.removeValue(forKey: id)
        let data = responseBuffers.removeValue(forKey: id) ?? Data()
        let stagedURL = stagedFilesToDelete.removeValue(forKey: id)
        lock.unlock()

        if let stagedURL {
            try? FileManager.default.removeItem(at: stagedURL)
        }

        guard let continuation else {
            // Task finished after an app relaunch/wake where original Swift continuation no longer existed;
            // MayStore will reconcile via HTTP 308 / remoteId check on wake.
            return
        }

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                continuation.resume(throwing: CancellationError())
            } else {
                continuation.resume(throwing: error)
            }
            return
        }

        guard let http = task.response as? HTTPURLResponse else {
            continuation.resume(throwing: MayError(.drive))
            return
        }
        continuation.resume(returning: (data, http))
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        lock.lock()
        let handler = backgroundCompletionHandlers.removeValue(forKey: identifier)
        lock.unlock()

        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .mayBackgroundUploadsDidFinish, object: nil)
            handler?()
        }
    }

    // MARK: - Streaming Staging Helpers (Low Peak RAM)

    private static func writeSliceToStaging(
        sourceURL: URL,
        offset: Int64,
        length: Int,
        stagingDir: URL
    ) throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: stagingDir.path) {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        }
        let destURL = stagingDir.appendingPathComponent("chunk_\(UUID().uuidString).bin")
        fm.createFile(atPath: destURL.path, contents: nil)

        do {
            let reader = try FileHandle(forReadingFrom: sourceURL)
            defer { try? reader.close() }
            try reader.seek(toOffset: UInt64(offset))

            let writer = try FileHandle(forWritingTo: destURL)
            defer { try? writer.close() }

            let bufferStep = 1024 * 1024 // 1 MB streaming buffer
            var remaining = length
            var writtenTotal = 0
            while remaining > 0 {
                let toRead = min(bufferStep, remaining)
                let block: Data? = try autoreleasepool {
                    try reader.read(upToCount: toRead)
                }
                guard let block, !block.isEmpty else { break }
                try writer.write(contentsOf: block)
                remaining -= block.count
                writtenTotal += block.count
            }

            guard writtenTotal > 0 else {
                try? fm.removeItem(at: destURL)
                throw MayError(.file, "Không đọc được dữ liệu tệp trên máy.")
            }
            return destURL
        } catch {
            try? fm.removeItem(at: destURL)
            throw error
        }
    }

    private static func copyToStaging(sourceURL: URL, stagingDir: URL) throws -> URL {
        let fm = FileManager.default
        if !fm.fileExists(atPath: stagingDir.path) {
            try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        }
        let destURL = stagingDir.appendingPathComponent("file_\(UUID().uuidString).bin")
        if fm.fileExists(atPath: destURL.path) {
            try? fm.removeItem(at: destURL)
        }
        try fm.copyItem(at: sourceURL, to: destURL)
        return destURL
    }

    private func pruneStaleStagedFiles() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: stagingDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-3600)
        for url in urls {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mod < cutoff {
                try? fm.removeItem(at: url)
            }
        }
    }
}

private final class LockedTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionUploadTask?
    private var cancelled = false

    func set(_ newTask: URLSessionUploadTask) {
        lock.lock()
        task = newTask
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel {
            newTask.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let current = task
        lock.unlock()
        current?.cancel()
    }
}
