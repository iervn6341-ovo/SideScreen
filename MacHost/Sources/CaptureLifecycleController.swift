struct CaptureLifecycleController {
    private(set) var isStreaming = false
    private(set) var isSleepSuspended = false
    private(set) var recoveryInProgress = false
    private(set) var fallbackActive = false
    private var generation: UInt64 = 0

    var shouldIgnoreStreamStop: Bool {
        !isStreaming || isSleepSuspended || recoveryInProgress || fallbackActive
    }

    mutating func startStreaming() {
        generation &+= 1
        isStreaming = true
        isSleepSuspended = false
        recoveryInProgress = false
        fallbackActive = false
    }

    mutating func stopStreaming() {
        generation &+= 1
        isStreaming = false
        isSleepSuspended = false
        recoveryInProgress = false
        fallbackActive = false
    }

    /// Returns true when active capture resources need to be suspended.
    mutating func prepareForSleep() -> Bool {
        guard isStreaming else { return false }

        if isSleepSuspended {
            guard recoveryInProgress else { return false }
            // A second sleep can race a wake recovery. Invalidate that work.
            generation &+= 1
            recoveryInProgress = false
            fallbackActive = false
            return true
        }

        generation &+= 1
        isSleepSuspended = true
        recoveryInProgress = false
        fallbackActive = false
        return true
    }

    mutating func beginWakeRecovery() -> UInt64? {
        guard isStreaming, isSleepSuspended, !recoveryInProgress else {
            return nil
        }
        generation &+= 1
        recoveryInProgress = true
        return generation
    }

    mutating func beginRuntimeRecovery() -> UInt64? {
        guard isStreaming,
              !isSleepSuspended,
              !recoveryInProgress,
              !fallbackActive else {
            return nil
        }
        generation &+= 1
        recoveryInProgress = true
        return generation
    }

    func isCurrentRecovery(_ token: UInt64) -> Bool {
        isStreaming && recoveryInProgress && generation == token
    }

    mutating func completeRecovery(_ token: UInt64) -> Bool {
        guard isCurrentRecovery(token) else { return false }
        recoveryInProgress = false
        isSleepSuspended = false
        fallbackActive = false
        return true
    }

    mutating func failRecovery(_ token: UInt64) -> Bool {
        guard isCurrentRecovery(token) else { return false }
        recoveryInProgress = false
        isSleepSuspended = false
        return true
    }

    mutating func beginFallback() -> Bool {
        guard isStreaming,
              !isSleepSuspended,
              !recoveryInProgress,
              !fallbackActive else {
            return false
        }
        fallbackActive = true
        return true
    }

    mutating func endFallback() {
        fallbackActive = false
    }
}
