import Foundation
import AppKit
import IOKit.pwr_mgt
import IOKit.ps

/// Keep-awake modes:
/// - `.system`: strictly non-keep-awake — zero IOPM assertions and `SleepDisabled 0`
///   (normal macOS sleep). Switching to `.system` always clears `SleepDisabled 1`
///   if active; if `SleepDisabled 1` was already set outside Backlit at launch,
///   the UI flags it with a one-click restore action.
/// - `.displays`: keeps screens and the Mac awake indefinitely with no timeout
///   (IOPM `PreventUserIdleDisplaySleep` + `PreventUserIdleSystemSleep`, like
///   `caffeinate -di`; no administrator password needed; closing the lid still sleeps).
/// - `.closedLid`: keeps the computer active even when the screen dims/turns off
///   or the lid is closed with no external display (`pmset -a disablesleep 1` +
///   `PreventUserIdleSystemSleep`, without `PreventUserIdleDisplaySleep` so the
///   display can dim or sleep normally while the Mac stays active).
///
/// One-time admin permission (same scoped sudoers pattern as Amphetamine Power Protect):
/// On the first `pmset` toggle, Backlit asks for the administrator password once to
/// validate (via `visudo -cf`) and install `/private/etc/sudoers.d/backlit_pmset`,
/// granting `%admin` passwordless access ONLY to the two literal commands:
///   `/usr/bin/pmset -a disablesleep 1` and `/usr/bin/pmset -a disablesleep 0`.
/// All subsequent switches, launch/quit cleanups, and automatic low-battery safety
/// cutoffs run instantly via `sudo -n` with no password prompt.
///
/// Safety guards (learned from Apple Silicon Low Power Sleep + hibernation panic):
/// - Never restores `.closedLid` after an unclean exit (`!AppDelegate.previousExitWasClean`):
///   falls back to `.system` and cleans up owned `SleepDisabled`.
/// - Refuses to enable `.closedLid` when battery charge is below 15 % or macOS's
///   low-battery warning is active, and automatically disengages `.closedLid` via
///   `sudo -n` if battery drops below that threshold while active.
@MainActor
final class KeepAwakeService: ObservableObject, @unchecked Sendable {
    static let shared = KeepAwakeService()

    /// Minimum battery percentage required to enable Lid Closed mode safely.
    /// Below this threshold macOS may still force emergency Low Power Sleep
    /// hibernation on lid close even when `SleepDisabled 1` is set.
    nonisolated static let minBatteryPercentForClosedLid = 15

    private nonisolated static let sudoersPath = "/private/etc/sudoers.d/backlit_pmset"
    private nonisolated static let sudoersContent =
        "# Managed by Backlit — allows toggling pmset disablesleep without repeated password prompts\n" +
        "%admin ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\n"

    enum Mode: String, CaseIterable, Identifiable {
        case system, displays, closedLid
        var id: String { rawValue }

        var title: String {
            switch self {
            case .system:    return "System"
            case .displays:  return "Screens"
            case .closedLid: return "Lid Closed"
            }
        }

        var help: String {
            switch self {
            case .system:    return "Normal macOS sleep — no keep-awake assertions and system sleep enabled"
            case .displays:  return "Keeps screens and the Mac awake indefinitely (no timeout); closing the lid still sleeps"
            case .closedLid: return "Keeps the Mac active even with the screen off or lid closed (displays can still dim/sleep; asks for admin password once to remember permission)"
            }
        }

        /// IOPM assertion types held in this mode (all created without timeout).
        fileprivate var assertionTypes: [String] {
            switch self {
            case .system:
                return []
            case .displays:
                return [
                    kIOPMAssertPreventUserIdleDisplaySleep,
                    kIOPMAssertPreventUserIdleSystemSleep
                ]
            case .closedLid:
                // Keep the system active indefinitely while allowing displays to dim or turn off.
                return [kIOPMAssertPreventUserIdleSystemSleep]
            }
        }
    }

    @Published private(set) var mode: Mode = .system
    /// Last failure (e.g. password prompt cancelled or battery too low), shown under the picker.
    @Published private(set) var lastError: String?
    /// True while an administrator password prompt or `pmset` call is in progress.
    @Published private(set) var isBusy = false
    /// True when `.closedLid` is active using a `SleepDisabled 1` that was already
    /// enabled outside Backlit (so quitting Backlit won't change it unexpectedly).
    @Published private(set) var externalSleepDisabled = false
    /// True when macOS currently has `SleepDisabled 1` active while not in `.closedLid`.
    @Published private(set) var systemSleepDisabledExternally = false
    /// Non-nil warning when `.closedLid` is active and battery drops below the safety floor.
    @Published private(set) var lowBatteryWarning: String?
    /// True when `/private/etc/sudoers.d/backlit_pmset` is installed (no more password prompts).
    @Published private(set) var hasStoredPermission = FileManager.default.fileExists(atPath: KeepAwakeService.sudoersPath)

    private var assertions: [String: IOPMAssertionID] = [:]
    private var wakeObserver: NSObjectProtocol?
    private var batteryTimer: Timer?
    private static let modeKey = "fd.keepAwake.mode"
    private static let ownsDisableSleepKey = "fd.keepAwake.sleepDisabledByBacklit"

    private var ownsDisableSleep: Bool {
        get { UserDefaults.standard.bool(forKey: Self.ownsDisableSleepKey) }
        set {
            if newValue { UserDefaults.standard.set(true, forKey: Self.ownsDisableSleepKey) }
            else { UserDefaults.standard.removeObject(forKey: Self.ownsDisableSleepKey) }
        }
    }

    private init() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                KeepAwakeService.shared.handleWake()
            }
        }
    }

    /// Switches mode. Uses passwordless `sudo -n` once `/private/etc/sudoers.d/backlit_pmset`
    /// is installed; on the very first privileged toggle, installs that scoped rule and
    /// runs `pmset` in a single admin password prompt.
    func setMode(_ newMode: Mode) {
        guard newMode != mode, !isBusy else { return }
        lastError = nil

        if newMode == .closedLid, let reason = Self.lowBatteryBlockReason() {
            lastError = reason
            return
        }

        let sleepAlreadyDisabled = Self.isSleepDisabled()
        let targetSleepDisabled: Bool?

        switch newMode {
        case .closedLid:
            targetSleepDisabled = sleepAlreadyDisabled ? nil : true
        case .system:
            // System MUST be a real non-keep-awake mode: clear SleepDisabled if it is on.
            targetSleepDisabled = sleepAlreadyDisabled ? false : nil
        case .displays:
            // Leaving Lid Closed (or owned disablesleep): re-enable lid-closed sleep so
            // Screens mode only prevents idle display/system sleep.
            let shouldClear = sleepAlreadyDisabled && (mode == .closedLid || ownsDisableSleep)
            targetSleepDisabled = shouldClear ? false : nil
        }

        guard let targetSleepDisabled else {
            if newMode == .closedLid {
                externalSleepDisabled = sleepAlreadyDisabled && !ownsDisableSleep
                systemSleepDisabledExternally = false
            } else {
                if mode == .closedLid { ownsDisableSleep = false }
                externalSleepDisabled = false
                systemSleepDisabledExternally = sleepAlreadyDisabled && !ownsDisableSleep
            }
            applyAssertionsAndCommit(newMode, persist: true)
            updateBatteryMonitor()
            return
        }

        isBusy = true
        Task {
            let err = await Self.applyPmsetDisableSleepAsync(targetSleepDisabled)
            let actualDisabled = await Task.detached(priority: .userInitiated) { Self.isSleepDisabled() }.value
            isBusy = false
            hasStoredPermission = FileManager.default.fileExists(atPath: Self.sudoersPath)
            if let err {
                lastError = err
                return
            }
            guard actualDisabled == targetSleepDisabled else {
                lastError = targetSleepDisabled
                    ? "macOS did not enable closed-lid sleep override (SleepDisabled is still 0)"
                    : "macOS did not re-enable normal sleep (SleepDisabled is still 1)"
                return
            }
            ownsDisableSleep = (newMode == .closedLid)
            externalSleepDisabled = false
            systemSleepDisabledExternally = false
            applyAssertionsAndCommit(newMode, persist: true)
            updateBatteryMonitor()
        }
    }

    /// Re-checks `pmset -g` and battery status off the main thread so the UI notices
    /// external `SleepDisabled 1` changes or low battery.
    func refreshExternalSleepState() {
        hasStoredPermission = FileManager.default.fileExists(atPath: Self.sudoersPath)
        checkBatterySafety()
        Task {
            let disabled = await Task.detached(priority: .utility) { Self.isSleepDisabled() }.value
            let owned = self.ownsDisableSleep
            self.systemSleepDisabledExternally = disabled && self.mode != .closedLid
            if self.mode == .closedLid {
                self.externalSleepDisabled = disabled && !owned
            }
        }
    }

    /// Explicitly turns off an externally-set `SleepDisabled 1` when the user
    /// clicks the warning in KeepAwakeView.
    func enableSystemSleep() {
        guard !isBusy else { return }
        lastError = nil
        isBusy = true
        Task {
            let err = await Self.applyPmsetDisableSleepAsync(false)
            let stillDisabled = await Task.detached(priority: .userInitiated) { Self.isSleepDisabled() }.value
            isBusy = false
            hasStoredPermission = FileManager.default.fileExists(atPath: Self.sudoersPath)
            if let err {
                lastError = err
                return
            }
            if stillDisabled {
                lastError = "macOS did not re-enable normal sleep (SleepDisabled is still 1)"
                return
            }
            ownsDisableSleep = false
            externalSleepDisabled = false
            systemSleepDisabledExternally = false
        }
    }

    /// Launch: restores the remembered mode after a clean exit.
    /// After a crash / force-off (`!AppDelegate.previousExitWasClean`), never
    /// stays in `.closedLid` — resets to `.system` and cleans up owned `disablesleep`
    /// so a lid-close crash cannot trap the Mac in a crash loop.
    func restoreAtLaunch() {
        hasStoredPermission = FileManager.default.fileExists(atPath: Self.sudoersPath)
        let saved = Mode(rawValue: UserDefaults.standard.string(forKey: Self.modeKey) ?? "") ?? .system

        if !AppDelegate.previousExitWasClean && saved == .closedLid {
            UserDefaults.standard.set(Mode.system.rawValue, forKey: Self.modeKey)
            releaseAllAssertions()
            releaseDisableSleepAsyncIfOwned()
            refreshExternalSleepState()
            return
        }

        switch saved {
        case .system:
            releaseAllAssertions()
            releaseDisableSleepAsyncIfOwned()
        case .displays:
            releaseDisableSleepAsyncIfOwned()
            applyAssertionsAndCommit(.displays, persist: false)
        case .closedLid:
            if Self.lowBatteryBlockReason() != nil {
                // Don't re-enter Lid Closed while battery is critically low.
                UserDefaults.standard.set(Mode.system.rawValue, forKey: Self.modeKey)
                releaseAllAssertions()
                releaseDisableSleepAsyncIfOwned()
                lastError = "Lid Closed paused because battery is low (< \(Self.minBatteryPercentForClosedLid) % or macOS low-battery warning active)."
            } else if Self.isSleepDisabled() {
                externalSleepDisabled = !ownsDisableSleep
                systemSleepDisabledExternally = false
                applyAssertionsAndCommit(.closedLid, persist: false)
            } else {
                setMode(.closedLid)
            }
        }
        updateBatteryMonitor()
        refreshExternalSleepState()
    }

    /// Quit: release all power assertions and undo `disablesleep` if Backlit turned it on.
    /// Uses passwordless `sudo -n` when authorized so quitting never prompts.
    func restoreSystemDefault() {
        batteryTimer?.invalidate()
        batteryTimer = nil
        lowBatteryWarning = nil
        releaseAllAssertions()
        _ = releaseDisableSleepBlocking()
        externalSleepDisabled = false
        systemSleepDisabledExternally = false
        mode = .system
    }

    // MARK: - Private

    /// After manual sleep/wake, re-verify assertions and external `SleepDisabled` state.
    private func handleWake() {
        if mode != .system {
            applyAssertionsAndCommit(mode, persist: false)
        }
        refreshExternalSleepState()
    }

    private func updateBatteryMonitor() {
        batteryTimer?.invalidate()
        batteryTimer = nil
        checkBatterySafety()
        guard mode == .closedLid else {
            lowBatteryWarning = nil
            return
        }
        let timer = Timer(timeInterval: 30.0, repeats: true) { _ in
            Task { @MainActor in
                KeepAwakeService.shared.checkBatterySafety()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        batteryTimer = timer
    }

    private func checkBatterySafety() {
        guard mode == .closedLid else {
            lowBatteryWarning = nil
            return
        }
        guard Self.lowBatteryBlockReason() != nil else {
            lowBatteryWarning = nil
            return
        }
        let pctText = Self.batteryPercent().map { "\($0) %" } ?? "low"
        // If passwordless sudo is installed, automatically disengage Lid Closed
        // right away (even if the lid is closed) to prevent a Low Power Sleep panic.
        if !isBusy && Self.runPasswordlessPmset(false) {
            ownsDisableSleep = false
            externalSleepDisabled = false
            systemSleepDisabledExternally = false
            applyAssertionsAndCommit(.system, persist: true)
            updateBatteryMonitor()
            lastError = "Lid Closed turned off automatically at \(pctText) battery to protect against Low Power Sleep crashes."
            return
        }
        lowBatteryWarning = "Battery is low (\(pctText)) — switch to System before closing the lid so macOS Low Power Sleep doesn't collide with SleepDisabled."
    }

    /// Returns a user-facing reason why Lid Closed is unsafe right now, or nil if safe.
    /// Checks both percentage (< 15 %) and macOS's own low-battery warning level
    /// (which can fire earlier on aged batteries).
    nonisolated static func lowBatteryBlockReason() -> String? {
        if let pct = batteryPercent(), pct < minBatteryPercentForClosedLid {
            return "Battery is at \(pct) % — charge above \(minBatteryPercentForClosedLid) % before using Lid Closed (macOS Low Power Sleep can crash on lid close with SleepDisabled)."
        }
        if IOPSGetBatteryWarningLevel() != kIOPSLowBatteryWarningNone {
            return "macOS low-battery warning is active — charge the Mac before using Lid Closed."
        }
        return nil
    }

    /// Returns the internal battery charge percentage (0…100), or nil on desktops
    /// (Macs without an internal battery).
    nonisolated static func batteryPercent() -> Int? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef]
        else { return nil }
        for item in list {
            guard let desc = IOPSGetPowerSourceDescription(blob, item)?.takeUnretainedValue() as? [String: Any],
                  (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
                  maxCap > 0
            else { continue }
            return Int((Double(current) / Double(maxCap) * 100.0).rounded())
        }
        return nil
    }

    private func applyAssertionsAndCommit(_ newMode: Mode, persist: Bool) {
        lastError = nil
        let wanted = Set(newMode.assertionTypes)

        // Release assertions no longer needed (for `.system`, releases everything).
        for (type, id) in assertions where !wanted.contains(type) {
            IOPMAssertionRelease(id)
            assertions[type] = nil
        }

        // Acquire missing assertions (no timeout); roll back newly added ones on failure.
        var added: [String] = []
        for type in wanted where assertions[type] == nil {
            var id: IOPMAssertionID = 0
            let result = IOPMAssertionCreateWithName(
                type as CFString,
                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                "Backlit: keep awake" as CFString,
                &id
            )
            if result == kIOReturnSuccess {
                assertions[type] = id
                added.append(type)
            } else {
                for addedType in added {
                    if let addedID = assertions.removeValue(forKey: addedType) {
                        IOPMAssertionRelease(addedID)
                    }
                }
                lastError = "Could not keep the Mac awake (error \(result))"
                return
            }
        }

        mode = newMode
        if persist {
            UserDefaults.standard.set(newMode.rawValue, forKey: Self.modeKey)
        }
    }

    private func releaseAllAssertions() {
        for (_, id) in assertions {
            IOPMAssertionRelease(id)
        }
        assertions.removeAll()
    }

    /// Non-blocking launch cleanup when a previous session crashed with `disablesleep 1`.
    private func releaseDisableSleepAsyncIfOwned() {
        guard ownsDisableSleep else { return }
        guard Self.isSleepDisabled() else {
            ownsDisableSleep = false
            return
        }
        isBusy = true
        Task {
            let err = await Self.applyPmsetDisableSleepAsync(false)
            isBusy = false
            hasStoredPermission = FileManager.default.fileExists(atPath: Self.sudoersPath)
            if let err {
                lastError = "Previous session left sleep disabled: \(err)"
            } else {
                ownsDisableSleep = false
                systemSleepDisabledExternally = false
            }
        }
    }

    /// Blocking quit cleanup: turns `disablesleep` off if Backlit turned it on.
    /// Uses `sudo -n` first so quitting is instant and never prompts once authorized.
    private func releaseDisableSleepBlocking() -> String? {
        guard ownsDisableSleep else { return nil }
        if Self.isSleepDisabled() {
            if let err = Self.applyPmsetDisableSleepBlocking(false) {
                return err
            }
        }
        ownsDisableSleep = false
        return nil
    }

    /// `pmset -g` reports "SleepDisabled 1" while `disablesleep` is active.
    nonisolated static func isSleepDisabled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        process.arguments = ["-g"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let output = String(decoding: data, as: UTF8.self)
        return output.split(separator: "\n").contains {
            let parts = $0.split(whereSeparator: \.isWhitespace)
            return parts.count >= 2 && parts[0] == "SleepDisabled" && parts[1] == "1"
        }
    }

    // MARK: - Privileged `pmset` (passwordless `sudo -n` + one-time sudoers install)

    /// Attempts `/usr/bin/sudo -n /usr/bin/pmset -a disablesleep <0|1>` without prompting.
    /// Returns true on success.
    private nonisolated static func runPasswordlessPmset(_ disabled: Bool) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
        process.arguments = ["-n", "/usr/bin/pmset", "-a", "disablesleep", disabled ? "1" : "0"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }

    /// Async wrapper: tries passwordless `sudo -n` first; if not yet authorized, prompts
    /// once via `/usr/bin/osascript` to validate & install `/private/etc/sudoers.d/backlit_pmset`
    /// and run `pmset` in the same step.
    private static func applyPmsetDisableSleepAsync(_ disabled: Bool) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: applyPmsetDisableSleepBlocking(disabled))
            }
        }
    }

    private nonisolated static func applyPmsetDisableSleepBlocking(_ disabled: Bool) -> String? {
        if runPasswordlessPmset(disabled) {
            return nil
        }

        let flag = disabled ? "1" : "0"
        // Stage the narrowly-scoped sudoers rule in a private (0700) temp dir,
        // validate with `visudo -cf` as root before installing, then run `pmset`.
        let stagingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fd-sudoers-\(UUID().uuidString)", isDirectory: true)
        let tmpFile = stagingDir.appendingPathComponent("backlit_pmset")
        var command = "/usr/bin/pmset -a disablesleep \(flag)"

        do {
            try FileManager.default.createDirectory(
                at: stagingDir, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700])
            try Data(sudoersContent.utf8).write(to: tmpFile, options: .atomic)
            let p = tmpFile.path
            command =
                "/usr/sbin/visudo -cf '\(p)' && " +
                "/usr/sbin/chown root:wheel '\(p)' && " +
                "/bin/chmod 0440 '\(p)' && " +
                "/bin/mv -f '\(p)' '\(sudoersPath)' && " +
                "/usr/bin/pmset -a disablesleep \(flag)"
        } catch {
            // If staging fails, still run pmset directly.
        }
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        return runOsascriptPrivileged(command)
    }

    /// Synchronous `/usr/bin/osascript` via `Process` (not in-process `NSAppleScript`)
    /// so it works cleanly under Hardened Runtime without AppleEvents entitlements.
    private nonisolated static func runOsascriptPrivileged(_ command: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", "do shell script \"\(command)\" with administrator privileges"]
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        do {
            try process.run()
        } catch {
            return "Could not start osascript: \(error.localizedDescription)"
        }
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus == 0 { return nil }
        let msg = String(decoding: errData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return msg.localizedCaseInsensitiveContains("cancel") || msg.contains("-128")
            ? "Password prompt cancelled"
            : "pmset failed: \(msg.isEmpty ? "exit \(process.terminationStatus)" : msg)"
    }
}
