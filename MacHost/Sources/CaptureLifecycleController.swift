struct CaptureLifecycleController {
    private(set) var isStreaming = false
    private(set) var isSleepSuspended = false
    private(set) var recoveryInProgress = false
    private(set) var fallbackActive = false
    private(set) var isReceiverSuspended = false
    private var generation: UInt64 = 0

    var shouldIgnoreStreamStop: Bool {
        !isStreaming || isSleepSuspended || isReceiverSuspended || recoveryInProgress || fallbackActive
    }

    var canSubmitFrames: Bool {
        isStreaming && !isSleepSuspended && !isReceiverSuspended
    }

    mutating func startStreaming(receiverConnected: Bool = true) {
        generation &+= 1
        isStreaming = true
        isSleepSuspended = false
        recoveryInProgress = false
        fallbackActive = false
        isReceiverSuspended = !receiverConnected
    }

    mutating func stopStreaming() {
        generation &+= 1
        isStreaming = false
        isSleepSuspended = false
        recoveryInProgress = false
        fallbackActive = false
        isReceiverSuspended = false
    }

    /// Disconnect is independent of idle content and system sleep.
    mutating func suspendForReceiver() -> Bool {
        guard isStreaming, !isReceiverSuspended else { return false }
        generation &+= 1
        isReceiverSuspended = true
        recoveryInProgress = false
        fallbackActive = false
        return true
    }

    mutating func resumeForReceiver() -> UInt64? {
        guard isStreaming, isReceiverSuspended else { return nil }
        isReceiverSuspended = false
        return beginRuntimeRecovery()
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
        if isReceiverSuspended {
            isSleepSuspended = false
            return nil
        }
        generation &+= 1
        recoveryInProgress = true
        return generation
    }

    mutating func beginRuntimeRecovery() -> UInt64? {
        guard isStreaming,
              !isReceiverSuspended,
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
        isStreaming && !isReceiverSuspended && recoveryInProgress && generation == token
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
              !isReceiverSuspended,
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
