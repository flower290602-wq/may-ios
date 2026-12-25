import Foundation

enum AppTab: String, CaseIterable, Hashable {
    case home
    case albums
    case queue
    case drive

    var title: String {
        switch self {
        case .home: return "Thư viện"
        case .albums: return "Album"
        case .queue: return "Tải lên"
        case .drive: return "Drive"
        }
    }

    var systemImage: String {
        switch self {
        case .home: return "photo.on.rectangle.angled"
        case .albums: return "rectangle.stack"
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
    var file: String?
    var folder: String?
    var label: String?
    var remoteId: String?
    var remoteFolder: String?
    var error: String
    var issue: String

    var isUploaded: Bool {
        if let file, !file.isEmpty { return true }
        return false
    }

    var driveFileURL: URL? {
        guard let file, !file.isEmpty,
              let encoded = file.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return nil
        }
        return URL(string: "https://drive.google.com/open?id=\(encoded)")
    }
}

struct AppConfig: Codable, Equatable {
    var albums: [String] = ["Ảnh iPhone"]
    var album: String = "Ảnh iPhone"
    var drives: [DriveAccount] = []
    var target: String = "auto"
    var googleClientID: String = ""
    var renewalReminderEnabled: Bool = false

    enum CodingKeys: String, CodingKey {
        case albums, album, drives, target, googleClientID, renewalReminderEnabled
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
