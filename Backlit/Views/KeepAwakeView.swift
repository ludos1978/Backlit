import SwiftUI

/// Keep-awake mode picker: System (normal sleep) / Screens (no timeout) / Lid Closed.
struct KeepAwakeView: View {
    @ObservedObject private var service = KeepAwakeService.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PickerSettingRow(icon: service.mode == .system ? "moon.zzz.fill" : "cup.and.saucer.fill",
                             label: "Keep Awake",
                             selection: Binding(get: { service.mode }, set: { service.setMode($0) }),
                             options: KeepAwakeService.Mode.allCases, title: \.title,
                             accent: service.mode == .system ? .secondary : .brown,
                             help: service.mode.help)
                .disabled(service.isBusy)
            if service.isBusy {
                HintRow(text: service.hasStoredPermission
                        ? "Updating sleep setting…"
                        : "Waiting for one-time administrator password (saved for future switches)…",
                        systemImage: "lock.fill", color: .secondary)
            } else if let error = service.lastError {
                HintRow(text: error, systemImage: "exclamationmark.triangle.fill", color: .red)
            } else if let warning = service.lowBatteryWarning {
                HintRow(text: warning, systemImage: "battery.25percent", color: .red) {
                    service.setMode(.system)
                }
            } else if service.mode == .closedLid && service.externalSleepDisabled {
                HintRow(text: "Mac stays active with screen off or lid closed — displays can still dim/sleep (SleepDisabled was already on outside Backlit; switching to System restores normal sleep).")
            } else if service.mode != .closedLid && service.systemSleepDisabledExternally {
                HintRow(text: "macOS SleepDisabled is currently ON (set outside Backlit) — click here to restore normal sleep.",
                        systemImage: "exclamationmark.triangle.fill", color: .orange) {
                    service.enableSystemSleep()
                }
            } else if service.mode != .system {
                HintRow(text: service.mode.help)
            }
        }
        .onAppear { service.refreshExternalSleepState() }
    }
}
