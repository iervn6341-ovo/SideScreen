import Cocoa
import SwiftUI
import Combine
import ApplicationServices
import os.log
@preconcurrency import ScreenCaptureKit

// Debug file logger - writes to /tmp/sidescreen.log.
// Uses a persistent handle and a utility-QoS serial queue: debugLog is called
// from the encode and network queues, and the old open/seek/write/close per
// call put synchronous file I/O on the streaming hot path.
private let debugLogQueue = DispatchQueue(label: "com.sidescreen.debuglog", qos: .utility)
private let debugLogHandle: FileHandle? = {
    let path = "/tmp/sidescreen.log"
    if !FileManager.default.fileExists(atPath: path) {
        FileManager.default.createFile(atPath: path, contents: nil)
    }
    let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: path))
    handle?.seekToEndOfFile()
    return handle
}()

func debugLog(_ message: String) {
    let timestamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
    print(message)
    debugLogQueue.async {
        if let data = "[\(timestamp)] \(message)\n".data(using: .utf8) {
            debugLogHandle?.write(data)
        }
    }
}

// MARK: - Gesture State Machine

enum GestureState {
    case idle
    case pending          // Touch down, waiting to determine gesture
    case scrolling        // 1-finger scroll
    case longPressReady   // Long press detected, waiting for drag or release
    case dragging         // Long press + drag (left mouse drag)
    case twoFingerScroll  // 2-finger scroll
    case pinching         // Pinch zoom
}

struct GestureThresholds {
    static let tapMaxDistance: CGFloat = 15
    static let tapMaxTime: UInt64 = 250_000_000       // 250ms
    static let doubleTapMaxTime: UInt64 = 400_000_000  // 400ms
    static let doubleTapMaxDistance: CGFloat = 20
    static let longPressTime: UInt64 = 500_000_000     // 500ms
    static let scrollSensitivity: CGFloat = 1.2
    static let pinchMinDistance: CGFloat = 20
    static let minTouchInterval: UInt64 = 8_000_000    // ~120Hz
}

class AppDelegate: NSObject, NSApplicationDelegate {
    private var lifecycleTask: Task<Void, Never>?
    var streamingServer: StreamingServer?
    var screenCapture: ScreenCapture?
    var virtualDisplayManager: VirtualDisplayManager?
    private var additionalSessions: [AdditionalDisplaySession] = []
    private var observedAdditionalModes: [ConnectionMode] = []
    private var observedAdditionalProfiles: [DisplayProfile] = []
    private var additionalProfileUpdateTasks: [Int: Task<Void, Never>] = [:]
    var settings = DisplaySettings()
    var settingsWindow: SettingsWindowController?
    var statusItem: NSStatusItem?
    let pairedDeviceStore = PairedDeviceStore()
    /// Name of the wireless device currently streaming (nil when no wireless client is active).
    /// Used to roll its `lastConnected` timestamp forward every status refresh tick so the UI
    /// shows "just now" while connected and freezes at the disconnect moment afterward.
    private var currentWirelessDevice: String?
    private var additionalWirelessDevices: [Int: String] = [:]
    private var cancellables = Set<AnyCancellable>()
    private var permissionCheckTimer: Timer?
    private var statusRefreshTimer: Timer?
    var isDaemonMode = false // Deprecated: keeping variable for ABI compatibility but unused
    private var activeLogicalSize = StreamResolutionPolicy.Size(width: 1920, height: 1200)
    private var activePhysicalSize = StreamResolutionPolicy.Size(width: 1920, height: 1200)
    private var activeHiDPI = false
    private var activeRefreshRate = 60
    private var negotiatedClientRenderSize: StreamResolutionPolicy.Size?
    private var negotiatedCodec: StreamCodec = .hevc
    private lazy var bleDiscoveryAdvertiser = BLEDiscoveryAdvertiser()
    private let lanServiceAdvertiser = LANServiceAdvertiser()
    /// iPad peer-to-peer (AWDL) diagnostic; idle until an iPad asks for it.
    private let p2pProbe = P2PProbeResponder()
    private let disconnectNotifier = DisconnectNotifier()

    private func streamingEncodeSize(
        logicalWidth: Int,
        logicalHeight: Int,
        hiDPI: Bool,
        refreshRate: Int,
        bitrateMbps: Int
    ) -> (width: Int, height: Int) {
        let physicalScale = hiDPI ? 2 : 1
        let result = StreamResolutionPolicy.resolve(
            logical: .init(width: logicalWidth, height: logicalHeight),
            physical: .init(
                width: logicalWidth * physicalScale,
                height: logicalHeight * physicalScale
            ),
            clientRender: nil,
            hiDPI: hiDPI,
            refreshRate: refreshRate,
            bitrateMbps: bitrateMbps,
            quality: settings.effectiveQuality,
            gamingBoost: settings.gamingBoost,
            codec: .hevc
        )
        return (result.width, result.height)
    }

    private func negotiatedStreamSize(codec: StreamCodec) -> StreamResolutionPolicy.Size {
        StreamResolutionPolicy.resolve(
            logical: activeLogicalSize,
            physical: activePhysicalSize,
            clientRender: negotiatedClientRenderSize,
            hiDPI: activeHiDPI,
            refreshRate: activeRefreshRate,
            bitrateMbps: settings.effectiveBitrate,
            quality: settings.effectiveQuality,
            gamingBoost: settings.gamingBoost,
            codec: codec
        )
    }

    private func applyCurrentProfileToActiveStream() {
        guard settings.isRunning, let capture = screenCapture else { return }
        let size = negotiatedStreamSize(codec: negotiatedCodec)
        let codec = negotiatedCodec
        let bitrate = settings.effectiveBitrate
        let quality = settings.effectiveQuality
        let gamingBoost = settings.gamingBoost
        let frameRate = activeRefreshRate
        let rotation = settings.rotation
        let server = streamingServer
        let current = capture.encodeSize(for: codec)
        if capture.codec == codec, current.width == size.width, current.height == size.height,
           server?.hasDisplaySize(width: size.width, height: size.height, rotation: rotation) == true {
            capture.updateEncoderSettings(bitrateMbps: bitrate, quality: quality, gamingBoost: gamingBoost)
            return
        }
        let pausedActiveStream = server?.beginStreamReconfiguration() ?? false

        Task { [weak capture] in
            guard let capture else { return }
            do {
                try await capture.reconfigureStream(
                    width: size.width,
                    height: size.height,
                    codec: codec,
                    bitrateMbps: bitrate,
                    quality: quality,
                    gamingBoost: gamingBoost,
                    frameRate: frameRate
                )
                server?.updateDisplaySize(
                    width: size.width,
                    height: size.height,
                    rotation: rotation,
                    bitDepth: capture.bitDepth
                )
            } catch {
                debugLog("Profile-driven stream reconfiguration failed: \(error)")
                if pausedActiveStream {
                    server?.cancelStreamReconfiguration()
                }
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        print("✅ App launched")

        let workspaceNotifications = NSWorkspace.shared.notificationCenter
        workspaceNotifications.addObserver(
            self,
            selector: #selector(workspaceWillSleep(_:)),
            name: NSWorkspace.willSleepNotification,
            object: nil
        )
        workspaceNotifications.addObserver(
            self,
            selector: #selector(workspaceScreensDidSleep(_:)),
            name: NSWorkspace.screensDidSleepNotification,
            object: nil
        )
        workspaceNotifications.addObserver(
            self,
            selector: #selector(workspaceDidWake(_:)),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
        workspaceNotifications.addObserver(
            self,
            selector: #selector(workspaceScreensDidWake(_:)),
            name: NSWorkspace.screensDidWakeNotification,
            object: nil
        )

        // Create menu bar item
        setupMenuBar()

        // Setup settings window
        setupSettingsWindow()

        // Setup settings observers
        setupSettingsObservers()
        PairingCodeRegistry.shared.portsChanged = { [weak self] in self?.refreshWirelessDiscovery() }
        NotificationCenter.default.publisher(for: WirelessAuth.tokenResetNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                // The QR, listener authorization and public discovery identity
                // must change together when pairing is reset.
                Task { @MainActor [weak self] in
                    self?.restartServer(reason: "Wireless pairing token reset")
                }
            }
            .store(in: &cancellables)

        // Check permissions
        Task {
            await checkPermissions()
        }

        // Periodic status refresh for the per-mode checklist (ADB / WiFi / Listening IP).
        statusRefreshTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStatusIndicators()
            }
        }
        // Initial refresh so the UI isn't blank for 2 seconds.
        Task { @MainActor in
            refreshStatusIndicators()
        }

        if #available(macOS 13.0, *) {
            if DaemonManager.shared.isEnabled {
                print("🚀 Launch at Login is enabled - starting silently in background")
                // Do not show settings window automatically.
                // applicationShouldHandleReopen will show it if the user manually launched the app.
            } else {
                showSettings()
            }
        } else {
            showSettings()
        }

        // Declarative auto-start (no Mac interaction): start the server in the
        // chosen Startup mode if enabled. No blocking permission modal here —
        // it cannot be acted on when the Mac is headless.
        if settings.autoStartStreamingOnLaunch {
            settings.connectionMode = settings.startupMode
            Task {
                await self.checkPermissions()
                if self.settings.hasScreenRecordingPermission {
                    self.runLifecycle { await self.startServer() }
                } else {
                    debugLog("Auto-start skipped: Screen Recording permission not granted")
                }
            }
        }
    }

    @objc private func workspaceWillSleep(_ notification: Notification) {
        screenCapture?.prepareForSystemSleep()
        additionalSessions.forEach { $0.capture?.prepareForSystemSleep() }
    }

    @objc private func workspaceScreensDidSleep(_ notification: Notification) {
        screenCapture?.prepareForSystemSleep()
        additionalSessions.forEach { $0.capture?.prepareForSystemSleep() }
    }

    @objc private func workspaceDidWake(_ notification: Notification) {
        screenCapture?.resumeAfterSystemWake()
        additionalSessions.forEach { $0.capture?.resumeAfterSystemWake() }
    }

    @objc private func workspaceScreensDidWake(_ notification: Notification) {
        screenCapture?.resumeAfterSystemWake()
        additionalSessions.forEach { $0.capture?.resumeAfterSystemWake() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showSettings()
        }
        return true
    }

    /// Tick counter for refreshStatusIndicators throttling.
    private var statusTickCount = 0

    @MainActor
    private func refreshStatusIndicators() {
        statusTickCount &+= 1

        // While actively streaming to a connected client, ADB/WiFi probing is
        // pure overhead: every tick spawns adb subprocesses that compete with
        // the capture/encode pipeline for scheduling. The checklist UI is
        // hidden behind an active stream anyway — poll at 1/5 rate (10s) and
        // keep only the lightweight lastConnected refresh below at full rate.
        let streamingActive = settings.isRunning && settings.clientConnected
        if streamingActive, let name = currentWirelessDevice {
            pairedDeviceStore.upsert(name: name, lastConnected: Date())
        }
        if streamingActive {
            for name in additionalWirelessDevices.values {
                pairedDeviceStore.upsert(name: name, lastConnected: Date())
            }
        }
        if streamingActive && statusTickCount % 5 != 0 {
            return
        }

        settings.wifiConnected = StatusDetector.wifiReachable()
        settings.listeningAddress = LANAddressResolver.primaryIPv4()

        // While a wireless client is actively streaming, keep its lastConnected
        // rolling forward so the UI shows "just now". On disconnect, the
        // onClientDisconnected handler clears currentWirelessDevice — from that
        // point lastConnected stays frozen at the disconnect moment, so the
        // "X minutes ago" label counts up correctly.
        if let name = currentWirelessDevice {
            pairedDeviceStore.upsert(name: name, lastConnected: Date())
        }

        // Wireless streaming does not use ADB. Starting its daemon merely to
        // populate hidden USB status can trigger unrelated macOS file prompts.
        let usbPorts = settings.usbPorts()
        guard !usbPorts.isEmpty else { return }
        Task.detached { [weak self] in
            let status = StatusDetector.usbStatus(ports: usbPorts)
            await MainActor.run { [weak self] in
                guard let self = self, self.settings.usbPorts() == usbPorts else { return }
                
                let isConnected = !status.devices.isEmpty
                self.settings.adbInstalled = status.serverAvailable

                self.settings.usbDeviceConnected = isConnected
                self.settings.adbReverseConfigured = status.reverseConfigured
                self.settings.adbReverseConfiguredPorts = status.reverseConfiguredPorts

                // Self-healing USB bridge (level-triggered, not edge-triggered):
                // whenever we are in USB mode with the server running and a
                // device present but adb reverse missing, (re)establish it.
                // Covers replug, adb-server restart, etc. The server lifecycle
                // is NOT tied to device events — it stays up and the tablet
                // reconnects via its own connect button.
                if self.settings.isRunning
                    && (!status.serverAvailable || (isConnected && !status.reverseConfigured)) {
                    debugLog("🔌 USB bridge missing while running — (re)establishing adb reverse")
                    Task { await self.setupADBReverse() }
                }
            }
        }
    }

    @MainActor
    private func handleConnectionModeChange(to mode: ConnectionMode) async {
        debugLog("Connection mode changed to: \(mode.rawValue)")
        // Disconnect any active client immediately (per spec §6 / fix #2).
        let wasRunning = settings.isRunning
        if wasRunning {
            stopServer()
        }
        if mode == .wireless {
            // Generate token if missing; the QR will reflect it.
            _ = WirelessAuth.loadOrCreate()
            await removeADBReverse(for: 0)
        }
        if wasRunning {
            await startServer()
        }
    }

    /// Check permissions on demand (called when settings window opens or manually)
    func refreshPermissions() {
        Task {
            await checkPermissions()
        }
    }

    func setupSettingsObservers() {
        observedAdditionalModes = settings.additionalConnectionModes
        observedAdditionalProfiles = settings.additionalProfiles
        // Observer cho gaming boost changes
        settings.$gamingBoost
            .dropFirst() // Skip initial value
            .sink { [weak self] gamingBoost in
                guard let self = self, self.settings.isRunning else { return }
                print("🎮 Gaming Boost \(gamingBoost ? "ENABLED" : "DISABLED")")
                if self.settings.refreshRate != 120 {
                    Task { @MainActor in
                        self.restartServer(reason: "Gaming Boost changed")
                    }
                } else {
                    self.applyCurrentProfileToActiveStream()
                }
            }
            .store(in: &cancellables)

        // Observer cho bitrate/quality changes (chỉ khi không gaming boost)
        // Debounced: dragging the bitrate slider emits every step, and each
        // emission tears down and rebuilds the VT compression session. Rebuild
        // once after the user settles instead of dozens of times mid-drag.
        Publishers.CombineLatest(settings.$bitrate, settings.$quality)
            .dropFirst()
            .debounce(for: .milliseconds(300), scheduler: DispatchQueue.main)
            .sink { [weak self] bitrate, quality in
                guard let self = self, self.settings.isRunning, !self.settings.gamingBoost else { return }
                print("⚙️ Settings updated: \(bitrate)Mbps (effective \(self.settings.effectiveBitrate)), \(quality)")
                self.applyCurrentProfileToActiveStream()
            }
            .store(in: &cancellables)

        // Geometry changes rebuild the affected virtual display.
        settings.$rotation
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] rotation in
                guard let self else { return }
                Task { @MainActor in
                    self.restartServer(reason: "Display 1 rotated to \(rotation)°")
                }
            }
            .store(in: &cancellables)

        settings.$refreshRate.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.restartServer(reason: "Display 1 geometry changed")
                }
            }
            .store(in: &cancellables)
        settings.$hiDPI.dropFirst().removeDuplicates()
            .sink { [weak self] _ in
                guard let self else { return }
                Task { @MainActor in
                    self.restartServer(reason: "Display 1 geometry changed")
                }
            }
            .store(in: &cancellables)

        // Observer cho touch enable/disable - propagate to streaming server so
        // incoming touch frames from the client are dropped early when off.
        settings.$touchEnabled
            .dropFirst()
            .sink { [weak self] enabled in
                self?.streamingServer?.touchEnabled = enabled
            }
            .store(in: &cancellables)

        Publishers.CombineLatest(settings.$shadowLift, settings.$shadowLiftEnabled)
            .dropFirst()
            .sink { [weak self] value, enabled in
                self?.screenCapture?.shadowLiftAmount = enabled ? value / 100 : 0
            }
            .store(in: &cancellables)

        settings.$additionalProfiles
            .dropFirst()
            .sink { [weak self] profiles in
                guard let self else { return }
                let changes = profiles.indices.compactMap { slot -> (Int, DisplayProfile, DisplayProfile)? in
                    guard self.observedAdditionalProfiles.indices.contains(slot),
                          profiles[slot] != self.observedAdditionalProfiles[slot] else { return nil }
                    return (slot + 1, self.observedAdditionalProfiles[slot], profiles[slot])
                }
                self.observedAdditionalProfiles = profiles
                guard self.settings.isRunning else { return }
                Task { @MainActor in
                    for (index, old, new) in changes where index < self.settings.displayCount {
                        if old.resolution != new.resolution || old.hiDPI != new.hiDPI ||
                            old.refreshRate != new.refreshRate || old.rotation != new.rotation ||
                            old.gamingBoost != new.gamingBoost {
                            await self.restartAdditionalSession(index: index)
                        } else if let session = self.additionalSessions.first(where: { $0.index == index }) {
                            session.server?.touchEnabled = new.touchEnabled
                            session.capture?.shadowLiftAmount = new.effectiveShadowLift / 100
                            if old.bitrate != new.bitrate || old.quality != new.quality {
                                self.additionalProfileUpdateTasks[index]?.cancel()
                                self.additionalProfileUpdateTasks[index] = Task { @MainActor [weak session] in
                                    try? await Task.sleep(nanoseconds: 300_000_000)
                                    guard !Task.isCancelled, let session,
                                          self.additionalSessions.contains(where: { $0 === session }) else { return }
                                    session.updateProfile()
                                    self.additionalProfileUpdateTasks.removeValue(forKey: index)
                                }
                            }
                        }
                    }
                }
            }
            .store(in: &cancellables)

        // Observer cho connection mode changes — restart server with new auth/ADB policy.
        settings.$connectionMode
            .dropFirst()
            .sink { [weak self] mode in
                guard let self = self else { return }
                Task { @MainActor in
                    self.runLifecycle { await self.handleConnectionModeChange(to: mode) }
                }
            }
            .store(in: &cancellables)

        settings.$additionalConnectionModes
            .dropFirst()
            .sink { [weak self] modes in
                guard let self else { return }
                let changed = modes.indices.filter {
                    self.observedAdditionalModes.indices.contains($0) &&
                    modes[$0] != self.observedAdditionalModes[$0]
                }
                self.observedAdditionalModes = modes
                guard self.settings.isRunning else { return }
                Task { @MainActor in
                    for index in changed where index + 1 < self.settings.displayCount {
                        await self.restartAdditionalSession(index: index + 1)
                    }
                }
            }
            .store(in: &cancellables)

        // Observer cho resolution changes — the virtual display is created at
        // server start, so a new resolution (list row or custom Apply) needs a
        // stop/start cycle to take effect, same as a connection-mode change.
        // Without this, changing resolution mid-run silently did nothing.
        settings.$resolution
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] resolution in
                guard let self = self else { return }
                Task { @MainActor in
                    self.restartServer(reason: "Resolution changed to \(resolution)")
                }
            }
            .store(in: &cancellables)

        settings.$displayCount
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] count in
                guard let self else { return }
                Task { @MainActor in
                    self.restartServer(reason: "Virtual display count changed to \(count)")
                }
            }
            .store(in: &cancellables)
    }

    func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            button.image = NSImage(systemSymbolName: "display.2", accessibilityDescription: "Virtual Display")
        }

        let menu = NSMenu()

        menu.addItem(NSMenuItem(title: "Settings", action: #selector(showSettings), keyEquivalent: "s"))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))

        statusItem?.menu = menu
    }

    func setupSettingsWindow() {
        settingsWindow = SettingsWindowController(settings: settings)

        settings.onToggleServer = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                // A click while a start/stop is still running is ignored (the
                // button is disabled then too): a second Start used to overlap
                // the first one's port binding.
                guard !self.settings.isTransitioning else { return }
                if self.settings.isRunning {
                    self.runLifecycle { self.stopServer() }
                } else {
                    self.runLifecycle { await self.startServer() }
                }
            }
        }
    }

    /// Start/stop work runs one request at a time, in order. Before this a
    /// display-count change or a quick second Start could run while an
    /// earlier start was still binding ports; that start's error path then
    /// stopped the newer server and the ports stayed occupied.
    @MainActor func runLifecycle(_ work: @escaping @MainActor () async -> Void) {
        let previous = lifecycleTask
        settings.isTransitioning = true
        let task = Task { @MainActor in
            await previous?.value
            await work()
        }
        lifecycleTask = task
        Task { @MainActor [weak self] in
            await task.value
            if let self, self.lifecycleTask == task { self.settings.isTransitioning = false }
        }
    }

    @MainActor func restartServer(reason: String) {
        runLifecycle { [weak self] in
            guard let self, self.settings.isRunning else { return }
            debugLog("\(reason) — restarting streams")
            self.stopServer()
            await self.startServer()
        }
    }

    @objc func showSettings() {
        settingsWindow?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func checkPermissions() async {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        debugLog("checkPermissions — macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)")

        // Check Screen Recording permission using CoreGraphics API
        let hasScreenCapture = CGPreflightScreenCaptureAccess()
        await MainActor.run {
            settings.hasScreenRecordingPermission = hasScreenCapture
        }
        if hasScreenCapture {
            debugLog("Screen recording permission granted (CGPreflight)")

            // On macOS 26+, also verify ScreenCaptureKit is actually functional
            if version.majorVersion >= 26 {
                do {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
                    debugLog("SCShareableContent verification OK — \(content.displays.count) displays found")
                } catch {
                    debugLog("WARNING: CGPreflight OK but SCShareableContent failed on macOS 26: \(error.localizedDescription)")
                    debugLog("CGDisplayStream fallback will likely activate at capture time")
                }
            }
        } else {
            debugLog("Screen recording permission not granted yet")
            CGRequestScreenCaptureAccess()
        }

        // Check Accessibility permission (required for touch/mouse injection)
        await checkAccessibilityPermission()
    }

    func checkAccessibilityPermission() async {
        let trusted = AXIsProcessTrusted()
        await MainActor.run {
            settings.hasAccessibilityPermission = trusted
        }
        if trusted {
            print("✅ Accessibility permission granted")
        } else {
            print("⚠️  Accessibility permission not granted - touch control will not work")
        }
    }

    @MainActor
    func promptAccessibilityPermission() {
        // This will show the system prompt to grant Accessibility permission
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        settings.hasAccessibilityPermission = trusted

        if !trusted {
            print("⚠️  User needs to grant Accessibility permission in System Settings")
        }
    }

    /// Start a missing local ADB daemon once, then configure USB through the
    /// smart-socket client. Recovery runs off the UI/capture queues.
    func setupADBReverse() async {
        let ports = settings.usbPorts()
        guard !ports.isEmpty else { return }
        guard await ADBServerManager.shared.ensureRunning() else { return }
        guard settings.usbPorts() == ports else { return }
        await Task.detached(priority: .utility) {
            let client = ADBClient()
            do {
                for serial in try client.devices() {
                    // Reissuing an existing reverse can disturb its live TCP
                    // sessions. A transiently missing control mapping must not
                    // tear down the video mapping as well.
                    let configured = try client.reverseList(serial: serial)
                    for port in ports {
                        for mappedPort in [port, port + 1] {
                            if !configured.contains("tcp:\(mappedPort) tcp:\(mappedPort)") {
                                try client.reverse(serial: serial, port: mappedPort)
                                debugLog("Restored ADB reverse tcp:\(mappedPort) for \(serial)")
                            }
                        }
                    }
                }
            } catch ADBClient.Failure.unavailable {
                debugLog("ADB server unavailable on 127.0.0.1:5037; USB reverse will retry")
            } catch {
                debugLog("ADB reverse deferred while USB transport recovers: \(error)")
            }
        }.value
    }

    private func removeADBReverse(for index: Int) async {
        guard let port = DisplaySettings.port(base: settings.port, displayIndex: index) else { return }
        await Task.detached(priority: .utility) {
            let client = ADBClient()
            do {
                for serial in try client.devices() {
                    let configured = try client.reverseList(serial: serial)
                    for mappedPort in [port, port + 1]
                    where configured.contains("tcp:\(mappedPort) tcp:\(mappedPort)") {
                        try client.removeReverse(serial: serial, port: mappedPort)
                        debugLog("Removed ADB reverse tcp:\(mappedPort) for \(serial)")
                    }
                }
            } catch {
                debugLog("ADB reverse removal deferred: \(error)")
            }
        }.value
    }

    private func refreshWirelessDiscovery() {
        let name = Host.current().localizedName ?? "Mac"
        let active = settings.wirelessPorts().compactMap { index, _ -> (Int, UInt16, Data)? in
            let server = index == 0 ? streamingServer : additionalSessions.first(where: { $0.index == index })?.server
            // Advertise only a listener that actually bound, using its current
            // port/authentication rather than potentially edited settings.
            guard let port = server?.boundPort, let token = server?.expectedAuthToken else { return nil }
            return (index, port, token)
        }
        if let (_, port, token) = active.first {
            bleDiscoveryAdvertiser.start(token: token, port: port)
        } else {
            bleDiscoveryAdvertiser.stop()
        }
        let records = active.map { index, port, token in
            let codePort = PairingCodeRegistry.shared.displays[port]?.available == true && port <= 65532 ? port + 3 : nil
            return LANServiceRecord(macName: name, display: index + 1, port: port, token: token, codePort: codePort)
        }
        PairingCodeRegistry.shared.configure(active.map { index, port, token in
            let displayName = LANServiceRecord(macName: name, display: index + 1, port: port, token: token).macName
            return PairingCodeTarget(port: port, token: token, name: "\(displayName) · Display \(index + 1)")
        })
        lanServiceAdvertiser.update(records)
    }

    func showPermissionAlert() {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        let isMacOS26 = version.majorVersion >= 26

        let alert = NSAlert()
        if isMacOS26 {
            alert.messageText = "Screen & System Audio Recording Permission Required"
            alert.informativeText = "Please grant Screen & System Audio Recording permission in System Settings > Privacy & Security."
        } else {
            alert.messageText = "Screen Recording Permission Required"
            alert.informativeText = "Please grant Screen Recording permission in System Settings > Privacy & Security."
        }
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")

        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
    }

    func startServer() async {
        debugLog("🚀 startServer() invoked. Check permission: \(settings.hasScreenRecordingPermission)")
        guard settings.hasScreenRecordingPermission else {
            debugLog("❌ startServer aborted: Missing Screen Recording permission")
            await showPermissionAlert()
            return
        }

        guard (0..<settings.displayCount).allSatisfy({
            DisplaySettings.port(base: settings.port, displayIndex: $0) != nil
        }) else {
            await MainActor.run {
                let alert = NSAlert()
                alert.messageText = "Invalid port for virtual display count"
                alert.informativeText = "Choose a lower base port or fewer displays. Each display reserves four ports."
                alert.runModal()
            }
            return
        }

        do {
            // Create virtual display and run ADB setup in parallel
            virtualDisplayManager = VirtualDisplayManager(slot: 0)
            let size = settings.resolutionSize
            let refreshRate = settings.effectiveRefreshRate
            let streamSize = streamingEncodeSize(
                logicalWidth: size.width,
                logicalHeight: size.height,
                hiDPI: settings.hiDPI,
                refreshRate: refreshRate,
                bitrateMbps: settings.effectiveBitrate
            )
            try virtualDisplayManager?.createDisplay(
                width: size.width,
                height: size.height,
                refreshRate: refreshRate,
                hiDPI: settings.hiDPI,
                name: "SideScreen"
            )

            // Disable mirror mode (may fail if already in extend mode)
            do {
                try virtualDisplayManager?.disableMirrorMode()
            } catch {
                // Not critical - continue anyway
            }

            await MainActor.run {
                settings.displayCreated = true
                settings.createdDisplayIndices.insert(0)
            }

            // Run ADB setup (USB only) and display init wait in parallel.
            // For wireless mode, skip ADB entirely — the auth handshake gates LAN connections instead.
            await withTaskGroup(of: Void.self) { group in
                if settings.hasUSBDisplay {
                    group.addTask { await self.setupADBReverse() }
                } else {
                    debugLog("No USB displays: skipping ADB setup")
                }
                group.addTask { try? await Task.sleep(nanoseconds: 500_000_000) }
            }

            virtualDisplayManager?.restoreDisplayPosition()

            // Verify display is registered in the system
            if let vdm = virtualDisplayManager {
                let registered = vdm.verifyDisplayRegistered()
                if !registered {
                    debugLog("WARNING: Virtual display not found in online display list — capture may fail")
                }
            }

            // Setup capture
            guard let displayID = virtualDisplayManager?.displayID else { return }
            let physicalSize = ScreenCapture.physicalSize(for: displayID)
            activeLogicalSize = .init(width: size.width, height: size.height)
            activePhysicalSize = .init(width: physicalSize.width, height: physicalSize.height)
            activeHiDPI = settings.hiDPI
            activeRefreshRate = refreshRate
            negotiatedClientRenderSize = nil
            negotiatedCodec = .hevc
            screenCapture = try await ScreenCapture()
            screenCapture?.onCaptureMethodChanged = { [weak self] method in
                guard let self = self else { return }
                debugLog("Capture method: \(method)")
                Task { @MainActor in
                    self.settings.captureMethod = method
                    self.settings.captureMethodsByDisplay[0] = method
                }
            }
            try await screenCapture?.setupForVirtualDisplay(
                displayID,
                refreshRate: refreshRate,
                encodeWidth: streamSize.width,
                encodeHeight: streamSize.height
            )

            // Setup server
            streamingServer = StreamingServer(port: settings.port)
            streamingServer?.touchEnabled = settings.touchEnabled
            screenCapture?.shadowLiftAmount = settings.profile(for: 0).effectiveShadowLift / 100
            // Clients that understand it will drive their display mode and
            // decoder at this rate instead of guessing from the panel.
            streamingServer?.targetFps = refreshRate
            if settings.mode(for: 0) == .wireless {
                let token = WirelessAuth.loadOrCreate()
                streamingServer?.expectedAuthToken = token
                streamingServer?.onWirelessClientPaired = { [weak self] deviceName in
                    guard let self = self else { return }
                    Task { @MainActor in
                        self.currentWirelessDevice = deviceName
                        self.settings.currentWirelessDevice = deviceName
                        self.pairedDeviceStore.upsert(name: deviceName, lastConnected: Date())
                    }
                }
            }
            // Initial fallback for legacy clients. Renderer-aware clients hold
            // startup until the negotiated profile size replaces this value.
            streamingServer?.setDisplaySize(width: streamSize.width, height: streamSize.height, rotation: settings.rotation)
            streamingServer?.onClientConnected = { [weak self, weak capture = screenCapture] in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    capture?.setReceiverConnected(true)
                    capture?.resetKeyframeRequestThrottle()
                    capture?.requestKeyframeOrReplayCachedFrame(force: true)
                    self.disconnectNotifier.connected(display: 0)
                    self.settings.connectedDisplayIndices.insert(0)
                    self.settings.clientConnected = true
                }
            }
            // Display config is held until Android reports its renderer and the
            // capture + encoder pipeline has adopted the exact negotiated size.
            streamingServer?.onStreamPreparationRequested = {
                [weak self] codec, requestedDepth, clientWidth, clientHeight, completion in
                guard let self, let capture = self.screenCapture else {
                    completion(0, 0, 8)
                    return
                }

                if let clientWidth, let clientHeight {
                    self.negotiatedClientRenderSize = .init(
                        width: clientWidth,
                        height: clientHeight
                    )
                } else {
                    self.negotiatedClientRenderSize = nil
                }
                self.negotiatedCodec = codec
                let negotiated = self.negotiatedStreamSize(codec: codec)
                let bitrate = self.settings.effectiveBitrate
                let quality = self.settings.effectiveQuality
                let gamingBoost = self.settings.gamingBoost

                Task {
                    do {
                        try await capture.reconfigureStream(
                            width: negotiated.width,
                            height: negotiated.height,
                            codec: codec,
                            bitDepth: requestedDepth,
                            bitrateMbps: bitrate,
                            quality: quality,
                            gamingBoost: gamingBoost,
                            frameRate: refreshRate
                        )
                        debugLog(
                            "Resolution negotiation: source \(physicalSize.width)x\(physicalSize.height), " +
                                "client \(clientWidth ?? 0)x\(clientHeight ?? 0), " +
                                "profile \(quality), stream \(negotiated.width)x\(negotiated.height)"
                        )
                        completion(negotiated.width, negotiated.height, capture.bitDepth)
                    } catch {
                        if requestedDepth == 10 {
                            do {
                                try await capture.reconfigureStream(width: negotiated.width, height: negotiated.height,
                                    codec: codec, bitDepth: 8, bitrateMbps: bitrate, quality: quality,
                                    gamingBoost: gamingBoost, frameRate: refreshRate)
                                completion(negotiated.width, negotiated.height, 8)
                                return
                            } catch { debugLog("8-bit recovery failed: \(error)") }
                        }
                        debugLog("Unable to prepare negotiated stream: \(error)")
                        completion(0, 0, 8)
                    }
                }
            }
            streamingServer?.onKeyframeRequested = { [weak self] force in
                self?.screenCapture?.requestKeyframeOrReplayCachedFrame(force: force)
            }

            streamingServer?.onClientDisconnected = { [weak self, weak capture = screenCapture] in
                guard let self = self else { return }
                DispatchQueue.main.async {
                    capture?.setReceiverConnected(false)
                    if self.settings.isRunning {
                        self.disconnectNotifier.disconnected(display: 0, usb: self.settings.connectionMode == .usb)
                    }
                    self.settings.connectedDisplayIndices.remove(0)
                    self.settings.clientConnected = !self.settings.connectedDisplayIndices.isEmpty
                    // Final lastConnected snapshot at the disconnect moment, then
                    // freeze (currentWirelessDevice = nil stops the rolling update
                    // in refreshStatusIndicators).
                    if let name = self.currentWirelessDevice {
                        self.pairedDeviceStore.upsert(name: name, lastConnected: Date())
                        self.currentWirelessDevice = nil
                        self.settings.currentWirelessDevice = nil
                    }
                }
            }

            streamingServer?.onTouchEvent = { [weak self] x, y, action, pointerCount, x2, y2 in
                self?.handleTouch(x: x, y: y, action: action, pointerCount: pointerCount, x2: x2, y2: y2)
            }

            streamingServer?.onStats = { [weak self] fps, mbps in
                let captured = self
                Task { @MainActor in
                    captured?.settings.currentFPS = fps
                    captured?.settings.currentBitrate = mbps
                    captured?.settings.fpsByDisplay[0] = fps
                    captured?.settings.bitrateByDisplay[0] = mbps
                }
            }

            streamingServer?.onDeviceIdentified = { [weak self] id in
                DispatchQueue.main.async { self?.settings.rememberDevice(id, for: 0) }
            }
            screenCapture?.automaticBitrateEnabled = { [weak self] in self?.settings.automaticBitrate == true }
            try await streamingServer?.start()
            screenCapture?.startStreaming(
                to: streamingServer,
                bitrateMbps: settings.effectiveBitrate,
                quality: settings.effectiveQuality,
                gamingBoost: settings.gamingBoost,
                frameRate: refreshRate
            )
            if settings.displayCount > 1 {
                for index in 1..<settings.displayCount {
                    try await startAdditionalSession(index: index)
                }
            }

            refreshWirelessDiscovery()

            await MainActor.run {
                settings.isRunning = true
            }
            p2pProbe.start()

            print("✅ Server started on port \(settings.port)")
        } catch {
            bleDiscoveryAdvertiser.stop()
            stopServer()
            print("❌ Failed to start: \(error)")
            await MainActor.run {
                settings.isRunning = false
                settings.displayCreated = false

                let alert = NSAlert()
                alert.messageText = "Failed to Start Server"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .critical
                alert.runModal()
            }
        }
    }

    private func startAdditionalSession(index: Int) async throws {
        guard let slotPort = DisplaySettings.port(base: settings.port, displayIndex: index) else { return }
        let session = AdditionalDisplaySession(index: index, port: slotPort, settings: settings)
        additionalSessions.append(session)
        let token = settings.mode(for: index) == .wireless ? WirelessAuth.loadOrCreate() : nil
        try await session.start(
            token: token,
            onTouch: { [weak self, weak session] x, y, action, count, x2, y2 in
                guard let session else { return }
                self?.handleTouch(x: x, y: y, action: action, pointerCount: count,
                                  x2: x2, y2: y2,
                                  displayIndex: index,
                                  displayID: session.displayManager.displayID,
                                  capture: session.capture)
            },
            onConnectionChanged: { [weak self, weak session] connected in
                Task { @MainActor in
                    guard let self, let session,
                          self.additionalSessions.contains(where: { $0 === session }) else { return }
                    if connected {
                        self.disconnectNotifier.connected(display: index)
                        self.settings.connectedDisplayIndices.insert(index)
                    } else {
                        if self.settings.isRunning {
                            self.disconnectNotifier.disconnected(
                                display: index, usb: self.settings.connectionMode == .usb)
                        }
                        self.settings.connectedDisplayIndices.remove(index)
                        if let name = self.additionalWirelessDevices.removeValue(forKey: index) {
                            self.pairedDeviceStore.upsert(name: name, lastConnected: Date())
                            self.settings.additionalWirelessDevices.remove(name)
                        }
                    }
                    self.settings.clientConnected = !self.settings.connectedDisplayIndices.isEmpty
                }
            },
            onCaptureMethodChanged: { [weak self] method in
                Task { @MainActor in self?.settings.captureMethodsByDisplay[index] = method }
            },
            onStats: { [weak self] fps, mbps in
                Task { @MainActor in
                    self?.settings.fpsByDisplay[index] = fps
                    self?.settings.bitrateByDisplay[index] = mbps
                }
            },
            onWirelessClientPaired: { [weak self, weak session] name in
                Task { @MainActor in
                    guard let self, let session,
                          self.additionalSessions.contains(where: { $0 === session }) else { return }
                    self.additionalWirelessDevices[index] = name
                    self.settings.additionalWirelessDevices.insert(name)
                    self.pairedDeviceStore.upsert(name: name, lastConnected: Date())
                }
            }
        )
        settings.createdDisplayIndices.insert(index)
    }

    @MainActor
    private func restartAdditionalSession(index: Int) async {
        guard settings.isRunning, index < settings.displayCount,
              let old = additionalSessions.first(where: { $0.index == index }) else { return }
        old.stop()
        additionalProfileUpdateTasks[index]?.cancel()
        additionalProfileUpdateTasks.removeValue(forKey: index)
        additionalSessions.removeAll(where: { $0 === old })
        settings.createdDisplayIndices.remove(index)
        refreshWirelessDiscovery()
        settings.captureMethodsByDisplay.removeValue(forKey: index)
        settings.fpsByDisplay.removeValue(forKey: index)
        settings.bitrateByDisplay.removeValue(forKey: index)
        settings.connectedDisplayIndices.remove(index)
        settings.clientConnected = !settings.connectedDisplayIndices.isEmpty
        if let name = additionalWirelessDevices.removeValue(forKey: index) {
            pairedDeviceStore.upsert(name: name, lastConnected: Date())
            settings.additionalWirelessDevices.remove(name)
        }
        if settings.mode(for: index) == .usb {
            await setupADBReverse()
        } else {
            await removeADBReverse(for: index)
        }
        do {
            try await startAdditionalSession(index: index)
            refreshWirelessDiscovery()
            debugLog("Display \(index + 1) switched to \(settings.mode(for: index).rawValue)")
        } catch {
            debugLog("Display \(index + 1) mode switch failed: \(error)")
        }
    }

    func stopServer() {
        bleDiscoveryAdvertiser.stop()
        lanServiceAdvertiser.stop()
        PairingCodeRegistry.shared.stop()
        p2pProbe.stop()
        additionalSessions.forEach { $0.stop() }
        additionalProfileUpdateTasks.values.forEach { $0.cancel() }
        additionalProfileUpdateTasks.removeAll()
        additionalSessions.removeAll()
        additionalWirelessDevices.removeAll()
        settings.additionalWirelessDevices.removeAll()
        // Save display position before destroying
        virtualDisplayManager?.saveDisplayPosition()

        screenCapture?.stopStreaming()
        streamingServer?.stop()
        virtualDisplayManager?.destroyDisplay()

        settings.isRunning = false
        settings.displayCreated = false
        settings.createdDisplayIndices.removeAll()
        settings.captureMethodsByDisplay.removeAll()
        settings.clientConnected = false
        settings.connectedDisplayIndices.removeAll()
        settings.currentFPS = 0
        settings.currentBitrate = 0
        settings.fpsByDisplay.removeAll()
        settings.bitrateByDisplay.removeAll()

        print("⏹️ Server stopped")
    }

    // MARK: - Gesture Properties

    private let eventSource = CGEventSource(stateID: .hidSystemState)
    private var accessibilityWarningShown = false
    private var gestureState: GestureState = .idle
    private var lastTouchTime: UInt64 = 0

    // Touch tracking
    private var touchStartPosition: CGPoint = .zero
    private var touchLastPosition: CGPoint = .zero
    private var touchStartTime: UInt64 = 0
    private var touchLastMoveTime: UInt64 = 0
    private var lastScrollDeltaX: CGFloat = 0
    private var lastScrollDeltaY: CGFloat = 0

    // Double tap tracking
    private var lastTapTime: UInt64 = 0
    private var lastTapPosition: CGPoint = .zero

    // Long press timer
    private var longPressTimer: DispatchWorkItem?

    // 2-finger tracking
    private var initialPinchDistance: CGFloat = 0
    private var lastPinchDistance: CGFloat = 0

    // Momentum scrolling
    private var momentumTimer: Timer?
    private var momentumVelocityX: CGFloat = 0
    private var momentumVelocityY: CGFloat = 0
    private var lastMomentumPosition: CGPoint = .zero

    // MARK: - Touch Entry Point

    func handleTouch(x: Float, y: Float, action: Int, pointerCount: Int = 1,
                     x2: Float = 0, y2: Float = 0,
                     displayIndex: Int = 0,
                     displayID requestedDisplayID: CGDirectDisplayID? = nil,
                     capture requestedCapture: ScreenCapture? = nil) {
        guard settings.profile(for: displayIndex).touchEnabled else { return }

        // Pre-arm full-rate pacing before posting the input event. The encoder,
        // decoder, and capture session stay alive during idle; this is only an
        // immediate cadence hint and never rebuilds pipeline state.
        (requestedCapture ?? screenCapture)?.noteInteractiveActivity()

        if !AXIsProcessTrusted() {
            if !accessibilityWarningShown {
                accessibilityWarningShown = true
                print("⚠️  Accessibility not granted - touch ignored")
                Task { @MainActor in
                    settings.hasAccessibilityPermission = false
                }
            }
            return
        }

        guard let displayID = requestedDisplayID ?? virtualDisplayManager?.displayID else { return }
        let bounds = CGDisplayBounds(displayID)

        let p1 = CGPoint(
            x: bounds.origin.x + CGFloat(x) * bounds.width,
            y: bounds.origin.y + CGFloat(y) * bounds.height
        )
        let p2 = CGPoint(
            x: bounds.origin.x + CGFloat(x2) * bounds.width,
            y: bounds.origin.y + CGFloat(y2) * bounds.height
        )

        if pointerCount >= 2 {
            handleTwoFingerTouch(p1: p1, p2: p2, action: action)
        } else {
            handleOneFingerTouch(at: p1, action: action)
        }
    }

    // MARK: - 1-Finger Gesture State Machine

    private func handleOneFingerTouch(at point: CGPoint, action: Int) {
        switch action {
        case 0: oneFingerDown(at: point)
        case 1: oneFingerMove(to: point)
        case 2: oneFingerUp(at: point)
        default: break
        }
    }

    private func oneFingerDown(at point: CGPoint) {
        stopMomentumScroll()
        cancelLongPressTimer()

        touchStartPosition = point
        touchLastPosition = point
        touchStartTime = DispatchTime.now().uptimeNanoseconds
        touchLastMoveTime = touchStartTime
        gestureState = .pending

        // Move cursor to touch position (absolute)
        moveCursor(to: point)

        // Start long press timer
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.gestureState == .pending else { return }
            self.gestureState = .longPressReady
        }
        longPressTimer = timer
        DispatchQueue.main.asyncAfter(
            deadline: .now() + .nanoseconds(Int(GestureThresholds.longPressTime)),
            execute: timer
        )
    }

    private func oneFingerMove(to point: CGPoint) {
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastTouchTime < GestureThresholds.minTouchInterval { return }
        lastTouchTime = now

        let deltaX = point.x - touchLastPosition.x
        let deltaY = point.y - touchLastPosition.y
        let totalDistance = hypot(point.x - touchStartPosition.x, point.y - touchStartPosition.y)

        switch gestureState {
        case .pending:
            if totalDistance > GestureThresholds.tapMaxDistance {
                cancelLongPressTimer()
                gestureState = .scrolling
                let sx = deltaX * GestureThresholds.scrollSensitivity
                let sy = deltaY * GestureThresholds.scrollSensitivity
                injectScrollEvent(deltaX: sx, deltaY: sy, at: point)
                lastScrollDeltaX = sx
                lastScrollDeltaY = sy
            }

        case .longPressReady:
            if totalDistance > GestureThresholds.tapMaxDistance {
                // Long press + drag → left mouse drag
                gestureState = .dragging
                injectMouseDown(at: touchStartPosition)
                injectMouseDragged(to: point)
            }

        case .scrolling:
            let sx = deltaX * GestureThresholds.scrollSensitivity
            let sy = deltaY * GestureThresholds.scrollSensitivity
            injectScrollEvent(deltaX: sx, deltaY: sy, at: point)
            let timeDelta = now - touchLastMoveTime
            if timeDelta > 0 && timeDelta < 100_000_000 {
                lastScrollDeltaX = sx
                lastScrollDeltaY = sy
            }

        case .dragging:
            injectMouseDragged(to: point)

        default:
            break
        }

        touchLastPosition = point
        touchLastMoveTime = now
    }

    private func oneFingerUp(at point: CGPoint) {
        cancelLongPressTimer()
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now - touchStartTime
        let distance = hypot(point.x - touchStartPosition.x, point.y - touchStartPosition.y)

        switch gestureState {
        case .pending:
            // Quick release, no movement → tap or double tap
            if distance < GestureThresholds.tapMaxDistance && elapsed < GestureThresholds.tapMaxTime {
                // Check double tap
                let timeSinceLastTap = now - lastTapTime
                let distFromLastTap = hypot(point.x - lastTapPosition.x, point.y - lastTapPosition.y)

                if timeSinceLastTap < GestureThresholds.doubleTapMaxTime
                    && distFromLastTap < GestureThresholds.doubleTapMaxDistance {
                    performDoubleClick(at: point)
                    lastTapTime = 0  // Reset so triple tap doesn't trigger
                } else {
                    performClick(at: point)
                    lastTapTime = now
                    lastTapPosition = point
                }
            }

        case .longPressReady:
            // Held long but didn't drag → right click
            performRightClick(at: point)

        case .scrolling:
            // Check momentum
            let timeSinceLastMove = now - touchLastMoveTime
            if timeSinceLastMove < 50_000_000 {
                let threshold: CGFloat = 2.0
                if abs(lastScrollDeltaX) > threshold || abs(lastScrollDeltaY) > threshold {
                    // Halved from 6.0 when the momentum tick went 16ms → 8ms so
                    // pixels-per-second and total travel distance stay the same.
                    startMomentumScroll(
                        velocityX: lastScrollDeltaX * 3.0,
                        velocityY: lastScrollDeltaY * 3.0,
                        at: point
                    )
                }
            }

        case .dragging:
            injectMouseUp(at: point)

        default:
            break
        }

        gestureState = .idle
    }

    // MARK: - 2-Finger Gestures

    private func handleTwoFingerTouch(p1: CGPoint, p2: CGPoint, action: Int) {
        let distance = hypot(p2.x - p1.x, p2.y - p1.y)
        let midpoint = CGPoint(x: (p1.x + p2.x) / 2, y: (p1.y + p2.y) / 2)

        switch action {
        case 0: // Down
            cancelLongPressTimer()
            stopMomentumScroll()
            gestureState = .idle  // Reset so 2-finger detection starts fresh
            initialPinchDistance = distance
            lastPinchDistance = distance
            touchLastPosition = midpoint

        case 1: // Move
            let distanceChange = abs(distance - initialPinchDistance)
            let midDelta = hypot(midpoint.x - touchLastPosition.x, midpoint.y - touchLastPosition.y)

            // Determine mode if not yet decided
            if gestureState != .twoFingerScroll && gestureState != .pinching {
                if distanceChange > GestureThresholds.pinchMinDistance {
                    gestureState = .pinching
                } else if midDelta > GestureThresholds.tapMaxDistance {
                    gestureState = .twoFingerScroll
                }
            }

            switch gestureState {
            case .twoFingerScroll:
                let dx = (midpoint.x - touchLastPosition.x) * GestureThresholds.scrollSensitivity
                let dy = (midpoint.y - touchLastPosition.y) * GestureThresholds.scrollSensitivity
                injectScrollEvent(deltaX: dx, deltaY: dy, at: midpoint)

            case .pinching:
                let scaleDelta = distance - lastPinchDistance
                // Cmd + scroll = zoom in most Mac apps
                let zoomAmount = Int32(scaleDelta * 0.5)
                if zoomAmount != 0 {
                    injectZoomEvent(delta: zoomAmount, at: midpoint)
                }
                lastPinchDistance = distance

            default:
                break
            }

            touchLastPosition = midpoint

        case 2: // Up
            gestureState = .idle
            // Reset 1-finger tracking so leftover moves don't trigger scroll
            touchStartPosition = .zero
            touchLastPosition = .zero

        default:
            break
        }
    }

    // MARK: - Event Injection

    private func moveCursor(to point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func performClick(at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: 1)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: 1)
            up.post(tap: .cghidEventTap)
        }
    }

    private func performDoubleClick(at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            down.setIntegerValueField(.mouseEventClickState, value: 2)
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            up.setIntegerValueField(.mouseEventClickState, value: 2)
            up.post(tap: .cghidEventTap)
        }
    }

    private func performRightClick(at point: CGPoint) {
        if let down = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseDown, mouseCursorPosition: point, mouseButton: .right) {
            down.post(tap: .cghidEventTap)
        }
        if let up = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseUp, mouseCursorPosition: point, mouseButton: .right) {
            up.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseDown(at point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDown, mouseCursorPosition: point, mouseButton: .left) {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseDragged(to point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseDragged, mouseCursorPosition: point, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectMouseUp(at point: CGPoint) {
        if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: point, mouseButton: .left) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func injectScrollEvent(deltaX: CGFloat, deltaY: CGFloat, at position: CGPoint) {
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 2,
            wheel1: Int32(deltaY),
            wheel2: Int32(deltaX),
            wheel3: 0
        ) else { return }
        scrollEvent.location = position
        scrollEvent.post(tap: .cghidEventTap)
    }

    private func injectZoomEvent(delta: Int32, at position: CGPoint) {
        guard let scrollEvent = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .pixel,
            wheelCount: 1,
            wheel1: delta,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        scrollEvent.location = position
        // Set Cmd flag for zoom
        scrollEvent.flags = .maskCommand
        scrollEvent.post(tap: .cghidEventTap)
    }

    // MARK: - Long Press Timer

    private func cancelLongPressTimer() {
        longPressTimer?.cancel()
        longPressTimer = nil
    }

    // MARK: - Momentum Scrolling

    private func startMomentumScroll(velocityX: CGFloat, velocityY: CGFloat, at position: CGPoint) {
        stopMomentumScroll()
        momentumVelocityX = velocityX
        momentumVelocityY = velocityY
        lastMomentumPosition = position
        // 8ms tick (~120Hz): the old 16ms tick meant momentum scrolling could
        // only ever update the screen at 60fps regardless of the stream rate.
        momentumTimer = Timer.scheduledTimer(withTimeInterval: 0.008, repeats: true) { [weak self] _ in
            self?.momentumTick()
        }
    }

    private func momentumTick() {
        // sqrt(0.92) — same decay per unit time at the doubled (8ms) tick rate.
        let decay: CGFloat = 0.96
        let minVelocity: CGFloat = 0.25

        if abs(momentumVelocityX) < minVelocity && abs(momentumVelocityY) < minVelocity {
            stopMomentumScroll()
            return
        }

        injectScrollEvent(deltaX: momentumVelocityX, deltaY: momentumVelocityY, at: lastMomentumPosition)
        momentumVelocityX *= decay
        momentumVelocityY *= decay
    }

    private func stopMomentumScroll() {
        momentumTimer?.invalidate()
        momentumTimer = nil
        momentumVelocityX = 0
        momentumVelocityY = 0
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)

        // Stop momentum scrolling
        stopMomentumScroll()

        // Stop server and cleanup
        stopServer()

        // Cancel all combine subscriptions
        cancellables.removeAll()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
}
