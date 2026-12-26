import AVFoundation
import Foundation
import UIKit
import UniformTypeIdentifiers

// MARK: - In-Memory LRU Video Chunk Cache (0 bytes on flash, instant replay when swiping back!)

final class VideoChunkCache: @unchecked Sendable {
    static let shared = VideoChunkCache()
    static let blockSize: Int64 = 1_048_576 // 1 MB aligned blocks

    private let lock = NSLock()
    private let maxBytes: Int = 36 * 1024 * 1024 // 36 MB RAM cap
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

    private func key(fileId: String, blockIndex: Int64) -> String {
        "\(fileId)#\(blockIndex)"
    }

    func get(fileId: String, blockIndex: Int64) -> Data? {
        let k = key(fileId: fileId, blockIndex: blockIndex)
        lock.lock()
        defer { lock.unlock() }
        guard let data = entries[k] else { return nil }
        if let idx = order.firstIndex(of: k) {
            order.remove(at: idx)
            order.append(k)
        }
        return data
    }

    func put(fileId: String, blockIndex: Int64, data: Data) {
        guard !data.isEmpty, data.count <= Int(Self.blockSize) else { return }
        let k = key(fileId: fileId, blockIndex: blockIndex)
        lock.lock()
        defer { lock.unlock() }

        if let existing = entries[k] {
            totalBytes -= existing.count
            if let idx = order.firstIndex(of: k) {
                order.remove(at: idx)
            }
        }
        entries[k] = data
        order.append(k)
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

// MARK: - Block-Aligned Realtime Google Drive Video Streamer

/// Streams videos directly from Google Drive using strict HTTP Byte-Range (Accept-Encoding: identity)
/// in 1 MB live-forwarded chunks backed by a 36 MB RAM LRU cache:
/// - Small probes (e.g. bytes=0-1 or moov atom) finish immediately once requestedLength arrives (never stalls!).
/// - Playback streams live as TCP packets arrive (~1s startup).
/// - Swiping away and back replays cached blocks in ~0.1s with 0 bytes written to flash.
final class DriveVideoResourceLoader: NSObject, AVAssetResourceLoaderDelegate, URLSessionDataDelegate, @unchecked Sendable {
    static let customScheme = "maydrive"

    private final class RequestState {
        let loadingRequest: AVAssetResourceLoadingRequest
        var currentOffset: Int64
        let endOffset: Int64 // exclusive; Int64.max if requestsAllDataToEndOfResource and total unknown
        let isUnbounded: Bool
        var currentTask: URLSessionDataTask?
        var currentTaskId: Int?
        var activeBlockIndex: Int64?
        var activeFetchStart: Int64 = 0
        var activeFetchEnd: Int64 = 0 // inclusive
        var activeStreamCursor: Int64 = 0
        var activeBlockBuffer = Data()
        var activeResponseWas206 = false
        var retriedAuth = false
        var isFinished = false

        init(loadingRequest: AVAssetResourceLoadingRequest, knownSize: Int64) {
            self.loadingRequest = loadingRequest
            if let dataReq = loadingRequest.dataRequest {
                let start = dataReq.currentOffset != 0 ? dataReq.currentOffset : dataReq.requestedOffset
                self.currentOffset = start
                self.isUnbounded = dataReq.requestsAllDataToEndOfResource
                if dataReq.requestsAllDataToEndOfResource {
                    self.endOffset = knownSize > 0 ? knownSize : Int64.max
                } else {
                    self.endOffset = start + max(1, Int64(dataReq.requestedLength))
                }
            } else {
                self.currentOffset = 0
                self.endOffset = 0
                self.isUnbounded = false
            }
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
        cfg.timeoutIntervalForResource = 600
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
        item.preferredForwardBufferDuration = 4.0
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
        pumpState(state)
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

    // MARK: - Block-Aligned Cache & Network Pump (runs on loaderQueue)

    private func pumpState(_ state: RequestState) {
        guard !isInvalidated, !state.isFinished, !state.loadingRequest.isCancelled else {
            cleanupState(state)
            return
        }

        // Info-only request when totalLength wasn't known upfront.
        if state.loadingRequest.dataRequest == nil {
            fetchRange(for: state, fetchStart: 0, fetchEnd: 1, blockIndex: nil, forceRefreshToken: false)
            return
        }

        let blockSize = VideoChunkCache.blockSize

        // 1. Drain any consecutive already-cached 1 MB blocks immediately at 0ms!
        while state.currentOffset < state.endOffset {
            if totalLength > 0 && state.currentOffset >= totalLength {
                finishState(state, error: nil)
                return
            }
            let blockIdx = state.currentOffset / blockSize
            guard let cached = VideoChunkCache.shared.get(fileId: fileId, blockIndex: blockIdx) else {
                break
            }
            let blockStart = blockIdx * blockSize
            let localStart = Int(state.currentOffset - blockStart)
            if localStart >= cached.count {
                // Reached actual EOF inside the final cached block.
                finishState(state, error: nil)
                return
            }
            let remainingInRequest = state.endOffset == Int64.max
                ? Int64(cached.count - localStart)
                : (state.endOffset - state.currentOffset)
            let take = Int(min(Int64(cached.count - localStart), remainingInRequest))
            if take <= 0 {
                finishState(state, error: nil)
                return
            }
            let slice = cached.subdata(in: localStart..<(localStart + take))
            state.loadingRequest.dataRequest?.respond(with: slice)
            state.currentOffset += Int64(take)
        }

        // Done if entire request was satisfied from RAM cache!
        if state.currentOffset >= state.endOffset || (totalLength > 0 && state.currentOffset >= totalLength) {
            finishState(state, error: nil)
            return
        }

        // 2. Decide next network range to fetch.
        let remaining = state.endOffset == Int64.max ? blockSize : (state.endOffset - state.currentOffset)

        // Tiny probe (like AVPlayer's initial 2-byte Content-Range check): fetch exact bytes for minimum latency!
        if !state.isUnbounded && remaining <= 64 {
            let fetchStart = state.currentOffset
            let fetchEnd = fetchStart + remaining - 1
            fetchRange(for: state, fetchStart: fetchStart, fetchEnd: fetchEnd, blockIndex: nil, forceRefreshToken: false)
            return
        }

        // Fetch a 1 MB aligned block so it streams live AND gets cached for instant replay/seeking!
        let blockIdx = state.currentOffset / blockSize
        let blockStart = blockIdx * blockSize
        var blockEnd = blockStart + blockSize - 1
        if totalLength > 0 {
            blockEnd = min(blockEnd, totalLength - 1)
        }
        if blockEnd < blockStart {
            finishState(state, error: nil)
            return
        }

        fetchRange(for: state, fetchStart: blockStart, fetchEnd: blockEnd, blockIndex: blockIdx, forceRefreshToken: false)
    }

    private func fetchRange(
        for state: RequestState,
        fetchStart: Int64,
        fetchEnd: Int64,
        blockIndex: Int64?,
        forceRefreshToken: Bool
    ) {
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
                    // CRITICAL: Disable gzip so Google Drive always honors Range and returns 206 Partial Content!
                    req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
                    req.setValue("bytes=\(fetchStart)-\(fetchEnd)", forHTTPHeaderField: "Range")

                    state.activeBlockIndex = blockIndex
                    state.activeFetchStart = fetchStart
                    state.activeFetchEnd = fetchEnd
                    state.activeStreamCursor = fetchStart
                    state.activeBlockBuffer.removeAll(keepingCapacity: true)
                    if blockIndex != nil {
                        let cap = Int(min(VideoChunkCache.blockSize, fetchEnd - fetchStart + 1))
                        state.activeBlockBuffer.reserveCapacity(max(0, cap))
                    }
                    state.activeResponseWas206 = false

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

    // MARK: - URLSessionDataDelegate (all callbacks run serially on loaderQueue)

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
            fetchRange(
                for: state,
                fetchStart: state.activeFetchStart,
                fetchEnd: state.activeFetchEnd,
                blockIndex: state.activeBlockIndex,
                forceRefreshToken: true
            )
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
            state.activeResponseWas206 = true
            state.activeStreamCursor = parseRangeStart(from: http) ?? state.activeFetchStart
        } else {
            // Server ignored Range and returned 200 OK from byte 0; slice cleanly and cancel once satisfied!
            state.activeResponseWas206 = false
            state.activeStreamCursor = 0
            state.activeBlockIndex = nil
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

        let packetStart = state.activeStreamCursor
        let packetEnd = packetStart + Int64(data.count)
        state.activeStreamCursor = packetEnd

        // Accumulate complete 1 MB aligned block for RAM cache when receiving 206.
        if state.activeResponseWas206, state.activeBlockIndex != nil {
            state.activeBlockBuffer.append(data)
        }

        // Stream the overlapping slice straight into AVPlayer immediately as packets arrive!
        let wantStart = state.currentOffset
        let wantEnd = (totalLength > 0 && state.endOffset == Int64.max) ? totalLength : state.endOffset
        let overlapStart = max(packetStart, wantStart)
        let overlapEnd = min(packetEnd, wantEnd)

        if overlapEnd > overlapStart {
            let lo = Int(overlapStart - packetStart)
            let hi = Int(overlapEnd - packetStart)
            let slice = (lo == 0 && hi == data.count) ? data : data.subdata(in: lo..<hi)
            state.loadingRequest.dataRequest?.respond(with: slice)
            state.currentOffset = overlapEnd
        }

        // CRITICAL: For bounded probes/requests (or 200 OK fallback), cut off IMMEDIATELY once all requested bytes arrive!
        if !state.isUnbounded && state.currentOffset >= state.endOffset {
            if let blk = state.activeBlockIndex,
               state.activeResponseWas206,
               Int64(state.activeBlockBuffer.count) >= (state.activeFetchEnd - state.activeFetchStart + 1) {
                VideoChunkCache.shared.put(fileId: fileId, blockIndex: blk, data: state.activeBlockBuffer)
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

        // Save completed 1 MB block into RAM cache for 0ms seeking & instant replay!
        if let blk = state.activeBlockIndex, state.activeResponseWas206, !state.activeBlockBuffer.isEmpty {
            VideoChunkCache.shared.put(fileId: fileId, blockIndex: blk, data: state.activeBlockBuffer)
        }
        state.activeBlockBuffer.removeAll(keepingCapacity: false)

        // If the server returned fewer bytes than requested (true EOF), finish cleanly.
        let reachedEOF = (totalLength > 0 && state.currentOffset >= totalLength)
            || (state.activeStreamCursor <= state.activeFetchEnd)
        if state.currentOffset >= state.endOffset || reachedEOF {
            finishState(state, error: nil)
            return
        }

        // Continue pumping next 1 MB block seamlessly.
        pumpState(state)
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
