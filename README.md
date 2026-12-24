# Mây — App iOS Native (SwiftUI) sao lưu ảnh lên nhiều Google Drive

Ứng dụng iPhone gốc viết bằng **SwiftUI** (không dùng thư viện bên thứ ba), tương thích 100% cấu trúc dữ liệu với bản web Mây (`Mây - Ảnh iPhone/<Album>`, tự động chuyển Google Drive khi đầy, kiểm tra trùng & toàn vẹn bằng SHA-256 `mayHash`).

## Tính năng chính
- **Chọn nhiều ảnh gốc (HEIC / DNG / JPEG / PNG)** bằng `PHPicker` gốc của iOS, tính SHA-256 dạng stream nên không tràn RAM.
- **Đăng nhập nhiều tài khoản Google Drive** bằng `ASWebAuthenticationSession` + PKCE (`S256`), lưu refresh token vĩnh viễn trong **iOS Keychain** (không cần server trung gian, không cần client secret).
- **Tự chuyển khi đầy**: tự động đẩy ảnh sang tài khoản Drive còn trống tiếp theo.
- **Thư viện & Album đồng bộ 2 chiều** với thư mục `Mây - Ảnh iPhone` trên Google Drive, xem toàn màn hình hỗ trợ vuốt & phóng to mượt chuẩn iOS.
- **Tự động build file `.ipa` trên GitHub Actions (`macos-15`)** — không cần máy Mac.

---

## Bước 1: Tạo Google iOS OAuth Client ID (mất ~2 phút)

> **Lưu ý:** Không dùng lại *Web Client ID* của bản web vì Google chặn custom URL scheme đối với Web Client.

1. Mở [Google Cloud Console → Credentials](https://console.cloud.google.com/apis/credentials) và chọn đúng project Google Cloud bạn đã tạo cho Mây (đã bật sẵn Google Drive API và OAuth consent screen).
2. Nhấn **+ CREATE CREDENTIALS** → **OAuth client ID**.
3. Ở mục **Application type**, chọn **iOS**.
4. Đặt tên (ví dụ `May iOS`), mục **Bundle ID** nhập:
   ```
   com.may.saoluuanh
   ```
5. Nhấn **Create** và copy mã **Client ID** mới tạo (dạng `132924969625-xxxxxxxxxxxx.apps.googleusercontent.com`).
6. *(Nếu ứng dụng Google OAuth của bạn đang ở trạng thái Testing, hãy chắc chắn các email Gmail bạn muốn đăng nhập đều đã có trong danh sách **Test users** ở mục OAuth consent screen).*

---

## Bước 2: Đẩy code lên GitHub và chạy macOS Action build `.ipa`

1. Tạo một repository mới trên GitHub (Public để chạy GitHub Actions macOS **miễn phí không giới hạn**, hoặc Private nếu muốn).
2. Tải toàn bộ nội dung bên trong thư mục `May-iOS/` lên root của repo đó (đảm bảo trên GitHub có đường dẫn `.github/workflows/build-ios.yml`, `project.yml`, `Sources/`, `Resources/`).
3. *(Khuyên dùng)* Vào **Settings → Secrets and variables → Actions → New repository secret**:
   - Name: `GOOGLE_IOS_CLIENT_ID`
   - Value: dán mã iOS Client ID bạn vừa tạo ở Bước 1.
   *(Nếu chưa tạo ở Bước 1, bạn vẫn có thể build trước rồi dán mã trực tiếp trong mục **Drive → Google iOS Client ID** ngay trên iPhone sau khi cài app!)*
4. Vào tab **Actions** → chọn **Build iOS IPA (Unsigned)** → nhấn **Run workflow** (có thể tích `create_release` nếu muốn có link tải trực tiếp trong mục Releases).
5. Chờ ~2–3 phút cho máy ảo `macos-15` biên dịch xong → vào run vừa chạy, cuộn xuống mục **Artifacts** và tải `May-iOS-v1.0.0-bX.zip` → giải nén ra file **`May-iOS.ipa`**.

---

## Bước 3: Cài `May-iOS.ipa` lên iPhone (không cần tài khoản Apple $99/năm)

Chọn 1 trong các cách sau:
- **SideStore** (khuyên dùng — miễn phí, tự gia hạn mỗi 7 ngày qua Wi-Fi không cần máy tính sau lần cài đầu): mở `May-iOS.ipa` trong ứng dụng SideStore trên iPhone.
- **Sideloadly** (Windows/Mac): cắm cáp iPhone vào máy tính, kéo thả `May-iOS.ipa` vào Sideloadly, nhập Apple ID miễn phí rồi bấm **Start**.
- **AltStore**: mở `May-iOS.ipa` từ app AltStore trên iPhone.
- **Chứng chỉ ngoài (ESign / Feather / KSign) hoặc TrollStore**: nhập thẳng file `May-iOS.ipa` để ký và cài (không bị giới hạn 7 ngày).

Sau khi cài xong, trên iPhone vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị** để nhấn **Tin cậy** (nếu cài bằng Apple ID miễn phí), mở **Mây** → tab **Drive** → **Đăng nhập Google** là xong!
