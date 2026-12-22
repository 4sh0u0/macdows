import Foundation

/// MS-RDPERP `TS_WINDOW_STATE_ORDER` field-presence bits actually used here, verified
/// against `ThirdParty/FreeRDP/include/freerdp/window.h` and how
/// `libfreerdp/core/window.c`'s own order parser (`update_read_window_state_order`,
/// its per-field `if` branches) gates each sub-field's read on the matching bit.
private enum WindowOrderField {
    /// `WINDOW_ORDER_FIELD_OWNER` (`include/freerdp/window.h`) — gates `ownerWindowId` (adr/0008 §3).
    static let owner: UInt32 = 0x0000_0002
    static let title: UInt32 = 0x0000_0004
    static let style: UInt32 = 0x0000_0008 // gates BOTH style and extendedStyle together
    static let show: UInt32 = 0x0000_0010
    // 0x0000_0100 is WINDOW_ORDER_FIELD_WND_RECTS, which gates `numWindowRects` (+ the
    // clip-rect array) in `update_read_window_state_order` (`libfreerdp/core/window.c`) — a
    // field this probe/payload never captures. The one we *do* capture,
    // `numVisibilityRects`, is gated by WINDOW_ORDER_FIELD_VISIBILITY (0x0000_0200) in that
    // same function, a completely separate bit. Using 0x100 here was a real bug (M1 in the
    // W2 review) — it happened to never fire on any of the six phase05 samples only because
    // every WindowUpdate that ever set numVisibilityRects in those captures apparently also
    // happened to have bit 0x100 set for unrelated reasons, so the wrong-bit gate still let
    // the value through by coincidence, not because the bit was correct.
    static let visibility: UInt32 = 0x0000_0200 // numVisibilityRects (+ rect array we don't capture)
    static let size: UInt32 = 0x0000_0400 // windowWidth/windowHeight together
    static let offset: UInt32 = 0x0000_0800 // windowOffsetX/windowOffsetY together
    /// `WINDOW_ORDER_FIELD_VIS_OFFSET` (`include/freerdp/window.h`, 0x00001000) — gates
    /// `visibleOffsetX/Y` together (adr/0010 §1). Distinct from `offset` above
    /// (`WINDOW_ORDER_FIELD_WND_OFFSET`, `windowOffsetX/Y`, the window's own origin) — the
    /// two anchors agree only when the window is unoccluded (adr/0010 §0(b)).
    static let visOffset: UInt32 = 0x0000_1000
    /// `WINDOW_ORDER_FIELD_CLIENT_AREA_OFFSET` (`include/freerdp/window.h`, 0x00004000) — gates
    /// `clientOffsetX/Y` together (that bit's branch of `update_read_window_state_order`).
    static let clientAreaOffset: UInt32 = 0x0000_4000
    /// `WINDOW_ORDER_FIELD_WND_CLIENT_DELTA` (`include/freerdp/window.h`, 0x00008000) — gates
    /// `windowClientDeltaX/Y` together (that bit's branch of `update_read_window_state_order`). A
    /// SEPARATE bit from `clientAreaOffset` above: window.c reads the two pairs in two independent
    /// `if`s, so a merge that gated both on one of them would silently apply the other pair's
    /// never-written zero.
    static let wndClientDelta: UInt32 = 0x0000_8000
    // 0x0001_0000 is WINDOW_ORDER_FIELD_CLIENT_AREA_SIZE, gating `clientAreaWidth/Height` (that
    // bit's branch of `update_read_window_state_order`) — deliberately absent here and from
    // `WindowState`: the frozen-corpus census (`ClientRectCorpusPinTests`) counts that bit on 0
    // of 202 window orders, against 142 each for the two above, so the server states the client
    // rectangle's ORIGIN and never its SIZE. Named in this comment rather than left out entirely
    // so the next reader does not have to rediscover that the third bit exists and is empty.
}

/// Everything RAIL/RDPGFX order-handling needs to know about one remote window.
public struct WindowState: Sendable, Equatable {
    public var windowId: UInt32
    public var offsetX: Int32 = 0
    public var offsetY: Int32 = 0
    /// `UInt32`, not `Int32` — matches `WindowOrderPayload.windowWidth`/`windowHeight`
    /// (see that type's doc comment: FreeRDP's own parser reads these unsigned).
    public var width: UInt32 = 0
    public var height: UInt32 = 0
    public var numVisibilityRects: UInt32 = 0
    public var style: UInt32 = 0
    public var styleEx: UInt32 = 0
    public var show: UInt32 = 0
    public var title: String = ""
    /// `TS_WINDOW_STATE_ORDER.ownerWindowId` (adr/0008 §3), bit-gated on
    /// `WINDOW_ORDER_FIELD_OWNER` exactly like every other conditional sub-field below —
    /// an absent bit means "unchanged", not "no owner"; 0 is itself a legitimate owner
    /// value ("no owner"/desktop-owned) once actually observed on the wire.
    public var ownerWindowId: UInt32 = 0
    /// `TS_WINDOW_STATE_ORDER.visibleOffsetX/Y` (adr/0010 §1) — the screen-space top-left
    /// corner of this window's VISIBLE region bounding box, NOT the same anchor as
    /// `offsetX`/`offsetY` above (adr/0010 §0(b)). Meaningless until `hasSeenVisibleOffset`
    /// is `true`; bit-gated on `WindowOrderField.visOffset` exactly like every other
    /// conditional sub-field here — an order without the bit leaves both fields (and the
    /// flag) unchanged from whatever was last known, never silently reset to 0.
    public var visibleOffsetX: Int32 = 0
    public var visibleOffsetY: Int32 = 0
    /// `false` until the `VIS_OFFSET` bit has been observed at least once for this window.
    /// adr/0010 §3 rule 2's fail-open discriminator: a consumer must never assume
    /// `visibleOffset == windowOffset` just because this stays `false` — "anchor unknown"
    /// (whole-window fail-open) is the only correct reading, distinct from "anchor is
    /// (0, 0)" (a legitimate value once this is `true`).
    public var hasSeenVisibleOffset: Bool = false
    /// `TS_WINDOW_STATE_ORDER.clientOffsetX/Y` and `windowClientDeltaX/Y` — **remote px**,
    /// signed, the screen-space origin of this window's CLIENT rectangle and that rectangle's
    /// offset from the window's own origin. W3 route B step 1.
    ///
    /// MEASUREMENT ONLY: nothing reads these yet. They are carried so a 1x and a 2x recording
    /// can say what the server puts here before `WindowGeometry`'s per-style border constants
    /// are considered for replacement (survey §6.2 route B; no constant may move until then).
    ///
    /// Bit-gated on `WindowOrderField.clientAreaOffset` and `.wndClientDelta` INDEPENDENTLY,
    /// exactly as window.c reads them — an order without a bit leaves that pair unchanged from
    /// whatever was last known, never silently reset to 0, and 0 with the bit set is a real
    /// value. Like `ownerWindowId` (and unlike `visibleOffset*`) there is no `hasSeen…`
    /// discriminator: nothing consumes these, so there is no consumer that could yet need to
    /// tell "never observed" from "observed as 0". Adding one is the wiring step's job, and
    /// belongs with the consumer that needs it.
    public var clientOffsetX: Int32 = 0
    public var clientOffsetY: Int32 = 0
    public var windowClientDeltaX: Int32 = 0
    public var windowClientDeltaY: Int32 = 0
    /// Set once a `WindowIcon` or `WindowCachedIcon` order has been seen for this window.
    /// The probe log doesn't carry icon bytes, only that an icon order occurred.
    public var hasIcon: Bool = false

    init(windowId: UInt32) {
        self.windowId = windowId
    }

    /// Applies only the sub-fields flagged present in `payload.fieldFlags`.
    /// `TS_WINDOW_STATE_ORDER` is a *delta* structure — a field with its bit unset means
    /// "unchanged from this window's prior state", not "reset to empty/zero". Getting
    /// this wrong (naively overwriting the whole struct on every order) silently wipes a
    /// window's title back to "" on the next geometry-only update — confirmed against
    /// real capture data: `rail-probe.c`'s `probe_window_common` always logs a `"title"`
    /// key, but it's only ever non-empty when `WINDOW_ORDER_FIELD_TITLE` is actually set
    /// for that specific order (the C source zero-initializes `titleEsc` and only
    /// populates it inside that `if`). s1's "About Windows" window's title arrives on one
    /// `WindowUpdate`; several later updates for the same window carry no title bit and
    /// would otherwise erase it.
    mutating func merge(_ payload: WindowOrderPayload) {
        if payload.fieldFlags & WindowOrderField.owner != 0 {
            ownerWindowId = payload.ownerWindowId
        }
        if payload.fieldFlags & WindowOrderField.offset != 0 {
            offsetX = payload.windowOffsetX
            offsetY = payload.windowOffsetY
        }
        if payload.fieldFlags & WindowOrderField.visOffset != 0 {
            visibleOffsetX = payload.visibleOffsetX
            visibleOffsetY = payload.visibleOffsetY
            hasSeenVisibleOffset = true
        }
        if payload.fieldFlags & WindowOrderField.clientAreaOffset != 0 {
            clientOffsetX = payload.clientOffsetX
            clientOffsetY = payload.clientOffsetY
        }
        if payload.fieldFlags & WindowOrderField.wndClientDelta != 0 {
            windowClientDeltaX = payload.windowClientDeltaX
            windowClientDeltaY = payload.windowClientDeltaY
        }
        if payload.fieldFlags & WindowOrderField.size != 0 {
            width = payload.windowWidth
            height = payload.windowHeight
        }
        if payload.fieldFlags & WindowOrderField.visibility != 0 {
            numVisibilityRects = payload.numVisibilityRects
        }
        if payload.fieldFlags & WindowOrderField.style != 0 {
            style = payload.style
            styleEx = payload.styleEx
        }
        if payload.fieldFlags & WindowOrderField.show != 0 {
            show = payload.show
        }
        if payload.fieldFlags & WindowOrderField.title != 0 {
            title = payload.title
        }
    }
}

/// A notification-area (systray) icon. Its `windowId` is the RAIL-reported owner window —
/// which, per real capture data, is frequently a window that never receives its own
/// top-level `WindowCreate` (see `WindowModel`'s doc comment on why that's not modeled as
/// an anomaly).
public struct NotifyIconState: Sendable, Equatable, Hashable {
    public var windowId: UInt32
    public var notifyIconId: UInt32

    /// Phase 2 W6: the implicit memberwise init Swift synthesizes for a struct with no
    /// explicit `init` is only as visible as the struct's LEAST visible stored property --
    /// here that's `public`, but the synthesized init itself is still only `internal` (a
    /// Swift access-control quirk, not a visibility bug in the properties themselves), so
    /// `TrayModel`/`TrayStatusController` (a different module, the App target) couldn't
    /// construct this type as a dictionary key without this explicit `public init`.
    public init(windowId: UInt32, notifyIconId: UInt32) {
        self.windowId = windowId
        self.notifyIconId = notifyIconId
    }
}

public struct ExecResult: Sendable, Equatable {
    public var program: String
    public var execResult: UInt32
    public var rawResult: UInt32
}

/// Something `WindowModel.apply(_:)` saw that violates the create-before-touch invariant
/// it enforces. Carries the source line number (from `RailEvent.lineNumber`, when the
/// event came from `parseJSONL`) so a replay failure can point straight at the offending
/// JSONL line.
public struct Anomaly: Sendable, Equatable {
    public let lineNumber: Int?
    public let kind: Kind

    public enum Kind: Sendable, Equatable {
        /// `WindowCreate` for a `windowId` that's already in `windows` — model overwrites
        /// with the new state (matching what the server clearly intends: this windowId
        /// now means something new), but flags it since a well-behaved server shouldn't
        /// double-create without an intervening `WindowDelete`.
        case duplicateWindowCreate(windowId: UInt32)
        /// `WindowUpdate` for a `windowId` never (or no longer) created. Ignored — no
        /// implicit window creation from an update-shaped order.
        case updateUnknownWindow(windowId: UInt32)
        /// `WindowDelete` for a `windowId` never (or no longer) created. Ignored.
        case deleteUnknownWindow(windowId: UInt32)
        /// `WindowIcon`/`WindowCachedIcon` for a `windowId` never (or no longer) created.
        /// Ignored. Not observed in any of the six phase05 samples — every icon order in
        /// the real captures follows its window's `WindowCreate` — but the policy is
        /// implemented for the same reason `WindowUpdate`/`WindowDelete` are: an icon
        /// order is conceptually an update to existing window state, so it gets the same
        /// "never implicitly create a window" treatment.
        case iconUnknownWindow(windowId: UInt32)
    }
}

/// Pure state machine consuming `RailEvent`s into a picture of "what windows/notify icons/
/// surface bindings currently exist" — no AppKit, no FreeRDP, no I/O (adr/0006 §2's
/// no-AppKit boundary; adr/0005 §6's replay-gate requirement that this be a pure function
/// of the event stream).
///
/// ## Anomaly scope (a deliberate, evidence-based choice — see W2 report)
///
/// Exploring all six `samples/phase05-rail-events-2026-08-19/*.jsonl` captures surfaced
/// two very common patterns that are *not* treated as `Anomaly`:
///
/// 1. **`NotifyIconCreate`/`Update`/`Delete` referencing a `windowId` with no
///    `WindowCreate`.** This happens dozens of times in every single sample — real
///    Windows commonly parents a systray icon to a hidden/message-only owner window that
///    is never published as a top-level RAIL window. That's normal MS-RDPERP behavior,
///    not an ordering bug in the server or in this model, so `notifyIcons` is tracked
///    unconditionally by `(windowId, notifyIconId)` with no cross-check against `windows`.
/// 2. **`GfxMapSurfaceToWindow` naming a `windowId` not yet in `windows`.** This is the
///    *designed* case adr/0005 §2's SurfaceSlot/pending-binding mechanism exists for
///    (RAIL and RDPGFX are separate channels/threads with no cross-channel ordering
///    guarantee) — every sample has several of these, and all but two settle within the
///    same session once the matching `WindowCreate` arrives. It is expected control flow,
///    routed through `pendingBindings`, not flagged as an `Anomaly`.
///
/// What *is* flagged (`Anomaly.Kind`, all three cases) never actually occurs in the six
/// phase05 samples — see `ReplayTests` for the explicit "zero anomalies" assertion this
/// implies, and the W2 report for why an empty expected-set is itself a real finding
/// worth pinning down as a regression check.
public struct WindowModel: Sendable {
    public private(set) var windows: [UInt32: WindowState] = [:]
    public private(set) var notifyIcons: Set<NotifyIconState> = []
    public private(set) var monitoredDesktopActive: Bool = false
    public private(set) var activeWindowId: UInt32?

    /// Settled surface -> window bindings (adr/0005 §2 SurfaceSlot).
    public private(set) var surfaceBindings: [UInt32: UInt64] = [:]
    /// Surface -> window bindings still waiting on a `WindowCreate` for their target
    /// window. Settles into `surfaceBindings` the moment that `WindowCreate` arrives;
    /// anything still here at the end of a replay named a window that was never created
    /// in that session (real, reproducible cases: surfaces mapped to windowIds 65548 and
    /// 66174 in every phase05 sample that has any GfxMapSurfaceToWindow traffic at all —
    /// see the W2 report).
    public private(set) var pendingBindings: [UInt32: UInt64] = [:]

    public private(set) var execResults: [ExecResult] = []

    public init() {}

    @discardableResult
    public mutating func apply(_ e: RailEvent) -> [Anomaly] {
        var anomalies: [Anomaly] = []
        func flag(_ kind: Anomaly.Kind) {
            anomalies.append(Anomaly(lineNumber: e.lineNumber, kind: kind))
        }

        switch e.kind {
        case .windowCreate(let payload):
            if windows[payload.windowId] != nil {
                flag(.duplicateWindowCreate(windowId: payload.windowId))
            }
            // Always a fresh WindowState on Create — "a repeated Create -> flag an Anomaly
            // and overwrite" means overwrite, not merge onto whatever the old (about-to-be-replaced)
            // window happened to have. Sub-fields absent from *this* create order still
            // fall back to WindowState's zero/empty defaults, not the prior window's
            // values, matching a real re-Create's intent of establishing a new identity
            // under a reused windowId.
            var state = WindowState(windowId: payload.windowId)
            state.merge(payload)
            windows[payload.windowId] = state
            settlePendingBindings(forWindowId: payload.windowId)

        case .windowUpdate(let payload):
            if var state = windows[payload.windowId] {
                state.merge(payload)
                windows[payload.windowId] = state
            } else {
                flag(.updateUnknownWindow(windowId: payload.windowId))
            }

        case .windowDelete(let windowId):
            if windows[windowId] == nil {
                flag(.deleteUnknownWindow(windowId: windowId))
            } else {
                windows.removeValue(forKey: windowId)
            }

        case .windowIcon(let windowId), .windowCachedIcon(let windowId):
            if windows[windowId] == nil {
                flag(.iconUnknownWindow(windowId: windowId))
            } else {
                windows[windowId]?.hasIcon = true
            }

        case .notifyIconCreate(let windowId, let notifyIconId),
             .notifyIconUpdate(let windowId, let notifyIconId):
            notifyIcons.insert(NotifyIconState(windowId: windowId, notifyIconId: notifyIconId))

        case .notifyIconDelete(let windowId, let notifyIconId):
            notifyIcons.remove(NotifyIconState(windowId: windowId, notifyIconId: notifyIconId))

        case .monitoredDesktop(_, let activeWindowId, _):
            monitoredDesktopActive = true
            self.activeWindowId = activeWindowId

        case .nonMonitoredDesktop:
            monitoredDesktopActive = false
            activeWindowId = nil

        case .gfxMapSurfaceToWindow(let surfaceId, let windowId, _, _):
            bindSurface(surfaceId: surfaceId, windowId: windowId)

        case .gfxMapSurfaceToScaledWindow(let surfaceId, let windowId, _, _, _, _):
            bindSurface(surfaceId: surfaceId, windowId: windowId)

        case .serverExecuteResult(_, let execResult, let rawResult, let exeOrFile):
            execResults.append(ExecResult(program: exeOrFile, execResult: execResult, rawResult: rawResult))

        default:
            break
        }

        return anomalies
    }

    private mutating func bindSurface(surfaceId: UInt32, windowId: UInt64) {
        if let narrowedWindowId = UInt32(exactly: windowId), windows[narrowedWindowId] != nil {
            surfaceBindings[surfaceId] = windowId
            pendingBindings.removeValue(forKey: surfaceId)
        } else {
            pendingBindings[surfaceId] = windowId
            // A surface can legitimately get remapped to a *different* windowId that
            // isn't known yet (surface reuse/rebinding — real, observed behavior, see
            // WindowModel's doc comment). Without clearing the old surfaceBindings entry
            // here, both dictionaries would simultaneously claim authoritative state for
            // the same surfaceId: a stale settled binding alongside a newer pending one.
            surfaceBindings.removeValue(forKey: surfaceId)
        }
    }

    private mutating func settlePendingBindings(forWindowId windowId: UInt32) {
        let target = UInt64(windowId)
        for (surfaceId, pendingWindowId) in pendingBindings where pendingWindowId == target {
            surfaceBindings[surfaceId] = pendingWindowId
            pendingBindings.removeValue(forKey: surfaceId)
        }
    }
}
