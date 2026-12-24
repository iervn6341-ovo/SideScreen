import CryptoKit
import Foundation
import Network
import SideScreenPairing
import SwiftUI

struct DiscoveredMac: Identifiable, Equatable {
    let id: String
    let name: String
    let display: Int
    let host: String
    let port: UInt16
    let pair: String
    let codePort: UInt16?
    var label: String { "\(name) · 顯示器 \(display)" }
    func matches(_ mac: PairedMac) -> Bool {
        mac.port == port && CodePairing.pairingID(mac.token) == pair
    }
}

final class LANPairingDiscovery: NSObject, ObservableObject, NetServiceBrowserDelegate, NetServiceDelegate {
    @Published private(set) var macs: [DiscoveredMac] = []
    @Published private(set) var status = "正在搜尋區網內的 Mac…"
    private var browser: NetServiceBrowser?
    private var resolving: [String: NetService] = [:]
    private var found: [String: DiscoveredMac] = [:]
    private var timeout: DispatchWorkItem?
    private var running = false

    func start() {
        guard !running else { return }
        stop(); running = true; macs = []; found = [:]
        status = "正在搜尋區網內的 Mac…"
        let browser = NetServiceBrowser(); self.browser = browser
        browser.delegate = self
        browser.searchForServices(ofType: "_sidescreen-lan._tcp.", inDomain: "local.")
        let timeout = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.stop()
            self.status = self.macs.isEmpty ? "找不到 Mac。請在相同 Wi-Fi 的 Mac 啟動 Wireless，或直接掃描 QR Code。" : "請選擇要配對的 Mac。"
        }
        self.timeout = timeout; DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: timeout)
    }
    func refresh() { stop(); start() }
    func stop() {
        running = false; timeout?.cancel(); timeout = nil
        browser?.stop(); browser?.delegate = nil; browser = nil
        resolving.values.forEach { $0.stop(); $0.delegate = nil }; resolving = [:]
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard self.browser === browser, running else { return }
        resolving[service.name]?.stop()
        resolving[service.name] = service; service.delegate = self; service.resolve(withTimeout: 5)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard self.browser === browser else { return }
        resolving.removeValue(forKey: service.name)?.stop()
        found.removeValue(forKey: service.name); update()
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard self.browser === browser else { return }
        stop(); status = "搜尋失敗。請允許區域網路存取後重試，或掃描 QR Code。"
    }
    func netServiceDidResolveAddress(_ sender: NetService) {
        guard running, resolving[sender.name] === sender, let record = sender.txtRecordData() else { return }
        let values = NetService.dictionary(fromTXTRecord: record)
        func text(_ key: String) -> String? { values[key].flatMap { String(data: $0, encoding: .utf8) } }
        guard text("v") == "1", let name = text("name"), !name.isEmpty,
              let display = text("display").flatMap(Int.init), (1...16).contains(display),
              let pair = text("pair"), (try? CodePairing.bytes(pair, count: 16)) != nil,
              let port = UInt16(exactly: sender.port), port > 0 else { return }
        let addresses = (sender.addresses ?? []).compactMap { data -> (Bool, String)? in
            data.withUnsafeBytes { raw in
                guard raw.count >= MemoryLayout<sockaddr>.size, let base = raw.baseAddress else { return nil }
                let address = base.assumingMemoryBound(to: sockaddr.self)
                var buffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(address, socklen_t(data.count), &buffer, socklen_t(buffer.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
                let host = String(cString: buffer)
                guard host != "0.0.0.0", host != "::1", !host.hasPrefix("127.") else { return nil }
                return (address.pointee.sa_family == sa_family_t(AF_INET), host)
            }
        }.sorted { $0.0 && !$1.0 }
        guard let host = addresses.first?.1 else { return }
        found[sender.name] = DiscoveredMac(id: sender.name, name: String(name.prefix(80)), display: display,
            host: host, port: port, pair: pair, codePort: text("cp").flatMap(UInt16.init).flatMap { $0 > 0 ? $0 : nil })
        update()
    }
    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        if resolving[sender.name] === sender { resolving.removeValue(forKey: sender.name) }
    }
    private func update() {
        macs = found.values.sorted { ($0.name, $0.display, $0.id) < ($1.name, $1.display, $1.id) }
        if !macs.isEmpty { status = "選擇 Mac 後，可輸入配對碼或掃描 QR Code。" }
    }
}

struct CodePairingSheet: View {
    let mac: DiscoveredMac
    let onPaired: (PairedMac) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var code = ""
    @State private var message: String?
    @State private var busy = false
    @State private var work: Task<Void, Never>?
    var body: some View {
        NavigationStack {
            Form {
                Section(mac.label) {
                    Text("在 Mac 的 Wireless 設定按下 Generate New Code，再輸入顯示的 6 位數代碼。代碼兩分鐘到期，成功使用後立即失效。")
                    TextField("6 位數配對碼", text: $code)
                        .keyboardType(.numberPad).textContentType(.oneTimeCode)
                        .font(.title.monospaced()).disabled(busy)
                        .onChange(of: code) { _, value in code = String(value.filter { $0.isASCII && $0.isNumber }.prefix(6)) }
                    if let message { Text(message).foregroundStyle(.red) }
                    Button(busy ? "正在配對…" : "配對") { pair() }
                        .disabled(busy || !CodePairing.validCode(code))
                }
            }
            .navigationTitle("使用配對碼")
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { work?.cancel(); dismiss() } } }
        }
        .onDisappear { work?.cancel() }
        .onChange(of: scenePhase) { _, phase in if phase != .active { work?.cancel(); busy = false } }
    }
    private func pair() {
        guard let cp = mac.codePort else { return }
        message = nil; busy = true
        work = Task { @MainActor in
            do {
                let grant = try await CodePairingClient.pair(host: mac.host, pairingPort: cp,
                    streamPort: mac.port, pair: mac.pair, code: code)
                try Task.checkCancellation()
                try onPaired(PairedMac(host: grant.host, port: grant.port, token: grant.token, name: grant.name))
                dismiss()
            } catch is CancellationError {
            } catch {
                if !Task.isCancelled { message = translated(error) }
            }
            busy = false
        }
    }
    private func translated(_ error: Error) -> String {
        switch error as? CodePairingError {
        case .unavailable: return "請先在 Mac 產生配對碼。"
        case .expired: return "代碼已到期，請在 Mac 產生新碼。"
        case .locked: return "嘗試次數已用完，請在 Mac 產生新碼。"
        case .rejected: return "代碼錯誤或已使用，請確認 Mac 上的代碼後重試。"
        default: return "無法驗證配對，請確認 Mac 與網路連線後重試。"
        }
    }
}
