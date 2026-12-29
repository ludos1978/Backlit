import Foundation
import CoreGraphics

/// Display presets of Apple panels (System Settings → Displays → Preset), via the
/// private SkyLight preset API (loaded with dlsym, approved by the maintainer).
///
/// Used only by XDR Brightness: an SDR-limited preset such as "Apple Display
/// (P3-500 nits)" caps the peak at SDR white, so there is no headroom to unlock.
/// While XDR is on, such a preset is switched to the panel's XDR preset ("Apple XDR
/// Display (P3-1600 nits)"); the user's preset is restored when XDR turns off, on
/// quit, and at the next launch after a crash (`fd.xdr.replacedPresets`).
@MainActor
final class DisplayPresetService: @unchecked Sendable {
    static let shared = DisplayPresetService()

    private typealias CountFn = @convention(c) (CGDirectDisplayID) -> Int32
    private typealias CopyFn = @convention(c) (CGDirectDisplayID, Int32) -> Unmanaged<CFDictionary>?
    private typealias SetIndexFn = @convention(c) (CGDirectDisplayID, Int32) -> Int32

    private static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func sym<T>(_ name: String, _: T.Type) -> T? {
        guard let skyLight, let p = dlsym(skyLight, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
    private static let getCount = sym("SLSDisplayGetPresetCount", CountFn.self)
    private static let copyPreset = sym("SLSDisplayCopyPreset", CopyFn.self)
    private static let getActive = sym("SLSDisplayGetActivePresetIndex", CountFn.self)
    private static let setActive = sym("SLSDisplaySetActivePresetIndex", SetIndexFn.self)

    /// Presets whose potential headroom reaches this are XDR presets (they report 16).
    private static let xdrPotentialHeadroom = 8.0
    private static let replacedKey = "fd.xdr.replacedPresets"

    /// displayID → the user's preset index Backlit replaced (persisted for crash recovery).
    private var replaced: [CGDirectDisplayID: Int32] = [:] {
        didSet {
            let stored = Dictionary(uniqueKeysWithValues: replaced.map { (String($0.key), Int($0.value)) })
            UserDefaults.standard.set(stored, forKey: Self.replacedKey)
        }
    }

    private init() {}

    private var isAvailable: Bool {
        Self.getCount != nil && Self.copyPreset != nil && Self.getActive != nil && Self.setActive != nil
    }

    private func preset(_ displayID: CGDirectDisplayID, _ index: Int32) -> [String: Any]? {
        Self.copyPreset?(displayID, index)?.takeRetainedValue() as? [String: Any]
    }

    private func potential(_ preset: [String: Any]) -> Double {
        (preset["PresetHostMaxPotentialEDRHeadroom"] as? NSNumber)?.doubleValue ?? 0
    }

    /// Name of the active preset, for display.
    func activePresetName(_ displayID: CGDirectDisplayID) -> String? {
        guard isAvailable, let active = Self.getActive?(displayID), active >= 0 else { return nil }
        return preset(displayID, active)?["PresetName"] as? String
    }

    /// True if this panel exposes at least one XDR preset (potential headroom ≥ 8).
    /// Lets XDR stay available even while the user has a reference SDR preset active
    /// (e.g. sRGB / Photography, which report potential EDR = 1).
    func hasXDRPreset(_ displayID: CGDirectDisplayID) -> Bool {
        guard isAvailable, let count = Self.getCount?(displayID), count > 0 else { return false }
        for i in 0..<count {
            if let p = preset(displayID, i), potential(p) >= Self.xdrPotentialHeadroom {
                return true
            }
        }
        return false
    }

    /// If the active preset caps HDR at SDR white, switch to the panel's XDR preset
    /// and remember the old one. Returns true when it switched.
    @discardableResult
    func switchToXDRPresetIfLimited(_ displayID: CGDirectDisplayID) -> Bool {
        guard isAvailable, replaced[displayID] == nil,
              let count = Self.getCount?(displayID), count > 0,
              let active = Self.getActive?(displayID), active >= 0,
              let current = preset(displayID, active),
              potential(current) < Self.xdrPotentialHeadroom else { return false }

        // The XDR preset: the one with the highest potential headroom.
        var best: (index: Int32, potential: Double)?
        for i in 0..<count {
            guard let p = preset(displayID, i) else { continue }
            let value = potential(p)
            if value >= Self.xdrPotentialHeadroom, value > (best?.potential ?? 0) { best = (i, value) }
        }
        guard let best, Self.setActive?(displayID, best.index) == 0 else { return false }
        replaced[displayID] = active
        debugLog("[DisplayPreset] \(displayID): \(current["PresetName"] ?? "?") → index \(best.index) for XDR")
        return true
    }

    /// Restores the preset replaced for XDR on one display (or all).
    func restore(_ displayID: CGDirectDisplayID? = nil) {
        for (id, index) in replaced where displayID == nil || id == displayID {
            _ = Self.setActive?(id, index)
            replaced[id] = nil
        }
    }

    /// Launch: a session crashed while a preset was replaced — put the user's back.
    func restoreAfterUncleanExit() {
        guard let stored = UserDefaults.standard.dictionary(forKey: Self.replacedKey) as? [String: Int],
              !stored.isEmpty else { return }
        for (key, index) in stored {
            guard let id = CGDirectDisplayID(key) else { continue }
            _ = Self.setActive?(id, Int32(index))
        }
        UserDefaults.standard.removeObject(forKey: Self.replacedKey)
    }
}
