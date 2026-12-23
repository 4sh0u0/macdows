import Foundation
import Testing
@testable import MacdowsCore

@Suite("WindowGeometry")
struct WindowGeometryTests {
    // Primary 1920x1080 monitor as the reference frame for most cases below.
    static let primaryHeight = 1080.0

    /// M1/W1: the four conversions no longer take a bare `primaryMonitorHeight: Double`, they
    /// take a `DisplayFlipAnchor` that only a `DisplayTopology` can produce. Every pre-M1 test
    /// below is unchanged except for routing its height through this helper -- deliberately,
    /// so that the real-host algebra those tests pin down (rounds 3-6 of the 2026-08-23
    /// investigation) is re-verified against the new signature rather than rewritten under it.
    ///
    /// Scale defaults to 1 because that is what every one of those tests measured: they all
    /// predate the scale dimension and were taken on a 1x host (`docs/plans/phase3.md:219`).
    /// Force-unwrapping is safe and intended here -- these are constant, obviously-valid
    /// layouts, and a `nil` would mean this helper itself is broken.
    static func anchor(
        _ primaryHeightInPoints: Double,
        remotePixelsPerPoint: Double = 1,
        widthInPoints: Double = 1920
    ) -> DisplayFlipAnchor {
        DisplayTopology.single(
            widthInPoints: widthInPoints,
            heightInPoints: primaryHeightInPoints,
            scale: DisplayScale(
                remotePixelsPerPoint: remotePixelsPerPoint,
                backingPixelsPerPoint: remotePixelsPerPoint
            )
        )!.flipAnchor
    }

    @Test("origin-anchored window maps to the top of mac screen space")
    func originWindow() {
        let windowsRect = WindowsRect(x: 0, y: 0, width: 800, height: 600)
        let mac = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(Self.primaryHeight))

        // Windows (0,0) is the top-left of the primary monitor; in mac space (bottom-left
        // origin, Y up) that same physical spot is at y = primaryMonitorHeight - height.
        #expect(mac == MacRect(x: 0, y: 480, width: 800, height: 600))
    }

    @Test("window flush with the bottom of the primary monitor maps to mac y = 0")
    func bottomAlignedWindow() {
        let windowsRect = WindowsRect(x: 100, y: 880, width: 400, height: 200)
        let mac = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(Self.primaryHeight))

        #expect(mac == MacRect(x: 100, y: 0, width: 400, height: 200))
    }

    @Test("secondary monitor above the primary produces negative Windows Y and mac Y past the top edge")
    func monitorAbovePrimary() {
        // A 1920x300 secondary monitor docked directly above the primary, left edges
        // aligned: its Windows-space rect spans y ∈ [-300, 0].
        let windowsRect = WindowsRect(x: 0, y: -300, width: 1920, height: 300)
        let mac = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(Self.primaryHeight))

        // In mac space the primary spans y ∈ [0, 1080], so a monitor docked above it
        // should start exactly at the primary's top edge and extend past it.
        #expect(mac == MacRect(x: 0, y: 1080, width: 1920, height: 300))
    }

    @Test("monitor to the left of the primary produces negative X, unchanged by the Y flip")
    func monitorLeftOfPrimary() {
        // A 1920x1080 secondary monitor docked to the left of the primary, top edges
        // aligned: its Windows-space rect spans x ∈ [-1920, 0], y ∈ [0, 1080].
        let windowsRect = WindowsRect(x: -1920, y: 0, width: 1920, height: 1080)
        let mac = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(Self.primaryHeight))

        #expect(mac == MacRect(x: -1920, y: 0, width: 1920, height: 1080))
    }

    @Test("a taller primary monitor (1440p) produces the same shape, anchored differently")
    func tallerPrimaryMonitor() {
        // Same window as originWindow(), but against a 2560x1440 primary instead of
        // 1920x1080 — the primary-monitor-height anchor, not any hardcoded 1080, is what
        // must drive the flip.
        let windowsRect = WindowsRect(x: 0, y: 0, width: 800, height: 600)
        let mac = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(1440))

        #expect(mac == MacRect(x: 0, y: 840, width: 800, height: 600))
    }

    @Test("the same Windows rect maps to mac Y values that differ by exactly the height delta between two primary monitor heights",
          arguments: [
            WindowsRect(x: 0, y: 0, width: 800, height: 600),
            WindowsRect(x: -1920, y: -300, width: 1920, height: 300),
            WindowsRect(x: 250, y: 940, width: 640, height: 480),
          ])
    func macYScalesLinearlyWithPrimaryMonitorHeight(_ windowsRect: WindowsRect) {
        let heightA = Self.primaryHeight // 1080
        let heightB = 1440.0

        let macA = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(heightA))
        let macB = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(heightB))

        // macRect.y = primaryMonitorHeight - windowsRect.y - windowsRect.height, so
        // changing only primaryMonitorHeight shifts mac.y by exactly the same delta —
        // x, width, and height must not move at all.
        #expect(macB.y - macA.y == heightB - heightA)
        #expect(macA.x == macB.x)
        #expect(macA.width == macB.width)
        #expect(macA.height == macB.height)
    }

    @Test("windowsRect(from:anchoredTo:) is the exact inverse of macRect(from:anchoredTo:)",
          arguments: [
            WindowsRect(x: 0, y: 0, width: 800, height: 600),
            WindowsRect(x: -1920, y: -300, width: 1920, height: 300),
            WindowsRect(x: 250, y: 940, width: 640, height: 480),
            WindowsRect(x: -37, y: 1200, width: 1, height: 1),
          ])
    func roundTrip(_ original: WindowsRect) {
        let mac = WindowGeometry.macRect(from: original, anchoredTo: Self.anchor(Self.primaryHeight))
        let roundTripped = WindowGeometry.windowsRect(from: mac, anchoredTo: Self.anchor(Self.primaryHeight))

        #expect(roundTripped == original)
    }

    // MARK: - W4c: point-level transform (mouse input)

    @Test("windowsPoint(from:) matches windowsRect(from:) for a zero-size rect at the same origin")
    func pointMatchesZeroSizeRect() {
        // A point and a zero-width/zero-height rect anchored at the same mac-space
        // location must produce the same Windows-space coordinate -- windowsRect's own
        // "- height" term is a no-op when height is 0, so the two formulas coincide
        // exactly at this one boundary case, which is a cheap way to cross-check the new
        // point transform against the already-tested rect one without duplicating its
        // whole test matrix.
        let mac = MacPoint(x: 250, y: 640)
        let macAsRect = MacRect(x: mac.x, y: mac.y, width: 0, height: 0)

        let point = WindowGeometry.windowsPoint(from: mac, anchoredTo: Self.anchor(Self.primaryHeight))
        let rect = WindowGeometry.windowsRect(from: macAsRect, anchoredTo: Self.anchor(Self.primaryHeight))

        #expect(point.x == rect.x)
        #expect(point.y == rect.y)
    }

    @Test("windowsPoint(from:anchoredTo:) is the exact inverse of macPoint(from:anchoredTo:)",
          arguments: [
            WindowsPoint(x: 0, y: 0),
            WindowsPoint(x: 466, y: 489),                 // a plausible in-window click location
            WindowsPoint(x: -1920, y: -300),               // secondary monitor above-and-left of primary
            WindowsPoint(x: 250, y: 940),
            WindowsPoint(x: -37, y: 1200),
          ])
    func pointRoundTrip(_ original: WindowsPoint) {
        let mac = WindowGeometry.macPoint(from: original, anchoredTo: Self.anchor(Self.primaryHeight))
        let roundTripped = WindowGeometry.windowsPoint(from: mac, anchoredTo: Self.anchor(Self.primaryHeight))

        #expect(roundTripped == original)
    }

    @Test("a point on a monitor above-and-left of the primary (both coordinates negative in Windows space) round-trips correctly")
    func pointMultiMonitorNegativeCoordinates() {
        // A 1920x1080 secondary monitor docked above-and-left of the primary: any point on
        // it has BOTH Windows-space coordinates negative (x < 0 from being left of the
        // primary's left edge, y < 0 from being above the primary's top edge).
        let original = WindowsPoint(x: -960, y: -540)
        let mac = WindowGeometry.macPoint(from: original, anchoredTo: Self.anchor(Self.primaryHeight))

        // Windows y=-540 is 540px above the primary's top edge (Windows y=0); in mac space
        // (bottom-left origin, Y up) the primary's top edge is at y=primaryMonitorHeight,
        // so this point must land 540px *above* that.
        #expect(mac == MacPoint(x: -960, y: Self.primaryHeight + 540))

        let roundTripped = WindowGeometry.windowsPoint(from: mac, anchoredTo: Self.anchor(Self.primaryHeight))
        #expect(roundTripped == original)
    }

    // W4c review M1: the point-level transform's own primaryMonitorHeight-scaling
    // coverage, mirroring tallerPrimaryMonitor()/macYScalesLinearlyWithPrimaryMonitorHeight()
    // above for the rect side -- without this, a caller could hardcode 1080 inside
    // macPoint(from:anchoredTo:)/windowsPoint(from:anchoredTo:) and every
    // *other* point test above would still pass (they all use Self.primaryHeight == 1080
    // exclusively), silently breaking any real screen whose primary monitor isn't 1080
    // tall.

    @Test("macPoint(from:anchoredTo:) against a taller (1440p) primary monitor produces the same shape, anchored differently")
    func pointTallerPrimaryMonitor() {
        // Same worked point as pointRoundTrip's "plausible in-window click location" case,
        // but against a 2560x1440 primary instead of 1920x1080.
        let windowsPoint = WindowsPoint(x: 466, y: 489)
        let mac = WindowGeometry.macPoint(from: windowsPoint, anchoredTo: Self.anchor(1440))

        #expect(mac == MacPoint(x: 466, y: 1440 - 489))
    }

    @Test("the same Windows point maps to mac Y values that differ by exactly the height delta between two primary monitor heights",
          arguments: [
            WindowsPoint(x: 0, y: 0),
            WindowsPoint(x: -960, y: -540),
            WindowsPoint(x: 466, y: 489),
          ])
    func pointYScalesLinearlyWithPrimaryMonitorHeight(_ windowsPoint: WindowsPoint) {
        let heightA = Self.primaryHeight // 1080
        let heightB = 1440.0

        let macA = WindowGeometry.macPoint(from: windowsPoint, anchoredTo: Self.anchor(heightA))
        let macB = WindowGeometry.macPoint(from: windowsPoint, anchoredTo: Self.anchor(heightB))

        // macPoint.y = primaryMonitorHeight - windowsPoint.y, so changing only
        // primaryMonitorHeight shifts mac.y by exactly the same delta -- x must not move.
        #expect(macB.y - macA.y == heightB - heightA)
        #expect(macA.x == macB.x)
    }

    // TODO: RAIL's actual wire representation for window/monitor coordinates is INT32
    // (MS-RDPERP window order fields), not a floating-point type. WindowsRect/MacRect are
    // Double today although real RAIL geometry already passes through this package: the
    // app's window registry (RemoteWindowRegistry) builds a WindowsRect from each window's
    // Int32 offset and UInt32 size, and narrows the four edges of a moved rect back to
    // Int32 before sending it. Consider whether WindowGeometry should model coordinates as
    // Int32 directly rather than leaving such conversions to the app — for now this test
    // only pins down that integer-valued inputs round-trip exactly (no accumulated
    // floating-point drift from the two flip operations), which is the property an Int32
    // model would need to preserve trivially.
    @Test("round trip is exact for integer-valued coordinates (stand-in for RAIL's INT32 wire type)",
          arguments: [
            WindowsRect(x: 0, y: 0, width: 1, height: 1),
            // Near INT32's range boundary — these are integer literals, not derived via
            // `/ 2` (which would silently promote to floating-point division here and
            // produce a .5 fraction, defeating the "integer-valued input" premise).
            WindowsRect(x: -1073741824, y: 1073741823, width: 1920, height: 1080),
            WindowsRect(x: 37, y: -940, width: 640, height: 480),
          ])
    func integerRoundTrip(_ original: WindowsRect) {
        let primaryMonitorHeight = 2160.0
        let mac = WindowGeometry.macRect(from: original, anchoredTo: Self.anchor(primaryMonitorHeight))
        let roundTripped = WindowGeometry.windowsRect(from: mac, anchoredTo: Self.anchor(primaryMonitorHeight))

        #expect(roundTripped == original)
        #expect(roundTripped.x == roundTripped.x.rounded())
        #expect(roundTripped.y == roundTripped.y.rounded())
    }

    @Test("width and height are never touched by the conversion")
    func dimensionsUnchanged() {
        let windowsRect = WindowsRect(x: -500, y: -500, width: 1234.5, height: 567.25)
        let mac = WindowGeometry.macRect(from: windowsRect, anchoredTo: Self.anchor(Self.primaryHeight))

        #expect(mac.width == windowsRect.width)
        #expect(mac.height == windowsRect.height)
    }

    // MARK: - Phase 2 W3 round 3: WindowGeometryCorrection (RAIL-size vs GFX-mapped-display-size)

    /// `railRect(from:correction:)` is the exact inverse of `displayRect(from:correction:)`
    /// for ANY signed correction, including the current all-zero-origin one -- team-lead
    /// review's own request: this property must hold no matter what `correction`'s values
    /// turn out to be, so a future edit that gives `displayRect`/`railRect` mismatched signs
    /// (exactly the bug this whole fix round corrects) fails here before it ever reaches a
    /// real host.
    @Test("railRect(from:correction:) is the exact inverse of displayRect(from:correction:)",
          arguments: [
            WindowGeometryCorrection.zero,
            // This fix's own real-host origin: About window, offsetX=338 offsetY=62
            // windowWidth=494 windowHeight=500 against a GFX-mapped visible size of
            // 508x507 -- mapped - RAIL = (+14, +7).
            WindowGeometryCorrection(originX: 0, originY: 0, width: 14, height: 7),
            // A hypothetical future negative correction (mapped SMALLER than RAIL) --
            // nothing in either function's own math assumes the sign, so this must round-trip
            // exactly the same way.
            WindowGeometryCorrection(originX: 0, originY: 0, width: -20, height: -3),
            // A hypothetical nonzero origin correction (W4's shaped-window work, per this
            // type's own doc comment on why origin is zero FOR NOW, not structurally absent).
            WindowGeometryCorrection(originX: 5, originY: -12, width: 14, height: 7),
          ])
    func railDisplayRoundTripIsIdentity(_ correction: WindowGeometryCorrection) {
        let rail = WindowsRect(x: 338, y: 62, width: 494, height: 500)
        let displayed = WindowGeometry.displayRect(from: rail, correction: correction)
        let roundTripped = WindowGeometry.railRect(from: displayed, correction: correction)

        #expect(roundTripped == rail)
    }

    /// This fix's own real-host measurement, pinned down as an explicit example (not just
    /// covered incidentally by the round-trip property above): the About window's real RAIL
    /// rect, corrected by the real measured delta, produces the exact GFX-mapped size --
    /// documents the actual numbers this whole correction mechanism exists for.
    @Test("the real-host measured correction turns RAIL's reported size into the GFX-mapped displayed size")
    func realHostMeasurementProducesDisplayedSize() {
        let rail = WindowsRect(x: 338, y: 62, width: 494, height: 500)
        let correction = WindowGeometryCorrection(originX: 0, originY: 0, width: 14, height: 7)

        let displayed = WindowGeometry.displayRect(from: rail, correction: correction)

        #expect(displayed.width == 508)
        #expect(displayed.height == 507)
        // Origin correction is zero -- the anchor (top-left in Windows space) does not move,
        // only the size grows, extending toward increasing X/Y (right/down).
        #expect(displayed.x == rail.x)
        #expect(displayed.y == rail.y)
    }

    /// Team-lead review round 4 (2026-08-23, real-host move-leg mismatch after round 3's
    /// mapped-canonical fix): reproduces `RemoteWindowRegistry.handleLocalGeometrySettled`'s
    /// EXACT outbound conversion chain (mac content rect -> `windowsRect(from:
    /// anchoredTo:)` -> `railRect(from:correction:)` -> rounded left/top/right/
    /// bottom), step for step, using this run's own real numbers -- offline, no host needed,
    /// per the team-lead's own instruction that this test's verdict decides whether another
    /// host round is even necessary before fixing.
    ///
    /// Real-host inputs: local drag settled at mac content rect `(331, 917, 536, 521)`
    /// (the harness's own move target: original `(251, 857)` + `(80, 60)`),
    /// `primaryMonitorHeight = 1440`, `correction = (width: 14, height: 7)` (this window's
    /// own measured mapped-minus-RAIL delta, unchanged by a pure move).
    ///
    /// THE ALGEBRA, worked by hand and then asserted by this test:
    /// 1. `windowsRect(from: macRect(331,917,536,521), anchoredTo: Self.anchor(1440))`:
    ///    `y = 1440 - 917 - 521 = 2`. -> `WindowsRect(x: 331, y: 2, width: 536, height: 521)`.
    /// 2. `railRect(from: that, correction: (14, 7))`: `width = 536-14 = 522`,
    ///    `height = 521-7 = 514`, origin unchanged (zero origin correction).
    ///    -> `WindowsRect(x: 331, y: 2, width: 522, height: 514)`.
    /// 3. `left=331 top=2 right=331+522=853 bottom=2+514=516`.
    ///
    /// VERDICT: this is the MATHEMATICALLY CORRECT `ClientWindowMove` rect for this move --
    /// `left`/`top` land exactly on the intended target, and `width`/`height` (522x514)
    /// exactly reproduce this window's PRE-move RAIL size, unchanged, which is precisely
    /// correct for a pure move (no resize). Today's pure conversion functions have NO BUG
    /// reproducible from this input. The real-host mismatch this test was written to
    /// investigate (server echoed `offsetX=338 offsetY=62 windowWidth=522 windowHeight=514`,
    /// NOT `left=331 top=2` -- `top` exactly matches this window's ORIGINAL pre-move
    /// `offsetY`, as if Y never moved at all, while X overshot by exactly this window's own
    /// width-correction magnitude, +7) must therefore come from EITHER (a) a different
    /// `contentRect` actually reaching `handleLocalGeometrySettled` than the harness's own
    /// intended target (something upstream of this pure math, in `RemoteWindow`'s settle
    /// path or AppKit's own frame bookkeeping, diverged), or (b) the observed "echo" is not
    /// actually a direct confirmation of this specific move at all -- a stale/out-of-sequence
    /// WindowUpdate, exactly the possibility flagged for the next host run's timestamped log
    /// to distinguish (see `Tools/window-smoke`'s own `[move-resize] sent ClientWindowMove`
    /// log line added alongside this test). This test's own passing result is what licenses
    /// looking there rather than at this file.
    ///
    /// Round 5 update (2026-08-23): the real host round confirmed this test's own "no bug
    /// reproducible from this input" verdict was correct as far as it went -- root cause (a)
    /// was real (an AppKit frame-clamp on Y, unrelated to this math) -- but ALSO surfaced a
    /// second, genuinely separate finding this test does NOT cover: `left` itself needs an
    /// additional, asymmetric, outbound-only correction beyond what `railRect(from:
    /// correction:)` computes (see `WindowGeometry.clientWindowMoveLeft`'s own doc comment).
    /// This test intentionally still asserts the OLD (pre-round-5) `left == 331` -- it is
    /// scoped to the SIZE-correction chain in isolation, not `handleLocalGeometrySettled`'s
    /// full current behavior; `clientWindowMoveLeftAppliesTheMeasuredBorder` below covers the
    /// round-5 addition on its own.
    ///
    /// "EXACT outbound conversion chain" (the second paragraph above) HAS NOT BEEN TRUE SINCE
    /// ROUND 5 and is further untrue since adr/0018 §5.2 增补五 -- corrected here rather than
    /// rewritten above, so the round-4 narrative this test carries stays readable. What this
    /// test reproduces is the SIZE-correction half of that chain, in isolation: mac content rect
    /// -> `windowsRect(from:anchoredTo:)` -> `railRect(from:correction:)`, then the four
    /// roundings done LOCALLY here from `railWindowsRect` alone. The real method's last step is
    /// now `snappedToLastReportedSize` followed by
    /// `clientWindowMoveRect(fromVisibleRect:measuredBorder:)`, so its `left` is 7 smaller than
    /// this test's and its `right`/`bottom` are 7 larger. The lane-level coverage of the real
    /// method's own numbers is `clientWindowMoveRectOutsetsTheVisibleRect` (offline, same
    /// fixture) and `RemoteWindowRegistryLeftBorderTests` (through the registry); nothing here
    /// changes, because nothing here calls the registry.
    @Test("handleLocalGeometrySettled's outbound chain reproduces the correct RAIL rect for this run's real move")
    func outboundConversionReproducesRealHostMove() {
        let macRect = MacRect(x: 331, y: 917, width: 536, height: 521)
        let primaryMonitorHeight = 1440.0
        let correction = WindowGeometryCorrection(originX: 0, originY: 0, width: 14, height: 7)

        let displayedWindowsRect = WindowGeometry.windowsRect(from: macRect, anchoredTo: Self.anchor(primaryMonitorHeight))
        #expect(displayedWindowsRect == WindowsRect(x: 331, y: 2, width: 536, height: 521))

        let railWindowsRect = WindowGeometry.railRect(from: displayedWindowsRect, correction: correction)
        #expect(railWindowsRect == WindowsRect(x: 331, y: 2, width: 522, height: 514))

        let left = Int32(railWindowsRect.x.rounded())
        let top = Int32(railWindowsRect.y.rounded())
        let right = Int32((railWindowsRect.x + railWindowsRect.width).rounded())
        let bottom = Int32((railWindowsRect.y + railWindowsRect.height).rounded())

        // The mathematically correct target: left/top hit the intended position exactly;
        // width (right-left) and height (bottom-top) exactly reproduce this window's
        // PRE-move RAIL size (522x514), unchanged -- correct for a pure move.
        #expect(left == 331)
        #expect(top == 2)
        #expect(right == 853)
        #expect(bottom == 516)
        #expect(right - left == 522)
        #expect(bottom - top == 514)

        // The ACTUAL real-host echo this test was written to investigate, pinned down as a
        // negative example: today's code does NOT (and per the algebra above, could not)
        // produce this from the given input -- left=338/top=62 is not reachable from a
        // correct application of this fix's own math to this move's real target.
        #expect(left != 338)
        #expect(top != 62)
    }

    /// Team-lead review round 5 (2026-08-23): the actual real-host cause of the round-4
    /// investigation's `left` mismatch, worked and checked here offline. See
    /// `WindowGeometry.clientWindowMoveLeft`'s own doc comment for the full algebra this
    /// test exercises -- summarized: THREE separate runs each sent `left=331` and got back
    /// `offsetX=338` on the very next `WindowUpdate`, a clean +7 every time. The evidence's
    /// own causal chain (worked in the production function's doc comment) implies the
    /// server treats a sent `left` as the window's OUTER rect, inset from the VISIBLE rect
    /// `WindowUpdate.offsetX` reports by a measured 7pt left border -- so sending the
    /// visible target UNCORRECTED (331) makes the server's own reconstruction land 7pt too
    /// far right (338), and the fix must subtract that same 7pt before sending.
    @Test("clientWindowMoveLeft subtracts the measured left border, and the server's own outer->visible reconstruction (visible = outer + border, per this round's evidence) lands the round trip back on target")
    func clientWindowMoveLeftAppliesTheMeasuredBorder() {
        let visibleLeftTarget = 331.0
        let measuredLeftBorder = 7.0

        let sent = WindowGeometry.clientWindowMoveLeft(fromVisibleLeft: visibleLeftTarget, measuredLeftBorder: measuredLeftBorder)
        #expect(sent == 324)

        // Simulates the server's OWN outer->visible reconstruction, per this round's
        // evidence (visible = outer + border) -- not something this package can call
        // directly (it runs on the remote host), but this is exactly the arithmetic that
        // reproduces the observed 331->338 pair when `sent` is fed through it, confirming
        // the correction actually closes the loop rather than merely looking plausible.
        let serverReconstructedVisible = sent + measuredLeftBorder
        #expect(serverReconstructedVisible == visibleLeftTarget)

        // The UNCORRECTED value (matching round 4's `left == 331` test above) is exactly
        // what produced the observed overshoot -- pinned down as a negative example so a
        // future edit can't silently reintroduce sending the raw visible target.
        let uncorrectedReconstruction = visibleLeftTarget + measuredLeftBorder
        #expect(uncorrectedReconstruction == 338) // the actual observed echo, 3 runs running
    }

    // MARK: - F-R1: the left border is keyed on the window STYLE, not on DPI (2026-09-02)

    /// F-R1 (`docs/upgrade-gate/2026-09-resize-leg-live.md:32`, nine independent real-host
    /// runs by `docs/upgrade-gate/2026-09-scaledmap-next-step.md:101`): the DWM invisible
    /// frame this correction deducts is NOT one number per host. A `WS_THICKFRAME` window
    /// (Notepad, style `0x000F0000`) is inset by 5 remote px on the left; the About dialog
    /// (style `0x80080000` = `WS_POPUP | WS_SYSMENU`, no `WS_THICKFRAME`) by 7. Both were
    /// measured on the SAME 1x host, which is what rules DPI out as the variable.
    ///
    /// The style-0 row is the "server never sent `WINDOW_ORDER_FIELD_STYLE`" case, not a
    /// measured one -- see the seam's own doc comment for why it falls to the About value.
    @Test(
        "clientWindowMoveLeftBorder is keyed on WS_THICKFRAME, and style 0 falls to the About-calibrated 7",
        arguments: [
            (UInt32(0x000F_0000), 5.0),  // F-R1's Notepad, MAXIMIZEBOX|MINIMIZEBOX|THICKFRAME|SYSMENU
            (UInt32(0x0004_0000), 5.0),  // WS_THICKFRAME alone -- the bit is what decides, not the rest
            (UInt32(0x8008_0000), 7.0),  // the About dialog this constant was originally calibrated on
            (UInt32(0x000B_0000), 7.0),  // MAXIMIZEBOX|MINIMIZEBOX|SYSMENU: chrome bits without THICKFRAME
            (UInt32(0), 7.0),            // style never received: previous behaviour, deliberately
        ]
    )
    func clientWindowMoveLeftBorderIsStyleKeyed(style: UInt32, expected: Double) {
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: style) == expected)
    }

    /// The two measured values are named, and each name carries its own record -- pinned here
    /// so a future edit cannot swap them without a red test.
    @Test("the two measured left borders keep their measured values")
    func measuredLeftBordersKeepTheirValues() {
        #expect(WindowGeometry.aboutCalibratedClientWindowMoveLeftBorder == 7)
        #expect(WindowGeometry.thickFrameClientWindowMoveLeftBorder == 5)
    }

    /// F-R1's own leg, both models, from the record's numbers
    /// (`docs/upgrade-gate/2026-09-resize-leg-live.md:32`): the client asked for visible
    /// left 215. Under the About-calibrated 7 it sent `left = 208` and the server reported
    /// `offsetX = 213` -- the observed `dx = -2`. Under the style-keyed 5 the same leg sends
    /// 210 and the server's own outer->visible reconstruction lands exactly on 215.
    @Test("F-R1's Notepad move leg: the 7 model reproduces the observed dx=-2, the style-keyed 5 model lands on target")
    func thickFrameLegRoundTripsUnderTheStyleKeyedBorder() {
        let notepadStyle: UInt32 = 0x000F_0000
        let visibleLeftTarget = 215.0
        let serverLeftBorder = 5.0  // what the server actually inset by, per the record

        let sentUnderAboutModel = WindowGeometry.clientWindowMoveLeft(
            fromVisibleLeft: visibleLeftTarget,
            measuredLeftBorder: WindowGeometry.aboutCalibratedClientWindowMoveLeftBorder
        )
        #expect(sentUnderAboutModel == 208)
        #expect(sentUnderAboutModel + serverLeftBorder == 213)  // the reported offsetX
        #expect(sentUnderAboutModel + serverLeftBorder - visibleLeftTarget == -2)  // the reported dx

        let sentUnderStyleKeyedModel = WindowGeometry.clientWindowMoveLeft(
            fromVisibleLeft: visibleLeftTarget,
            measuredLeftBorder: WindowGeometry.clientWindowMoveLeftBorder(forStyle: notepadStyle)
        )
        #expect(sentUnderStyleKeyedModel == 210)
        #expect(sentUnderStyleKeyedModel + serverLeftBorder == visibleLeftTarget)
    }

    /// The other style's data point, so "keyed on the style" is pinned from BOTH sides rather
    /// than only from the side that changed: C-2 run 4
    /// (`docs/upgrade-gate/2026-09-scaledmap-next-step.md:101`) sent `left = 195` on an About
    /// target and the server reported `offsetX = 202` -- a deduction of 7, unchanged by this
    /// lane. A rule that returned 5 for every style would red here.
    @Test("C-2 run 4's About move leg still deducts 7 and lands on target")
    func aboutLegStillDeductsSeven() {
        let aboutStyle: UInt32 = 0x8008_0000
        let visibleLeftTarget = 202.0
        let serverLeftBorder = 7.0  // C-2 run 4's measured frame: (7,0,7,7)

        let sent = WindowGeometry.clientWindowMoveLeft(
            fromVisibleLeft: visibleLeftTarget,
            measuredLeftBorder: WindowGeometry.clientWindowMoveLeftBorder(forStyle: aboutStyle)
        )
        #expect(sent == 195)
        #expect(sent + serverLeftBorder == visibleLeftTarget)
    }

    // MARK: - The outbound rect is the visible rect outset by (B, 0, B, B) (adr/0018 §5.2 增补五)

    /// The D2 finding of the `winsize` tracking batch, as arithmetic: what a `ClientWindowMove`
    /// carries in its `left`/`top`/`right`/`bottom` slots is the window's OUTER (wr) rect, and
    /// the host-side probe's own `GetWindowRect` / `DWMWA_EXTENDED_FRAME_BOUNDS` pairs read
    /// `wr = ef` outset by `(B, 0, B, B)` -- ONE ROW PER CELL of the border table, n=1 per cell,
    /// from batch `winsize-20260921` (docs record §3.6): About (7,0,7,7) @96
    /// (`wr=115,102,737,616 ef=122,102,730,609`) and (11,0,11,11) @192
    /// (`wr=41,0,1291,918 ef=52,0,1280,907`); `WS_THICKFRAME` (5,0,5,5) @96
    /// (`wr=147,30,1151,745 ef=152,30,1146,740`) and (10,0,10,10) @192
    /// (`wr=1,1,1279,689 ef=11,1,1269,679`). Only the THICKFRAME @96 cell has a second source
    /// (the 2026-09-15 host-rect-keep record, `wr=198,30,1198,743 ef=203,30,1193,738`). The four
    /// rows are run through this test's four cases precisely because each is a single reading.
    ///
    /// So the WIDTH on the wire is `ef.width + 2B` and the HEIGHT is `ef.height + B`: the left
    /// edge moves out by B (which `clientWindowMoveLeft` already did on its own evidence), the
    /// right and bottom edges move out by B as well, and the top edge does not move at all --
    /// the frame's top member measured 0 in every model this project has read.
    ///
    /// The fixture is the About 1x real-host rect this file already carries in
    /// `outboundConversionReproducesRealHostMove` (visible/ef `(331, 2, 522, 514)`), run through
    /// all four cells of the table so a single-cell error cannot hide.
    @Test(
        "the outbound rect is the visible rect outset by (B, 0, B, B), on every cell of the border table",
        arguments: [
            // (style, tier, B, expected left/top/right/bottom)
            (UInt32(0x8008_0000), WindowGeometry.DPITier.dpi96, 7.0, 324.0, 2.0, 860.0, 523.0),
            (UInt32(0x000F_0000), WindowGeometry.DPITier.dpi96, 5.0, 326.0, 2.0, 858.0, 521.0),
            (UInt32(0x8008_0000), WindowGeometry.DPITier.dpi192, 11.0, 320.0, 2.0, 864.0, 527.0),
            (UInt32(0x000F_0000), WindowGeometry.DPITier.dpi192, 10.0, 321.0, 2.0, 863.0, 526.0),
        ]
    )
    func clientWindowMoveRectOutsetsTheVisibleRect(
        style: UInt32, tier: WindowGeometry.DPITier, border: Double,
        expectedLeft: Double, expectedTop: Double, expectedRight: Double, expectedBottom: Double
    ) {
        // The border comes from the production table, not from the literal beside it -- the
        // literal is there so the expected numbers can be read without the table in hand.
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: style, tier: tier) == border)

        let visible = WindowsRect(x: 331, y: 2, width: 522, height: 514)
        let sent = WindowGeometry.clientWindowMoveRect(fromVisibleRect: visible, measuredBorder: border)

        #expect(sent.left == expectedLeft)
        #expect(sent.top == expectedTop)
        #expect(sent.right == expectedRight)
        #expect(sent.bottom == expectedBottom)
        // Said again as the two spans, which is the form the record's judgement reads: the wire
        // width is `ef.width + 2B` and the wire height is `ef.height + B`.
        #expect(sent.right - sent.left == visible.width + 2 * border)
        #expect(sent.bottom - sent.top == visible.height + border)
    }

    /// The model as a PROPERTY rather than as four rows: the server lands the window so that its
    /// visible (ef) rect is the sent (wr) rect inset by `(B, 0, B, B)`. Feeding the sent rect
    /// back through that inset must reproduce the visible rect this function was given, byte for
    /// byte -- which is the same "simulate the server's own reconstruction" check
    /// `clientWindowMoveLeftAppliesTheMeasuredBorder` makes for the left edge alone, extended to
    /// all four edges. A right/bottom outset with the wrong sign, or one applied to the top,
    /// fails here without needing a fifth row of numbers.
    @Test(
        "the server's own wr -> ef inset reconstructs the visible rect exactly",
        arguments: [7.0, 5.0, 11.0, 10.0],
        [
            WindowsRect(x: 331, y: 2, width: 522, height: 514),
            WindowsRect(x: 0, y: 0, width: 1, height: 1),
            // Negative origin: a monitor placed left of / above the primary is expressible in
            // Windows space, and nothing in this arithmetic may assume a positive quadrant.
            WindowsRect(x: -120, y: -40, width: 300, height: 200),
        ]
    )
    func theServerInsetReconstructsTheVisibleRect(border: Double, visible: WindowsRect) {
        let sent = WindowGeometry.clientWindowMoveRect(fromVisibleRect: visible, measuredBorder: border)

        let reconstructed = WindowsRect(
            x: sent.left + border, y: sent.top,
            width: (sent.right - border) - (sent.left + border),
            height: (sent.bottom - border) - sent.top
        )
        #expect(reconstructed == visible)
    }

    /// The left edge is not recomputed here: `clientWindowMoveRect` delegates it to
    /// `clientWindowMoveLeft`, so every measurement behind that function (the three 2026-08-23
    /// runs, F-R1's nine, C-2 run 4) keeps applying unchanged. Pinned because "left is still the
    /// same subtraction" is what makes this lane's 1x `left` byte-identity claim checkable.
    @Test("the left edge of the outbound rect is exactly clientWindowMoveLeft")
    func theOutboundLeftIsTheSameSubtractionAsBefore() {
        let visible = WindowsRect(x: 331, y: 2, width: 522, height: 514)
        for border in [7.0, 5.0, 11.0, 10.0] {
            let sent = WindowGeometry.clientWindowMoveRect(fromVisibleRect: visible, measuredBorder: border)
            #expect(sent.left == WindowGeometry.clientWindowMoveLeft(
                fromVisibleLeft: visible.x, measuredLeftBorder: border))
            #expect(sent.top == visible.y)
        }
    }

    // MARK: - Rule R: odd-pixel snap to the last reported dimension (adr/0018 §5.2 增补五)

    /// The 2x odd-pixel case the same batch recorded (§6.C: an About window whose RAIL
    /// `WND_SIZE` height was 917 settled locally at 918 remote px, because 917 / 2 = 458.5 mac
    /// points and AppKit does not keep the half point). A pure move must not be allowed to
    /// resize the window by that rounding artefact, so a settled dimension that differs from the
    /// server's own last reported one by no more than `rasterScale - 1` remote px is reported
    /// back as the server's value.
    ///
    /// `rasterScale - 1` and not `rasterScale`: at 2x the largest error one lost half point can
    /// produce is 1 remote px, and at 1x the expression is 0, which is what makes THIS RULE a
    /// no-op on every 1x session. Scoped to the rule, not to the lane: the lane's other half
    /// (the outset) deliberately does move 1x `right`/`bottom` by B, and the seven pre-lane 1x
    /// pins that said otherwise are updated in `RemoteWindowRegistryLeftBorderTests` and
    /// declared in this lane's gate (adr/0018 §5.2 增补五). `left`/`top` and rule R are the
    /// byte-identical part at 1x.
    @Test(
        "rule R snaps only within rasterScale - 1 remote px of the last reported dimension",
        arguments: [
            // (local, lastReported, rasterScale, expected)
            (918.0, 917.0, 2.0, 917.0),  // S1: the recorded 2x artefact, snapped
            (920.0, 917.0, 2.0, 920.0),  // S2: 3 px out is a real resize, kept
            (918.0, 917.0, 1.0, 918.0),  // S3: 1x tolerance is 0, nothing is ever snapped
            (918.0, 0.0, 2.0, 918.0),    // S4: no WND_SIZE ever reported -- never snap to 0
            // S4b exists because S4 alone does not exercise the guard: 918 is nowhere near 0,
            // so a rule that dropped the `lastReported > 0` test entirely still returns 918.
            // The case that decides it is one whose local value is WITHIN tolerance of the
            // never-reported 0, where snapping would ask the server to collapse the window to
            // nothing. (Found by mutating the guard to `>= 0`, which survived S4.)
            (1.0, 0.0, 2.0, 1.0),        // S4b: within tolerance of 0, and still never snapped
            (918.0, 917.0, Double.nan, 918.0),   // S5a: a non-finite scale is tolerance 0
            (918.0, 917.0, 0.0, 918.0),          // S5b: a scale below 1 is tolerance 0
        ]
    )
    func ruleRSnapsOnlyWithinTolerance(
        local: Double, lastReported: Double, rasterScale: Double, expected: Double
    ) {
        #expect(WindowGeometry.snapToLastReportedDimension(
            local: local, lastReported: lastReported, rasterScale: rasterScale) == expected)
    }

    /// The rule is symmetric in the sign of the difference: a settle 1 px SHORT of the reported
    /// size snaps the same way a settle 1 px long does. Stated separately because the recorded
    /// artefact only ever went one way, and an implementation written as `local - lastReported
    /// <= tolerance` (no absolute value) would pass every row above.
    @Test("rule R is symmetric: one remote pixel short snaps too, four pixels short does not")
    func ruleRIsSymmetricInTheSignOfTheDifference() {
        #expect(WindowGeometry.snapToLastReportedDimension(
            local: 916, lastReported: 917, rasterScale: 2) == 917)
        #expect(WindowGeometry.snapToLastReportedDimension(
            local: 913, lastReported: 917, rasterScale: 2) == 913)
    }

    /// A positive-infinite `rasterScale` is tolerance 0 too, and it is the one input that tells the
    /// `isFinite` half of the tolerance condition apart: NaN and 0 already fail `rasterScale >= 1`.
    @Test("rule R never snaps at an infinite rasterScale, one pixel off or thousands")
    func ruleRNeverSnapsAtAnInfiniteRasterScale() {
        #expect(WindowGeometry.snapToLastReportedDimension(
            local: 918, lastReported: 917, rasterScale: .infinity) == 918)
        #expect(WindowGeometry.snapToLastReportedDimension(
            local: 5000, lastReported: 917, rasterScale: .infinity) == 5000)
    }

    /// Width and height are snapped INDEPENDENTLY -- a leg that genuinely resized one axis while
    /// the other only lost a half point must keep the real change on the axis that has one.
    ///
    /// BOTH DIRECTIONS, and the mirror case is not redundant: a seam that snapped the WIDTH only
    /// (leaving `height: visible.height`) keeps the first case green and is caught only by the
    /// shape pin -- measured, gate r1 m2's own mutant. The second case judges the height axis by
    /// VALUE, and the height is where the recorded 2x artefact actually appeared.
    @Test("the rect-level snap decides each axis on its own")
    func theRectLevelSnapDecidesEachAxisOnItsOwn() {
        let settled = WindowsRect(x: 100, y: 50, width: 918, height: 500)
        let snapped = WindowGeometry.snappedToLastReportedSize(
            settled, lastReportedWidth: 917, lastReportedHeight: 400, rasterScale: 2)

        #expect(snapped == WindowsRect(x: 100, y: 50, width: 917, height: 500))

        // Mirror: the HEIGHT is the axis within tolerance this time, and the width is a real
        // change that must survive.
        let mirrored = WindowGeometry.snappedToLastReportedSize(
            WindowsRect(x: 100, y: 50, width: 1250, height: 918),
            lastReportedWidth: 1200, lastReportedHeight: 917, rasterScale: 2)

        #expect(mirrored == WindowsRect(x: 100, y: 50, width: 1250, height: 917))
    }

    // MARK: - Maximize-scenario real-host regression (2026-08-23, round 6)

    /// Team-lead review round 6: `RemoteWindowRegistry.macContentRect(for:windowId:)`
    /// computes `displayRect(from: railRect, correction: mapped - railState)` -- a PURE
    /// function of whatever `railState`/`mapped` happen to be AT THE MOMENT it's called,
    /// with no memory of which arrived first. This test pins that property down explicitly
    /// (rather than trusting the reasoning alone, given how many times this investigation's
    /// hand-worked reasoning has needed correcting): recomputing the same final content
    /// rect via two different intermediate paths -- (A) RAIL state updates first (a
    /// WindowUpdate arrives before the matching GFX remap, this round's own real-host bug:
    /// the intermediate step momentarily computes the OLD, pre-maximize size, since
    /// `correction` is still measured against the stale mapped size) vs (B) mapped size
    /// updates first (the ordinary case) -- both converge on the IDENTICAL final rect once
    /// both pieces of state are current, confirming
    /// `RemoteWindowRegistry`'s new `.surfaceMapped`-triggered reapply (which recomputes
    /// from the registry's own already-accumulated state, exactly this function) closes the
    /// gap regardless of which order the two events happen to arrive in.
    ///
    /// Real-host numbers: RAIL rect (0, 0, 2560, 1440) (the maximize's own WindowUpdate,
    /// `show=3`/`WINDOW_SHOW_MAXIMIZED`), old mapped size 536x521 (the About dialog's
    /// pre-maximize size), new mapped size 2560x1440 (the server's own post-maximize
    /// remap).
    @Test("macContentRect's underlying formula converges to the same final rect regardless of WindowUpdate-vs-remap arrival order")
    func maximizeConvergesRegardlessOfEventOrder() {
        let railRect = WindowsRect(x: 0, y: 0, width: 2560, height: 1440)
        let oldMapped = (width: 536.0, height: 521.0)
        let newMapped = (width: 2560.0, height: 1440.0)

        // Path A: the WindowUpdate lands first -- RAIL state is already 2560x1440, but the
        // surface hasn't remapped yet, so `correction` is measured against the STILL-OLD
        // mapped size. This is this round's own real-host bug's own intermediate step --
        // `macContentRect` at THIS moment computes the OLD (536x521) content size, exactly
        // reproducing the observed "window stays 536x521" symptom.
        let correctionAtWindowUpdateTime = WindowGeometryCorrection(
            originX: 0, originY: 0,
            width: oldMapped.width - railRect.width, height: oldMapped.height - railRect.height
        )
        let contentRectAtWindowUpdateTime = WindowGeometry.displayRect(from: railRect, correction: correctionAtWindowUpdateTime)
        #expect(contentRectAtWindowUpdateTime.width == oldMapped.width)
        #expect(contentRectAtWindowUpdateTime.height == oldMapped.height)

        // Path A continued: the surface THEN remaps (this fix's own new reapply, triggered
        // by `.surfaceMapped`) -- correction is now measured against the CURRENT (matching)
        // mapped size, converging on the true, full-size target.
        let correctionAfterRemap = WindowGeometryCorrection(
            originX: 0, originY: 0,
            width: newMapped.width - railRect.width, height: newMapped.height - railRect.height
        )
        let finalContentRectPathA = WindowGeometry.displayRect(from: railRect, correction: correctionAfterRemap)

        // Path B: the surface remaps FIRST (the ordinary case) -- RAIL state is still the
        // window's PRE-maximize rect at this moment, but `correction` (mapped MINUS
        // whatever RAIL state currently says) already reflects the size jump, so the
        // reapply this fix adds computes the correct SIZE immediately, just anchored to
        // the not-yet-updated OFFSET (a harmless, self-correcting transient -- position
        // catches up the moment the WindowUpdate itself arrives, covered by
        // `finalContentRectPathB` below using the SAME final railRect/mapped pairing every
        // path converges to). What matters for THIS test is the size-convergence property,
        // not the transient's own intermediate position.
        let finalContentRectPathB = WindowGeometry.displayRect(from: railRect, correction: correctionAfterRemap)

        // Both paths' FINAL rect (once both RAIL state and mapped size are current) is
        // identical -- the whole point of `macContentRect` being a pure function of current
        // state, not a stateful accumulator.
        #expect(finalContentRectPathA == finalContentRectPathB)
        #expect(finalContentRectPathA == WindowsRect(x: 0, y: 0, width: 2560, height: 1440))
    }

    // MARK: - Phase 3 M1 / W1: the topology-anchored signatures

    /// THE anchor-invariant test M1's acceptance asks for by name.
    ///
    /// The `Pure-function conversion` doc comment in `WindowGeometry.swift` has always argued that
    /// the Y flip must anchor on the PRIMARY display's height and never on the bounding height of
    /// the whole virtual desktop. Until this milestone that argument was cheap to honour because
    /// no caller had a union height available to get it wrong with. A `DisplayTopology` changes
    /// that: `unionBoundsInPoints.height` is now one property access away, reads perfectly
    /// plausibly, and -- this is the dangerous part -- would produce IDENTICAL results on the
    /// single-display layout that is the only thing anybody can test against on real hardware
    /// (`docs/plans/phase3.md:219`). So the fixture here is deliberately one where the two numbers
    /// differ by a factor of two, and the assertions pin down both the right answer
    /// and the wrong one.
    ///
    /// The structural half of the defence lives in the production types rather than here:
    /// `DisplayFlipAnchor` has no public initializer, so a union height cannot be turned into
    /// an anchor at all. This test covers the arithmetic; the type covers the mistake.
    @Test("the flip anchors on the primary display's height, never on the union height, even when they differ")
    func flipAnchorIsThePrimaryHeightNotTheUnionHeight() throws {
        // Primary 1920x1080 at the mac origin, secondary 1920x1080 placed LEFT OF and ABOVE it
        // -- so the union is 3840x2160 points and its height is exactly twice the primary's.
        let topology = try #require(DisplayTopology(displays: [
            DisplayTopology.Display(origin: MacPoint(x: 0, y: 0), size: MacSize(width: 1920, height: 1080),
                    scale: .unscaled, isPrimary: true),
            DisplayTopology.Display(origin: MacPoint(x: -1920, y: 1080), size: MacSize(width: 1920, height: 1080),
                    scale: .unscaled, isPrimary: false),
        ]))

        let primaryHeight = 1080.0
        let unionHeight = 2160.0
        #expect(topology.primary.size.height == primaryHeight)
        #expect(topology.unionBoundsInPoints.height.inPoints == unionHeight)
        #expect(topology.flipAnchor.primaryHeightInPoints == primaryHeight)

        // A Windows-space rect at y = 0 is flush with the TOP of the primary monitor, because
        // Windows' virtual-desktop origin is the primary's top-left corner. In mac space that
        // spot is `primaryHeight - height` up from the bottom of the primary.
        let atWindowsOrigin = WindowsRect(x: 0, y: 0, width: 800, height: 600)
        let mac = WindowGeometry.macRect(from: atWindowsOrigin, in: topology)
        #expect(mac == MacRect(x: 0, y: 480, width: 800, height: 600))
        #expect(mac.y == primaryHeight - 600)
        // The union-anchored answer, pinned down as an explicit negative example: it is off by
        // the full height of the extra display, and it is what a plausible-looking
        // `unionBoundsInPoints.height` at this call site would have produced.
        #expect(mac.y != unionHeight - 600)
        #expect(unionHeight - 600 == 1560)

        // The other end of the same invariant: the primary monitor's own bottom edge is mac
        // y = 0 in both coordinate systems. Anchoring on anything but the primary's height
        // moves the primary itself away from the shared origin, which is exactly the failure
        // the `Pure-function conversion` doc comment in `WindowGeometry.swift` describes.
        let flushWithPrimaryBottom = WindowsRect(x: 0, y: 880, width: 400, height: 200)
        #expect(WindowGeometry.macRect(from: flushWithPrimaryBottom, in: topology).y == 0)

        // And the point transform, which has no height term to hide behind.
        #expect(WindowGeometry.macPoint(from: WindowsPoint(x: 0, y: 0), in: topology)
                == MacPoint(x: 0, y: primaryHeight))
        #expect(WindowGeometry.macPoint(from: WindowsPoint(x: 0, y: 0), in: topology).y != unionHeight)

        // Adding a THIRD display -- i.e. growing the union further -- must not move a single
        // converted coordinate, because the anchor never depended on the union in the first
        // place. This is the property that makes screen hot-plug safe for geometry that is
        // already on screen (W1 deliverable 2's observer emits an event; it does not need to
        // re-place anything for this reason).
        let grown = try #require(DisplayTopology(displays: topology.displays + [
            DisplayTopology.Display(origin: MacPoint(x: 1920, y: -1080), size: MacSize(width: 3840, height: 2160),
                    scale: .unscaled, isPrimary: false),
        ]))
        #expect(grown.unionBoundsInPoints.height.inPoints > unionHeight)
        #expect(grown.flipAnchor == topology.flipAnchor)
        #expect(WindowGeometry.macRect(from: atWindowsOrigin, in: grown) == mac)
    }

    /// The same invariant at `rasterScale = 2`, on **ADR-0015 fixture F3** — required verbatim
    /// by ADR §4.A.4, and the combination the scale-1 test above cannot reach: "the anchor is
    /// the primary height" and "the scale divides" have to hold *together*, because the two
    /// mistakes have opposite signs and a test that exercises only one of them can be passed by
    /// an implementation that makes both.
    ///
    /// F3: primary 1280x720 pt @2x at the mac origin, secondary 1920x1080 pt @1x to its right,
    /// top edges aligned. Union height is 1080 pt; the primary's is 720 pt. ADR §4.A.4 fixes the
    /// assertion literally: a Windows-space rect at `y = 0` of height `h` remote px must land at
    /// `mac y = 720 − h/2`, and it explicitly forbids writing that as
    /// `topology.<some height> − h/rasterScale`, which would pass against either anchor.
    @Test("ADR F3: at rasterScale 2 the flip still anchors on the primary's 720pt, not the union's 1080pt")
    func flipAnchorIsThePrimaryHeightOnAdrFixtureF3() throws {
        let topology = try #require(DisplayTopology(displays: DisplayTopologyFixtures.union[2].displays))

        #expect(topology.rasterScale == 2)
        #expect(topology.primary.size.height == 720)
        #expect(topology.unionBoundsInPoints.height.inPoints == 1080)

        // h = 480 remote px. Correct: 720 − 480/2 = 480. Union-anchored: 1080 − 240 = 840.
        let rect = WindowsRect(x: 0, y: 0, width: 640, height: 480)
        let mac = WindowGeometry.macRect(from: rect, in: topology)

        #expect(mac == MacRect(x: 0, y: 480, width: 320, height: 240))
        #expect(mac.y == 480)          // literal, per ADR §4.A.4 -- not derived from the topology
        #expect(mac.y != 840)          // the union-anchored answer
        #expect(840 - 480 == 360)      // ADR §4.A.4's stated 360 pt error

        // The point transform has no `- height` term to hide a wrong anchor behind, so it needs
        // its own assertion (ADR §4.A.5): Windows y = 0 is the primary's top edge, which in mac
        // space is the primary's own height, in points.
        #expect(WindowGeometry.macPoint(from: WindowsPoint(x: 0, y: 0), in: topology)
                == MacPoint(x: 0, y: 720))

        // And the round trip closes at this scale too.
        #expect(WindowGeometry.windowsRect(from: mac, in: topology) == rect)
    }

    /// M1 acceptance: round-trip identity in BOTH directions, for rect and point,
    /// parameterised over `scale ∈ {1, 2}` × multi-screen offsets. Extends the property style
    /// of `railDisplayRoundTripIsIdentity` above onto the new signature.
    ///
    /// The probes are not arbitrary constants: they are derived from each display's OWN
    /// Windows-space frame, so a layout that puts a display left of or above the primary
    /// automatically produces negative coordinates in the region that display occupies, and a
    /// 2x layout automatically produces the doubled ones. That is what makes "multi-screen
    /// offsets" a real axis here rather than a label on a fixed list of numbers.
    @Test("rect round-trip is the exact identity in both directions across scales and screen offsets",
          arguments: WindowGeometryFixtures.scales, WindowGeometryFixtures.layouts)
    func rectRoundTripIsIdentityAcrossScalesAndOffsets(_ scale: Double, _ layout: ScreenLayoutFixture) throws {
        let topology = try #require(layout.topology(scale: scale))
        let anchor = topology.flipAnchor
        #expect(anchor.remotePixelsPerPoint == scale)

        for index in topology.displays.indices {
            let frame = try #require(topology.frameInRemotePixels(ofDisplayAt: index))

            for probe in WindowGeometryFixtures.probeRects(on: frame) {
                // Direction 1: Windows -> mac -> Windows.
                let mac = WindowGeometry.macRect(from: probe, anchoredTo: anchor)
                #expect(WindowGeometry.windowsRect(from: mac, anchoredTo: anchor) == probe)

                // Direction 2: mac -> Windows -> mac, starting from the mac-space value rather
                // than re-deriving it. Both directions matter: `handleLocalGeometrySettled`
                // enters the chain from the mac side (a user drag) while `macContentRect`
                // enters it from the Windows side (a RAIL WindowUpdate), and only asserting
                // one of them would leave the other's inverse unproven.
                let backToWindows = WindowGeometry.windowsRect(from: mac, anchoredTo: anchor)
                #expect(WindowGeometry.macRect(from: backToWindows, anchoredTo: anchor) == mac)

                // The topology-taking overload must be the same function.
                #expect(WindowGeometry.macRect(from: probe, in: topology) == mac)
                #expect(WindowGeometry.windowsRect(from: mac, in: topology) == probe)
            }

            // A mac-space start that was never produced by a forward conversion: the display's
            // own frame in points, plus a fractional-point rect, since AppKit frames are not
            // obliged to be integral.
            let macStarts = [
                topology.displays[index].frameInPoints,
                MacRect(x: topology.displays[index].origin.x + 12.5,
                        y: topology.displays[index].origin.y + 37.25,
                        width: 536.5, height: 521.75),
            ]
            for macStart in macStarts {
                let windows = WindowGeometry.windowsRect(from: macStart, anchoredTo: anchor)
                #expect(WindowGeometry.macRect(from: windows, anchoredTo: anchor) == macStart)
            }
        }
    }

    @Test("point round-trip is the exact identity in both directions across scales and screen offsets",
          arguments: WindowGeometryFixtures.scales, WindowGeometryFixtures.layouts)
    func pointRoundTripIsIdentityAcrossScalesAndOffsets(_ scale: Double, _ layout: ScreenLayoutFixture) throws {
        let topology = try #require(layout.topology(scale: scale))
        let anchor = topology.flipAnchor

        for index in topology.displays.indices {
            let frame = try #require(topology.frameInRemotePixels(ofDisplayAt: index))

            for probe in WindowGeometryFixtures.probePoints(on: frame) {
                // Windows -> mac -> Windows.
                let mac = WindowGeometry.macPoint(from: probe, anchoredTo: anchor)
                #expect(WindowGeometry.windowsPoint(from: mac, anchoredTo: anchor) == probe)

                // mac -> Windows -> mac.
                let backToWindows = WindowGeometry.windowsPoint(from: mac, anchoredTo: anchor)
                #expect(WindowGeometry.macPoint(from: backToWindows, anchoredTo: anchor) == mac)

                #expect(WindowGeometry.macPoint(from: probe, in: topology) == mac)
                #expect(WindowGeometry.windowsPoint(from: mac, in: topology) == probe)
            }
        }
    }

    /// The rect and point transforms must stay in agreement under scale too -- the same
    /// cross-check `pointMatchesZeroSizeRect` makes at 1x, re-run across the whole fixture
    /// matrix. A zero-height rect has no `- height` term to apply, so the two formulas must
    /// coincide exactly; if a future edit scales one of them and not the other, this catches
    /// it even where the round-trip identity (which is symmetric in the error) would not.
    @Test("the point transform agrees with a zero-size rect at every scale and offset",
          arguments: WindowGeometryFixtures.scales, WindowGeometryFixtures.layouts)
    func pointAgreesWithZeroSizeRectAcrossScalesAndOffsets(_ scale: Double, _ layout: ScreenLayoutFixture) throws {
        let topology = try #require(layout.topology(scale: scale))
        let anchor = topology.flipAnchor

        for index in topology.displays.indices {
            let frame = try #require(topology.frameInRemotePixels(ofDisplayAt: index))
            for probe in WindowGeometryFixtures.probePoints(on: frame) {
                let mac = WindowGeometry.macPoint(from: probe, anchoredTo: anchor)
                let asRect = WindowGeometry.macRect(
                    from: WindowsRect(x: probe.x, y: probe.y, width: 0, height: 0),
                    anchoredTo: anchor
                )
                #expect(mac.x == asRect.x)
                #expect(mac.y == asRect.y)
            }
        }
    }

    /// Round-trip identity alone would still pass if the scale were silently ignored (an
    /// identity is symmetric in its own mistakes), so this pins the actual numbers down.
    ///
    /// The layout is `docs/plans/phase3.md:219`'s own planned 2x test session: the 2560x1440
    /// panel switched to "looks like 1280x720", which is a zero-downsample exact 2x. NOTE what
    /// this test is and is not: it is offline coverage for the arithmetic that a
    /// `remotePixelsPerPoint == 2` session would need. It is not a claim that any session runs
    /// at 2x today -- reaching that requires the `DesktopScaleFactor` advertising W3 owns, and
    /// M1's MUST-NOT list forbids it.
    @Test("at remotePixelsPerPoint == 2 the conversion really halves, and the 1x answer differs")
    func scaleIsActuallyApplied() {
        let scaled = Self.anchor(720, remotePixelsPerPoint: 2, widthInPoints: 1280)
        let unscaled = Self.anchor(720, remotePixelsPerPoint: 1, widthInPoints: 1280)

        // 1024x768 remote pixels at remote (640, 200):
        //   x = 640/2 = 320, w = 1024/2 = 512, h = 768/2 = 384
        //   y = 720 - 200/2 - 768/2 = 720 - 100 - 384 = 236
        let windows = WindowsRect(x: 640, y: 200, width: 1024, height: 768)
        let mac = WindowGeometry.macRect(from: windows, anchoredTo: scaled)
        #expect(mac == MacRect(x: 320, y: 236, width: 512, height: 384))
        #expect(WindowGeometry.windowsRect(from: mac, anchoredTo: scaled) == windows)

        // The same input under a 1x anchor must NOT agree -- i.e. the factor is load-bearing,
        // not decorative.
        #expect(WindowGeometry.macRect(from: windows, anchoredTo: unscaled) != mac)
        #expect(WindowGeometry.macRect(from: windows, anchoredTo: unscaled)
                == MacRect(x: 640, y: 720 - 200 - 768, width: 1024, height: 768))

        // Points scale the same way, without the height term.
        let point = WindowsPoint(x: 640, y: 200)
        #expect(WindowGeometry.macPoint(from: point, anchoredTo: scaled) == MacPoint(x: 320, y: 620))
        #expect(WindowGeometry.windowsPoint(from: MacPoint(x: 320, y: 620), anchoredTo: scaled) == point)

        // Width and height are pure scalings -- no anchor term leaks into them.
        #expect(mac.width * 2 == windows.width)
        #expect(mac.height * 2 == windows.height)
    }

    /// At `remotePixelsPerPoint == 1` -- every configuration that exists today -- the new
    /// signature must compute bit-for-bit what the pre-M1 one did. This is the "the unit
    /// separation changed no behavior" claim M1's acceptance makes (§3 验收, replay-gate
    /// clause), asserted directly rather than inferred from the suite still being green.
    @Test("at scale 1 the topology-anchored conversion equals the pre-M1 arithmetic, exactly",
          arguments: [
            WindowsRect(x: 0, y: 0, width: 800, height: 600),
            WindowsRect(x: -1920, y: -300, width: 1920, height: 300),
            WindowsRect(x: 250, y: 940, width: 640, height: 480),
            WindowsRect(x: -37, y: 1200, width: 1, height: 1),
            WindowsRect(x: 338, y: 62, width: 494, height: 500), // the real-host About window
          ])
    func scaleOneReproducesThePreM1Arithmetic(_ windowsRect: WindowsRect) {
        let height = Self.primaryHeight
        let anchor = Self.anchor(height)

        // The literal pre-M1 expressions from `WindowGeometry.swift` before this milestone.
        let expectedMac = MacRect(
            x: windowsRect.x,
            y: height - windowsRect.y - windowsRect.height,
            width: windowsRect.width,
            height: windowsRect.height
        )
        #expect(WindowGeometry.macRect(from: windowsRect, anchoredTo: anchor) == expectedMac)
        #expect(WindowGeometry.windowsRect(from: expectedMac, anchoredTo: anchor) == WindowsRect(
            x: expectedMac.x,
            y: height - expectedMac.y - expectedMac.height,
            width: expectedMac.width,
            height: expectedMac.height
        ))

        let windowsPoint = WindowsPoint(x: windowsRect.x, y: windowsRect.y)
        #expect(WindowGeometry.macPoint(from: windowsPoint, anchoredTo: anchor)
                == MacPoint(x: windowsPoint.x, y: height - windowsPoint.y))
        #expect(WindowGeometry.windowsPoint(from: MacPoint(x: windowsPoint.x, y: height - windowsPoint.y),
                                            anchoredTo: anchor) == windowsPoint)
    }
    // `deprecatedShimsForwardToAScaleOneAnchor` stood here from wave 1 until wave 3. It pinned the
    // four `primaryMonitorHeight:` shims' forwarding to a scale-1 anchor for exactly as long as
    // those shims sat on the live window-placement path. L9 deleted the shims once the last call
    // site (`Tools/window-smoke/main.swift`'s `evaluateMoveResizeLeg`) migrated onto the topology
    // entries, and this test went with them, as ADR-0015 §9's L9 row and the shims' own header
    // both required. Nothing is left uncovered by its removal: it only ever asserted that the
    // deleted forwarders agreed with the `anchoredTo:` entries the rest of this suite exercises
    // directly.
}

// MARK: - Fixtures for the scale × offset matrix

/// A multi-screen layout, parameterised over the scale every display in it runs at.
///
/// Uniform scale per layout on purpose: the anchor takes the PRIMARY's scale, so a mixed-scale
/// layout would exercise "which display governs this window" -- an open ADR-0015 question
/// (U1's per-window/per-surface half) that no lane may answer. Mixed scale IS covered where it
/// is well-defined, in `DisplayTopologyFixtures.union`'s bounding-box row.
struct ScreenLayoutFixture: Sendable, CustomStringConvertible {
    let name: String
    /// Secondary display origins in mac points, relative to a primary whose own origin is
    /// (0, 0). Empty means a single-display layout.
    let secondaryOriginsInPoints: [MacPoint]

    var description: String { name }

    /// Primary is always 1920x1080 POINTS; the scale multiplies its remote-pixel extent, not
    /// its point extent, which is what a "looks like NxM" display mode actually does.
    func topology(scale: Double) -> DisplayTopology? {
        let displayScale = DisplayScale(remotePixelsPerPoint: scale, backingPixelsPerPoint: scale)
        let primary = DisplayTopology.Display(
            origin: MacPoint(x: 0, y: 0),
            size: MacSize(width: 1920, height: 1080),
            scale: displayScale,
            isPrimary: true
        )
        let secondaries = secondaryOriginsInPoints.map {
            DisplayTopology.Display(origin: $0, size: MacSize(width: 1920, height: 1080),
                    scale: displayScale, isPrimary: false)
        }
        return DisplayTopology(displays: [primary] + secondaries)
    }
}

enum WindowGeometryFixtures {
    /// `scale ∈ {1, 2}` exactly as M1's acceptance names it. 1 is today's real configuration;
    /// 2 is the offline fixture for the mode-switch session phase3.md §8.1② plans.
    static let scales: [Double] = [1, 2]

    /// Every placement that produces a distinct sign pattern in Windows space, plus a
    /// three-display layout so nothing quietly assumes "at most two".
    static let layouts: [ScreenLayoutFixture] = [
        ScreenLayoutFixture(name: "single display", secondaryOriginsInPoints: []),
        ScreenLayoutFixture(name: "secondary right", secondaryOriginsInPoints: [MacPoint(x: 1920, y: 0)]),
        ScreenLayoutFixture(name: "secondary left (negative Windows x)",
                            secondaryOriginsInPoints: [MacPoint(x: -1920, y: 0)]),
        ScreenLayoutFixture(name: "secondary above (negative Windows y)",
                            secondaryOriginsInPoints: [MacPoint(x: 0, y: 1080)]),
        ScreenLayoutFixture(name: "secondary left and above (both negative)",
                            secondaryOriginsInPoints: [MacPoint(x: -1920, y: 1080)]),
        ScreenLayoutFixture(name: "secondary below and right (positive Windows y past the primary)",
                            secondaryOriginsInPoints: [MacPoint(x: 1920, y: -1080)]),
        ScreenLayoutFixture(name: "three displays: left, above, right",
                            secondaryOriginsInPoints: [
                                MacPoint(x: -1920, y: 0),
                                MacPoint(x: 0, y: 1080),
                                MacPoint(x: 1920, y: 0),
                            ]),
        ScreenLayoutFixture(name: "secondary offset diagonally by a non-multiple of its own size",
                            secondaryOriginsInPoints: [MacPoint(x: -777, y: 333)]),
    ]

    /// Probes anchored to a specific display's Windows-space frame, so each layout exercises
    /// coordinates in the region that layout actually occupies -- including the negative ones.
    ///
    /// Odd offsets and odd sizes are deliberate: at scale 2 they produce half-point mac values,
    /// which is where a rounding step sneaking into a conversion would show up.
    ///
    /// What they do NOT catch, stated because the earlier version of this comment claimed
    /// otherwise and r1 review disproved it by mutation: rewriting `macRect`'s Y term as
    /// `primaryHeight - (y + height)/s` leaves every test in this file green. It cannot be
    /// otherwise -- at `s ∈ {1, 2}` with dyadic inputs both groupings are exact, which is
    /// precisely what ADR §9's floating-point clause asserts. The grouping is chosen for
    /// textual identity with the pre-M1 source at `s == 1` and is protected by
    /// `scaleOneReproducesThePreM1Arithmetic` plus source review, not by a discriminating
    /// assertion; there is nothing here to discriminate, and a test pretending otherwise would
    /// be worse than none.
    static func probeRects(on frame: WindowsRect) -> [WindowsRect] {
        [
            // Flush with the display's own top-left corner.
            WindowsRect(x: frame.x, y: frame.y, width: 640, height: 480),
            // Flush with its bottom-right corner.
            WindowsRect(x: frame.x + frame.width - 640, y: frame.y + frame.height - 480,
                        width: 640, height: 480),
            // Odd offsets and odd extents, interior.
            WindowsRect(x: frame.x + 337, y: frame.y + 129, width: 501, height: 373),
            // Straddling the display's top-left corner -- i.e. partly on a neighbour, which is
            // the case a per-display scale rule would eventually have to answer for.
            WindowsRect(x: frame.x - 101, y: frame.y - 97, width: 203, height: 199),
            // Degenerate but legal: a zero-size rect, which is what the point transform must
            // agree with.
            WindowsRect(x: frame.x + 1, y: frame.y + 1, width: 0, height: 0),
        ]
    }

    static func probePoints(on frame: WindowsRect) -> [WindowsPoint] {
        [
            WindowsPoint(x: frame.x, y: frame.y),
            WindowsPoint(x: frame.x + frame.width, y: frame.y + frame.height),
            WindowsPoint(x: frame.x + 337, y: frame.y + 129),
            WindowsPoint(x: frame.x - 101, y: frame.y - 97),
        ]
    }
}

// MARK: - The left border by style x DPI tier (ADR-0018 §5.2 增补二 item 2)

/// The DPI half of ADR-0015 §7 (a)'s trigger, answered at last. `WindowGeometryTests`'s own
/// `clientWindowMoveLeftBorderIsStyleKeyed` above pins the WINDOW half (the two 1x values, 5 and
/// 7, measured on one host at one DPI); this suite pins the second axis the ADR's table adds,
/// and -- the point of keeping both suites -- pins that adding it did NOT move the first.
///
/// WHAT THIS SUITE DOES NOT CLAIM: the 192-DPI column has n=1 per cell, and its "style unknown"
/// cell was never measured at all -- it is the non-THICKFRAME row by the same fail-closed rule
/// the 96 column already follows, not a reading. The seam's own doc comment carries that.
@Suite("WindowGeometry.clientWindowMoveLeftBorder, keyed on style x DPI tier")
struct WindowGeometryDPITierTests {
    /// F-R1's Notepad: `WS_MAXIMIZEBOX | WS_MINIMIZEBOX | WS_THICKFRAME | WS_SYSMENU`.
    static let thickFrameStyle: UInt32 = 0x000F_0000
    /// The About dialog: `WS_POPUP | WS_SYSMENU`, no `WS_THICKFRAME`.
    static let aboutStyle: UInt32 = 0x8008_0000
    /// `WS_THICKFRAME` alone -- the bit is what decides, not the rest.
    static let thickFrameBitAlone: UInt32 = 0x0004_0000
    /// Chrome bits without `WS_THICKFRAME`.
    static let chromeWithoutThickFrame: UInt32 = 0x000B_0000

    /// The table, both columns, all four measured cells (ADR-0018 §5.2 增补二 item 2, from the
    /// 2026-09-15 hostrect and hostrect-keep records' `B = ef.l - wr.l` readings).
    @Test("the four cells: non-THICKFRAME 7/11, THICKFRAME 5/10")
    func theFourMeasuredCells() {
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.aboutStyle, tier: .dpi96) == 7)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.thickFrameStyle, tier: .dpi96) == 5)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.aboutStyle, tier: .dpi192) == 11)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.thickFrameStyle, tier: .dpi192) == 10)
        // The bit, not the rest of the style word, is what picks the row -- in BOTH columns.
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.thickFrameBitAlone, tier: .dpi96) == 5)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.thickFrameBitAlone, tier: .dpi192) == 10)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.chromeWithoutThickFrame, tier: .dpi96) == 7)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.chromeWithoutThickFrame, tier: .dpi192) == 11)
        // Stated as the per-column DELTA too: a table that returned one column for both tiers,
        // or swapped the rows, still produces four plausible-looking border values.
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.aboutStyle, tier: .dpi192)
            - WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.aboutStyle, tier: .dpi96) == 4)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.thickFrameStyle, tier: .dpi192)
            - WindowGeometry.clientWindowMoveLeftBorder(forStyle: Self.thickFrameStyle, tier: .dpi96) == 5)
    }

    /// `style == 0` is "no order ever carried `WINDOW_ORDER_FIELD_STYLE`", not a measurement --
    /// the seam's own doc comment explains why it keeps the non-THICKFRAME value. Adding a DPI
    /// axis does not add a measurement for it: it stays on that row in BOTH columns.
    @Test("style 0 falls to the non-THICKFRAME row in both tiers")
    func styleZeroFallsToTheNonThickFrameRowInBothTiers() {
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: 0, tier: .dpi96) == 7)
        #expect(WindowGeometry.clientWindowMoveLeftBorder(forStyle: 0, tier: .dpi192) == 11)
    }

    /// The two 192-DPI values are named, so an edit cannot swap them without a red test -- the
    /// same discipline `measuredLeftBordersKeepTheirValues` applies to the 96-DPI pair.
    @Test("the two 192 DPI borders keep their measured values")
    func measured192BordersKeepTheirValues() {
        #expect(WindowGeometry.aboutCalibratedClientWindowMoveLeftBorder192 == 11)
        #expect(WindowGeometry.thickFrameClientWindowMoveLeftBorder192 == 10)
    }

    /// The tier is decided by what THIS SESSION advertised in `TS_UD_CS_CORE`, not by the local
    /// display's scale: the fixture's `none` knob advertises nothing while the display is still
    /// 2x, and those runs were told 96-DPI-equivalent. 200 is the only value with a 192 reading
    /// behind it; everything else -- 0 (nothing advertised), 100, and any value nobody measured
    /// -- falls closed onto today's row.
    @Test("the tier comes from the advertised DesktopScaleFactor, and only 200 leaves the 96 row")
    func tierIsDerivedFromTheAdvertisedDesktopScale() {
        #expect(WindowGeometry.DPITier(advertisedDesktopScaleFactor: 200) == .dpi192)
        #expect(WindowGeometry.DPITier(advertisedDesktopScaleFactor: 100) == .dpi96)
        #expect(WindowGeometry.DPITier(advertisedDesktopScaleFactor: 0) == .dpi96)
        #expect(WindowGeometry.DPITier(advertisedDesktopScaleFactor: 150) == .dpi96)
        #expect(WindowGeometry.DPITier(advertisedDesktopScaleFactor: 300) == .dpi96)
        #expect(WindowGeometry.DPITier(advertisedDesktopScaleFactor: 1) == .dpi96)
    }

    /// The predicate behind the call site's one-line fallback log: 0 and 100 are ordinary (they
    /// ARE today's row, deliberately), 200 has its own row, and anything else is a value this
    /// project has no reading for and is silently treated as 96 -- which is the thing worth
    /// saying out loud once.
    @Test("isUnmeasuredAdvertisement is true for exactly the values that are neither 0, 100 nor 200")
    func unmeasuredAdvertisementPredicate() {
        #expect(WindowGeometry.DPITier.isUnmeasuredAdvertisement(150))
        #expect(WindowGeometry.DPITier.isUnmeasuredAdvertisement(300))
        #expect(WindowGeometry.DPITier.isUnmeasuredAdvertisement(1))
        #expect(WindowGeometry.DPITier.isUnmeasuredAdvertisement(99))
        #expect(WindowGeometry.DPITier.isUnmeasuredAdvertisement(201))
        #expect(!WindowGeometry.DPITier.isUnmeasuredAdvertisement(0))
        #expect(!WindowGeometry.DPITier.isUnmeasuredAdvertisement(100))
        #expect(!WindowGeometry.DPITier.isUnmeasuredAdvertisement(200))
    }

    /// 1x BYTE-IDENTITY, as one assertion: the legacy one-argument seam -- the only one every
    /// pre-lane caller and every pre-lane pin goes through -- IS the 96 column, for every style
    /// row this project has, including the unknown-style fallback and a style word with every
    /// bit set. A lane that quietly re-pointed it at the 192 column would leave
    /// `clientWindowMoveLeftBorderIsStyleKeyed` above red; a lane that re-pointed it at a THIRD
    /// set of numbers would leave this red instead.
    @Test("the legacy one-argument function is exactly the 96 DPI column, row for row")
    func legacyFunctionIsTheNinetySixColumn() {
        let styles: [UInt32] = [
            0, Self.thickFrameBitAlone, Self.chromeWithoutThickFrame, Self.thickFrameStyle,
            Self.aboutStyle, 0x800F_0000, 0xFFFF_FFFF,
        ]
        for style in styles {
            #expect(
                WindowGeometry.clientWindowMoveLeftBorder(forStyle: style)
                    == WindowGeometry.clientWindowMoveLeftBorder(forStyle: style, tier: .dpi96),
                "style \(String(style, radix: 16))"
            )
        }
    }

    /// ADR-0018 §5.2 增补二 item 2 and ADR-0015 §7 (a) both rule out "the border scales with the
    /// display" BY NAME: the two columns are separate readings (7 -> 11 is not 7 x 2), so the
    /// lookup must stay a table. Pinned on the function's BODY rather than on the file, because
    /// the doc comment above it legitimately DISCUSSES `rasterScale` -- a bare name count would
    /// read that prose as code (project memory: source pins must match call shapes, not names).
    @Test("the tiered lookup's body is a table: no rasterScale term, no multiplication, no division")
    func theTieredLookupBodyIsATableNotArithmetic() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let src = try String(
            contentsOf: root.appendingPathComponent("Packages/MacdowsCore/Sources/MacdowsCore/WindowGeometry.swift"),
            encoding: .utf8
        )
        let signature = "public static func clientWindowMoveLeftBorder(forStyle style: UInt32, tier: DPITier) -> Double {"
        let start = try #require(src.range(of: signature), "the tiered lookup's signature moved -- re-anchor this pin")
        // Brace-matched from the signature onward, so what is examined is the BODY and nothing
        // above it. The first brace encountered is the body's own (the signature carries none).
        var depth = 0
        var body = ""
        for character in src[start.lowerBound...] {
            if character == "{" { depth += 1 }
            if depth > 0 { body.append(character) }
            if character == "}" {
                depth -= 1
                if depth == 0 { break }
            }
        }
        #expect(body.hasPrefix("{") && body.hasSuffix("}"))
        #expect(!body.contains("rasterScale"))
        #expect(!body.contains("*"))
        #expect(!body.contains("/"))
        // All four cells are returned by NAME, so each keeps its own record; a literal in the
        // body would be a number with no provenance.
        #expect(body.contains("aboutCalibratedClientWindowMoveLeftBorder"))
        #expect(body.contains("thickFrameClientWindowMoveLeftBorder"))
        #expect(body.contains("aboutCalibratedClientWindowMoveLeftBorder192"))
        #expect(body.contains("thickFrameClientWindowMoveLeftBorder192"))
    }

}

/// Shape pins on this lane's two new seams (adr/0018 §5.2 增补五), beside the value pins in
/// `WindowGeometryTests`: what the bodies may and may not contain.
@Suite("the outbound outset and rule R, as shapes")
struct WindowGeometryOutboundRectShapeTests {

    /// The outset is a plain ADDITION of the same `B` on three edges, with NO scale factor --
    /// the same shape claim the tiered lookup above makes about itself, for the same reason: a
    /// `* rasterScale` here would reproduce one measured cell (THICKFRAME 5 -> 10) and get the
    /// other wrong (About 7 -> 11), which is exactly the linear model ADR-0015 §7 (a) rules out
    /// by name. Pinned on the BODY because the arithmetic is what carries the claim; the
    /// numbers themselves are pinned by `clientWindowMoveRectOutsetsTheVisibleRect`.
    @Test("the outbound outset adds the measured border, and multiplies nothing")
    func theOutsetBodyAddsTheBorderAndMultipliesNothing() throws {
        let body = try Self.body(
            ofFunctionWithSignature:
                "public static func clientWindowMoveRect(",
            in: "Packages/MacdowsCore/Sources/MacdowsCore/WindowGeometry.swift"
        )
        #expect(!body.contains("rasterScale"))
        // `*` AND `/` BOTH: the shape being forbidden is "scaled by something", and a scaling can
        // be written either way (`border * 2` or `border / 0.5`) -- forbidding only the
        // multiplication would leave the other spelling of the same mistake unpinned. Neither
        // operator has any legitimate use in an outset that adds one measured quantity to three
        // edges (gate r1 m6: this reason used to name only `* rasterScale`).
        #expect(!body.contains("*"))
        #expect(!body.contains("/"))
        // The left edge is DELEGATED, never re-derived: that is what keeps every pre-lane `left`
        // measurement applying byte for byte.
        #expect(body.contains("clientWindowMoveLeft(fromVisibleLeft: visible.x, measuredLeftBorder: border)"))
        // Top is the visible top, untouched -- the frame's top member measured 0 in every model.
        #expect(body.contains("top: visible.y,"))
        // Right and bottom each add the border exactly once.
        #expect(body.components(separatedBy: "+ border").count - 1 == 2)
    }

    /// Rule R decides the two axes INDEPENDENTLY -- the rect-level seam calls the scalar rule
    /// exactly twice, and does not touch the origin. A single shared decision (e.g. "snap both
    /// if either is within tolerance") would keep every scalar case green.
    @Test("the rect-level snap calls the scalar rule once per axis and leaves the origin alone")
    func theRectLevelSnapCallsTheScalarRuleOncePerAxis() throws {
        let body = try Self.body(
            ofFunctionWithSignature:
                "public static func snappedToLastReportedSize(",
            in: "Packages/MacdowsCore/Sources/MacdowsCore/WindowGeometry.swift"
        )
        #expect(body.components(separatedBy: "snapToLastReportedDimension(").count - 1 == 2)
        #expect(body.contains("x: visible.x, y: visible.y,"))
    }

    /// Brace-matched from a function's signature onward, so what is examined is the BODY and
    /// nothing above it -- the same reader `WindowGeometryDPITierTests
    /// .theTieredLookupBodyIsATableNotArithmetic` works inline. Written out a second time here
    /// rather than refactored out of that pin: that pin is frozen evidence for another lane, and
    /// a pin that changes shape stops being the same pin.
    ///
    /// CODE ONLY: every `//`-to-end-of-line comment is stripped BEFORE the brace match, the same
    /// discipline `RemoteWindowRegistryOutboundRectPinTests.registryCode()` follows (gate r1 m5:
    /// the two readers disagreed, and the pins here are NEGATIVE -- `!contains("*")` and friends
    /// -- so an unstripped reader would turn any future explanatory comment inside one of these
    /// bodies into a mystery red). Same known blind spot as that reader: a `//` inside a string
    /// literal truncates its line, which can only LOSE text and so can only make a POSITIVE pin
    /// red -- the safe direction. (The older inline reader above does not strip, which is why
    /// its own pins are positive `contains` checks plus three negatives over a body that is a
    /// pure `switch`.)
    private static func body(ofFunctionWithSignature signature: String, in relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let raw = try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
        let src = raw
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                guard let marker = line.range(of: "//") else { return line }
                return line[line.startIndex..<marker.lowerBound]
            }
            .joined(separator: "\n")
        let start = try #require(src.range(of: signature), "\(signature) moved -- re-anchor this pin")
        var depth = 0
        var body = ""
        for character in src[start.lowerBound...] {
            if character == "{" { depth += 1 }
            if depth > 0 { body.append(character) }
            if character == "}" {
                depth -= 1
                if depth == 0 { break }
            }
        }
        #expect(body.hasPrefix("{") && body.hasSuffix("}"))
        return body
    }
}
