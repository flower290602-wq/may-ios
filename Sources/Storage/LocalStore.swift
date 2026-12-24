import CryptoKit
import Foundation

final class LocalStore {
    static let shared = LocalStore()

    private let fm = FileManager.default
    let baseDirectory: URL
    let pendingDirectory: URL
    let thumbnailsDirectory: URL
    private let configURL: URL
    private let jobsURL: URL

    private init() {
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        baseDirectory = appSupport.appendingPathComponent("MayPhotoBackup", isDirectory: true)
        pendingDirectory = baseDirectory.appendingPathComponent("pending", isDirectory: true)
        thumbnailsDirectory = baseDirectory.appendingPathComponent("thumbs", isDirectory: true)
        configURL = baseDirectory.appendingPathComponent("config.json")
        jobsURL = baseDirectory.appendingPathComponent("jobs.json")

        createDirectories()
    }

    private func createDirectories() {
        for dir in [baseDirectory, pendingDirectory, thumbnailsDirectory] {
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
        guard let data = try? JSONEncoder().encode(config) else { return }
        try? data.write(to: configURL, options: .atomic)
    }

    func loadJobs() -> [PhotoJob] {
        guard let data = try? Data(contentsOf: jobsURL),
              let decoded = try? JSONDecoder().decode([PhotoJob].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.created > $1.created }
    }

    func saveJobs(_ jobs: [PhotoJob]) {
        guard let data = try? JSONEncoder().encode(jobs) else { return }
        try? data.write(to: jobsURL, options: .atomic)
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
        let url = thumbnailURL(for: jobId)
        try? data.write(to: url, options: .atomic)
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

    func makeTemporaryCopyForSharing(job: PhotoJob) -> URL? {
        let source = pendingFileURL(for: job.id)
        guard fm.fileExists(atPath: source.path) else { return nil }
        let safeName = job.name.isEmpty ? "IMG.jpg" : job.name
        let tempDir = fm.temporaryDirectory.appendingPathComponent("MayShare-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let dest = tempDir.appendingPathComponent(safeName)
        do {
            try fm.copyItem(at: source, to: dest)
            return dest
        } catch {
            return nil
        }
    }
}
