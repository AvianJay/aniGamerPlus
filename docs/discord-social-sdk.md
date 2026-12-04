# Discord 播放動態（Discord Social SDK）

Flutter App 的「Discord 播放動態」改用 Discord 官方的 **Discord Social SDK 1.11.24259**：
使用者用 Discord 官方 OAuth2 授權連結帳號，App 透過 SDK 顯示「正在觀看」動態。
手機與平板用 SDK 的 `Client::Authorize`；Android TV 用 Discord 官方給主機的
OAuth2 device flow，由 aniGamerPlus 伺服器代為向 Discord 取得代碼與 token（見第 8 節）。

舊版的非官方實作已全部移除，也沒有保留為備援：Discord 使用者 token、WebView 登入與 token 擷取、
Gateway WebSocket（IDENTIFY / RESUME / HEARTBEAT / OP 3）、非官方外部圖片 API、
伺服器上的加密 token 同步，以及手機傳 token 到電視的功能。

本文與 [Discord Activity 語音頻道一起看](discord-activity.md) 無關；那是 Dashboard 網頁版使用的
Embedded App SDK，功能保持不變。

## 1. 架構

| 位置 | 內容 |
| --- | --- |
| `flutter_app/packages/discord_social_sdk/` | 本地 Flutter 外掛。Dart API 走 `MethodChannel` `tw.avianjay/discord_social_sdk` 與 `EventChannel` `tw.avianjay/discord_social_sdk/events` |
| `…/src/agp_discord_core.{h,cpp}` | Android 與 iOS 共用的 C++20 核心，包裝 `discordpp::Client`（唯一定義 `DISCORDPP_IMPLEMENTATION` 的檔案） |
| `…/android/` | JNI 橋接（`libagp_discord_bridge.so`，CMake + prefab）、Java 外掛、Gradle 從本機 Maven 目錄取得 SDK 的 AAR |
| `…/ios/` | Objective-C++ 外掛、CocoaPods podspec，以 `vendored_frameworks` 內嵌 SDK 的 XCFramework |
| `…/sdk.lock.json` | 釘選版本、壓縮檔與每個 SDK 檔案的 SHA-256 |
| `flutter_app/tool/discord_social_sdk.py` | 下載／安裝／驗證 SDK（本機開發與 CI 共用） |
| `flutter_app/lib/src/state/discord_playback.dart` | 播放狀態 → Rich Presence 內容的轉換 |
| `flutter_app/lib/src/state/discord_presence.dart` | 授權（含 Android TV 的 device flow）、token、連線、更新節流、生命週期 |
| `Dashboard/discord_device.py` | Android TV 連結用的伺服器端點 `/discord/device/{start,poll,cancel}` |

外掛在 `packages/` 底下，`tool/prepare_platforms.sh` 重新產生 `android/`、`ios/` 時不會被覆蓋；
平台設定（回呼 scheme、移除語音權限等）由同一支腳本每次重新套用。

SDK client 存在時，主執行緒每 100 ms 呼叫一次 `RunCallbacks()`；停止播放 30 秒後 client 會整個關閉，
輪詢也隨之停止。SDK 只在 App 行程存在時運作，
沒有為了播放動態新增背景服務、靜音播放或額外的 iOS 背景模式。

## 2. Discord Developer Portal 設定

使用應用程式 ID `1555902211140231211`（或你自己的 Application）：

1. **Discord Social SDK → Getting Started**：填寫表單並送出，為這個 Application 啟用 Social SDK
   （同時同意 Discord Social SDK 條款）。
2. **OAuth2 → Redirects** 新增：

   ```
   discord-1555902211140231211:/authorize/callback
   ```

   使用自己的 Application 時，把數字換成你的應用程式 ID。
3. **OAuth2 → Public Client** 打開。App 不包含任何 Client Secret，授權碼由 SDK 以 PKCE
   直接交換（`Client::GetToken`），也用 PKCE 防止回呼網址被攔截。
4. Application 的名稱就是 Discord 上顯示的「正在觀看 ___」，請設為 `aniGamerPlus`。
   App 雖然也送出這個名稱，但依 `discordpp.h` 的說明，`UpdateRichPresence` 會以 Application 名稱覆蓋它。
5. 不需要上傳 Rich Presence 圖片：封面直接使用 `https://` 網址（見第 6 節）。

App 要求的權限只有 SDK 的預設播放動態權限 `openid sdk.social_layer_presence`
（`Client::GetDefaultPresenceScopes()`），**不**要求 `activities.write`。

Android TV 的 device flow 不需要額外的 Redirect，也不需要 Client Secret：它同樣依賴上面第 3 步的
**Public Client**。2026-12-04 以應用程式 ID `1555902211140231211` 實測
`POST https://discord.com/api/v10/oauth2/device/authorize`（`client_id` 放在表單內、不帶 secret、
`scope=openid sdk.social_layer_presence`）回傳 200 與 `device_code`、`user_code`、
`verification_uri`（`https://discord.com/activate`）、`verification_uri_complete`、
`expires_in: 300`、`interval: 5`；接著以同一個 `device_code` 呼叫 `/oauth2/token`
（`grant_type=urn:ietf:params:oauth:grant-type:device_code`）回傳 `authorization_pending`，
表示這個 Application 可以用 public client 走完 device flow。
同一天也用 `Dashboard/discord_device.py` 本身的 `start` / `poll` 以真實 Discord 帳號走完一次：
使用者在 `discord.com/activate` 核准後，伺服器拿到 Bearer token（`expires_in: 604800`、附 refresh token），
伺服器上的代碼隨即清除；以官方 `GET /oauth2/@me` 檢查回傳 200，application 為 `1555902211140231211`。
Discord 把要求的 `sdk.social_layer_presence` 展開成
`openid identify sdk.social_layer_presence applications.commands rpc.activities.write`
（SDK 的預設 presence 範圍本來就會展開；沒有 `activities.write`），手機的 `Client::Authorize` 要求的是同一組範圍。
Discord 文件的主機流程範例使用 Client ID + Secret 的 Basic 驗證，那是給 confidential client 的寫法；
本專案沒有 secret，若日後改成 confidential client，secret 只能放在伺服器設定，不可進 App。

### 換成自己的應用程式 ID

應用程式 ID 是公開值，不是密鑰。執行 `prepare_platforms.sh` 前設定：

```bash
DISCORD_APPLICATION_ID=123456789012345678 bash tool/prepare_platforms.sh
```

CI 讀 repository variable（不是 secret）`DISCORD_APPLICATION_ID`；未設定時使用
`1555902211140231211`。腳本會把它寫進 Android 的字串資源 `discord_application_id`、
`AuthenticationActivity` 的 `discord-<ID>` scheme，以及 iOS `Info.plist` 的
`AGPDiscordApplicationId` 與 `CFBundleURLTypes`。

Android 外掛以 `Resources.getIdentifier` 依名稱讀取這個字串，程式碼沒有直接參照，
release 建置的資源縮減會把它刪掉（App 會顯示「這個版本沒有設定 Discord 應用程式 ID」）。
因此腳本同時寫入 `res/raw/discord_social_sdk_keep.xml`（`tools:keep`，不會打包進 App），
CI 也會用 `aapt2 dump resources` 確認 APK 內仍有這個 ID。

## 3. SDK 壓縮檔內容（1.11.24259）

官方下載檔 `DiscordSocialSdk-1.11.24259.zip`（788,636,617 bytes，
SHA-256 `5a42c7b0f8b192ad7ddc470c3fae4d206f12c726c1e4012cab2eb56836f02306`）
包含所有平台。這個 App 只用到其中三樣：

| 用途 | 壓縮檔內路徑 |
| --- | --- |
| Android | `discord_social_sdk/lib/release/discord_partner_sdk.aar`（30,192,737 bytes） |
| iOS | `discord_social_sdk/lib/release/discord_partner_sdk.xcframework/`（12 個檔案） |
| 第三方授權聲明 | `discord_social_sdk/License-Notices.txt` |

- **Android AAR**：`jni/` 內有 `arm64-v8a`、`armeabi-v7a`、`x86`、`x86_64` 四種 ABI 的
  `libdiscord_partner_sdk.so`（16 KB 頁面對齊）；`prefab/` 內有 `discordpp.h`、`cdiscord.h`
  與 CMake 用的 `discord_partner_sdk` 模組；`classes.jar` 內有 `com.discord.socialsdk.*`
  （`DiscordSocialSdkInit`、`AuthenticationActivity` 等）。AAR 自帶的 manifest 會加入語音用的權限與
  `ForegroundService`，`prepare_platforms.sh` 以 `tools:node="remove"` 移除（見第 7 節）。
- **iOS XCFramework**：動態 framework，兩個 slice：`ios-arm64`（實機）與
  `ios-arm64-simulator`（僅 Apple Silicon 模擬器，沒有 x86_64）。`Headers/` 內有
  `discordpp.h`、`cdiscord.h`、`discord_partner_sdk.h` 與 `Modules/module.modulemap`。
  二進位標示的最低版本為 iOS 11.0；Discord 官方支援 iOS 15.1 以上。
- **不使用**：`lib/debug/`（除錯版）、`*_krisp.*`（語音降噪）、`bin/`（Windows DLL）、
  `include/`（與 AAR/XCFramework 內的標頭相同）、macOS / Linux / Windows 的函式庫。

### 建議上傳的檔案：重新打包的平台壓縮檔

原始 ZIP 將近 800 MB，每次 CI 下載太浪費，而且大部分內容與手機無關。建議用工具把需要的檔案
**原封不動**地取出，各自打包成一個小壓縮檔（不修改任何 SDK 檔案，只是少放不需要的檔案）：

```bash
cd flutter_app
python3 tool/discord_social_sdk.py package \
  --zip ~/Downloads/DiscordSocialSdk-1.11.24259.zip --out /tmp/discord-sdk
```

輸出可重現（固定時間戳、固定順序、不壓縮），與 `sdk.lock.json` 的值逐位元相同：

| 檔名 | 大小 | SHA-256 |
| --- | --- | --- |
| `discord_social_sdk-1.11.24259-android.zip` | 30,211,468 bytes | `8215585c9b1c7a920bfdb296ecc8ac9badc9a6e0b1efc3302905c4b9668fc132` |
| `discord_social_sdk-1.11.24259-ios.zip` | 15,562,247 bytes | `780e720ed64456c85f73e979ccfff343d21333618a4739d7510f6c60e3948ae7` |

兩個壓縮檔都保持官方目錄結構：

```
discord_social_sdk-1.11.24259-android.zip
└── discord_social_sdk/
    ├── License-Notices.txt
    └── lib/release/discord_partner_sdk.aar

discord_social_sdk-1.11.24259-ios.zip
└── discord_social_sdk/
    ├── License-Notices.txt
    └── lib/release/discord_partner_sdk.xcframework/
        ├── Info.plist
        ├── ios-arm64/discord_partner_sdk.framework/…
        └── ios-arm64-simulator/discord_partner_sdk.framework/…
```

工具在 Windows 上也能執行（`python tool\discord_social_sdk.py package --zip … --out …`）。
也可以直接上傳官方原始 ZIP，兩個平台的 secret 都指向它、SHA-256 都填
`5a42c7b0…2306`，只是每次建置要下載約 800 MB。

## 4. 授權與再散布限制

依 Discord Social SDK 條款：

- SDK 可以**作為 App 的一部分**散布給使用者（編進 APK / AAB / IPA 裡）。
- 不能把 SDK 本身再散布、公開分享或另外提供下載。

因此：

- SDK 檔案**不進 Git**。`flutter_app/.gitignore` 已忽略安裝位置
  （`packages/discord_social_sdk/android/third_party/`、`packages/discord_social_sdk/ios/Frameworks/`）。
- **不要**把 SDK 壓縮檔放到公開的 GitHub Release、公開 artifact、公開的 Gist 或公開儲存桶。
- CI **不**使用 Actions cache 保存 SDK：公開 repository 的 cache 可被 pull request 的工作流程讀回。
  每次建置都從私有位置下載，建置結束後刪除工作目錄裡的 SDK。
- 建好的 APK / AAB / IPA 內含 SDK，屬於條款允許的「整合進 App 後散布」；
  第三方授權聲明會在 App 的「授權」頁面中以「Discord Social SDK」列出。

## 5. 私有存放位置與 GitHub 設定

### 上傳到哪裡

任何能用 **HTTPS GET** 下載、且只有你能取得網址的位置都可以，例如：

- 私有儲存桶（S3 / R2 / GCS）的預簽網址，或需要標頭驗證的私有網址；
- 私有 GitHub repository 的 Release 資產（以 API 網址下載，標頭帶 token）；
- 自己的伺服器（加上驗證）。

公開但「網址不好猜」的位置不算私有，不要使用。工具只接受 `https://`、最多 1 GiB，
不會在輸出中印出網址或標頭內容；HTTP 錯誤時只顯示狀態碼。

### Repository secrets（Settings → Secrets and variables → Actions → Secrets）

| 名稱 | 必填 | 值 |
| --- | --- | --- |
| `DISCORD_SOCIAL_SDK_ANDROID_URL` | 是 | Android 壓縮檔的 HTTPS 下載網址 |
| `DISCORD_SOCIAL_SDK_ANDROID_SHA256` | 是 | `8215585c9b1c7a920bfdb296ecc8ac9badc9a6e0b1efc3302905c4b9668fc132`（64 個小寫十六進位字元） |
| `DISCORD_SOCIAL_SDK_IOS_URL` | 是 | iOS 壓縮檔的 HTTPS 下載網址 |
| `DISCORD_SOCIAL_SDK_IOS_SHA256` | 是 | `780e720ed64456c85f73e979ccfff343d21333618a4739d7510f6c60e3948ae7` |
| `DISCORD_SOCIAL_SDK_AUTH_HEADER` | 否 | 下載時附加的一個 HTTP 標頭，格式 `名稱: 值` |

`DISCORD_SOCIAL_SDK_AUTH_HEADER` 範例：

```
Authorization: Bearer github_pat_xxxxxxxx
```

以私有 GitHub repository 的 Release 資產為例，網址用 API 形式
`https://api.github.com/repos/<owner>/<private-repo>/releases/assets/<asset_id>`，
標頭需要同時指定 `Accept: application/octet-stream`；因為工具只能附加一個標頭，
較簡單的做法是改用預簽網址（標頭留空）。

若上傳的是官方原始 ZIP，兩個 URL 都指向同一檔案，兩個 SHA-256 都填
`5a42c7b0f8b192ad7ddc470c3fae4d206f12c726c1e4012cab2eb56836f02306`。

### Repository variable（選填）

| 名稱 | 值 |
| --- | --- |
| `DISCORD_APPLICATION_ID` | 自己的 Discord 應用程式 ID；未設定時使用 `1555902211140231211` |

### CI 行為（`.github/workflows/Flutter-build.yml`）

1. `discord-sdk` 工作先檢查四個必填 secret：
   - 都有：繼續建置。
   - 缺少且事件是 `pull_request`（fork 與 Dependabot 拿不到 secrets）：顯示警告並**略過**
     Android / iOS 建置，不會產生沒有 Discord 功能的 App。
   - 缺少且是 push / release / 手動觸發：**建置失敗**，列出缺少的 secret 名稱。
2. `android` / `ios` 工作執行 `tool/discord_social_sdk.py install`：下載 → 驗證整個壓縮檔的
   SHA-256 → 才解壓 → 逐檔比對 `sdk.lock.json` → 安裝。任何一步不符就失敗。
3. Gradle 與 CocoaPods 也會在找不到 SDK 或版本不符時直接報錯。
4. 建置完成後檢查成品：APK 與 AAB 的 `arm64-v8a`、`armeabi-v7a`、`x86_64` 都包含
   `libdiscord_partner_sdk.so` 與 `libagp_discord_bridge.so`，manifest 有
   `AuthenticationActivity` 與 `discord-<ID>` scheme 且沒有語音權限；IPA 內嵌
   `discord_partner_sdk.framework` 與外掛，`Info.plist` 有回呼 scheme。
5. 無論成功或失敗，最後都刪除工作目錄裡的 SDK。

## 6. 本機開發

```bash
cd flutter_app
# 官方 ZIP、重新打包的平台 ZIP，或已解壓的目錄都可以
python3 tool/discord_social_sdk.py install --platform all \
  --zip ~/Downloads/DiscordSocialSdk-1.11.24259.zip
# 或: --dir ~/Downloads/DiscordSocialSdk-1.11.24259
python3 tool/discord_social_sdk.py verify      # 檢查安裝結果
python3 tool/discord_social_sdk.py status      # 顯示目前狀態
bash tool/prepare_platforms.sh
flutter run
```

也可用環境變數 `DISCORD_SOCIAL_SDK_ZIP` 或 `DISCORD_SOCIAL_SDK_DIR` 指定來源，
或與 CI 相同的 `DISCORD_SOCIAL_SDK_{ANDROID,IOS}_URL` + `_SHA256`。
官方 ZIP 與兩個平台 ZIP 的 SHA-256 已釘在 `sdk.lock.json`，不用另外輸入；
其他壓縮檔需用 `--sha256` 指定，且內容仍須與釘選的每個檔案相符。

沒有安裝 SDK 時，`flutter analyze` 與 `flutter test` 照常執行（測試使用假的 SDK），
但 `flutter build apk` 會在 Gradle 階段報錯、`pod install` 會在 podspec 階段報錯，
訊息會說明安裝指令。

### 更新 SDK 版本

1. 從 Developer Portal 的 Social SDK Downloads 下載新版 ZIP。
2. 在 `sdk.lock.json` 更新 `version` 與 `archives.original`，清空 `files`、Android、iOS 雜湊。
3. 執行 `package`，再用 `install --sha256 <新原始 ZIP 雜湊>` 安裝、計算各檔雜湊填回 `files`，
   並填入兩個平台壓縮檔的雜湊。
4. 重新上傳兩個平台壓縮檔並更新四個 secret。
5. 檢查 Discord 的變更紀錄與 `discordpp.h` 的 API 差異，跑完整測試與實機驗證。

## 7. 平台設定（`prepare_platforms.sh` 自動套用）

**Android**

- `com.discord.socialsdk.AuthenticationActivity` 加上
  `VIEW` / `DEFAULT` / `BROWSABLE` 與 `discord-<ID>` scheme，接收授權回呼。
- 以 `tools:node="remove"` 移除 SDK 為語音帶入的 `RECORD_AUDIO`、
  `FOREGROUND_SERVICE_MICROPHONE`、`MODIFY_AUDIO_SETTINGS`、`BLUETOOTH`、`BLUETOOTH_CONNECT`
  以及 `com.discord.socialsdk.ForegroundService`。App 只用 Rich Presence，不要求麥克風或藍牙權限。
- `minSdk` 維持 24（Android 7.0，與 SDK 的最低需求相同）。
- OAuth token 存在 `flutter_secure_storage`（Android Keystore），並排除於雲端備份與換機搬移之外。

**iOS**

- `CFBundleURLTypes` 加入 `discord-<ID>`；`LSApplicationQueriesSchemes` 加入 `discord`
  （有安裝 Discord App 時直接在 App 內授權，否則 SDK 使用 `ASWebAuthenticationSession`）。
- `FlutterDeepLinkingEnabled` 設為 `false`，回呼網址交給 SDK 處理，不會被當成頁面路由。
- 最低版本維持 iOS 15.0（見第 10 節的限制）。

## 8. App 行為

### 連結與授權

「我的 → App 偏好設定 → Discord 播放動態」：

- **連結 Discord**（手機、平板）：`Client::Authorize`（PKCE），有 Discord App 時在 App 內授權，
  沒有時開瀏覽器。取消、逾時、網路錯誤與拒絕授權都會顯示對應訊息，不會留下半套狀態。
  等待授權時設定頁會出現「取消授權」（例如跳到 Discord App 後沒有回來）。
- **連結 Discord**（Android TV）：依 Discord〈Account Linking on Consoles〉的 device flow：
  1. App 呼叫目前登入的 aniGamerPlus 伺服器 `POST /discord/device/start`（帶 App 的應用程式 ID）。
     伺服器以 public client 呼叫 Discord `POST /oauth2/device/authorize`，範圍固定為
     `openid sdk.social_layer_presence`，只回傳 `user_code` 與 `discord.com/activate` 網址；
     `device_code` 留在伺服器。
  2. 電視顯示 QR 碼（`verification_uri_complete`）與代碼，使用者用手機掃描，或在任何裝置開啟
     `discord.com/activate` 輸入代碼並按下授權。
  3. App 依 Discord 給的 `interval` 呼叫 `POST /discord/device/poll`；伺服器照同樣的間隔向
     Discord `/oauth2/token` 交換，處理 `authorization_pending`、`slow_down`（間隔加 5 秒）、
     `429 Retry-After`、`expired_token`、`access_denied`。授權成功時 token 只在那一次回應交給電視，
     伺服器不寫入檔案、不記錄、不保留。
  4. App 把 access token 交給 SDK（`Client::UpdateToken` + `Client::Connect`，與手機相同），
     之後的更新、撤銷、帳號隔離都和手機一樣在裝置上進行。
  設定頁在等待時顯示 QR 碼、代碼與「取消授權」；取消、過期（5 分鐘）、拒絕、換帳號或登出都會結束
  這次連結並通知伺服器丟掉代碼。取消會立刻生效，不等手上的請求回來；取消後才到的授權結果也不會連結。
  伺服器暫時連不上（每次請求最多等 30 秒）或回傳 5xx 時會繼續等，直到代碼過期。
- token 依「伺服器 + 帳號」分開保存；切換伺服器、登出或換帳號時，SDK 會先清除動態並關閉，
  再載入該帳號自己的連結。授權途中換了帳號時，結果只會存到發起授權的帳號底下，目前的帳號需要自己連結。
- **重新授權**（例如換一個 Discord 帳號）：先清除舊連線上的動態並關閉 SDK client，再用新 token 重新連線。
- access token 剩不到 24 小時或 SDK 通知即將到期時，以 refresh token 更新（同時只會有一個更新動作，
  新 token 先存好才使用）。refresh token 失效或被撤銷時清除本機資料並提示重新連結，不會無限重試。
- **中斷連結**：向 Discord 撤銷 refresh token 並刪除本機資料。Discord 的撤銷會讓這個應用程式在
  該 Discord 帳號的所有 token 失效，其他裝置也要重新連結（確認對話框會說明）。離線時撤銷可能失敗，
  本機資料仍會刪除，可到 Discord「設定 → 已授權的 App」手動移除。

### 動態內容

| 欄位 | 內容 |
| --- | --- |
| 類型 | Watching（正在觀看） |
| 名稱 | Developer Portal 的 Application 名稱（應設為 `aniGamerPlus`；SDK 會覆蓋 App 送出的值） |
| Details | 作品名稱（2–128 個字元，超過時截斷，不會切斷 emoji） |
| State | 集數；暫停時加上「· 已暫停」 |
| 時間 | 播放中顯示開始／結束時間（依倍速換算）；暫停時不顯示時間 |
| 大圖 | 作品封面的 `https://` 網址（≤300 字元）；`http://`、localhost、`.local`、沒有網域的主機、私有 IP 或帶帳密的網址不送出（Discord 抓不到，也避免洩漏區網位址） |

- 只有在內容有意義地改變時才送出：換集、暫停／繼續、跳轉超過 2 秒、倍速、封面或片長改變。
  兩次更新至少間隔 5 秒；Discord 回傳限流時依 `Retry-After` 延後。
- 離線播放、自動下一集、子母畫面、AirPlay 都沿用同一個播放狀態。
- Chromecast 投放中離開播放頁：動態改為跟隨電視上的播放；停止投放後清除。
- 播放結束、離開播放頁（未投放）、關閉開關、中斷連結、登出、換帳號時清除動態；
  閒置 30 秒後關閉 SDK client（連同回呼輪詢），下次播放再重新建立與連線。
- App 回到前景時若連線中斷會重新連線；連線意外中斷時以指數退避重試。
  App 被使用者關閉（`detached`）時會先清除動態再中斷；被系統直接終止時無法主動清除，
  由 Discord 在連線中斷後處理（未以實機驗證所需時間）。

## 9. 從舊版遷移

- **手機上**：第一次執行新版本時，刪除舊版存在安全儲存區的 Discord 登入資料（只刪除、不讀取使用），
  並刪除舊版 WebView 登入留下的資料目錄，設定頁會提示「播放動態已改用 Discord 官方授權，
  舊的登入已移除，請重新連結」。舊的使用者 token 不會被轉換或交給 SDK。
- **自架伺服器（Android TV 連結）**：`config.json` 的 `dashboard.discord_social_sdk.application_ids`
  列出允許電視用 device flow 連結的應用程式 ID（預設 `["1555902211140231211"]`，設定檔版本 18.6
  會自動補上）；換成自己的應用程式 ID 建置 App 時要一併加入，設成空陣列則停用。
  開啟 `user_control` 時端點要求登入，每個帳號同時只有一個等待中的代碼；未開啟時以連線位址區分
  （經反向代理時所有電視看起來是同一個位址，同一時間只能有一台在連結）。
  每個帳號（或位址）5 秒內只能開始一次，全伺服器最多 64 個等待中的代碼。端點只接受
  `Content-Type: application/json`（跨站表單送不出這種請求）。Discord 明確拒絕時，輪詢回傳
  `200 {"status": "failed"}`；5xx 一律代表伺服器或代理暫時出錯，電視會繼續等到代碼過期。
  狀態只存在記憶體，請以單一 worker 執行 Dashboard（與 Discord Activity 相同）。
- **自架伺服器**：`userdata.json` 中舊版以帳號密碼加密的 `discord_presence` 欄位，會在伺服器
  第一次載入使用者資料時刪除並寫回檔案。伺服器沒有密碼，無法也不應解密或轉換這些資料。
  `/user/discord`（GET / PUT / DELETE）改為回傳 `410 Gone` 與更新 App 的說明，不讀取請求內容，
  舊版 App 上傳的資料也不會被保存。
- **建議**：更新後提醒使用者到 Discord「設定 → 已授權的 App」與「裝置」檢查；舊版使用的是
  使用者 token，若擔心外洩，可在 Discord 變更密碼使舊 token 失效。

## 10. 限制

- **Android TV 需要更新伺服器**：電視連結依賴伺服器的 `/discord/device/*`；舊版伺服器會顯示
  「請先更新伺服器」。token 會經由電視與伺服器之間的連線傳送一次，伺服器若只用 `http://`，
  這一次傳送在區網上是明文（與該連線上的登入 cookie 相同），建議以 HTTPS 提供 Dashboard。
  電視之間不會互傳登入資料，手機傳送到電視的舊功能也沒有恢復。
- **Android TV 的 App 端尚未實機驗收**：伺服器端已用真實帳號走完（見第 2 節），但電視上
  「顯示代碼 → `UpdateToken` + `Connect` → 顯示動態」需要在電視上以真實 Discord 帳號驗收。
- **iOS 15.0.x**：App 的最低版本維持 iOS 15.0（與既有設定相同，未為此提高）；
  Discord 官方支援 iOS 15.1 以上，15.0.x 屬未經 Discord 驗證的版本。
- **iOS 模擬器**：SDK 只有 arm64 模擬器 slice，Intel Mac 的模擬器無法使用。
- **非遊戲用途**：SDK 文件以遊戲為主要對象。條款授權的是「你的 Application」，未找到限定遊戲的條文，
  但 Discord 可能審查整合內容；正式發行前建議向 Discord 確認媒體類 App 的使用資格。
- **Watching 類型的顯示**：SDK 接受 `ActivityTypes::Watching`，實際在 Discord 各平台的呈現方式
  尚未以真實帳號驗證。
- **Fork / Dependabot 的 pull request** 不會建置 Android / iOS 成品（拿不到 secrets）。
- 自動測試全部使用假的 SDK；真實授權、動態顯示與 token 更新需要以實機與 Discord 帳號驗收。

## 11. 測試

| 測試 | 內容 |
| --- | --- |
| `flutter_app/test/discord_presence_test.dart` | 動態內容、授權狀態、取消／失敗、token 更新與撤銷、帳號隔離、暫停／繼續／跳轉／換集、清除時機、Chromecast、重新連線、限流、舊資料清除、不支援的平台；Android TV device flow 的代碼顯示、輪詢間隔、取消、過期、拒絕、暫時錯誤、換帳號、API client |
| `tests/test_discord_device.py` | 伺服器 device flow：不外洩 `device_code`、固定範圍、應用程式 ID 白名單、登入要求、輪詢間隔／`slow_down`／`Retry-After`、token 只交出一次且不寫入記錄、帳號隔離、取消、格式檢查、設定檔升級 |
| `flutter_app/test/discord_social_sdk_channel_test.dart` | 外掛通道的編碼、解碼、錯誤對應、缺少外掛 |
| `flutter_app/test/tv_remote_test.dart` | 電視遙控不再傳送或接收 Discord 資料 |
| `tests/test_discord_presence.py` | 伺服器清除舊密文、`/user/discord` 回傳 410 |
| `tests/test_discord_social_sdk_tool.py` | 解壓前驗證雜湊、逐檔比對、路徑穿越、可重現打包、不印出網址 |
| `tests/test_discord_activity_*.py` | Discord Activity（Embedded App SDK）未受影響 |

建議的實機驗收：在 Android 手機（有／沒有 Discord App 各一次）與 iPhone 上連結、播放、暫停、
跳轉、換集、投放、子母畫面、離開播放頁、關閉開關、中斷連結，並以另一台裝置的 Discord 觀察動態。
Android TV：連到已更新的伺服器，掃描 QR 碼授權、播放後確認動態，再試取消、讓代碼過期與在 Discord 拒絕。
