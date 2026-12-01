import Combine
import Foundation
import MacdowsCore

/// adr/0026 lane L4 (§5.1, S1; owner ruling P-9): the App's one clipboard preference -- "Share
/// copied text between this Mac and the remote session", one `UserDefaults` key, ON by default,
/// global (not per host) -- and what it means for the next connection: on is `bidirectional`,
/// off is `off`
/// (MacdowsCore's `forUserSetting(enabled:)`, the one statement of that mapping).
///
/// Shaped like `AudioPlaybackPreferences`, and kept out of `App/UI/Settings/` for the same reason:
/// the Settings files keep no settings and touch no persistence API (`SettingsWindowTests` pins
/// that); the General page renders this object and calls its setter.
///
/// `AppDelegate` reads it at every session start and again in the reconnect hook, so a change
/// applies at the next connection -- a reconnect included -- and a connected session keeps the
/// mode it connected with (no switch mid-session; the page's note says so).
@MainActor
final class ClipboardPreferences: ObservableObject {
    /// The one key. A defaults domain without it reads as the default.
    nonisolated static let shareClipboardKey = "clipboard.shareWithRemote"
    /// P-9 / §5.1: on.
    nonisolated static let shareClipboardDefault = true

    /// The App's instance, on the standard defaults.
    static let shared = ClipboardPreferences()

    /// What every session is given as its clipboard byte limit: MacdowsCore's
    /// `ClipboardLimits.defaultMaxBytes`, the one place the number lives (CRSession.h).
    nonisolated static let sessionByteLimit = UInt(ClipboardLimits.defaultMaxBytes)

    @Published private(set) var shareClipboard: Bool

    private let defaults: UserDefaults

    /// Tests pass their own suite.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        shareClipboard = Self.storedValue(in: defaults)
    }

    /// The Settings checkbox.
    func setShareClipboard(_ on: Bool) {
        shareClipboard = on
        defaults.set(on, forKey: Self.shareClipboardKey)
    }

    /// The pure logic's mode for the next connection.
    var policyMode: ClipboardMode { Self.policyMode(shareClipboard: shareClipboard) }

    /// The bridge's mode for the next connection: the same number as `policyMode`.
    var sessionMode: CRClipboardMode { Self.sessionMode(for: policyMode) }

    /// On -> `.bidirectional`, off -> `.off`, through MacdowsCore's one mapping.
    nonisolated static func policyMode(shareClipboard: Bool) -> ClipboardMode {
        ClipboardMode.forUserSetting(enabled: shareClipboard)
    }

    /// The bridge value with the same number. The App never hands a session `.unmanaged`: that
    /// value is the bridge's default, so a mode that maps to it, or to no bridge value at all, is
    /// handed over as `.off`. The tools under `Tools/` leave the default in place; only
    /// window-smoke can change it, and only when its `WINDOW_SMOKE_CLIPBOARD` knob is set (see
    /// `Tools/window-smoke/LabChannelKnobs.swift`).
    nonisolated static func sessionMode(for mode: ClipboardMode) -> CRClipboardMode {
        guard let bridge = CRClipboardMode(rawValue: mode.rawValue), bridge != .unmanaged else { return .off }
        return bridge
    }

    /// The key absent -> the default; present -> `UserDefaults`' own Boolean reading of it.
    nonisolated static func storedValue(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: shareClipboardKey) == nil ? shareClipboardDefault : defaults.bool(forKey: shareClipboardKey)
    }
}
