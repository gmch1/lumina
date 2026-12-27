import Foundation
import AppKit
import IOKit.ps
import OSLog

/// Monitors macOS AC vs. Battery power, Low Power Mode, and system sleep & wake events.
/// Ensures Lumina never blocks MacBook sleep on battery, never heats up in a bag when the lid closes,
/// and stops active transcoders & background work immediately when entering sleep.
@MainActor
final class PowerStateMonitor: ObservableObject {
    static let shared = PowerStateMonitor()

    @Published private(set) var isOnACPower: Bool
    @Published private(set) var isLowPowerMode: Bool
    @Published private(set) var isSystemSleeping: Bool = false

    private let log = Logger(subsystem: "com.lumina.videoplayer", category: "Power")
    private var powerRunLoopSource: CFRunLoopSource?
    private var sleepObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?
    private var lowPowerObserver: NSObjectProtocol?

    private init() {
        self.isOnACPower = Self.queryIsOnACPower()
        self.isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        installObservers()
    }

    /// Pure decision rule for whether Lumina is allowed to hold `PreventUserIdleSystemSleep`.
    /// Never holds a sleep assertion on battery power, in macOS Low Power Mode, or while entering sleep.
    nonisolated static func shouldAllowPreventSleep(
        isServerRunning: Bool,
        userOptIn: Bool,
        isOnACPower: Bool,
        isLowPowerMode: Bool,
        isSystemSleeping: Bool
    ) -> Bool {
        isServerRunning && userOptIn && isOnACPower && !isLowPowerMode && !isSystemSleeping
    }

    /// Pure decision rule for whether gentle background work (e.g., timeline thumbnail pre-warming) should run.
    nonisolated static func shouldAllowBackgroundWork(
        isOnACPower: Bool,
        isLowPowerMode: Bool,
        isSystemSleeping: Bool
    ) -> Bool {
        isOnACPower && !isLowPowerMode && !isSystemSleeping
    }

    /// Reads IOKit power sources to determine whether the Mac is on AC power.
    /// Desktop Macs (Mac mini / Mac Studio / iMac) have no internal battery and return `true`.
    nonisolated static func queryIsOnACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return true
        }
        guard let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef],
              !list.isEmpty else {
            return true
        }
        if let sourceType = IOPSGetProvidingPowerSourceType(snapshot)?.takeRetainedValue() as? String {
            return sourceType == kIOPSACPowerValue
        }
        return true
    }

    /// Thread-safe snapshot check for background queues (e.g. SeekThumbnailService).
    nonisolated static var canRunBackgroundWorkNow: Bool {
        queryIsOnACPower() && !ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private func installObservers() {
        // 1. Real-time AC <-> Battery notification (MagSafe / USB-C plug/unplug)
        let unmanagedSelf = Unmanaged.passUnretained(self).toOpaque()
        if let src = IOPSNotificationCreateRunLoopSource({ ctx in
            guard let ctx else { return }
            let monitor = Unmanaged<PowerStateMonitor>.fromOpaque(ctx).takeUnretainedValue()
            Task { @MainActor in
                monitor.refreshPowerSource()
            }
        }, unmanagedSelf)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), src, .defaultMode)
            self.powerRunLoopSource = src
        }

        // 2. macOS Low Power Mode toggle notification
        lowPowerObserver = NotificationCenter.default.addObserver(
            forName: .NSProcessInfoPowerStateDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.refreshPowerSource()
            }
        }

        // These observers run on the main queue. Handle the pair in delivery order:
        // a docked Mac can wake immediately after a sleep transition.
        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemWillSleep() }
        }

        // 4. System Wake notification -> refresh LAN IPv4 & resume server cleanly if enabled
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleSystemDidWake() }
        }
    }

    func refreshPowerSource() {
        let newAC = Self.queryIsOnACPower()
        let newLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        let changed = (newAC != isOnACPower) || (newLowPower != isLowPowerMode)
        isOnACPower = newAC
        isLowPowerMode = newLowPower

        if changed {
            if !newAC || newLowPower {
                SeekThumbnailService.shared.stopAllPrewarms()
            }
            RemoteWebServer.shared.handlePowerStateChanged()
        }
    }

    private func handleSystemWillSleep() {
        guard !isSystemSleeping else { return }
        log.info("System sleep: pausing LAN services, AC=\(self.isOnACPower), lowPower=\(self.isLowPowerMode)")
        isSystemSleeping = true
        BackgroundTaskCenter.shared.handleSystemWillSleep()
        SeekThumbnailService.shared.suspendAllActivity()
        SMBStreamingServer.shared.suspendForSystemSleep()
        RemoteWebServer.shared.handleSystemWillSleep()
    }

    private func handleSystemDidWake() {
        guard isSystemSleeping else { return }
        isSystemSleeping = false
        isOnACPower = Self.queryIsOnACPower()
        isLowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        log.info("System wake: restoring LAN services, AC=\(self.isOnACPower), lowPower=\(self.isLowPowerMode)")
        RemoteWebServer.shared.handleSystemDidWake()
    }
}
