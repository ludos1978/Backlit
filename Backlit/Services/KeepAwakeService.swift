import Foundation
import AppKit
import IOKit.pwr_mgt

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
///   display can dim or sleep normally while the Mac stays active). On Apple
///   Silicon, IOPM assertions alone (`caffeinate -s` / `PreventSystemSleep`)
///   cannot override lid-closed sleep.
///
/// The chosen mode is remembered (`fd.keepAwake.mode`) and restored at launch.
/// `disablesleep` is a system-wide setting that survives Backlit, so Backlit tracks
/// whether it turned it on (`fd.keepAwake.sleepDisabledByBacklit`) and undoes it
/// on switch, quit, and crash recovery.
@MainActor
final class KeepAwakeService: ObservableObject, @unchecked Sendable {
    static let shared = KeepAwakeService()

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
            case .closedLid: return "Keeps the Mac active even with the screen off or lid closed (displays can still dim/sleep; uses pmset disablesleep)"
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
    /// Last failure (e.g. password prompt cancelled), shown under the picker.
    @Published private(set) var lastError: String?
    /// True while the administrator password prompt is open (the picker is disabled).
    @Published private(set) var isBusy = false
    /// True when `.closedLid` is active using a `SleepDisabled 1` that was already
    /// enabled outside Backlit (so quitting Backlit won't prompt unexpectedly).
    @Published private(set) var externalSleepDisabled = false
    /// True when macOS currently has `SleepDisabled 1` active while not in `.closedLid`.
    @Published private(set) var systemSleepDisabledExternally = false

    private var assertions: [String: IOPMAssertionID] = [:]
    private var wakeObserver: NSObjectProtocol?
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

    /// Switches mode. Changes that need `pmset` run `/usr/bin/osascript` in a
    /// separate process so the menu stays responsive while the password prompt is open.
    func setMode(_ newMode: Mode) {
        guard newMode != mode, !isBusy else { return }
        lastError = nil

        let sleepAlreadyDisabled = Self.isSleepDisabled()
        let command: String?
        let expectedSleepDisabled: Bool

        switch newMode {
        case .closedLid:
            // Ensure SleepDisabled is 1 so the Mac stays awake with the lid closed.
            command = sleepAlreadyDisabled ? nil : "pmset -a disablesleep 1"
            expectedSleepDisabled = true
        case .system:
            // System MUST be a real non-keep-awake mode: clear SleepDisabled if it is on.
            command = sleepAlreadyDisabled ? "pmset -a disablesleep 0" : nil
            expectedSleepDisabled = false
        case .displays:
            // Leaving Lid Closed (or owned disablesleep): re-enable lid-closed sleep so
            // Screens mode only prevents idle display/system sleep.
            let shouldClear = sleepAlreadyDisabled && (mode == .closedLid || ownsDisableSleep)
            command = shouldClear ? "pmset -a disablesleep 0" : nil
            expectedSleepDisabled = false
        }

        guard let command else {
            if newMode == .closedLid {
                externalSleepDisabled = sleepAlreadyDisabled && !ownsDisableSleep
                systemSleepDisabledExternally = false
            } else {
                if mode == .closedLid { ownsDisableSleep = false }
                externalSleepDisabled = false
                systemSleepDisabledExternally = sleepAlreadyDisabled && !ownsDisableSleep
            }
            applyAssertionsAndCommit(newMode, persist: true)
            return
        }

        isBusy = true
        Task {
            let err = await Self.runPrivilegedAsync(command)
            let actualDisabled = await Task.detached(priority: .userInitiated) { Self.isSleepDisabled() }.value
            isBusy = false
            if let err {
                lastError = err
                return
            }
            guard actualDisabled == expectedSleepDisabled else {
                lastError = expectedSleepDisabled
                    ? "macOS did not enable closed-lid sleep override (SleepDisabled is still 0)"
                    : "macOS did not re-enable normal sleep (SleepDisabled is still 1)"
                return
            }
            ownsDisableSleep = (newMode == .closedLid)
            externalSleepDisabled = false
            systemSleepDisabledExternally = false
            applyAssertionsAndCommit(newMode, persist: true)
        }
    }

    /// Re-checks `pmset -g` off the main thread so the UI notices external
    /// `SleepDisabled 1` changes (e.g. from Terminal or another tool).
    func refreshExternalSleepState() {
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
            let err = await Self.runPrivilegedAsync("pmset -a disablesleep 0")
            let stillDisabled = await Task.detached(priority: .userInitiated) { Self.isSleepDisabled() }.value
            isBusy = false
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

    /// Launch: restores the remembered mode. Cleans up a `disablesleep` left on by
    /// a crashed session unless `.closedLid` is still wanted (then it is kept).
    func restoreAtLaunch() {
        let saved = Mode(rawValue: UserDefaults.standard.string(forKey: Self.modeKey) ?? "") ?? .system
        switch saved {
        case .system:
            releaseAllAssertions()
            releaseDisableSleepAsyncIfOwned()
        case .displays:
            releaseDisableSleepAsyncIfOwned()
            applyAssertionsAndCommit(.displays, persist: false)
        case .closedLid:
            if Self.isSleepDisabled() {
                externalSleepDisabled = !ownsDisableSleep
                systemSleepDisabledExternally = false
                applyAssertionsAndCommit(.closedLid, persist: false)
            } else {
                setMode(.closedLid)
            }
        }
        refreshExternalSleepState()
    }

    /// Quit: release all power assertions and undo `disablesleep` if Backlit turned it on.
    /// The remembered mode stays saved for the next launch.
    func restoreSystemDefault() {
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
            let err = await Self.runPrivilegedAsync("pmset -a disablesleep 0")
            isBusy = false
            if let err {
                lastError = "Previous session left sleep disabled: \(err)"
            } else {
                ownsDisableSleep = false
                systemSleepDisabledExternally = false
            }
        }
    }

    /// Blocking quit cleanup: turns `disablesleep` off if Backlit turned it on.
    private func releaseDisableSleepBlocking() -> String? {
        guard ownsDisableSleep else { return nil }
        if Self.isSleepDisabled(), let err = Self.runPrivilegedBlocking("pmset -a disablesleep 0") {
            return err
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

    /// Runs a fixed `pmset` command with administrator privileges in a child `osascript`
    /// process so the menu stays responsive while the password dialog is open.
    private static func runPrivilegedAsync(_ command: String) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: runPrivilegedBlocking(command))
            }
        }
    }

    /// Synchronous `/usr/bin/osascript` via `Process` (not in-process `NSAppleScript`)
    /// so it works cleanly under Hardened Runtime without AppleEvents entitlements.
    private nonisolated static func runPrivilegedBlocking(_ command: String) -> String? {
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
