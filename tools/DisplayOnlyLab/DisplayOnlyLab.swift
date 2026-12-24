import SwiftUI
import AppKit
import CoreGraphics

// Only required by the shared VirtualDisplayManager; no SideScreen services link in.
func debugLog(_ message: String) { print(message) }

@MainActor
final class DisplayModel: ObservableObject {
    @Published var status = "尚未建立虛擬桌面"
    @Published var running = false
    @Published var busy = false
    @Published var error: String?
    private var displays: [VirtualDisplayManager] = []

    func create() {
        guard !running, !busy else { return }
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: "com.sidescreen.app").contains(where: { !$0.isTerminated }) else {
            error = "請先結束 SideScreen，避免重複建立相同的虛擬顯示器。"
            return
        }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                for (index, size) in [(1920, 1200), (1600, 1200)].enumerated() {
                    let manager = VirtualDisplayManager(slot: index)
                    displays.append(manager)
                    try manager.createDisplay(width: size.0, height: size.1, refreshRate: 120,
                                              hiDPI: false, name: index == 0 ? "SideScreen" : "SideScreen 2")
                    // Match SideScreen: an already extended display can reject this operation.
                    try? manager.disableMirrorMode()
                }
                try await Task.sleep(nanoseconds: 500_000_000)
                guard displays.allSatisfy({ $0.verifyDisplayRegistered() && $0.displayID.map { CGDisplayIsInMirrorSet($0) == 0 } == true }) else {
                    throw VirtualDisplayError.creationFailed("系統未確認兩個顯示器上線")
                }
                running = true
                status = "兩個虛擬桌面已建立 · 120 Hz"
            } catch {
                remove()
                self.error = error.localizedDescription
            }
        }
    }

    func remove() {
        for display in displays { display.destroyDisplay() }
        displays.removeAll()
        running = false
        status = "尚未建立虛擬桌面"
    }
}

@main
struct DisplayOnlyLabApp: App {
    @StateObject private var model = DisplayModel()
    var body: some Scene {
        WindowGroup("虛擬桌面測試") {
            VStack(alignment: .leading, spacing: 20) {
                Label("虛擬桌面測試", systemImage: "display.2")
                    .font(.title2.bold())
                Text("只建立延伸螢幕，不擷取、不編碼、不傳送畫面。")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 8) {
                    Text("桌面 1　1920 × 1200 · 120 Hz")
                    Text("桌面 2　1600 × 1200 · 120 Hz")
                    Text("HiDPI 關閉 · 與 SideScreen 使用相同建立程式")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Label(model.status, systemImage: model.running ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(model.running ? .green : .secondary)
                HStack {
                    Button("建立兩個桌面") { model.create() }
                        .buttonStyle(.borderedProminent)
                        .disabled(model.running || model.busy)
                    Button("移除桌面") { model.remove() }
                        .disabled(!model.running || model.busy)
                    Spacer()
                    Button("結束") { model.remove(); NSApplication.shared.terminate(nil) }
                        .disabled(model.busy)
                }
                Text("測試 Mission Control 後，按「移除桌面」或結束 App 即可清除。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(28).frame(width: 490)
            .alert("無法建立桌面", isPresented: Binding(get: { model.error != nil }, set: { if !$0 { model.error = nil } })) {
                Button("好") { model.error = nil }
            } message: { Text(model.error ?? "") }
        }
        .windowResizability(.contentSize)
    }
}
