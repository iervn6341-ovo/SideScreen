import SwiftUI
import UIKit

@main
struct SideScreenIOSApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @StateObject private var discovery = LANPairingDiscovery()
    @Environment(\.scenePhase) private var scenePhase
    @State private var selectedMac: DiscoveredMac?
    @State private var codeSelection: DiscoveredMac?
    @State private var choosingPairing = false
    @StateObject private var stream = StreamSession()
    @State private var pairedMac = PairingStore.load()
    @State private var pairedMacs = PairingStore.loadAll()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var showingScanner = false
    @State private var showingSettings = false
    @State private var message: String?
    @State private var wiredHost = ""
    @AppStorage("floatingGearOpacity") private var gearOpacity = 0.8
    @AppStorage("floatingGearPosition") private var gearPosition = 0

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if stream.state == .streaming {
                GeometryReader { geometry in
                    ZStack {
                        VideoSurface(renderer: stream.renderer)
                        TouchSurface(stream: stream, videoSize: CGSize(
                            width: stream.displayWidth, height: stream.displayHeight))
                    }
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
                .ignoresSafeArea()
                GeometryReader { proxy in
                    Button { showingSettings = true } label: {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: 23, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(.black.opacity(0.82), in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.18)))
                            .shadow(color: .black.opacity(0.5), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .opacity(gearOpacity)
                    .accessibilityLabel("開啟顯示設定")
                    .position((GearPosition(rawValue: gearPosition) ?? .bottomRight).point(in: proxy.size))
                }
            } else {
                pairingPage
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(stream.state == .streaming)
        .onAppear { updateDiscovery() }
        .onDisappear { discovery.stop() }
        .onChange(of: scenePhase) { _, _ in updateDiscovery() }
        .onChange(of: showingScanner) { _, _ in updateDiscovery() }
        .onChange(of: codeSelection) { _, _ in updateDiscovery() }
        .onChange(of: stream.state) { previous, state in
            updateDiscovery()
            UIApplication.shared.isIdleTimerDisabled = state == .streaming
            // A stream that ends on its own; "中斷連線" goes to .disconnected instead.
            if previous == .streaming, case .failed(let reason) = state {
                showingSettings = false
                message = "與 Mac 的連線已中斷：\(reason)\n請確認 Mac 仍在串流，網路或 USB 連線正常後再重新連線。"
            }
        }
        .sheet(isPresented: $showingScanner) {
            NavigationStack {
                QRScanner(onCode: { code in
                    guard let mac = PairedMac(qrString: code) else {
                        message = "這不是有效的 Side Screen 配對 QR code。"
                        showingScanner = false
                        return
                    }
                    if let selectedMac, !selectedMac.matches(mac) {
                        message = "這個 QR Code 與選取的 Mac 或顯示器不符，請重新選擇並掃描。"
                        showingScanner = false
                        return
                    }
                    do {
                        try PairingStore.save(mac)
                        pairedMac = mac
                        pairedMacs = PairingStore.loadAll()
                        showingScanner = false
                        stream.connect(to: mac)
                    } catch {
                        message = "無法儲存配對資訊：\(error.localizedDescription)"
                        showingScanner = false
                    }
                }, onError: { error in
                    message = error
                    showingScanner = false
                })
                .ignoresSafeArea()
                .navigationTitle("掃描 Mac QR code")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .topBarTrailing) {
                    Button("取消") { showingScanner = false }
                }}
            }
        }
        .confirmationDialog("選擇配對方式", isPresented: $choosingPairing, titleVisibility: .visible) {
            Button("輸入 6 位數配對碼") { codeSelection = selectedMac }
            Button("掃描 QR Code") { showingScanner = true }
            Button("取消", role: .cancel) { selectedMac = nil }
        }
        .sheet(item: $codeSelection) { mac in
            CodePairingSheet(mac: mac) { paired in
                try PairingStore.save(paired)
                pairedMac = paired
                pairedMacs = PairingStore.loadAll()
                stream.connect(to: paired)
            }
        }
        .sheet(isPresented: $showingSettings) {
            DisplaySettingsSheet(stream: stream, pairedMac: pairedMac,
                                 gearOpacity: $gearOpacity, gearPosition: $gearPosition,
                                 onDisconnect: {
                                     showingSettings = false
                                     stream.disconnect()
                                 })
                .presentationDetents([.medium, .large])
        }
        .alert("Side Screen", isPresented: Binding(
            get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button("好") { message = nil }
            } message: { Text(message ?? "") }
    }


    private var pairingPage: some View {
        GeometryReader { geometry in
            let wide = geometry.size.width >= 760 && !dynamicTypeSize.isAccessibilitySize
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 14) {
                    Image(systemName: "display.2").font(.largeTitle).foregroundStyle(.cyan)
                    VStack(alignment: .leading) {
                        Text("Side Screen").font(.title.bold())
                        Text("選擇 Mac，開始延伸螢幕").font(.subheadline).foregroundStyle(.secondary)
                    }
                }
                if wide {
                    HStack(alignment: .top, spacing: 24) {
                        ScrollView { connectionControls }.frame(maxWidth: .infinity)
                        Divider()
                        ScrollView { devicePanel }.frame(maxWidth: .infinity)
                    }
                } else {
                    ScrollView { VStack(spacing: 20) { devicePanel; connectionControls } }
                }
            }.padding(24)
        }
    }

    private var connectionControls: some View {
        VStack(spacing: 16) {
                    if let mac = pairedMac {
                        VStack(spacing: 8) {
                            Text(mac.name).font(.headline)
                            Text("\(mac.host):\(mac.port)")
                                .font(.footnote.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .padding()
                        .frame(maxWidth: .infinity)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))

                        Button {
                            stream.connect(to: mac)
                        } label: {
                            Label("連線到 Mac", systemImage: "dot.radiowaves.left.and.right")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(stream.state == .connecting || stream.state == .authenticating)

                        Button {
                            stream.connectDirectly(to: mac)
                        } label: {
                            Label("只透過區網連線", systemImage: "wifi")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .disabled(stream.state == .connecting || stream.state == .authenticating)

                        DisclosureGroup("USB 網路測試") {
                            TextField("Mac 的 USB IPv4 位址", text: $wiredHost)
                                .keyboardType(.numbersAndPunctuation)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .textFieldStyle(.roundedBorder)
                            Button {
                                stream.connectDirectly(to: mac.usingHost(wiredHost.trimmingCharacters(in: .whitespacesAndNewlines)))
                            } label: {
                                Label("透過 USB 位址連線", systemImage: "cable.connector")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.bordered)
                            .disabled(!isValidWiredHost || stream.state == .connecting || stream.state == .authenticating)
                        }
                        .padding()
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))

                    }

                    Button {
                        selectedMac = nil
                        showingScanner = true
                    } label: {
                        Label(pairedMac == nil ? "掃描 Mac 上的 QR code" : "重新配對", systemImage: "qrcode.viewfinder")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    if case .failed(let reason) = stream.state {
                        Text(reason).foregroundStyle(.red).multilineTextAlignment(.center)
                    } else if stream.state == .connecting || stream.state == .authenticating {
                        ProgressView(stream.state == .connecting ? "正在連接 Mac…" : "正在驗證配對…")
                    }
                    Text("優先使用 AWDL 直連，連不上時改走區網。Mac 與此裝置仍需位於同一個 Wi-Fi 網路。請在 Mac 版切換至 Wireless 並啟動串流。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
        }.frame(maxWidth: .infinity)
    }

    private var devicePanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !pairedMacs.isEmpty {
                Text("已配對的 Mac").font(.headline)
                ForEach(pairedMacs, id: \.identity) { mac in
                    Button {
                        do {
                            try PairingStore.save(mac); pairedMac = mac
                            pairedMacs = PairingStore.loadAll(); stream.connect(to: mac)
                        } catch { message = "無法切換配對：\(error.localizedDescription)" }
                    } label: {
                        Label(mac.name, systemImage: pairedMac == mac ? "checkmark.circle.fill" : "desktopcomputer")
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 6)
                    }.buttonStyle(.bordered).disabled(stream.state == .connecting || stream.state == .authenticating)
                }
                Divider()
            }
            Text("附近可連線裝置").font(.headline)
            Text(discovery.status).font(.footnote).foregroundStyle(.secondary)
            ForEach(discovery.macs) { mac in
                Button {
                    if let saved = pairedMacs.first(where: { mac.matches($0) }) {
                        do {
                            try PairingStore.save(saved); pairedMac = saved
                            pairedMacs = PairingStore.loadAll(); stream.connect(to: saved)
                        } catch { message = "無法切換配對：\(error.localizedDescription)" }
                    } else {
                        selectedMac = mac
                        if mac.codePort != nil { choosingPairing = true } else { showingScanner = true }
                    }
                } label: {
                    HStack {
                        Image(systemName: "desktopcomputer")
                        Text(mac.label).frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                    }.padding(.vertical, 6)
                }.buttonStyle(.bordered).disabled(stream.state == .connecting || stream.state == .authenticating)
            }
            Button("重新搜尋") { discovery.refresh() }
                .disabled(stream.state == .connecting || stream.state == .authenticating)
        }
        .padding().frame(maxWidth: .infinity, alignment: .leading)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var isValidWiredHost: Bool {
        let parts = wiredHost.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            !part.isEmpty && part.count <= 3 && part.allSatisfy(\.isNumber) &&
            Int(part).map { (0...255).contains($0) } == true
        }
    }

    private func updateDiscovery() {
        let idle = stream.state != .streaming && stream.state != .connecting && stream.state != .authenticating
        if scenePhase == .active && idle && !showingScanner && codeSelection == nil { discovery.start() }
        else { discovery.stop() }
    }
}

private enum GearPosition: Int {
    case bottomRight = 0, bottomLeft, topRight, topLeft
    case topCenter, bottomCenter, centerLeft, centerRight

    func point(in size: CGSize) -> CGPoint {
        let inset: CGFloat = 52 // 24pt margin plus half of the 56pt button
        let left = inset
        let right = max(inset, size.width - inset)
        let top = inset
        let bottom = max(inset, size.height - inset)
        switch self {
        case .bottomRight: return CGPoint(x: right, y: bottom)
        case .bottomLeft: return CGPoint(x: left, y: bottom)
        case .topRight: return CGPoint(x: right, y: top)
        case .topLeft: return CGPoint(x: left, y: top)
        case .topCenter: return CGPoint(x: size.width / 2, y: top)
        case .bottomCenter: return CGPoint(x: size.width / 2, y: bottom)
        case .centerLeft: return CGPoint(x: left, y: size.height / 2)
        case .centerRight: return CGPoint(x: right, y: size.height / 2)
        }
    }

    var symbol: String {
        switch self {
        case .bottomRight: "↘"
        case .bottomLeft: "↙"
        case .topRight: "↗"
        case .topLeft: "↖"
        case .topCenter: "↑"
        case .bottomCenter: "↓"
        case .centerLeft: "←"
        case .centerRight: "→"
        }
    }
}

private struct DisplaySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var stream: StreamSession
    let pairedMac: PairedMac?
    @Binding var gearOpacity: Double
    @Binding var gearPosition: Int
    let onDisconnect: () -> Void

    private let positionGrid = [3, 4, 2, 6, -1, 7, 1, 5, 0]

    var body: some View {
        NavigationStack {
            Form {
                Section("連線狀態") {
                    LabeledContent("狀態", value: stream.state == .streaming ? "已連線" : "未連線")
                    LabeledContent("連線方式", value: stream.linkName)
                    if let mac = pairedMac {
                        LabeledContent("Mac", value: mac.name)
                        LabeledContent("位址", value: "\(mac.host):\(mac.port)")
                    }
                    LabeledContent("解析度", value: stream.displayWidth > 0
                                   ? "\(stream.displayWidth) × \(stream.displayHeight)" : "—")
                    LabeledContent("接收 FPS", value: String(format: "%.1f", stream.receivedFPS))
                    LabeledContent("接收位元率", value: String(format: "%.1f Mbps", stream.receivedMbps))
                    LabeledContent("往返延遲", value: stream.roundTripMs.map {
                        String(format: "%.1f ms", $0)
                    } ?? "—")
                }

                Section("浮動齒輪") {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("透明度")
                            Spacer()
                            Text("\(Int((gearOpacity * 100).rounded()))%")
                                .foregroundStyle(.secondary)
                        }
                        Slider(value: $gearOpacity, in: 0.2...1, step: 0.05)
                            .accessibilityLabel("浮動齒輪透明度")
                    }

                    VStack(alignment: .leading, spacing: 12) {
                        Text("位置")
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 3), spacing: 8) {
                            ForEach(positionGrid, id: \.self) { index in
                                if let position = GearPosition(rawValue: index) {
                                    Button {
                                        gearPosition = index
                                    } label: {
                                        Text(position.symbol)
                                            .font(.title3)
                                            .frame(maxWidth: .infinity)
                                            .frame(height: 44)
                                            .background(gearPosition == index ? Color.cyan.opacity(0.25) : Color.white.opacity(0.07),
                                                        in: RoundedRectangle(cornerRadius: 10))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("齒輪位置 \(position.symbol)")
                                } else {
                                    Color.clear.frame(height: 44)
                                }
                            }
                        }
                    }
                }

                Section {
                    Button("中斷連線", role: .destructive, action: onDisconnect)
                }
            }
            .navigationTitle("顯示設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct TouchSurface: UIViewRepresentable {
    let stream: StreamSession
    let videoSize: CGSize

    func makeUIView(context: Context) -> TouchView {
        let view = TouchView()
        view.isMultipleTouchEnabled = true
        view.backgroundColor = .clear
        view.onTouch = { [weak stream] x, y, action, second in
            stream?.sendTouch(x: x, y: y, action: action, second: second)
        }
        return view
    }

    func updateUIView(_ uiView: TouchView, context: Context) {
        uiView.videoSize = videoSize
    }
}

final class TouchView: UIView {
    var videoSize: CGSize = .zero
    var onTouch: ((Float, Float, Int32, (Float, Float)?) -> Void)?
    private var tracked: [UITouch] = []

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches where !tracked.contains(touch) { tracked.append(touch) }
        emit(0)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) { emit(1) }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(2)
        tracked.removeAll { touches.contains($0) }
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        emit(2)
        tracked.removeAll { touches.contains($0) }
    }

    private func emit(_ action: Int32) {
        guard let first = tracked.first else { return }
        let one = normalized(first.location(in: self))
        let two = tracked.count > 1 ? normalized(tracked[1].location(in: self)) : nil
        onTouch?(one.0, one.1, action, two)
    }

    private func normalized(_ point: CGPoint) -> (Float, Float) {
        guard bounds.width > 0, bounds.height > 0,
              videoSize.width > 0, videoSize.height > 0 else { return (0, 0) }
        let scale = min(bounds.width / videoSize.width, bounds.height / videoSize.height)
        let imageWidth = videoSize.width * scale
        let imageHeight = videoSize.height * scale
        let left = (bounds.width - imageWidth) / 2
        let top = (bounds.height - imageHeight) / 2
        return (Float(max(0, min(1, (point.x - left) / imageWidth))),
                Float(max(0, min(1, (point.y - top) / imageHeight))))
    }
}
