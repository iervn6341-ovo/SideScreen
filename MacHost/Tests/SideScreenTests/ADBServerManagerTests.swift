import XCTest
@testable import SideScreen

final class ADBServerManagerTests: XCTestCase {
    func testExistingDaemonDoesNotFindOrLaunchCLI() async {
        let manager = ADBServerManager(available: { true },
            executable: { XCTFail("Must not look up CLI for a working server"); return nil },
            launch: { _ in XCTFail("Must not restart a working server") }, log: { _ in })
        let result = await manager.ensureRunning()
        XCTAssertTrue(result)
    }

    func testConcurrentColdStartLaunchesOnce() async {
        var running = false
        var launches = 0
        let manager = ADBServerManager(available: { running },
            executable: { URL(fileURLWithPath: "/test/adb") },
            launch: { _ in launches += 1; running = true }, log: { _ in })
        await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<8 { group.addTask { await manager.ensureRunning() } }
            for await result in group { XCTAssertTrue(result) }
        }
        XCTAssertEqual(launches, 1)
    }

    func testMissingExecutableBacksOffButCanRecover() async {
        var clock = 100.0
        var found = false
        var running = false
        var lookups = 0
        let manager = ADBServerManager(available: { running }, executable: {
            lookups += 1
            return found ? URL(fileURLWithPath: "/test/adb") : nil
        }, launch: { _ in running = true }, now: { clock }, log: { _ in })
        let first = await manager.ensureRunning()
        let second = await manager.ensureRunning()
        XCTAssertFalse(first); XCTAssertFalse(second); XCTAssertEqual(lookups, 1)
        found = true; clock += 16
        let recovered = await manager.ensureRunning()
        XCTAssertTrue(recovered); XCTAssertEqual(lookups, 2)
    }

    func testFailedStartupAndExternalRecovery() async {
        var running = false
        var launches = 0
        let manager = ADBServerManager(available: { running },
            executable: { URL(fileURLWithPath: "/test/adb") },
            launch: { _ in launches += 1; throw ADBServerManager.StartupError.exitStatus(1) }, log: { _ in })
        let first = await manager.ensureRunning()
        let second = await manager.ensureRunning()
        XCTAssertFalse(first); XCTAssertFalse(second); XCTAssertEqual(launches, 1)
        running = true
        let recovered = await manager.ensureRunning()
        XCTAssertTrue(recovered); XCTAssertEqual(launches, 1)
    }

    func testSuccessfulExitWithoutServerIsNotSuccess() async {
        let manager = ADBServerManager(available: { false },
            executable: { URL(fileURLWithPath: "/test/adb") }, launch: { _ in }, log: { _ in })
        let result = await manager.ensureRunning()
        XCTAssertFalse(result)
    }

    func testFinderAndSDKLookupWithoutRelativePATH() {
        XCTAssertEqual(ADBServerManager.findExecutable(environment: [:], home: "/user",
            readLink: { _ in nil },
            isExecutable: { $0 == "/opt/homebrew/bin/adb" })?.path, "/opt/homebrew/bin/adb")
        XCTAssertEqual(ADBServerManager.findExecutable(environment: [:], home: "/user",
            readLink: { _ in nil },
            isExecutable: { $0 == "/user/Library/Android/sdk/platform-tools/adb" })?.path,
                       "/user/Library/Android/sdk/platform-tools/adb")
        XCTAssertEqual(ADBServerManager.findExecutable(environment: ["ANDROID_HOME": "/sdk with spaces"],
            readLink: { _ in nil },
            isExecutable: { $0 == "/sdk with spaces/platform-tools/adb" })?.path,
                       "/sdk with spaces/platform-tools/adb")
        XCTAssertNil(ADBServerManager.findExecutable(environment: ["PATH": ":.:relative"],
            readLink: { _ in nil },
            isExecutable: { !$0.hasPrefix("/") }))
    }

    func testRealProcessUsesFilteredUSBBackendAndSafeDirectory() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let script = folder.appendingPathComponent("fake adb")
        try """
        #!/bin/sh
        [ "$*" = "-P 5037 start-server" ] || exit 2
        [ "$ADB_LIBUSB" = "1" ] || exit 3
        [ "$PWD" = "/private/tmp" ] || exit 4
        [ -z "$ADB_SERVER_SOCKET" ] || exit 5
        exit 0
        """.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        XCTAssertNoThrow(try ADBServerManager.startProcess(at: script))
        try "#!/bin/sh\nexit 7\n".write(to: script, atomically: false, encoding: .utf8)
        XCTAssertThrowsError(try ADBServerManager.startProcess(at: script)) { error in
            guard case ADBServerManager.StartupError.exitStatus(7) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }
        try "#!/bin/sh\nexec /bin/sleep 20\n".write(to: script, atomically: false, encoding: .utf8)
        let start = Date()
        XCTAssertThrowsError(try ADBServerManager.startProcess(at: script, timeout: 0.1))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    func testLookupNeverProbesProtectedVolumesOrFolders() {
        var probes: [String] = []
        var linkReads: [String] = []
        let result = ADBServerManager.findExecutable(environment: [
            "ANDROID_HOME": "/Volumes/USB/sdk",
            "ANDROID_SDK_ROOT": "/Network/share/sdk",
            "PATH": "/Volumes/Other/bin:/user/Documents/tools:/System/Volumes/Data/Volumes/USB/bin:/safe/bin"
        ], home: "/user", readLink: { path in
            linkReads.append(path)
            return nil
        }, isExecutable: { path in
            probes.append(path)
            return path == "/safe/bin/adb"
        })
        XCTAssertEqual(result?.path, "/safe/bin/adb")
        for path in probes + linkReads {
            XCTAssertFalse(path.hasPrefix("/Volumes"))
            XCTAssertFalse(path.hasPrefix("/Network"))
            XCTAssertFalse(path.hasPrefix("/user/Documents"))
            XCTAssertFalse(path.hasPrefix("/System/Volumes/Data/Volumes"))
        }
    }

    func testLookupRejectsSymlinksToExternalDisksBeforeTouchingTheirTargets() {
        var visited: [String] = []
        let links = [
            "/opt/homebrew/bin/adb": "/Volumes/USB/adb",
            "/user/Library/Android/sdk": "../../VolumesAlias/sdk",
            "/user/VolumesAlias": "/Volumes/Android"
        ]
        let result = ADBServerManager.findExecutable(environment: [:], home: "/user",
            readLink: { path in
                visited.append(path)
                return links[path]
            }, isExecutable: { path in
                visited.append(path)
                return false
            })
        XCTAssertNil(result)
        XCTAssertFalse(visited.contains { $0.hasPrefix("/Volumes") })
    }

    func testLookupSupportsLocalSymlinksAndTerminatesSymlinkLoops() {
        XCTAssertEqual(ADBServerManager.findExecutable(environment: [:], home: "/user",
            readLink: { $0 == "/opt/homebrew/bin/adb" ? "../tools/adb" : nil },
            isExecutable: { $0 == "/opt/homebrew/tools/adb" })?.path,
            "/opt/homebrew/tools/adb")
        XCTAssertNil(ADBServerManager.findExecutable(environment: [:], home: "/user",
            readLink: { $0 == "/opt" ? "/opt" : nil },
            isExecutable: { _ in false }))
    }
}
