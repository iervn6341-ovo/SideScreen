SideScreen / Sidecar 對照測試工具 v1
=================================

目標：以 SideScreen 為主，觀察 Sidecar 行為，找出值得驗證的改善方向。
本工具不修改兩個產品、不變更渲染解析度/FPS/碼率、不實作 LLW/AWDL，
不逆向認證、不解密、不關閉 SIP、不 root，也不自動切換 Wi-Fi。
不用編譯或安裝新的 Mac App / APK。將整個資料夾帶到實際測試的 Mac 即可。

需求
----
- macOS、Python 3.8 以上（只用標準函式庫，沒有 pip 依賴）。
  先執行 python3 --version；若提示安裝開發工具，先取消並自行決定如何安裝 Python。
- 一台已能正常使用 Sidecar 的 iPad；SideScreen 測試仍用原本的 Android 平板。
- Chrome / Safari 等瀏覽器，用來開本機 pattern.html；不需要網路服務。
- 如需畫面延遲數據：一台可以同時拍到 Mac 與平板的高速攝影設備。
  建議 120/240 fps，必須知道「拍攝幀率」，不是慢動作影片播放幀率。

資料保護及限制
--------------
collect 只執行 /usr/sbin/netstat -ibn 並解析介面 byte counters。
原始輸出可能有位址，但不會保存；報告不收集 IP/MAC 位址、SSID、帳號、
配對密鑰、封包內容、桌面截圖、程序參數或裝置序號。沒有 sudo 或網路請求。
報告含 OS 版本、CPU 架構、介面名稱、計數器及你填入的測試參數。
每次建立新的私人輸出資料夾，不覆寫既有報告。Ctrl-C 會保存部分結果。
權限不足或命令失敗時記為 UNKNOWN 類狀態，絕不當成「零流量」或「不支援」。
退出碼 0：有有效計數區間；2：失敗/資料不足；0 不表示效能合格。
所有介面資料都是「整個系統的活動」，不等於 Sidecar/SideScreen 專屬流量。
awdl0/llw0 有流量也不能單獨證明 Sidecar 走該介面；沒有流量同樣不能證明未使用。
不同介面可能重複計帳，不能直接把介面 Mbps 相加。USB ADB 也不一定呈現為網路介面。
此版本刻意不收集 pcap / 核心 trace；它是行為對照工具，不是完整協定逆向器。

一、測試準備（手動，不由腳本修改）
----------------------------------
1. Terminal 進入本資料夾。執行：
   python3 lab.py --help
   open pattern.html
2. 固定設備位置、供電、Mac 負載、瀏覽器、視窗大小、亮度和更新率設定。
   記下 Mac/iPad/Android 型號及 OS 版本。避開正在執行的下載或其他串流。
3. 一次只開一種串流。USB 測試請接線；無線測試請拔除串流 USB 線。
   選擇 sidecar-usb 等標籤「不會」強制路由，也不會驗證產品真的走 USB。
4. SideScreen 的渲染解析度/FPS/碼率由你選擇並維持固定；工具不會自動降規。
   Sidecar 不能取得的內部渲染設定請留空（UNKNOWN），不能拿 UI 邏輯尺寸冒充。
   只在確定時填 --render-width / --render-height / --fps / --bitrate。
   兩台不同平板無法完全等價；不同解析度/更新率的結果不可當作純協定優劣。
5. 建議分兩組：
   A. 實際體驗：保留各自平常設定，只作描述性比較。
   B. 可控比較：在使用者同意且可設定時手動匹配條件，仍保留所有原本選項。

二、流量對照（不需要高速攝影）
------------------------------
先關閉 Sidecar 及 SideScreen 串流，記錄 30 秒背景值：
   python3 lab.py collect --mode baseline --phase idle --seconds 30 --output results

啟動 Sidecar 無線，等待 15 秒穩定，把本頁放在 iPad 顯示器上。
先選「靜態文字／細線」，再在 Terminal 開始收集：
   python3 lab.py collect --mode sidecar-wifi --phase static --seconds 60 --trial 1 --output results
然後選「移動圖形」，按重新開始，開始另一份：
   python3 lab.py collect --mode sidecar-wifi --phase motion --seconds 60 --trial 1 --output results
「捲動文字」同理，用 --phase scroll。--phase 是標籤，不會控制瀏覽器。
不要讓 Terminal 擋住測試視窗；延伸桌面時可將 Terminal 留在另一塊螢幕。

關閉 Sidecar，改開 SideScreen 無線，保留你自己的渲染設定：
   python3 lab.py collect --mode sidescreen-wifi --phase motion --seconds 60 --trial 1 --output results
若你實際選用 1920×1080 / 60 FPS / 20 Mbps，可額外加入：
   --render-width 1920 --render-height 1080 --fps 60 --bitrate 20
這些參數只寫入 metadata，不會操作 SideScreen 或改動設定。

再以 sidecar-usb / sidescreen-usb 重複。每種模式/情境至少三次，--trial 1/2/3。
輪替順序（例如 A-B-B-A），避免所有 A 都在冷機、B 都在熱機時測量。
每一輪前後可再量背景值；不可簡單扣掉另一輪背景就宣稱是產品專屬流量。
如測 recovery，僅手動停止/重新連線並記錄事件時間；腳本不切網路、不注入丟包。
此版本不自動量測重連時間，也不測原本 Wi-Fi 的持續上網能力。

每次輸出：
- metadata.json：測試標籤、設定標籤、環境版本及限制。
- interfaces.csv：時間、介面累積 byte counters、有效區間速率。
- summary.json：各介面平均與 P95「區間吞吐量」，不是延遲 P95。
約每秒取樣只能看粗粒度流量變化，不能解析毫秒級封包排程或重传機制。
若看到 COMMAND_FAILED，請先在一般 Terminal 執行 netstat -ibn 確認權限，
不用貼原始輸出，也不要因此停用 SIP 或使用 root。

三、畫面延遲（攝影＋手動標註）
------------------------------
1. 另外建立「鏡像測試」：由你手動讓平板鏡像 Mac 同一畫面。
   若產品當下不能鏡像同一來源，先跳過，不能用兩個獨立頁面代替。
   記下鏡像造成的設定差異；不要與延伸桌面結果混在一起。
2. 在 Mac 開啟 pattern.html，選手動閃光。拍到 Mac 與平板兩個完整測試區域，
   讓兩區域在相機畫面中接近同一高度，以減少 rolling shutter 偏差。
3. 每隔 2–3 秒點一次「切換閃光」；不要快速連點。至少記錄 30 次轉換。
   頁面不自動閃爍，且限制最多每秒切換一次；光敏感者請跳過此情境。
4. 逐格查看「同一段相機影片」。對同一 EVENT、同一方向的轉換，
   在兩塊螢幕各取固定中央區域第一次呈現新狀態的相機影格編號。
   每次使用同一判讀標準，不要挑選最佳結果；模糊或無法判讀者另記原因。
5. 仿照 camera-example.csv 建立自己的 CSV（範例是人工假資料，不是實測）：
   trial,source_frame,target_frame,camera_fps
   run1-event1,100,106,240
   run1-event2,300,308,240
   source_frame 是 Mac 畫面轉換的相機影格；target_frame 是平板的相機影格。
   camera_fps 填真實拍攝率（例如 240），不是慢動作匯出檔的 30/60。
   同一檔案只放同產品、同模式、同設定的樣本；trial 必須唯一。
6. 分析：
   python3 lab.py camera --mode sidecar-wifi --csv my-camera.csv --output results
   SideScreen 改用 --mode sidescreen-wifi。此命令可在非 Mac 執行。

輸出中位數/P95/最大值與每次的 frame delta。公式：影格差 × 1000 / 拍攝 FPS。
這是「相對 Mac 參考螢幕的可見延遲」，不是純網路延遲，也不是精確的
capture-to-photon。240 FPS 一格約 4.17 ms，顯示掃描、快門與判讀還會增加誤差。
相機掉格/插幀/變動幀率時，此公式不成立；需改用可靠的拍攝時間戳或重新拍攝。
不足 30 筆會顯示警告，小樣本 P95 不應過度解讀。

四、結果怎麼使用
----------------
請回傳 results 中對應的 metadata.json / summary.json / interfaces.csv，
以及你的攝影 CSV / camera-summary.json；不必先傳完整桌面錄影。
同時說明是否鏡像、实际設定、設備、連線方式、瀏覽器與目測異常。
此工具不會從 iPad 的限制反推 SideScreen 必須改用固定解析度。
後續改善仍以 SideScreen 自己的渲染、編碼與輸入功能為基礎。

離線自動測試：
   python3 -B -m unittest discover -s . -p test_lab.py -v
若開發環境已有 Node.js，可另執行 node test_pattern.js 驗證畫面腳本邏輯。
Node.js 不是使用本工具的必要條件；此測試也不取代真實瀏覽器的視覺檢查。

研究參考（不是本工具已完成逆向的宣稱）：
https://hpi.de/en/article/reverse-engineering-of-apples-low-latency-wi-fi/
https://talks.mrmcd.net/2026/talk/3R8PSJ/
https://troopers.de/troopers26/talks/vqrxgh/
