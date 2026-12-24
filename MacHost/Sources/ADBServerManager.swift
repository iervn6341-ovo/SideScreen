import Foundation
import Darwin

/// Only invoked when starting/recovering a USB display. Normal status checks
/// and wireless sessions keep using the in-process smart-socket client.
final class ADBServerManager: @unchecked Sendable {
    static let shared = ADBServerManager()
    private let queue = DispatchQueue(label: "com.sidescreen.adb-startup", qos: .utility)
    private let available: () -> Bool
    private let executable: () -> URL?
    private let launch: (URL) throws -> Void
    private let now: () -> TimeInterval
    private let log: (String) -> Void
    private var retryAfter: TimeInterval = 0

    init(available: @escaping () -> Bool = { (try? ADBClient().devices()) != nil },
         executable: @escaping () -> URL? = { ADBServerManager.findExecutable() },
         launch: @escaping (URL) throws -> Void = { try ADBServerManager.startProcess(at: $0) },
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         log: @escaping (String) -> Void = debugLog) {
        self.available = available; self.executable = executable
        self.launch = launch; self.now = now; self.log = log
    }

    func ensureRunning() async -> Bool {
        await withCheckedContinuation { continuation in
            // Serialize simultaneous display startup and status recovery. A
            // waiting caller rechecks the server instead of launching again.
            queue.async { continuation.resume(returning: self.ensureOnQueue()) }
        }
    }

    private func ensureOnQueue() -> Bool {
        if available() { return true } // never restart a working daemon
        guard now() >= retryAfter else { return false }
        retryAfter = now() + 15
        guard let url = executable() else {
            log("ADB auto-start: platform-tools not found; install Android platform-tools for USB")
            return false
        }
        do {
            try launch(url)
            guard available() else {
                log("ADB auto-start: process exited but local server is not ready; will retry")
                return false
            }
            retryAfter = 0
            log("ADB auto-start: local server ready (filtered libusb backend)")
            return true
        } catch {
            log("ADB auto-start failed: \(error.localizedDescription); will retry")
            return false
        }
    }

    static func findExecutable(environment: [String: String] = ProcessInfo.processInfo.environment,
                               home: String = NSHomeDirectory(),
                               readLink: (String) -> String? = {
                                   try? FileManager.default.destinationOfSymbolicLink(atPath: $0)
                               },
                               isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }) -> URL? {
        // Finder launches have a minimal PATH. Standard Homebrew/SDK locations
        // must work without sourcing shell profiles or scanning entire disks.
        var candidates = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                          home + "/Library/Android/sdk/platform-tools/adb"]
        for key in ["ANDROID_HOME", "ANDROID_SDK_ROOT"] {
            if let sdk = environment[key], sdk.hasPrefix("/") {
                candidates.append(sdk + "/platform-tools/adb")
            }
        }
        for path in (environment["PATH"] ?? "").split(separator: ":") where path.hasPrefix("/") {
            candidates.append(String(path) + "/adb")
        }
        for candidate in candidates {
            guard let path = localToolPath(candidate, home: home, readLink: readLink),
                  isExecutable(path) else { continue }
            return URL(fileURLWithPath: path)
        }
        return nil
    }

    /// Check every symlink target before following it: a Homebrew/SDK/PATH
    /// entry can point onto a removable disk even when its spelling does not.
    /// Automatic USB setup must not prompt for unrelated files and folders.
    private static func localToolPath(_ path: String, home: String,
                                      readLink: (String) -> String?) -> String? {
        guard path.hasPrefix("/") else { return nil }
        func protected(_ path: String) -> Bool {
            let roots = ["/Volumes", "/Network", "/System/Volumes/Data/Volumes",
                         "/System/Volumes/Data/Network"] +
                ["Desktop", "Documents", "Downloads"].map { home + "/" + $0 }
            return roots.contains { path == $0 || path.hasPrefix($0 + "/") }
        }
        var pending = path.split(separator: "/").map(String.init)
        var resolved: [String] = []
        var links = 0
        while !pending.isEmpty {
            let component = pending.removeFirst()
            if component == "." { continue }
            if component == ".." {
                if !resolved.isEmpty { resolved.removeLast() }
                continue
            }
            let current = "/" + (resolved + [component]).joined(separator: "/")
            guard !protected(current) else { return nil }
            if let target = readLink(current) {
                links += 1
                guard links <= 40 else { return nil }
                if target.hasPrefix("/") { resolved.removeAll() }
                pending = target.split(separator: "/").map(String.init) + pending
            } else {
                resolved.append(component)
            }
        }
        let result = "/" + resolved.joined(separator: "/")
        return protected(result) ? nil : result
    }

    enum StartupError: LocalizedError {
        case timedOut, exitStatus(Int32)
        var errorDescription: String? {
            switch self {
            case .timedOut: return "ADB startup timed out"
            case .exitStatus(let code): return "ADB startup exited with status \(code)"
            }
        }
    }

    static func startProcess(at url: URL, timeout: TimeInterval = 5) throws {
        let process = Process()
        process.executableURL = url
        // -H treats even 127.0.0.1 as a remote server and refuses cold-start.
        // Leave host unspecified so adb can create its local loopback daemon.
        process.arguments = ["-P", "5037", "start-server"]
        // Do not inherit the repository/removable-volume working directory.
        process.currentDirectoryURL = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
        var environment = ProcessInfo.processInfo.environment
        environment["PWD"] = "/private/tmp"
        // The native macOS backend creates an IOUSBLib plug-in for every USB
        // interface before checking its class. Opening a storage interface can
        // request RemovableVolumes permission under SideScreen's identity.
        // libusb checks the ADB interface descriptors before opening a device.
        environment["ADB_LIBUSB"] = "1"
        environment.removeValue(forKey: "ADB_SERVER_SOCKET")
        environment.removeValue(forKey: "ANDROID_ADB_SERVER_PORT")
        environment.removeValue(forKey: "ANDROID_ADB_SERVER_ADDRESS")
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        guard finished.wait(timeout: .now() + max(0, timeout)) == .success else {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 1) == .timedOut, process.isRunning {
                kill(process.processIdentifier, SIGKILL) // only our hung CLI, never an existing daemon
            }
            throw StartupError.timedOut
        }
        guard process.terminationStatus == 0 else { throw StartupError.exitStatus(process.terminationStatus) }
    }
}
