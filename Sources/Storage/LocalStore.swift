import CryptoKit
import Foundation

struct LocalStorageBreakdown: Sendable {
    let pendingBytes: Int64
    let displayCacheBytes: Int64
    let thumbnailBytes: Int64
    let tempBytes: Int64

    var totalBytes: Int64 {
        pendingBytes + displayCacheBytes + thumbnailBytes + tempBytes
    }

    var clearableBytes: Int64 {
        displayCacheBytes + tempBytes
    }
}

final class LocalStore: @unchecked Sendable {
    static let shared = LocalStore()

    private let fm = FileManager.default
    private let ioQueue = DispatchQueue(label: "com.may.localstore.io", qos: .utility)
    private var displayWriteCount = 0
    let baseDirectory: URL
    let pendingDirectory: URL
    let thumbnailsDirectory: URL
    let displayDirectory: URL
    private let configURL: URL
    private let jobsURL: URL

    private init() {
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first ?? appSupport

        baseDirectory = appSupport.appendingPathComponent("MayPhotoBackup", isDirectory: true)
        pendingDirectory = baseDirectory.appendingPathComponent("pending", isDirectory: true)
        thumbnailsDirectory = baseDirectory.appendingPathComponent("thumbs", isDirectory: true)
        displayDirectory = caches.appendingPathComponent("MayDisplayCache", isDirectory: true)
        configURL = baseDirectory.appendingPathComponent("config.json")
        jobsURL = baseDirectory.appendingPathComponent("jobs.json")

        createDirectories()
    }

    private func createDirectories() {
        for dir in [baseDirectory, pendingDirectory, thumbnailsDirectory, displayDirectory] {
            if !fm.fileExists(atPath: dir.path) {
                try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            var mutableDir = dir
            try? mutableDir.setResourceValues(resourceValues)
        }
    }

    func loadConfig() -> AppConfig {
        guard let data = try? Data(contentsOf: configURL),
              var decoded = try? JSONDecoder().decode(AppConfig.self, from: data) else {
            return AppConfig()
        }
        if decoded.albums.isEmpty {
            decoded.albums = ["Ảnh iPhone"]
        }
        if decoded.album.isEmpty || !decoded.albums.contains(decoded.album) {
            decoded.album = decoded.albums[0]
        }
        return decoded
    }

    func saveConfig(_ config: AppConfig) {
        let url = configURL
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(config) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    func loadJobs() -> [PhotoJob] {
        guard let data = try? Data(contentsOf: jobsURL),
              let decoded = try? JSONDecoder().decode([PhotoJob].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.created > $1.created }
    }

    func saveJobs(_ jobs: [PhotoJob]) {
        let url = jobsURL
        ioQueue.async {
            guard let data = try? JSONEncoder().encode(jobs) else { return }
            try? data.write(to: url, options: .atomic)
        }
    }

    func fileKey(for jobId: String) -> String {
        let digest = SHA256.hash(data: Data(jobId.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    func pendingFileURL(for jobId: String) -> URL {
        pendingDirectory.appendingPathComponent(fileKey(for: jobId))
    }

    func thumbnailURL(for jobId: String) -> URL {
        thumbnailsDirectory.appendingPathComponent("\(fileKey(for: jobId)).jpg")
    }

    func displayImageURL(for jobId: String) -> URL {
        displayDirectory.appendingPathComponent("\(fileKey(for: jobId)).jpg")
    }

    func hasPendingFile(for jobId: String) -> Bool {
        fm.fileExists(atPath: pendingFileURL(for: jobId).path)
    }

    func storePendingFile(from tempURL: URL, for jobId: String) throws -> URL {
        let dest = pendingFileURL(for: jobId)
        if fm.fileExists(atPath: dest.path) {
            try fm.removeItem(at: dest)
        }
        try fm.moveItem(at: tempURL, to: dest)
        return dest
    }

    func deletePendingFile(for jobId: String) {
        let url = pendingFileURL(for: jobId)
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    func saveThumbnailData(_ data: Data, for jobId: String) {
        try? data.write(to: thumbnailURL(for: jobId), options: .atomic)
    }

    func loadThumbnailData(for jobId: String) -> Data? {
        let url = thumbnailURL(for: jobId)
        guard fm.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    func deleteThumbnail(for jobId: String) {
        let url = thumbnailURL(for: jobId)
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    func saveDisplayData(_ data: Data, for jobId: String) {
        let url = displayImageURL(for: jobId)
        ioQueue.async { [weak self] in
            try? data.write(to: url, options: .atomic)
            guard let self else { return }
            self.displayWriteCount += 1
            if self.displayWriteCount % 3 == 0 {
                self.trimDisplayCacheIfNeeded(maxBytes: 40 * 1024 * 1024)
            }
        }
    }

    func loadDisplayData(for jobId: String) -> Data? {
        let url = displayImageURL(for: jobId)
        guard fm.fileExists(atPath: url.path) else { return nil }
        return try? Data(contentsOf: url)
    }

    func deleteDisplayImage(for jobId: String) {
        let url = displayImageURL(for: jobId)
        if fm.fileExists(atPath: url.path) {
            try? fm.removeItem(at: url)
        }
    }

    func trimDisplayCacheIfNeeded(maxBytes: Int64) {
        guard let urls = try? fm.contentsOfDirectory(
            at: displayDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? .distantPast
            entries.append((url, size, date))
            total += size
        }

        guard total > maxBytes else { return }
        let sorted = entries.sorted { $0.date < $1.date }
        let target = (maxBytes * 8) / 10
        for entry in sorted {
            guard total > target else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    func makeTemporaryCopyForSharing(job: PhotoJob) -> URL? {
        let source = pendingFileURL(for: job.id)
        guard fm.fileExists(atPath: source.path) else { return nil }
        return makeTemporaryCopyForSharing(from: source, name: job.name)
    }

    func makeTemporaryCopyForSharing(from source: URL, name: String) -> URL? {
        guard fm.fileExists(atPath: source.path) else { return nil }
        let safeName = name.isEmpty ? "IMG.jpg" : name
        let tempDir = fm.temporaryDirectory.appendingPathComponent("MayShare-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dest = tempDir.appendingPathComponent(safeName)
        do {
            try fm.linkItem(at: source, to: dest)
            return dest
        } catch {
            do {
                try fm.copyItem(at: source, to: dest)
                return dest
            } catch {
                return nil
            }
        }
    }

    func writeTemporaryFileForSharing(data: Data, name: String) -> URL? {
        let safeName = name.isEmpty ? "IMG.jpg" : name
        let tempDir = fm.temporaryDirectory.appendingPathComponent("MayShare-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dest = tempDir.appendingPathComponent(safeName)
        do {
            try data.write(to: dest, options: .atomic)
            return dest
        } catch {
            return nil
        }
    }

    func makeTemporaryPlaybackURL(extension ext: String) -> URL {
        let cleanExt = ext.isEmpty ? "mp4" : ext.lowercased()
        let dir = fm.temporaryDirectory.appendingPathComponent("MayVideoPlay", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("play_\(UUID().uuidString).\(cleanExt)")
    }

    func cleanTemporaryFiles() {
        ioQueue.async { [weak self] in
            guard let self else { return }
            let tmp = self.fm.temporaryDirectory
            guard let items = try? self.fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) else { return }
            for url in items {
                let name = url.lastPathComponent
                if name.hasPrefix("may_") || name.hasPrefix("MayShare-") || name == "MayVideoPlay" || name.hasSuffix(".jpg") || name.hasSuffix(".mov") || name.hasSuffix(".mp4") || name.hasSuffix(".pdf") {
                    try? self.fm.removeItem(at: url)
                }
            }
            URLCache.shared.removeAllCachedResponses()
        }
    }

    func clearDisplayCacheAndTemp() {
        ioQueue.sync {
            if let urls = try? fm.contentsOfDirectory(at: displayDirectory, includingPropertiesForKeys: nil) {
                for url in urls {
                    try? fm.removeItem(at: url)
                }
            }
            let tmp = fm.temporaryDirectory
            if let items = try? fm.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
                for url in items {
                    try? fm.removeItem(at: url)
                }
            }
            URLCache.shared.removeAllCachedResponses()
        }
    }

    func calculateStorageBreakdown() -> LocalStorageBreakdown {
        LocalStorageBreakdown(
            pendingBytes: directorySize(pendingDirectory),
            displayCacheBytes: directorySize(displayDirectory),
            thumbnailBytes: directorySize(thumbnailsDirectory),
            tempBytes: directorySize(fm.temporaryDirectory)
        )
    }

    private func directorySize(_ dir: URL) -> Int64 {
        guard let enumerator = fm.enumerator(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            if vals?.isRegularFile == true {
                total += Int64(vals?.fileSize ?? 0)
            }
        }
        return total
    }
}
