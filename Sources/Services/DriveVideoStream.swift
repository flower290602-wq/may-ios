import AVFoundation
import Foundation
import UIKit
import UniformTypeIdentifiers

// MARK: - In-Memory LRU Video Cache (64 MB RAM max, 0 bytes on flash)

final class VideoChunkCache: @unchecked Sendable {
    static let shared = VideoChunkCache()
    static let blockSize: Int64 = 1_048_576 // 1 MB aligned stream blocks

    private let lock = NSLock()
    private let maxBytes: Int = 64 * 1024 * 1024
    private var entries: [String: Data] = [:]
    private var order: [String] = []
    private var totalBytes: Int = 0
    private var memObserver: NSObjectProtocol?

    private init() {
        memObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.clear()
        }
    }

    func getBlock(fileId: String, blockIndex: Int64) -> Data? {
        get(key: "b:\(fileId)#\(blockIndex)")
    }

    func putBlock(fileId: String, blockIndex: Int64, data: Data) {
        guard !data.isEmpty, data.count <= Int(Self.blockSize) else { return }
        put(key: "b:\(fileId)#\(blockIndex)", data: data)
    }

    /// Caches exact small header/moov ranges so replaying .mov/.mp4 hits 100% RAM (0 network hops!).
    func getRange(fileId: String, start: Int64, end: Int64) -> Data? {
        get(key: "r:\(fileId)#\(start)-\(end)")
    }

    func putRange(fileId: String, start: Int64, end: Int64, data: Data) {
        guard !data.isEmpty, data.count <= 2 * 1024 * 1024 else { return }
        put(key: "r:\(fileId)#\(start)-\(end)", data: data)
    }

    private func get(key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        guard let data = entries[key] else { return nil }
        if let idx = order.firstIndex(of: key) {
            order.remove(at: idx)
            order.append(key)
        }
        return data
    }

    private func put(key: String, data: Data) {
        lock.lock()
        defer { lock.unlock() }

        if let existing = entries[key] {
            totalBytes -= existing.count
            if let idx = order.firstIndex(of: key) {
                order.remove(at: idx)
            }
        }
        entries[key] = data
        order.append(key)
        totalBytes += data.count

        while totalBytes > maxBytes, !order.isEmpty {
            let oldest = order.removeFirst()
            if let removed = entries.removeValue(forKey: oldest) {
                totalBytes -= removed.count
            }
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        totalBytes = 0
        lock.unlock()
    }
}

// MARK: - Continuous Single-Pipe Google Drive Video Streamer

/// Streams videos directly from Google Drive at full line speed using ONE continuous HTTP/2 Range pipe
/// (`Range: bytes=start-`, `Accept-Encoding: identity`) while caching 1 MB blocks + moov headers in 64 MB RAM:
/// - Bounded probes (bytes=0-1, moov atom) finish immediately once exact requested bytes arrive.
/// - Playback streams continuously down 1 pipe at maximum Wi-Fi/4G speed (zero stop-and-wait pauses!).
/// - Swiping away & back replays from 64 MB RAM cache instantaneously with 0 bytes written to flash.
final class DriveVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let customScheme = "maydrive"

    private final class RequestState {
        let loadingRequest: AVAssetResourceLoadingRequest
        var currentOffset: Int64
        let endOffset: Int64 // exclusive; Int64.max when requestsAllDataToEndOfResource and size unknown
        let isUnbounded: Bool
        let rangeCacheKey: (Int64, Int64)? // non-nil for small bounded probes/moov atoms

        var currentTask: URLSessionDataTask?
        var currentTaskId: Int?
        var streamCursor: Int64 = 0
        var responseWas206 = false
        var retriedAuth = false
        var isFinished = false

        // Accumulator for small bounded range cache (headers / moov atoms).
        var exactRangeBuffer = Data()

        // Rolling 1 MB aligned block accumulator populated on the fly during continuous streaming.
        var accumBlockIndex: Int64 = -1
        var accumBlockNextOffset: Int64 = 0
        var accumBlockData = Data()

        init(loadingRequest: AVAssetResourceLoadingRequest, knownSize: Int64) {
            self.loadingRequest = loadingRequest
            if let dataReq = loadingRequest.dataRequest {
                let start = dataReq.currentOffset != 0 ? dataReq.currentOffset : dataReq.requestedOffset
                self.currentOffset = start
                self.isUnbounded = dataReq.requestsAllDataToEndOfResource
                if dataReq.requestsAllDataToEndOfResource {
                    self.endOffset = knownSize > 0 ? knownSize : Int64.max
                    self.rangeCacheKey = nil
                } else {
                    let len = max(1, Int64(dataReq.requestedLength))
                    self.endOffset = start + len
                    self.rangeCacheKey = (len <= 1_500_000) ? (start, start + len - 1) : nil
                }
            } else {
                self.currentOffset = 0
                self.endOffset = 0
                self.isUnbounded = false
                self.rangeCacheKey = nil
            }
        }

        func ingestIntoBlockCache(fileId: String, packetStart: Int64, data: Data) {
            guard !data.isEmpty else { return }
            let blockSize = VideoChunkCache.blockSize
            var offsetInData = 0
            let totalCount = data.count

            while offsetInData < totalCount {
                let absPos = packetStart + Int64(offsetInData)
                let blkIdx = absPos / blockSize
                let blkStart = blkIdx * blockSize
                let blkEnd = blkStart + blockSize

                if accumBlockIndex != blkIdx {
                    // Only start capturing a block if we land cleanly on its start boundary.
                    if absPos == blkStart {
                        accumBlockIndex = blkIdx
                        accumBlockNextOffset = blkStart
                        accumBlockData.removeAll(keepingCapacity: true)
                        accumBlockData.reserveCapacity(Int(blockSize))
                    } else {
                        // Skip ahead to the start of the next 1 MB boundary inside this packet (if any).
                        let skip = Int(blkEnd - absPos)
                        offsetInData += skip
                        continue
                    }
                }

                if absPos != accumBlockNextOffset {
                    accumBlockIndex = -1
                    accumBlockData.removeAll(keepingCapacity: false)
                    let skip = Int(blkEnd - absPos)
                    offsetInData += skip
                    continue
                }

                let take = min(totalCount - offsetInData, Int(blkEnd - absPos))
                accumBlockData.append(data.subdata(in: offsetInData..<(offsetInData + take)))
                accumBlockNextOffset += Int64(take)
                offsetInData += take

                if accumBlockData.count == Int(blockSize) {
                    VideoChunkCache.shared.putBlock(fileId: fileId, blockIndex: blkIdx, data: accumBlockData)
                    accumBlockIndex = -1
                    accumBlockData.removeAll(keepingCapacity: false)
                }
            }
        }

        func flushFinalBlockAtEOF(fileId: String) {
            if accumBlockIndex >= 0 && !accumBlockData.isEmpty {
                VideoChunkCache.shared.putBlock(fileId: fileId, blockIndex: accumBlockIndex, data: accumBlockData)
            }
            accumBlockIndex = -1
            accumBlockData.removeAll(keepingCapacity: false)
        }
    }

    private let account: DriveAccount
    private let clientID: String
    private let fileId: String
    private let mimeType: String
    private var totalLength: Int64

    private let loaderQueue = DispatchQueue(label: "com.may.drive.videostream", qos: .userInitiated)
    private var statesByRequest: [ObjectIdentifier: RequestState] = [:]
    private var statesByTaskId: [Int: RequestState] = [:]
    private var isInvalidated = false

    private lazy var streamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.httpMaximumConnectionsPerHost = 4
        cfg.timeoutIntervalForRequest = 30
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
        self.totalLength = knownSize
        super.init()
    }

    func makePlayerItem() -> AVPlayerItem {
        let ext = MediaService.preferredExtension(for: mimeType)
        let safeId = fileId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileId
        let url = URL(string: "\(Self.customScheme)://stream/\(safeId).\(ext)")!
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: loaderQueue)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 8.0
        return item
    }

    func invalidate() {
        loaderQueue.async { [weak self] in
            guard let self, !self.isInvalidated else { return }
            self.isInvalidated = true
            for (_, state) in self.statesByRequest {
                state.isFinished = true
                state.currentTask?.cancel()
            }
            self.statesByRequest.removeAll()
            self.statesByTaskId.removeAll()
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

    private func fillContentInfo(_ info: AVAssetResourceLoadingContentInformationRequest, size: Int64, contentType: String?) {
        info.isByteRangeAccessSupported = true
        if size > 0 {
            info.contentLength = size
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

        if let info = loadingRequest.contentInformationRequest, totalLength > 0 {
            fillContentInfo(info, size: totalLength, contentType: mimeType)
            if loadingRequest.dataRequest == nil {
                loadingRequest.finishLoading()
                return true
            }
        }

        let state = RequestState(loadingRequest: loadingRequest, knownSize: totalLength)
        statesByRequest[ObjectIdentifier(loadingRequest)] = state
        startState(state)
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        guard let state = statesByRequest.removeValue(forKey: key) else { return }
        state.isFinished = true
        if let tid = state.currentTaskId {
            statesByTaskId.removeValue(forKey: tid)
        }
        state.currentTask?.cancel()
        state.currentTask = nil
    }

    // MARK: - Cache Hit Check & Single-Pipe Launch (runs on loaderQueue)

    private func startState(_ state: RequestState) {
        guard !isInvalidated, !state.isFinished, !state.loadingRequest.isCancelled else {
            cleanupState(state)
            return
        }

        // Info-only request when totalLength was unknown.
        if state.loadingRequest.dataRequest == nil {
            openStream(for: state, fetchOrigin: 0, rangeHeader: "bytes=0-1", forceRefreshToken: false)
            return
        }

        // 1. Instant 0ms hit for previously cached small ranges (probes & .mov moov atoms!).
        if let (rs, re) = state.rangeCacheKey,
           let exact = VideoChunkCache.shared.getRange(fileId: fileId, start: rs, end: re) {
            state.loadingRequest.dataRequest?.respond(with: exact)
            state.currentOffset = state.endOffset
            finishState(state, error: nil)
            return
        }

        // 2. Drain any consecutive already-cached 1 MB blocks immediately at 0ms!
        let blockSize = VideoChunkCache.blockSize
        while state.currentOffset < state.endOffset {
            if totalLength > 0 && state.currentOffset >= totalLength {
                finishState(state, error: nil)
                return
            }
            let blkIdx = state.currentOffset / blockSize
            guard let cached = VideoChunkCache.shared.getBlock(fileId: fileId, blockIndex: blkIdx) else {
                break
            }
            let blkStart = blkIdx * blockSize
            let localStart = Int(state.currentOffset - blkStart)
            if localStart >= cached.count {
                finishState(state, error: nil)
                return
            }
            let remaining = state.endOffset == Int64.max
                ? Int64(cached.count - localStart)
                : (state.endOffset - state.currentOffset)
            let take = Int(min(Int64(cached.count - localStart), remaining))
            if take <= 0 {
                finishState(state, error: nil)
                return
            }
            let slice = cached.subdata(in: localStart..<(localStart + take))
            state.loadingRequest.dataRequest?.respond(with: slice)
            state.currentOffset += Int64(take)
        }

        if state.currentOffset >= state.endOffset || (totalLength > 0 && state.currentOffset >= totalLength) {
            finishState(state, error: nil)
            return
        }

        // 3. Open ONE SINGLE continuous HTTP/2 Range pipe for the entire remaining span (ZERO stop-and-wait!).
        let rangeHeader: String
        let fetchOrigin: Int64
        if state.isUnbounded {
            // If streaming starts right after the tiny ftyp header (e.g. byte 36), align to 0 so Block 0 caches cleanly!
            fetchOrigin = state.currentOffset < 16_384 ? 0 : state.currentOffset
            rangeHeader = "bytes=\(fetchOrigin)-"
        } else {
            fetchOrigin = state.currentOffset
            let lastByte = max(state.currentOffset, state.endOffset - 1)
            rangeHeader = "bytes=\(fetchOrigin)-\(lastByte)"
        }
        openStream(for: state, fetchOrigin: fetchOrigin, rangeHeader: rangeHeader, forceRefreshToken: false)
    }

    private func openStream(for state: RequestState, fetchOrigin: Int64, rangeHeader: String, forceRefreshToken: Bool) {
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
                    guard let self, !self.isInvalidated, !state.isFinished, !state.loadingRequest.isCancelled else {
                        return
                    }
                    guard let encoded = fid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                          let mediaURL = URL(string: "https://www.googleapis.com/drive/v3/files/\(encoded)?alt=media") else {
                        self.finishState(state, error: MayError(.drive))
                        return
                    }

                    var req = URLRequest(url: mediaURL)
                    req.httpMethod = "GET"
                    req.cachePolicy = .reloadIgnoringLocalCacheData
                    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    req.setValue(rangeHeader, forHTTPHeaderField: "Range")

                    state.streamCursor = fetchOrigin
                    state.responseWas206 = false
                    state.exactRangeBuffer.removeAll(keepingCapacity: false)

                    let task = self.streamSession.dataTask(with: req)
                    let tid = task.taskIdentifier
                    state.currentTask = task
                    state.currentTaskId = tid
                    self.statesByTaskId[tid] = state
                    task.resume()
                }
            } catch {
                self.loaderQueue.async { [weak self] in
                    self?.finishState(state, error: error)
                }
            }
        }
    }

    private func finishState(_ state: RequestState, error: Error?) {
        guard !state.isFinished else { return }
        state.isFinished = true
        if let tid = state.currentTaskId {
            statesByTaskId.removeValue(forKey: tid)
        }
        state.currentTask?.cancel()
        state.currentTask = nil
        state.currentTaskId = nil
        statesByRequest.removeValue(forKey: ObjectIdentifier(state.loadingRequest))

        guard !state.loadingRequest.isCancelled else { return }
        if let error {
            state.loadingRequest.finishLoading(with: error)
        } else {
            state.loadingRequest.finishLoading()
        }
    }

    private func cleanupState(_ state: RequestState) {
        if let tid = state.currentTaskId {
            statesByTaskId.removeValue(forKey: tid)
        }
        state.currentTask?.cancel()
        state.currentTask = nil
        state.currentTaskId = nil
        statesByRequest.removeValue(forKey: ObjectIdentifier(state.loadingRequest))
    }

    // MARK: - URLSessionDataDelegate (runs serially on loaderQueue)

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let tid = dataTask.taskIdentifier
        guard let state = statesByTaskId[tid], !state.isFinished, !state.loadingRequest.isCancelled else {
            completionHandler(.cancel)
            return
        }

        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            finishState(state, error: MayError(.drive))
            return
        }

        if http.statusCode == 401 && !state.retriedAuth && account.remembered {
            state.retriedAuth = true
            statesByTaskId.removeValue(forKey: tid)
            state.currentTask = nil
            state.currentTaskId = nil
            completionHandler(.cancel)
            let retryRange = state.isUnbounded
                ? "bytes=\(state.currentOffset)-"
                : "bytes=\(state.currentOffset)-\(max(state.currentOffset, state.endOffset - 1))"
            openStream(for: state, fetchOrigin: state.currentOffset, rangeHeader: retryRange, forceRefreshToken: true)
            return
        }

        guard (200...299).contains(http.statusCode) else {
            completionHandler(.cancel)
            finishState(state, error: MayError(http.statusCode == 401 ? .auth : .drive, status: http.statusCode))
            return
        }

        let parsedTotal = parseTotalLength(from: http)
        if parsedTotal > 0 {
            totalLength = parsedTotal
        }

        if let info = state.loadingRequest.contentInformationRequest {
            let mime = http.value(forHTTPHeaderField: "Content-Type")
            fillContentInfo(info, size: totalLength, contentType: mime)
        }

        if http.statusCode == 206 {
            state.responseWas206 = true
            state.streamCursor = parseRangeStart(from: http) ?? state.streamCursor
        } else {
            state.responseWas206 = false
            state.streamCursor = 0
        }

        if state.loadingRequest.dataRequest == nil {
            completionHandler(.cancel)
            finishState(state, error: nil)
            return
        }

        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let tid = dataTask.taskIdentifier
        guard let state = statesByTaskId[tid], !state.isFinished, !state.loadingRequest.isCancelled else {
            dataTask.cancel()
            return
        }

        let packetStart = state.streamCursor
        let packetEnd = packetStart + Int64(data.count)
        state.streamCursor = packetEnd

        // Populate 64 MB RAM cache on the fly as full-speed packets stream through.
        state.ingestIntoBlockCache(fileId: fileId, packetStart: packetStart, data: data)

        let wantStart = state.currentOffset
        let wantEnd = (totalLength > 0 && state.endOffset == Int64.max) ? totalLength : state.endOffset
        let overlapStart = max(packetStart, wantStart)
        let overlapEnd = min(packetEnd, wantEnd)

        if overlapEnd > overlapStart {
            let lo = Int(overlapStart - packetStart)
            let hi = Int(overlapEnd - packetStart)
            let slice = (lo == 0 && hi == data.count) ? data : data.subdata(in: lo..<hi)
            if state.rangeCacheKey != nil {
                state.exactRangeBuffer.append(slice)
            }
            state.loadingRequest.dataRequest?.respond(with: slice)
            state.currentOffset = overlapEnd
        }

        // Bounded probe/moov request: finish & cut off immediately once every requested byte has arrived!
        if !state.isUnbounded && state.currentOffset >= state.endOffset {
            if let (rs, re) = state.rangeCacheKey, !state.exactRangeBuffer.isEmpty {
                VideoChunkCache.shared.putRange(fileId: fileId, start: rs, end: re, data: state.exactRangeBuffer)
            }
            finishState(state, error: nil)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let tid = task.taskIdentifier
        guard let state = statesByTaskId.removeValue(forKey: tid) else { return }
        state.currentTask = nil
        state.currentTaskId = nil

        guard !state.isFinished, !state.loadingRequest.isCancelled else {
            cleanupState(state)
            return
        }

        if let error {
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                return
            }
            finishState(state, error: error)
            return
        }

        if let (rs, re) = state.rangeCacheKey, !state.exactRangeBuffer.isEmpty {
            VideoChunkCache.shared.putRange(fileId: fileId, start: rs, end: re, data: state.exactRangeBuffer)
        }
        state.flushFinalBlockAtEOF(fileId: fileId)
        finishState(state, error: nil)
    }

    private func parseTotalLength(from response: HTTPURLResponse) -> Int64 {
        if let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
           let slash = contentRange.lastIndex(of: "/") {
            let tail = String(contentRange[contentRange.index(after: slash)...]).trimmingCharacters(in: .whitespaces)
            if let total = Int64(tail), total > 0 {
                return total
            }
        }
        if response.statusCode == 200 && response.expectedContentLength > 0 {
            return response.expectedContentLength
        }
        return totalLength
    }

    private func parseRangeStart(from response: HTTPURLResponse) -> Int64? {
        guard let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
              let bytesRange = contentRange.range(of: "bytes ") else { return nil }
        let rest = contentRange[bytesRange.upperBound...]
        guard let dash = rest.firstIndex(of: "-") else { return nil }
        return Int64(rest[..<dash].trimmingCharacters(in: .whitespaces))
    }
}
