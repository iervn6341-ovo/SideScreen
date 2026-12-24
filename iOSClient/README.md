# Side Screen for iOS

這個 iPhone / iPad 客戶端使用現有 Mac 版的 Wireless 串流協定。支援區網搜尋、一次性 6 位數配對碼與 QR Code 配對、Keychain 儲存配對金鑰、HEVC（裝置不支援時請求 H.264）硬體解碼，以及觸控輸入。

## 建置與安裝

1. 使用 Xcode 開啟 `SideScreen.xcodeproj`，選擇 **SideScreen** target。
2. 在 **Signing & Capabilities** 選擇自己的 Apple 開發團隊；如有需要，改成自己的 Bundle Identifier。
3. 選擇 iOS 17 以上的 iPhone 或 iPad，按 **Run** 安裝。

也可以在命令列檢查編譯：

```sh
xcodebuild -project iOSClient/SideScreen.xcodeproj \
  -scheme SideScreen -configuration Debug \
  -sdk iphoneos -destination 'generic/platform=iOS' \
  CODE_SIGNING_ALLOWED=NO build
```

匯出供後續簽章的未簽章 IPA：

```sh
./scripts/build_ios_unsigned.sh dist/ios-unsigned
```

產物為 `SideScreen-ios-unsigned.ipa`，內容是 `Payload/SideScreen.app`。腳本會建置 iPhoneOS Release、檢查圖示與執行檔，並逐檔驗證封裝。IPA 仍需有效簽章才能安裝；單純 `.app` ZIP 不作為 IPA 交付。

## 連線

1. 讓 Mac 與 iPhone / iPad 加入同一個 Wi-Fi 網路。
2. 在 Mac 版切換至 **Wireless** 並啟動串流；允許區域網路存取。
3. iOS 首頁會自動搜尋 **區網內的 Mac**。點選 Mac／顯示器後，選 **輸入 6 位數配對碼**，再於 Mac 的 Wireless 設定按 **Generate New Code**。代碼兩分鐘到期、最多嘗試五次、成功使用一次即失效，不需要相機。也可保留原有流程，選 **掃描 QR Code** 或直接點 **掃描 Mac 上的 QR code**。
4. 配對後會自動連線；之後可按 **連線到 Mac** 重連。

配對頁會常駐顯示「已配對的 Mac」與「附近可連線裝置」，可保留多台 Mac 的配對紀錄並直接切換，不必先忘記舊的電腦。iPad／寬螢幕採左右雙欄，窄螢幕與較大的輔助文字採上下排列；USB 網路測試預設收合。搜尋在退到背景或連線時停止，可按 **重新搜尋** 更新清單。若路由器阻擋區網探索，仍可直接掃描 QR Code。配對金鑰經過代碼驗證後加密交付，儲存到原有 Keychain；iOS 與 Mac 共用 `Shared/PairingKit`，Xcode 會自動解析其已固定版本的 SRP 相依套件。

串流畫面右下角有浮動齒輪。點開後可查看連線狀態、解析度、接收 FPS、位元率與往返延遲，也可調整齒輪的透明度和位置，或中斷連線。畫面頂部不顯示狀態列。

## USB 網路原型

已在 USB 連接的 iPad 與 Mac 之間驗證 TCP 可通。原型使用現有的配對金鑰與 TCP 串流協定；iOS 首頁可手動輸入 Mac 的 USB IPv4 位址，再按「透過 USB 位址連線」。位址通常是動態的 `169.254.x.x`，每次重新接線後都應重新確認。Mac 必須把目標顯示服務設為 **Wireless**，因為非 loopback 的 USB IP 連線仍需配對驗證；掃描 Mac 對應顯示服務的 QR code 取得金鑰與埠號。

目前尚未在實機驗證完整影像與觸控，亦未加入 USB 位址自動發現或拔線重連。連線成功後應分別在 iOS 的 `NWConnection.currentPath` 和 Mac 的介面流量確認串流走 USB，而非 Wi-Fi。Mac 每個顯示服務只容納一個串流客戶端；測試時使用閒置的第二顯示服務可避免取代 Android。

Mac 版必須授權螢幕錄製；若要用觸控操作 Mac，還要授權輔助使用。這個 iOS 版本目前以 Wi-Fi 的 TCP 影像串流連接，沒有 USB 或 UDP 視訊路徑。Mac 的 IP 或配對金鑰變更後，請重新掃描 QR code。

### TCP burst regression test

Run `bash tools/IOSStreamIntegration/run.sh` from the repository root on a Mac.
It compiles the production TCP parser and decoder, stubbing only UIKit screen
information and presentation. The test sends a fragmented handshake/header and
24 coalesced HEVC access units, verifies metadata flags independently of the
capture timestamp, then checks idle-to-motion and EOF handling. This is a host
regression test, not an iPad end-to-end latency benchmark.
