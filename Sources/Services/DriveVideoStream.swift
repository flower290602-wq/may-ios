import AVFoundation
import Foundation
import UniformTypeIdentifiers

/// Streams videos directly from Google Drive using HTTP Byte-Range (206 Partial Content) requests
/// via AVAssetResourceLoaderDelegate — enabling ~1s playback startup, instant timeline seeking,
/// and zero local disk bloat on iPhone.
final class DriveVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let customScheme = "maydrive"

    private let account: DriveAccount
    private let clientID: String
    private let fileId: String
    private let mimeType: String
    private let knownSize: Int64

    private let loaderQueue = DispatchQueue(label: "com.may.drive.videostream", qos: .userInitiated)
    private var activeRequests: [Int: AVAssetResourceLoadingRequest] = [:]
    private var activeTasks: [Int: URLSessionDataTask] = [:]
    private var retriedTaskIds: Set<Int> = []
    private var isInvalidated = false

    private lazy var streamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 1800
        cfg.waitsForConnectivity = true
        let opQueue = OperationQueue()
        opQueue.underlyingQueue = loaderQueue
        opQueue.maxConcurrentOperationCount = 1
        return URLSession(configuration: cfg, delegate: self, delegateQueue: opQueue)
    }()

    init(account: DriveAccount, clientID: String, fileId: String, mimeType: String, knownSize: Int64) {
        self.account = account
        self.clientID = clientID
        self.fileId = fileId
        self.mimeType = mimeType
        self.knownSize = knownSize
        super.init()
    }

    func makePlayerItem() -> AVPlayerItem {
        let ext = MediaService.preferredExtension(for: mimeType)
        let safeId = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        let url = URL(string: "\(Self.customScheme)://stream/\(safeId).\(ext)")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 6.0
        return item
    }

    func invalidate() {
        loaderQueue.async { [weak self] in
            guard let self, !self.isInvalidated else { return }
            self.isInvalidated = true
            for (_, task) in self.activeTasks {
                task.cancel()
            }
            self.activeTasks.removeAll()
            self.activeRequests.removeAll()
            self.retriedTaskIds.removeAll()
            self.streamSession.invalidateAndCancel()
        }
    }

    deinit {
        if !isInvalidated {
            streamSession.invalidateAndCancel()
        }
    }

    private var resolvedUTI: String {
        if let ut = UTType(mimeType: mimeType)?.identifier {
            return ut
        }
        let lower = mimeType.lowercased()
        if lower.contains("quicktime") { return UTType.quickTimeMovie.identifier }
        return UTType.mpeg4Movie.identifier
    }

    private func fillContentInfo(_ info: AVAssetResourceLoadingContentInformationRequest, totalLength: Int64, contentType: String?) {
        info.isByteRangeAccessSupported = true
        if totalLength > 0 {
            info.contentLength = totalLength
        }
        if let contentType, !contentType.isEmpty, let ut = UTType(mimeType: contentType)?.identifier {
            info.contentType = ut
        } else {
            info.contentType = resolvedUTI
        }
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard !isInvalidated else { return false }

        if let info = loadingRequest.contentInformationRequest, knownSize > 0 {
            fillContentInfo(info, totalLength: knownSize, contentType: mimeType)
            if loadingRequest.dataRequest == nil {
                loadingRequest.finishLoading()
                return true
            }
        }

        startRangeRequest(for: loadingRequest, forceRefreshToken: false)
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        if let pair = activeRequests.first(where: { $0.value === loadingRequest }) {
            let id = pair.key
            activeRequests.removeValue(forKey: id)
            activeTasks.removeValue(forKey: id)?.cancel()
            retriedTaskIds.remove(id)
        }
    }

    // MARK: - Range Request Execution

    private func startRangeRequest(for loadingRequest: AVAssetResourceLoadingRequest, forceRefreshToken: Bool) {
        let acc = self.account
        let cid = self.clientID
        let fid = self.fileId

        Task { [weak self] in
            guard let self else { return }
            do {
                let token = try await GoogleDriveService.shared.freshAccessToken(
                    for: acc,
                    clientID: cid,
                    forceRefresh: forceRefreshToken
                )
                self.loaderQueue.async { [weak self] in
                    guard let self, !self.isInvalidated, !loadingRequest.isCancelled else { return }
                    guard let encoded = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                          let mediaURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(encoded)?alt=media") else {
                        loadingRequest.finishLoading(with: MayError(.drive))
                        return
                    }

                    var req = URLRequest(url: mediaURL)
                    req.httpMethod = "GET"
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

                    if let dataReq = loadingRequest.dataRequest {
                        let start = dataReq.currentOffset != 0 ? dataReq.currentOffset : dataReq.requestedOffset
                        if dataReq.requestsAllDataToEndOfResource {
                            req.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
                        } else {
                            let len = max(1, Int64(dataReq.requestedLength))
                            let end = start + len - 1
                            req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
                        }
                    } else {
                        req.setValue("bytes=0-1", forHTTPHeaderField: "Range")
                    }

                    let task = self.streamSession.dataTask(with: req)
                    let tid = task.taskIdentifier
                    self.activeRequests[tid] = loadingRequest
                    self.activeTasks[tid] = task
                    if forceRefreshToken {
                        self.retriedTaskIds.insert(tid)
                    }
                    task.resume()
                }
            } catch {
                self.loaderQueue.async {
                    if !loadingRequest.isCancelled {
                        loadingRequest.finishLoading(with: error)
                    }
                }
            }
        }
    }

    // MARK: - URLSessionDataDelegate (runs serially on loaderQueue)

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let tid = dataTask.taskIdentifier
        guard let loadingRequest = activeRequests[tid], !loadingRequest.isCancelled else {
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            loadingRequest.finishLoading(with: MayError(.drive))
            return
        }

        // Auto-recover transparently if the OAuth token expired mid-stream.
        if http.statusCode == 401 && !retriedTaskIds.contains(tid) && account.remembered {
            activeRequests.removeValue(forKey: tid)
            activeTasks.removeValue(forKey: tid)
            completionHandler(.cancel)
            startRangeRequest(for: loadingRequest, forceRefreshToken: true)
            return
        }

        guard (200...299).contains(http.statusCode) else {
            activeRequests.removeValue(forKey: tid)
            activeTasks.removeValue(forKey: tid)
            completionHandler(.cancel)
            loadingRequest.finishLoading(with: MayError(http.statusCode == 401 ? .auth : .drive, status: http.statusCode))
            return
        }

        if let info = loadingRequest.contentInformationRequest {
            let total = parseTotalLength(from: http)
            let mime = http.value(forHTTPHeaderField: "Content-Type")
            fillContentInfo(info, totalLength: total > 0 ? total : knownSize, contentType: mime)
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tid = dataTask.taskIdentifier
        guard let loadingRequest = activeRequests[tid] else { return }
        if loadingRequest.isCancelled {
            dataTask.cancel()
            return
        }
        loadingRequest.dataRequest?.respond(with: data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let tid = task.taskIdentifier
        guard let loadingRequest = activeRequests.removeValue(forKey: tid) else {
            activeTasks.removeValue(forKey: tid)
            retriedTaskIds.remove(tid)
            return
        }
        activeTasks.removeValue(forKey: tid)
        retriedTaskIds.remove(tid)

        guard !loadingRequest.isCancelled else { return }
        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                return
            }
            loadingRequest.finishLoading(with: error)
        } else {
            loadingRequest.finishLoading()
        }
    }

    private func parseTotalLength(from response: HTTPURLResponse) -> Int64 {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/") {
            let tail = String(contentRange[contentRange.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            if let total = Int64(tail), total > 0 {
                return total
            }
        }
        if response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return knownSize
    }
}
