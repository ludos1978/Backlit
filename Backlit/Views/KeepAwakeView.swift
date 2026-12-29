import SwiftUI

/// Keep-awake mode picker: System (default) / Screens / Lid Closed.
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
                HintRow(text: "Waiting for the administrator password…", systemImage: "lock.fill", color: .secondary)
            } else if let error = service.lastError {
                HintRow(text: error, systemImage: "exclamationmark.triangle.fill", color: .red)
            } else if service.mode == .closedLid && service.externalSleepDisabled {
                HintRow(text: "Sleep was already disabled outside Backlit — staying awake with lid closed (Backlit will leave that setting alone on quit).")
            } else if service.mode != .closedLid && service.systemSleepDisabledExternally {
                HintRow(text: "macOS sleep is currently disabled outside Backlit — click here to re-enable normal sleep.",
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
