import Foundation
import AppKit
import IOKit
import IOKit.pwr_mgt

@MainActor
final class LidSleepMonitor: ObservableObject {
    @Published private(set) var isSleeping = false
    @Published private(set) var isLidClosed = false
    @Published private(set) var hasExternalDisplay = false
    @Published private(set) var shouldPauseService = false
    @Published private(set) var pauseReason: String?

    var onPauseStateChanged: ((Bool, String?) -> Void)?

    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var screenObserver: NSObjectProtocol?
    private var clamshellTimer: Timer?

    func start() {
        stop()

        let wsCenter = NSWorkspace.shared.notificationCenter
        sleepObserver = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSleeping = true
                self?.evaluatePauseState()
            }
        }

        wakeObserver = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSleeping = false
                self?.pollHardwareState()
                self?.evaluatePauseState()
            }
        }

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.pollHardwareState()
                self?.evaluatePauseState()
            }
        }

        // Poll IOKit AppleClamshellState every 1.2s (lightweight single registry read, catches clamshell close/open even without sleep)
        pollHardwareState()
        evaluatePauseState()
        clamshellTimer = Timer.scheduledTimer(withTimeInterval: 1.2, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.pollHardwareState()
                self?.evaluatePauseState()
            }
        }
    }

    func stop() {
        let wsCenter = NSWorkspace.shared.notificationCenter
        if let s = sleepObserver { wsCenter.removeObserver(s) }
        if let w = wakeObserver { wsCenter.removeObserver(w) }
        if let sc = screenObserver { NotificationCenter.default.removeObserver(sc) }
        sleepObserver = nil
        wakeObserver = nil
        screenObserver = nil
        clamshellTimer?.invalidate()
        clamshellTimer = nil
    }

    func reevaluateNow() {
        pollHardwareState()
        evaluatePauseState()
    }

    private func pollHardwareState() {
        let lid = Self.readAppleClamshellState()
        let external = Self.detectExternalDisplay()
        if lid != isLidClosed { isLidClosed = lid }
        if external != hasExternalDisplay { hasExternalDisplay = external }
    }

    private func evaluatePauseState() {
        let settings = PersistenceStore.shared.settings
        var nextPause = false
        var reason: String?

        if isSleeping {
            nextPause = true
            reason = "系统已休眠，传输服务已自动暂停"
        } else if settings.pauseOnLidClose && isLidClosed {
            if hasExternalDisplay && settings.keepRunningWithExternalDisplay {
                nextPause = false
                reason = nil
            } else {
                nextPause = true
                reason = "检测到笔记本合盖，传输服务已自动暂停"
            }
        }

        if nextPause != shouldPauseService || reason != pauseReason {
            shouldPauseService = nextPause
            pauseReason = reason
            onPauseStateChanged?(nextPause, reason)
        }
    }

    /// Reads `AppleClamshellState` from IOKit `IOPMrootDomain`.
    /// Returns false on desktop Macs without a built-in display lid where the key is absent.
    private static func readAppleClamshellState() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return false
        }
        return (prop as? Bool) ?? false
    }

    private static func detectExternalDisplay() -> Bool {
        for screen in NSScreen.screens {
            if let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                if CGDisplayIsBuiltin(screenNumber) == 0 {
                    return true
                }
            }
        }
        return false
    }
}
