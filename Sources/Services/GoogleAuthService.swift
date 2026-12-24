import AuthenticationServices
import CryptoKit
import Foundation
import Security
import UIKit

struct OAuthTokenResponse: Decodable {
    let access_token: String?
    let expires_in: Int?
    let refresh_token: String?
    let error: String?
    let error_description: String?
}

struct OAuthExchangeResult: Sendable {
    let accessToken: String
    let expiresIn: Int
    let refreshToken: String?
}

@MainActor
private final class WebAuthContextProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        if let keyWindow = activeScene?.keyWindow {
            return keyWindow
        }
        if let firstWindow = activeScene?.windows.first {
            return firstWindow
        }
        return ASPresentationAnchor()
    }
}

final class GoogleAuthService: @unchecked Sendable {
    static let shared = GoogleAuthService()

    private let authEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    private let tokenEndpoint = URL(string: "https://oauth2.googleapis.com/token")!
    private let revokeEndpoint = URL(string: "https://oauth2.googleapis.com/revoke")!

    @MainActor private var activeSession: ASWebAuthenticationSession?
    @MainActor private var contextProvider: WebAuthContextProvider?
    @MainActor private var pendingContinuation: CheckedContinuation<URL, Error>?

    private init() {}

    func bundledClientID() -> String {
        let value = (Bundle.main.object(forInfoDictionaryKey: "MayGoogleClientID") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if value.isEmpty || value.hasPrefix("$(") || value == "YOUR_IOS_CLIENT_ID.apps.googleusercontent.com" {
            return ""
        }
        return value
    }

    @MainActor
    func signIn(clientID: String, loginHint: String?) async throws -> OAuthExchangeResult {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw MayError(.config)
        }
        if trimmedID == MayConstants.webClientIDWarning {
            throw MayError(.config, "Đây là Web Client ID của bản web. Vui lòng tạo và nhập iOS OAuth Client ID trong Google Cloud Console.")
        }
        guard let reversedScheme = MayConstants.reversedClientID(from: trimmedID) else {
            throw MayError(.config, "Google iOS Client ID không hợp lệ (cần kết thúc bằng .apps.googleusercontent.com).")
        }

        let redirectURI = "\(reversedScheme):/oauth2redirect"
        let pkce = Self.generatePKCE()
        let state = Self.randomBase64URL(byteCount: 24)

        var components = URLComponents(string: authEndpoint)!
        var queryItems: [URLQueryItem] = [
            URLQueryItem(name: "client_id", value: trimmedID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: MayConstants.driveScope),
            URLQueryItem(name: "include_granted_scopes", value: "false"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "code_challenge", value: pkce.challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "state", value: state)
        ]

        if let loginHint, !loginHint.isEmpty {
            queryItems.append(URLQueryItem(name: "login_hint", value: loginHint))
            queryItems.append(URLQueryItem(name: "prompt", value: "consent"))
        } else {
            queryItems.append(URLQueryItem(name: "prompt", value: "select_account consent"))
        }
        components.queryItems = queryItems

        guard let authURL = components.url else {
            throw MayError(.config, "Không tạo được liên kết đăng nhập Google.")
        }

        let callbackURL = try await startWebAuthSession(url: authURL, callbackScheme: reversedScheme)
        let items = URLComponents(url: callbackURL, resolvingAgainstBaseURL: false)?.queryItems ?? []

        if let returnedError = items.first(where: { $0.name == "error" })?.value {
            if returnedError == "access_denied" {
                throw MayError(.auth, "Mây cần quyền tạo tệp và thư mục trên Drive.")
            }
            throw MayError(.auth, "Google từ chối đăng nhập (\(returnedError)).")
        }

        let returnedState = items.first(where: { $0.name == "state" })?.value
        guard returnedState == state else {
            throw MayError(.auth, "Phiên xác thực không hợp lệ. Vui lòng thử lại.")
        }

        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            throw MayError(.auth, "Không nhận được mã xác thực từ Google.")
        }

        return try await exchangeCode(
            code: code,
            codeVerifier: pkce.verifier,
            redirectURI: redirectURI,
            clientID: trimmedID
        )
    }

    @MainActor
    private func startWebAuthSession(url: URL, callbackScheme: String) async throws -> URL {
        if let existing = pendingContinuation {
            pendingContinuation = nil
            existing.resume(throwing: MayError(.cancelled))
        }
        activeSession?.cancel()
        activeSession = nil
        contextProvider = nil

        return try await withCheckedThrowingContinuation { continuation in
            let provider = WebAuthContextProvider()
            self.contextProvider = provider
            self.pendingContinuation = continuation

            let session = ASWebAuthenticationSession(
                url: url,
                callbackURLScheme: callbackScheme
            ) { [weak self] callbackURL, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.activeSession = nil
                    self.contextProvider = nil
                    guard let cont = self.pendingContinuation else { return }
                    self.pendingContinuation = nil

                    if let authError = error as? ASWebAuthenticationSessionError,
                       authError.code == .canceledLogin {
                        cont.resume(throwing: MayError(.cancelled))
                        return
                    }
                    if let error {
                        cont.resume(throwing: MayError(.auth, "Không mở được đăng nhập Google: \(error.localizedDescription)"))
                        return
                    }
                    guard let callbackURL else {
                        cont.resume(throwing: MayError(.auth, "Không nhận được phản hồi từ Google."))
                        return
                    }
                    cont.resume(returning: callbackURL)
                }
            }

            session.presentationContextProvider = provider
            session.prefersEphemeralWebBrowserSession = false
            self.activeSession = session

            if !session.start() {
                self.activeSession = nil
                self.contextProvider = nil
                if let cont = self.pendingContinuation {
                    self.pendingContinuation = nil
                    cont.resume(throwing: MayError(.auth, "Không thể mở trình duyệt đăng nhập Google."))
                }
            }
        }
    }

    func exchangeCode(
        code: String,
        codeVerifier: String,
        redirectURI: String,
        clientID: String
    ) async throws -> OAuthExchangeResult {
        let params: [String: String] = [
            "client_id": clientID,
            "code": code,
            "code_verifier": codeVerifier,
            "redirect_uri": redirectURI,
            "grant_type": "authorization_code"
        ]
        return try await postTokenRequest(params: params)
    }

    func refreshAccessToken(refreshToken: String, clientID: String) async throws -> OAuthExchangeResult {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw MayError(.config)
        }
        let params: [String: String] = [
            "client_id": trimmedID,
            "refresh_token": refreshToken,
            "grant_type": "refresh_token"
        ]
        return try await postTokenRequest(params: params)
    }

    func revokeToken(_ token: String) async {
        var request = URLRequest(url: revokeEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formURLEncoded(["token": token])
        request.timeoutInterval = 15
        _ = try? await URLSession.shared.data(for: request)
    }

    private func postTokenRequest(params: [String: String]) async throws -> OAuthExchangeResult {
        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Self.formURLEncoded(params)
        request.timeoutInterval = 30

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw MayError(.drive, "Không thể kết nối máy chủ Google. Kiểm tra mạng và thử lại.")
        }

        let httpStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoded = try? JSONDecoder().decode(OAuthTokenResponse.self, from: data)

        if httpStatus >= 200 && httpStatus < 300, let accessToken = decoded?.access_token {
            return OAuthExchangeResult(
                accessToken: accessToken,
                expiresIn: decoded?.expires_in ?? 3600,
                refreshToken: decoded?.refresh_token
            )
        }

        if decoded?.error == "invalid_grant" {
            throw MayError(.auth, MayError.defaultMessage(for: .auth), status: 401)
        }
        if decoded?.error == "invalid_client" || decoded?.error == "unauthorized_client" {
            throw MayError(.config, "Google iOS Client ID không đúng hoặc chưa được bật cho iOS.")
        }
        let detail = decoded?.error_description ?? decoded?.error ?? "HTTP \(httpStatus)"
        throw MayError(.drive, "Không thể lấy phiên Google (\(detail)).", status: httpStatus)
    }

    private static func generatePKCE() -> (verifier: String, challenge: String) {
        let verifier = randomBase64URL(byteCount: 32)
        let digest = SHA256.hash(data: Data(verifier.utf8))
        let challenge = base64URLEncode(Data(digest))
        return (verifier, challenge)
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        _ = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        return base64URLEncode(Data(bytes))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private static func formURLEncoded(_ params: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }
}
