import Foundation

enum AppTab: String, CaseIterable, Hashable {
    case home
    case albums
    case camera
    case queue
    case drive

    var title: String {
        switch self {
        case .home: return "Thư viện"
        case .albums: return "Album"
        case .camera: return ""
        case .queue: return "Tải lên"
        case .drive: return "Drive"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "photo.on.rectangle.angled"
        case .albums: return "rectangle.stack"
        case .camera: return ""
        case .queue: return "arrow.up.circle"
        case .drive: return "icloud"
        }
    }
}

struct DriveAccount: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var label: String
    var total: Int64
    var used: Int64
    var offline: Bool
    var remembered: Bool

    var remaining: Int64 {
        max(0, total - used)
    }
}

struct PhotoJob: Codable, Identifiable, Equatable, Sendable {
    let id: String
    var name: String
    var type: String
    var hash: String
    var album: String
    var target: String
    var route: String?
    var created: TimeInterval
    var size: Int64
    var duration: Double? = nil
    var file: String?
    var folder: String?
    var label: String?
    var remoteId: String?
    var remoteFolder: String?
    var assetId: String? = nil
    var uploadURL: String? = nil
    var error: String
    var issue: String

    var isUploaded: Bool {
        if let file, !file.isEmpty { return true }
        return false
    }

    var isVideo: Bool {
        type.lowercased().hasPrefix("video/")
    }

    var isPDF: Bool {
        type.lowercased() == "application/pdf" || name.lowercased().hasSuffix(".pdf")
    }

    var isImage: Bool {
        !isVideo && !isPDF
    }

    var driveFileURL: URL? {
        guard let file, !file.isEmpty,
              let encoded = file.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "https://drive.google.com/open?id=\(encoded)")
    }
}

struct UploadProgressInfo: Equatable, Sendable {
    var bytesSent: Int64
    var totalBytes: Int64
    var bytesPerSecond: Double
    var stage: String = ""

    var fraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(bytesSent) / Double(totalBytes)))
    }

    var percent: Int {
        Int(round(fraction * 100))
    }
}

struct AppConfig: Codable, Equatable {
    var albums: [String] = ["Ảnh iPhone"]
    var album: String = "Ảnh iPhone"
    var drives: [DriveAccount] = []
    var target: String = "auto"
    var googleClientID: String = ""
    var renewalReminderEnabled: Bool = false
    var timemarkEnabled: Bool = true
    var timemarkShowDateTime: Bool = true
    var timemarkShowLocation: Bool = true
    var timemarkUseCustomAddress: Bool = false
    var timemarkCustomAddress: String = ""
    var timemarkSavedAddresses: [String] = []
    var timemarkFloor: String = ""
    var timemarkUnit: String = ""
    var lightStorageMode: Bool = true

    enum CodingKeys: String, CodingKey {
        case albums, album, drives, target, googleClientID, renewalReminderEnabled
        case timemarkEnabled, timemarkShowDateTime, timemarkShowLocation
        case timemarkUseCustomAddress, timemarkCustomAddress, timemarkSavedAddresses, timemarkFloor, timemarkUnit
        case lightStorageMode
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        albums = try c.decodeIfPresent([String].self, forKey: .albums) ?? ["Ảnh iPhone"]
        album = try c.decodeIfPresent(String.self, forKey: .album) ?? "Ảnh iPhone"
        drives = try c.decodeIfPresent([DriveAccount].self, forKey: .drives) ?? []
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? "auto"
        googleClientID = try c.decodeIfPresent(String.self, forKey: .googleClientID) ?? ""
        renewalReminderEnabled = try c.decodeIfPresent(Bool.self, forKey: .renewalReminderEnabled) ?? false
        timemarkEnabled = try c.decodeIfPresent(Bool.self, forKey: .timemarkEnabled) ?? true
        timemarkShowDateTime = try c.decodeIfPresent(Bool.self, forKey: .timemarkShowDateTime) ?? true
        timemarkShowLocation = try c.decodeIfPresent(Bool.self, forKey: .timemarkShowLocation) ?? true
        timemarkUseCustomAddress = try c.decodeIfPresent(Bool.self, forKey: .timemarkUseCustomAddress) ?? false
        timemarkCustomAddress = try c.decodeIfPresent(String.self, forKey: .timemarkCustomAddress) ?? ""
        timemarkSavedAddresses = try c.decodeIfPresent([String].self, forKey: .timemarkSavedAddresses) ?? []
        timemarkFloor = try c.decodeIfPresent(String.self, forKey: .timemarkFloor) ?? ""
        timemarkUnit = try c.decodeIfPresent(String.self, forKey: .timemarkUnit) ?? ""
        lightStorageMode = try c.decodeIfPresent(Bool.self, forKey: .lightStorageMode) ?? true
    }
}

enum FloorPresets {
    static let orderedSteps: [String] = {
        var list = ["Hầm B3", "Hầm B2", "Hầm B1", "Trệt", "Lửng"]
        list.append(contentsOf: (1...50).map { "Tầng \($0)" })
        list.append(contentsOf: ["Sân thượng", "Mái"])
        return list
    }()

    static let quickPicks: [String] = {
        var list = ["Hầm B3", "Hầm B2", "Hầm B1", "Trệt", "Lửng"]
        list.append(contentsOf: (1...30).map { "Tầng \($0)" })
        list.append(contentsOf: ["Sân thượng", "Mái"])
        return list
    }()

    static func step(_ current: String, delta: Int) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delta >= 0 ? "Tầng 1" : "Hầm B1"
        }
        if let idx = orderedSteps.firstIndex(of: trimmed) {
            let next = max(0, min(orderedSteps.count - 1, idx + delta))
            return orderedSteps[next]
        }
        // Handle custom strings like "Tầng 5 - Khu A" by bumping the floor number cleanly if possible.
        if trimmed.hasPrefix("Tầng ") {
            let rest = trimmed.dropFirst(5)
            let digits = rest.prefix(while: { $0.isNumber })
            if let num = Int(digits) {
                let suffix = String(rest.dropFirst(digits.count))
                let nextNum = max(1, min(99, num + delta))
                return "Tầng \(nextNum)\(suffix)"
            }
        }
        return delta >= 0 ? "Tầng 1" : "Hầm B1"
    }
}

enum UnitPresets {
    static let quickPicks: [String] = (1...20).map { String(format: "Căn %02d", $0) }

    static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return "Căn \(trimmed)"
        }
        return trimmed
    }

    static func step(_ current: String, delta: Int) -> String {
        let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return delta > 0 ? "Căn 01" : ""
        }
        // Bump trailing digits while preserving prefix and zero-padding (e.g. "Căn 05", "Căn 1205", "CH08", "A12-05").
        var idx = trimmed.endIndex
        while idx > trimmed.startIndex {
            let prev = trimmed.index(before: idx)
            if trimmed[prev].isASCII && trimmed[prev].isNumber {
                idx = prev
            } else {
                break
            }
        }
        let digitPart = String(trimmed[idx...])
        if !digitPart.isEmpty, let num = Int(digitPart) {
            let nextNum = num + delta
            if nextNum <= 0 {
                return ""
            }
            let clamped = min(99_999, nextNum)
            let prefix = String(trimmed[..<idx])
            let width = digitPart.count
            let formatted = String(format: "%0\(width)d", clamped)
            return "\(prefix)\(formatted)"
        }
        return delta > 0 ? "Căn 01" : ""
    }
}

struct AccessGrant: Codable, Equatable, Sendable {
    let accountId: String
    let token: String
    let expiresAt: Date

    var isUsable: Bool {
        expiresAt.timeIntervalSinceNow > 15
    }

    var needsProactiveRefresh: Bool {
        expiresAt.timeIntervalSinceNow <= 90
    }
}

enum MayErrorCode: String, Sendable {
    case auth
    case full
    case name
    case file
    case drive
    case config
    case cancelled
}

struct MayError: LocalizedError, Sendable {
    let code: MayErrorCode
    let message: String
    let status: Int?

    init(_ code: MayErrorCode, _ message: String? = nil, status: Int? = nil) {
        self.code = code
        self.status = status
        self.message = message ?? MayError.defaultMessage(for: code)
    }

    var errorDescription: String? { message }

    static func defaultMessage(for code: MayErrorCode) -> String {
        switch code {
        case .auth:
            return "Phiên Google đã hết. Nhấn Đăng nhập lại trong mục Drive."
        case .full:
            return "Không đủ chỗ. Thêm Drive hoặc giải phóng dung lượng rồi thử lại."
        case .name:
            return "Tên thư mục không hợp lệ."
        case .file:
            return "Drive chưa xác nhận đúng nội dung ảnh. Bản trên máy vẫn được giữ."
        case .drive:
            return "Chưa nhận được phản hồi từ Drive. Hãy thử lại."
        case .config:
            return "Chưa cấu hình Google iOS Client ID. Nhập mã trong mục Drive."
        case .cancelled:
            return "Đã đóng đăng nhập."
        }
    }
}

enum MayConstants {
    static let rootDriveFolderName = "Mây - Ảnh iPhone"
    static let driveScope = "https://www.googleapis.com/auth/drive.file"
    static let webClientIDWarning = "132924969625-eiuvsmt91m07e2s5n0n4bl3p69agp3p7.apps.googleusercontent.com"

    static func formatBytes(_ bytes: Int64) -> String {
        let n = Double(max(0, bytes))
        if n >= 1_073_741_824 {
            return String(format: "%.1f GB", n / 1_073_741_824)
        }
        if n >= 1_048_576 {
            return String(format: "%.1f MB", n / 1_048_576)
        }
        return "\(Int(ceil(n / 1024))) KB"
    }

    static func formatSpeed(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 1024 else { return "" }
        if bytesPerSecond >= 1_048_576 {
            return String(format: "%.1f MB/s", bytesPerSecond / 1_048_576)
        }
        return "\(Int(round(bytesPerSecond / 1024))) KB/s"
    }

    static func driveFolderURL(id: String) -> URL? {
        guard let encoded = id.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else {
            return nil
        }
        return URL(string: "https://drive.google.com/drive/folders/\(encoded)")
    }

    static func reversedClientID(from clientID: String) -> String? {
        let trimmed = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = ".apps.googleusercontent.com"
        guard trimmed.hasSuffix(suffix) else { return nil }
        let prefix = String(trimmed.dropLast(suffix.count))
        guard !prefix.isEmpty, !prefix.contains(" ") else { return nil }
        return "com.googleusercontent.apps.\(prefix)"
    }
}
