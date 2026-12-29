import AppKit
import CoreGraphics
import Metal
import MetalKit

/// Unlocks the extended (XDR) brightness range of Apple XDR panels for normal SDR
/// content. The technique itself is public knowledge (popularized by BrightIntosh);
/// this is an independent implementation with its own calibration:
///
///  1. A 1×1 pt invisible overlay window per display renders a single EDR pixel
///     (extended-linear-sRGB white > 1.0) through Metal. Its presence makes macOS
///     engage HDR headroom, observable via
///     `NSScreen.maximumExtendedDynamicRangeColorComponentValue` rising above ~1.05.
///  2. Once headroom is engaged, the display's gamma table is scaled by a factor
///     > 1.0 (via GammaService, the sole gamma-table writer) so ordinary SDR white
///     lands in the extended range and the panel drives its full brightness.
///
/// The gain is the same at every backlight level and never exceeds the headroom
/// macOS currently grants, so macOS keeps thermal and battery control and can always
/// dial the effect back. An SDR-limited display preset is swapped for the XDR preset
/// while XDR is on (DisplayPresetService).
@MainActor
final class XDRBrightnessService: ObservableObject, @unchecked Sendable {
    static let shared = XDRBrightnessService()

    /// Headroom value above which the extended range counts as engaged.
    private static let engagedThreshold = 1.05
    /// Maximum extra gain, as a fraction of SDR white (scaled by `level`).
    /// 0.6 → SDR white is driven to 1.6× (BrightIntosh uses 0.59).
    private static let maxExtraGain = 0.6
    /// Time the trigger gets to engage the extended range before a reason is shown.
    private static let settleSeconds: TimeInterval = 3

    @Published var isEnabled: Bool = false {
        didSet {
            guard oldValue != isEnabled else { return }
            UserDefaults.standard.set(isEnabled, forKey: Keys.enabled)
            isEnabled ? start() : stop()
        }
    }

    /// Boost strength 0…1 (fraction of the panel's available extra range).
    @Published var level: Double = 1.0 {
        didSet {
            UserDefaults.standard.set(level, forKey: Keys.level)
            if isEnabled && !isStarting { updateBoosts() }
        }
    }

    /// Contrast 0…1: how much the boost goes to highlights rather than shadows
    /// (0 = flat linear scaling, higher = shadows stay at SDR while highlights lift).
    @Published var contrast: Double = 0.5 {
        didSet {
            UserDefaults.standard.set(contrast, forKey: Keys.contrast)
            GammaService.shared.setXDRContrast(contrast)
            if isEnabled && !isStarting { reapplyBoosts() }
        }
    }

    /// Rewrites the gamma tables with the current boost (after a curve change).
    private func reapplyBoosts() {
        for (displayID, factor) in appliedBoosts where factor > 1.0 {
            GammaService.shared.setXDRBoost(factor, for: displayID)
        }
    }

    /// Current EDR headroom of the first boosted display (diagnostic, drives UI).
    @Published private(set) var currentHeadroom: Double = 1.0
    /// Why the boost has no effect right now (macOS grants no extra range), or nil.
    @Published private(set) var unavailableReason: String?
    /// The display preset caps HDR at SDR white (e.g. "Apple Display (P3-500 nits)");
    /// only choosing an XDR preset in Displays settings helps.
    @Published private(set) var presetLimitsHeadroom = false
    /// XDR presets report a potential headroom of 16; SDR-limited presets about 5.
    private static let xdrPresetPotentialEDR = 8.0
    private var startedAt: Date?
    private var isStarting = false

    private enum Keys {
        static let enabled = "fd.xdr.enabled"
        static let level   = "fd.xdr.level"
        static let contrast = "fd.xdr.contrast"
    }

    private var overlays: [CGDirectDisplayID: EDRTriggerWindow] = [:]
    private var appliedBoosts: [CGDirectDisplayID: Double] = [:]
    private var pollTimer: Timer?
    private var screenObserver: NSObjectProtocol?
    private var wakeObserver: NSObjectProtocol?

    private init() {}

    /// Pushes the current XDR state onto the undo stack (⌘Z).
    func pushUndoSnapshot() {
        let wasEnabled = isEnabled
        let previousLevel = level
        let previousContrast = contrast
        UndoService.shared.push {
            Task { @MainActor in
                let service = XDRBrightnessService.shared
                service.level = previousLevel
                service.contrast = previousContrast
                service.isEnabled = wasEnabled
            }
        }
    }

    /// Restores the persisted XDR boost level (not the on/off state — launch never
    /// turns XDR on). Called once at app launch.
    func restoreSavedLevel() {
        if UserDefaults.standard.object(forKey: Keys.level) != nil {
            level = UserDefaults.standard.double(forKey: Keys.level)
        }
        if UserDefaults.standard.object(forKey: Keys.contrast) != nil {
            contrast = UserDefaults.standard.double(forKey: Keys.contrast)
        }
        GammaService.shared.setXDRContrast(contrast)
    }

    // MARK: - Eligibility

    /// Screens whose panel can exceed SDR (Liquid Retina XDR built-ins, Apple XDR
    /// externals, and other genuinely HDR-capable displays — including when currently
    /// set to an SDR reference preset whose potential EDR is 1).
    var eligibleScreens: [NSScreen] {
        NSScreen.screens.filter {
            $0.maximumPotentialExtendedDynamicRangeColorComponentValue >= 2.0
                || DisplayPresetService.shared.hasXDRPreset($0.displayID)
        }
    }

    var hasEligibleDisplays: Bool { !eligibleScreens.isEmpty }

    // MARK: - Lifecycle

    /// Called on app quit to tear down overlays and restore display presets cleanly.
    func stopForTermination() {
        if isEnabled {
            stop()
        } else {
            DisplayPresetService.shared.restore()
        }
    }

    private func start() {
        isStarting = true
        // Enabling with a near-zero level (left over from dragging the quick
        // slider to the bottom) would visibly do nothing — default to full boost.
        if level < 0.05 { level = 1.0 }
        GammaService.shared.setXDRContrast(contrast)
        startedAt = Date()
        // An SDR-limited preset ("Apple Display (P3-500 nits)") leaves no headroom:
        // switch to the XDR preset while XDR is on (restored in stop()).
        for screen in eligibleScreens { DisplayPresetService.shared.switchToXDRPresetIfLimited(screen.displayID) }
        rebuildOverlays()
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { _ in
            Task { @MainActor in
                XDRBrightnessService.shared.updateBoosts()
            }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                guard XDRBrightnessService.shared.isEnabled else { return }
                XDRBrightnessService.shared.rebuildOverlays()
                XDRBrightnessService.shared.updateBoosts()
            }
        }
        // WindowServer resets the gamma table on wake, and GammaService's wake
        // reapply is a no-op when no image adjustment is saved — the boost must
        // re-assert itself (project rule: gamma-writing services reapply on wake).
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in
                let service = XDRBrightnessService.shared
                guard service.isEnabled else { return }
                // Give WindowServer time to stabilize, then re-check enabled state
                // and force a rewrite by dropping the applied-factor cache.
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard service.isEnabled else { return }
                service.appliedBoosts.removeAll()
                service.rebuildOverlays()
                service.updateBoosts()
            }
        }
        isStarting = false
        updateBoosts()
    }

    private func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        if let obs = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            wakeObserver = nil
        }
        for (_, window) in overlays { window.tearDown() }
        overlays.removeAll()
        for (displayID, _) in appliedBoosts {
            GammaService.shared.setXDRBoost(nil, for: displayID)
        }
        appliedBoosts.removeAll()
        DisplayPresetService.shared.restore()
        currentHeadroom = 1.0
        unavailableReason = nil
        presetLimitsHeadroom = false
        startedAt = nil
    }

    /// Creates trigger overlays for all eligible screens and removes stale ones.
    private func rebuildOverlays() {
        let screens = eligibleScreens
        let wantedIDs = Set(screens.map(\.displayID))

        for (displayID, window) in overlays where !wantedIDs.contains(displayID) {
            window.tearDown()
            overlays.removeValue(forKey: displayID)
            if appliedBoosts.removeValue(forKey: displayID) != nil {
                GammaService.shared.setXDRBoost(nil, for: displayID)
            }
            DisplayPresetService.shared.restore(displayID)
        }
        for screen in screens {
            let displayID = screen.displayID
            guard displayID != 0 else { continue }
            DisplayPresetService.shared.switchToXDRPresetIfLimited(displayID)
            if let existing = overlays[displayID] {
                existing.pin(to: screen)
            } else {
                overlays[displayID] = EDRTriggerWindow(screen: screen)
            }
        }
    }

    // MARK: - Boost computation

    /// Re-reads each screen's headroom and pushes the resulting gamma factor to
    /// GammaService. Factors only change materially with backlight adjustments,
    /// so tiny fluctuations are ignored to avoid needless table rewrites.
    private func updateBoosts() {
        var headroomForUI = 1.0
        for screen in eligibleScreens {
            let displayID = screen.displayID
            guard displayID != 0, let overlay = overlays[displayID] else { continue }
            // Keep the trigger on top (Spaces, full-screen apps, window reordering).
            if !overlay.isVisible || !overlay.occlusionState.contains(.visible) { overlay.pin(to: screen) }

            let headroom = Double(screen.maximumExtendedDynamicRangeColorComponentValue)
            headroomForUI = max(headroomForUI, headroom)

            let factor: Double
            if headroom > Self.engagedThreshold && level > 0 {
                factor = boostFactor(headroom: headroom)
            } else {
                factor = 1.0
            }

            let previous = appliedBoosts[displayID] ?? 1.0
            if abs(factor - previous) > 0.01 {
                appliedBoosts[displayID] = factor
                GammaService.shared.setXDRBoost(factor > 1.0 ? factor : nil, for: displayID)
            } else {
                // macOS resets the gamma table on preset/profile changes; put the boost back.
                GammaService.shared.reassertXDRBoostIfReset(for: displayID)
            }
        }
        currentHeadroom = headroomForUI
        presetLimitsHeadroom = eligibleScreens.contains {
            Double($0.maximumPotentialExtendedDynamicRangeColorComponentValue) < Self.xdrPresetPotentialEDR
        }
        unavailableReason = headroomForUI > Self.engagedThreshold ? nil : noHeadroomReason()
    }

    /// The trigger engages within ~2 s when macOS has range to give. If it still
    /// hasn't, say why. Wait for the settle period first so an automatic preset
    /// switch (P3-500 nits → P3-1600 nits) has time to propagate to NSScreen.
    private func noHeadroomReason() -> String? {
        guard let startedAt, Date().timeIntervalSince(startedAt) > Self.settleSeconds else { return nil }
        if presetLimitsHeadroom {
            // Only reached if switching the preset automatically failed.
            return "The display preset caps brightness at normal white (e.g. “Apple Display (P3-500 nits)”). Choose “Apple XDR Display (P3-1600 nits)” in Displays settings — click here."
        }
        if ProcessInfo.processInfo.isLowPowerModeEnabled {
            return "macOS grants no extra brightness in Low Power Mode."
        }
        return "macOS grants no extra brightness right now (e.g. while the Mac is hot). It returns on its own."
    }

    func openDisplaySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Displays-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Boost factor: the same gain at every backlight level (as BrightIntosh does).
    /// Dimming the backlight raises the granted headroom, so the boosted image keeps
    /// fitting and dimming still works — an earlier version tapered the gain to 1.0
    /// as the backlight dimmed, which looked like XDR switching itself off below
    /// ~50 % brightness. `level` scales the gain.
    private func boostFactor(headroom: Double) -> Double {
        let factor = 1.0 + Self.maxExtraGain * min(max(level, 0.0), 1.0)
        // Never boost beyond the currently *granted* headroom: a factor above it
        // hard-clips the top of the curve (bright grays merge into white), e.g.
        // in Low Power Mode or under thermal limits.
        return min(factor, max(1.0, headroom * 0.95))
    }
}

// MARK: - EDR Trigger Window

/// Borderless, click-through 1×1 pt window pinned to a screen's top-left corner.
/// Its Metal view keeps a single EDR-white pixel on screen, which is what makes
/// macOS engage the panel's extended dynamic range.
private final class EDRTriggerWindow: NSWindow {
    init(screen: NSScreen) {
        super.init(
            contentRect: NSRect(x: screen.frame.minX, y: screen.frame.maxY - 1, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        ignoresMouseEvents = true
        hidesOnDeactivate = false
        animationBehavior = .none
        // Above everything, including full-screen games that capture the display at
        // the shielding level: if the trigger is covered or hidden, macOS drops the
        // headroom and the boost silently switches off.
        level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
        canHide = false
        // Present on every Space and next to native full-screen apps.
        collectionBehavior = [.stationary, .canJoinAllSpaces, .ignoresCycle,
                              .canJoinAllApplications, .fullScreenAuxiliary]
        contentView = EDRTriggerView()
        orderFrontRegardless()
    }

    /// Repositions the trigger pixel to the screen's top-left corner.
    func pin(to screen: NSScreen) {
        setFrameOrigin(NSPoint(x: screen.frame.minX, y: screen.frame.maxY - 1))
        orderFrontRegardless()
    }

    /// Pauses the MTKView's display link and hides the window cleanly.
    func tearDown() {
        (contentView as? MTKView)?.isPaused = true
        orderOut(nil)
    }
}

/// MTKView that clears to extended-range white at a few frames per second.
/// No shaders are needed — the clear color itself is the EDR content.
private final class EDRTriggerView: MTKView, MTKViewDelegate {
    private var commandQueue: MTLCommandQueue?

    init() {
        let device = MTLCreateSystemDefaultDevice()
        super.init(frame: NSRect(x: 0, y: 0, width: 1, height: 1), device: device)
        commandQueue = device?.makeCommandQueue()
        delegate = self
        colorPixelFormat = .rgba16Float
        colorspace = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        preferredFramesPerSecond = 4
        autoResizeDrawable = false
        drawableSize = CGSize(width: 1, height: 1)
        // Color > 1.0 engages the extended range even at near-zero alpha
        // (verified: headroom rises within ~1.5 s at alpha 0.01), which makes the
        // 1×1 trigger pixel genuinely invisible — including over dark menu bars
        // and full-screen video. Requesting 2.0 keeps headroom well above our
        // 1.6× max boost.
        clearColor = MTLClearColorMake(2.0, 2.0, 2.0, 0.01)
        if let metalLayer = layer as? CAMetalLayer {
            metalLayer.wantsExtendedDynamicRangeContent = true
            metalLayer.pixelFormat = .rgba16Float
            metalLayer.isOpaque = false
        }
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let descriptor = view.currentRenderPassDescriptor,
              let drawable = view.currentDrawable,
              let commandBuffer = commandQueue?.makeCommandBuffer(),
              let encoder = commandBuffer.makeRenderCommandEncoder(descriptor: descriptor)
        else { return }
        encoder.endEncoding()
        commandBuffer.present(drawable)
        commandBuffer.commit()
    }
}
