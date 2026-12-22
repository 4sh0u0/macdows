#import <Foundation/Foundation.h>
#import <IOSurface/IOSurface.h>

NS_ASSUME_NONNULL_BEGIN

/// ADR-0017 §4 row A2 / adr/0005 §2: the RDPGFX decode path is "intact" when both
/// `RdpgfxClientContext::SurfaceCommand` and `::UpdateSurfaces` are installed.
/// `gdi_graphics_pipeline_init_ex` nulls both when `FreeRDP_DeactivateClientDecoding` is TRUE,
/// and the symptom of that drifting upstream is "black window, zero errors" -- so the bridge
/// checks this explicitly when the channel comes up, refuses the session and surfaces the
/// refusal as a distinct `-lastConnectError`. It used to be a `WINPR_ASSERT` (libc `assert`):
/// that aborts the whole process instead of refusing one session, vanishes under any build
/// configuration that defines NDEBUG (this project's Release does not today -- verified by gate
/// a2-gfx-invariant r1 -- but nothing pins that), and cannot be exercised headlessly. Pure
/// predicate over the two callback pointers (opaque, so this ObjC header stays free of FreeRDP
/// types); exposed so the App test bundle can pin its meaning.
FOUNDATION_EXPORT BOOL CRBGfxDecodePathIntact(const void *_Nullable surfaceCommand,
                                              const void *_Nullable updateSurfaces);

/// One control-lane event delivered by `-[CRSession drainEventsWithHandler:]`.
///
/// Pure Objective-C, matching adr/0005 §5's "the bridge exposes only an ObjC header
/// externally, never C++" — this class is a lightweight, immutable snapshot of one `CrdpEvent` (the C POD event struct
/// defined by the CRDPQueue package), translated at the ObjC boundary so nothing C/C++
/// ever crosses `CRSession.h`. Only the fields relevant to `kind` are meaningful; the rest
/// hold their zero/nil default.
typedef NS_ENUM(NSInteger, CRDPEventKind) {
    CRDPEventKindWindowCreate,
    CRDPEventKindWindowUpdate,
    CRDPEventKindWindowDelete,
    CRDPEventKindWindowIcon,
    CRDPEventKindNotifyIconCreate,
    CRDPEventKindNotifyIconUpdate,
    CRDPEventKindNotifyIconDelete,
    CRDPEventKindMonitoredDesktop,
    CRDPEventKindExecResult,
    CRDPEventKindHandshakeFlags,
    CRDPEventKindSurfaceMapped,
    CRDPEventKindDisconnected,
    /// W4b: a frame became ready for `surfaceId` — the doorbell for
    /// `-copyPublishedSurface:`. Carries no pixels itself (adr/0005 §2: this is a
    /// notification, not a copy of the frame state).
    CRDPEventKindFrameReady,
    /// adr/0008 §1: ServerLocalMoveSize. NOT verified against any real capture (adr/0008
    /// §0's caveat — the six phase05 samples never dragged/resized a window); W3's first
    /// live occurrence is a verification event for this shape, not an already-proven one.
    CRDPEventKindLocalMoveSize,
    /// adr/0008 §1: ServerMinMaxInfo.
    CRDPEventKindMinMaxInfo,
    /// adr/0008 §1: ServerZOrderSync — a boundary marker only, carries no Z-order array
    /// (see `windowId`'s own doc comment below).
    CRDPEventKindZOrderSync,
};

@interface CRDPEvent : NSObject

@property (nonatomic, readonly) CRDPEventKind kind;
/// The session generation this event was stamped with at post time. Always equal to
/// `-[CRSession currentGeneration]` as observed by the drain call that delivered this
/// event — events from a stale generation are filtered out before ever reaching a
/// drain handler (adr/0005 §3), so this field is mostly useful for logging/diagnostics.
@property (nonatomic, readonly) uint32_t generation;

/// WindowCreate/Update/Delete/Icon, NotifyIconCreate/Update/Delete (window owner),
/// MonitoredDesktop.activeWindowId (adr/0008 §0: `0xFFFFFFFF` when no window on that
/// desktop currently has focus — callers MUST treat that sentinel as "no active window",
/// never as a literal windowId), LocalMoveSize/MinMaxInfo.windowId. Also reused
/// (adr/0008 §1) for ZOrderSync.windowIdMarker — despite the field name, that is NOT a
/// real window id, just an opaque Z-order sync boundary marker; never perform a
/// windowId-keyed lookup against it.
@property (nonatomic, readonly) uint32_t windowId;
/// NotifyIconCreate/Update/Delete only.
@property (nonatomic, readonly) uint32_t notifyIconId;

/// NotifyIconCreate/Update only. `NOTIFY_ICON_STATE_ORDER.toolTip` (adr/0013 §1), the tray
/// icon's own hover text — transcoded UTF-16→UTF-8 and truncated through the same
/// `crdpq_text_t` path `title` above uses. `nil` (NOT an empty string) when the order didn't
/// carry `WINDOW_ORDER_FIELD_NOTIFY_TIP`: notify-icon orders are delta-shaped like window
/// orders, so "the order said nothing" and "the order set it to empty" are different facts
/// and a consumer must be able to keep a previously-known tooltip across the first. This is
/// deliberately unlike `title`, which uses `@""` for its absent case — that property predates
/// the distinction being expressible and is left alone rather than churned.
@property (nonatomic, readonly, nullable) NSString *toolTip;
/// NotifyIconCreate/Update only. The tray icon's pixels, premultiplied RGBA8888, top-down,
/// `iconWidth * 4` bytes per row and `iconWidth * iconHeight * 4` bytes total (adr/0013 §2 —
/// `crdpq_icon_convert` does the DIB decode on T_rdp; this is already-converted output, not
/// wire bytes). `nil` when the order carried no icon, when the icon was refused
/// (see `iconSkipped`), or when the referenced side-store slot was recycled before this
/// event was drained — all three are the same thing to a consumer: show a placeholder.
/// Copied out of the store under its own lock at drain time, so this object's lifetime is
/// wholly independent of the session's (adr/0013 §3).
@property (nonatomic, readonly, nullable) NSData *iconRGBA;
/// NotifyIconCreate/Update only. Dimensions of `iconRGBA`, both 0 when it is `nil`. Bounded
/// by `CRDPQ_ICON_MAX_DIM` (48) — an icon larger than that is refused rather than downscaled
/// (`iconSkipped`), since scaling policy belongs to the AppKit layer that knows the menu
/// bar's own metrics, not to this transport.
@property (nonatomic, readonly) uint32_t iconWidth;
@property (nonatomic, readonly) uint32_t iconHeight;
/// NotifyIconCreate/Update only. `YES` iff the order DID carry an icon that this client
/// refused: oversize/unsupported-bpp/self-inconsistent bitmap fields, side-store slot
/// exhaustion, or the deferred CACHED_ICON variant (adr/0013 §2). adr/0008 §4's fail-open
/// contract applies — the consumer shows its placeholder and counts this; it is evidence
/// that a real icon existed and was dropped, which a plain `iconRGBA == nil` can't express.
@property (nonatomic, readonly) BOOL iconSkipped;
/// NotifyIconCreate/Update only. `YES` iff `iconSkipped`'s cause was specifically the
/// deferred CACHED_ICON variant (a cacheId/cacheEntry reference, adr/0013 §2) — always
/// accompanied by `iconSkipped == YES`. Split out (R1 review finding 3, confirmed live:
/// real Win11 sessions re-send their own tray icons as cache references routinely) so a
/// consumer can count deferred-protocol evidence separately from genuine converter/store
/// failures.
@property (nonatomic, readonly) BOOL iconCached;
/// NotifyIconCreate/Update only. `NOTIFY_ICON_STATE_ORDER.version` (freerdp/window.h),
/// meaningful only when `notifyIconVersionPresent` is `YES` — the order's
/// `WINDOW_ORDER_FIELD_NOTIFY_VERSION` (0x8) bit; upstream only parses the field inside that
/// bit's `if` in `update_read_notification_icon_state_order` (libfreerdp/core/window.c), so a bare
/// 0 here without the flag means "the order said nothing about the version", never "version 0".
///
/// **Observation only (adr/0014 §7)**: nothing in this client's behavior depends on it. It
/// exists because MS-RDPERP attaches a version precondition to the `NIN_*`/`WM_CONTEXTMENU`
/// notify messages, and adr/0014 §1 deliberately ships the version-free
/// `WM_LBUTTONDOWN`/`WM_LBUTTONUP` pair instead precisely because that precondition was
/// invisible to us. Counting what real servers actually send is the evidence a later round
/// needs before that choice can be revisited.
@property (nonatomic, readonly) uint32_t notifyIconVersion;
/// NotifyIconCreate/Update only. `YES` iff this order carried
/// `WINDOW_ORDER_FIELD_NOTIFY_VERSION` — see `notifyIconVersion` above.
@property (nonatomic, readonly) BOOL notifyIconVersionPresent;
/// WindowCreate/Update.fieldFlags; MonitoredDesktop.fieldFlags. Gates which of
/// offsetX/offsetY (together), width/height (together), and show below are actually
/// meaningful for a given WindowUpdate — an unset bit means "unchanged from this window's
/// prior state", not "reset to zero" (TS_WINDOW_STATE_ORDER is a delta structure; see
/// MacdowsCore's WindowModel.swift, the canonical reference for these bit values, even
/// though this class doesn't share its constants directly — adr/0005 §5 keeps this
/// transport-level type free of that merge policy, exactly like crdpq.h's own C layer).
@property (nonatomic, readonly) uint32_t fieldFlags;
/// WindowCreate/Update only. Empty string (not nil) when the underlying order didn't set
/// WINDOW_ORDER_FIELD_TITLE for this delta.
@property (nonatomic, readonly) NSString *title;
/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the offset bit
/// (0x0800). Windows-space desktop offset, top-left origin, Y down — feed straight into
/// `MacdowsCore.WindowGeometry.macRect(from:in:)` (the `DisplayTopology`-taking M1 signature;
/// the pre-M1 `primaryMonitorHeight:` shims are gone), never used directly as an NSWindow
/// frame origin.
@property (nonatomic, readonly) int32_t offsetX;
@property (nonatomic, readonly) int32_t offsetY;
/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the size bit (0x0400).
@property (nonatomic, readonly) uint32_t windowWidth;
@property (nonatomic, readonly) uint32_t windowHeight;
/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the show bit (0x0010).
/// `WINDOW_HIDE` (0) means hidden; any other value (`WINDOW_SHOW_MINIMIZED`=2,
/// `WINDOW_SHOW_MAXIMIZED`=3, `WINDOW_SHOW`=5, per freerdp/window.h) means shown in some
/// form — W4b's rendering layer only distinguishes hidden-vs-shown, not which shown state
/// (Z-order/minimize/restore fidelity is Phase 2, adr/0005 §7).
@property (nonatomic, readonly) uint32_t show;
/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the style bit (0x0008,
/// which gates BOTH `style` and `styleEx` together, per MacdowsCore's WindowModel.swift).
/// `TS_WINDOW_STATE_ORDER.style` (a `WS_*` bitmask, freerdp/window.h) — Phase 2 W0①'s
/// style/owner-based window filter (adr/0008 §3) is this field's first real consumer.
@property (nonatomic, readonly) uint32_t style;
/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the style bit (0x0008;
/// see `style` above). `TS_WINDOW_STATE_ORDER.extendedStyle` (a `WS_EX_*` bitmask).
@property (nonatomic, readonly) uint32_t styleEx;
/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the owner bit (0x0002,
/// `WINDOW_ORDER_FIELD_OWNER`). `TS_WINDOW_STATE_ORDER.ownerWindowId` (adr/0008 §3) — 0 is
/// a legitimate "no owner" value on the wire, not just "field absent"; callers must gate on
/// `fieldFlags` exactly like every other conditional sub-field on this class, never treat a
/// bare 0 here as authoritative without checking the bit first.
@property (nonatomic, readonly) uint32_t ownerWindowId;

/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the VIS_OFFSET bit
/// (0x1000, `WINDOW_ORDER_FIELD_VIS_OFFSET`). `TS_WINDOW_STATE_ORDER.visibleOffsetX/Y`
/// (adr/0010 §1) -- the screen-space top-left corner of the window's VISIBLE region
/// bounding box, NOT the same anchor as `offsetX`/`offsetY` above (those are
/// `windowOffsetX/Y`, the window's own origin; adr/0010 §0(b): the two agree only when the
/// window is unoccluded). Required to correctly place `visibilityRects` for an occluded
/// window (adr/0010 §2's shape transform) -- never assume `visibleOffset == windowOffset`
/// when this bit is unset; adr/0010 §3 rule 2 requires treating an unseen VIS_OFFSET as
/// "anchor unknown", not as an implicit zero or windowOffset fallback. 0 is itself a
/// legitimate value once the bit has actually been seen -- same fieldFlags-gating caveat as
/// `ownerWindowId` above.
@property (nonatomic, readonly) int32_t visibleOffsetX;
@property (nonatomic, readonly) int32_t visibleOffsetY;

/// WindowCreate/Update only. `TS_WINDOW_STATE_ORDER.clientOffsetX/Y` -- the screen-space
/// top-left corner of the window's CLIENT rectangle -- meaningful only when `fieldFlags` sets
/// `WINDOW_ORDER_FIELD_CLIENT_AREA_OFFSET` (0x4000). **remote px**, signed.
///
/// `windowClientDeltaX/Y` below is a SEPARATE field pair behind a SEPARATE bit,
/// `WINDOW_ORDER_FIELD_WND_CLIENT_DELTA` (0x8000): the client rectangle's offset from the
/// window's own origin (`offsetX`/`offsetY`). `update_read_window_state_order` in core/window.c
/// reads the two pairs in two independent `if`s, so an order may carry either, both or neither,
/// and a caller must check each bit separately -- checking one for both reads the other's zero as
/// data. Same fieldFlags-gating caveat as `ownerWindowId`/`visibleOffset*` above: 0 is a
/// legitimate value once the bit has actually been seen.
///
/// MEASUREMENT ONLY as of W3 route B step 1. The only consumer is window-smoke's
/// `[client-rect]` diagnostic line; no rendering or outbound-geometry path reads these, and
/// `rasterScale == 1` behaviour is bit-identical with and without them.
///
/// The third client-rect bit, `WINDOW_ORDER_FIELD_CLIENT_AREA_SIZE` (0x10000) with its
/// `clientAreaWidth/Height`, is not carried at all: the frozen-corpus census
/// (`ClientRectCorpusPinTests`) counts it on 0 of 202 window orders. The server states where
/// the client rectangle starts, never how big it is.
@property (nonatomic, readonly) int32_t clientOffsetX;
@property (nonatomic, readonly) int32_t clientOffsetY;
@property (nonatomic, readonly) int32_t windowClientDeltaX;
@property (nonatomic, readonly) int32_t windowClientDeltaY;

/// WindowCreate/Update only, meaningful only when `fieldFlags` sets the visibility bit
/// (0x0200, `WINDOW_ORDER_FIELD_VISIBILITY`). `TS_WINDOW_STATE_ORDER.visibilityRects`
/// (adr/0008 §2b), flattened as `[left, top, right, bottom, left, top, right, bottom, ...]`
/// — `visibilityRects.count / 4` is the number of rects actually carried (bounded by
/// `CRDPQ_MAX_VISIBILITY_RECTS`, 32); `numVisibilityRects` below is the wire's own
/// (possibly larger) count, and `visibilityRectsTruncated` says whether they differ. Not
/// yet consumed by any live rendering path (adr/0008 §6: the rects->mask algorithm is
/// adr/0010's job) — this class only carries them to the main thread unmodified.
@property (nonatomic, readonly) NSArray<NSNumber *> *visibilityRects;
/// WindowCreate/Update only. The wire's own `numVisibilityRects` — may exceed
/// `visibilityRects.count / 4` when truncated; see `crdpq_window_order_t`'s own doc
/// comment (crdpq.h) for why the wire count itself is preserved rather than just the
/// stored count.
@property (nonatomic, readonly) uint32_t numVisibilityRects;
/// WindowCreate/Update only. YES iff the server sent more rects than
/// `CRDPQ_MAX_VISIBILITY_RECTS` (32) could hold — adr/0008 §4's fail-open contract applies
/// (degrade to the full window rect, never fabricate a smaller one from a truncated set).
@property (nonatomic, readonly) BOOL visibilityRectsTruncated;

/// ExecResult.execResult; ExecResult.rawResult; ExecResult's program/file path.
@property (nonatomic, readonly) uint32_t execResult;
@property (nonatomic, readonly) uint32_t rawResult;
@property (nonatomic, readonly) NSString *program;

/// HandshakeFlags.buildNumber (also set, buildNumber-only, by the non-Ex ServerHandshake).
@property (nonatomic, readonly) uint32_t buildNumber;
/// HandshakeFlags.railHandshakeFlags (0 for the non-Ex ServerHandshake, which doesn't
/// carry this field on the wire).
@property (nonatomic, readonly) uint32_t railHandshakeFlags;

/// SurfaceMapped only. `mappedWindowId` is 64-bit, faithful to
/// RDPGFX_MAP_SURFACE_TO_WINDOW_PDU's actual wire type (real window IDs always fit in 32
/// bits, but the type stays honest about what FreeRDP hands us).
/// Also set (mappedWindowId/mappedWidth/mappedHeight left at their zero default) by
/// FrameReady, where this is simply "the surfaceId a new frame is ready for".
@property (nonatomic, readonly) uint32_t surfaceId;
@property (nonatomic, readonly) uint64_t mappedWindowId;
@property (nonatomic, readonly) uint32_t mappedWidth;
@property (nonatomic, readonly) uint32_t mappedHeight;

/// SurfaceMapped only. The GFX map order's display-scale hint —
/// `RDPGFX_MAP_SURFACE_TO_SCALED_WINDOW_PDU.targetWidth`/`targetHeight`. `CRDPEventKindSurfaceMapped`
/// covers BOTH GFX map PDUs (the plain and the scaled one are the same event here; see
/// `crdpq_surface_mapped_t`'s doc comment in crdpq.h for the full rationale), and these two
/// properties are what distinguishes them whenever the server sent a usable hint.
///
/// **SENTINEL: `(0, 0)` means "no target hint accompanied this map"** — the plain PDU, which
/// carries no such fields on the wire at all. The reason it is safe is the usable-hint argument,
/// which stands on its own — adr/0008 §5's replay-compat rule ① (an absent appended field reads
/// as 0/false) is an *analogy* worth knowing, not authority for this decision: that rule governs
/// the JSONL decoder's treatment of old recordings, and this event has no decoder path yet.
/// 0 is never a *usable* hint — a zero-area target describes an invisible surface, and FreeRDP's own
/// plain-variant handler models "no separate target" as target == mapped, not as 0 — so the
/// sentinel cannot collide with any usable server hint. It can still collide with an unusable
/// one: nothing in the protocol forbids a server sending a literal 0x0 target, and FreeRDP
/// validates neither field on receive, so such a map aliases to the plain form here. That is
/// harmless, because a zero-area hint has to be discarded either way.
/// Test BOTH against 0 before using either; a caller that wants an *effective* target must
/// apply its own `target := mapped` fallback, because this class deliberately does not — doing
/// so here would erase the one distinction these fields exist to expose.
///
/// OBSERVATION ONLY for now (phase3 M1 F2, the same posture `notifyIconVersion` already takes):
/// nothing in this project may branch rendering, window sizing, or coordinate conversion on
/// these yet. They are promoted so `target != mapped` stops being invisible to us; deciding
/// what to DO about such a case belongs to the wave that owns the DPI/scale-factor posture.
@property (nonatomic, readonly) uint32_t targetWidth;
@property (nonatomic, readonly) uint32_t targetHeight;

/// MonitoredDesktop only, meaningful only when `fieldFlags` sets the Z-order bit (0x10,
/// `WINDOW_ORDER_FIELD_DESKTOP_ZORDER`). Ordered top-to-bottom Z order (adr/0008 §2a) as
/// `NSNumber`-boxed `uint32_t` window ids — empty when that bit wasn't set for this order.
/// May hold fewer entries than `numWindowIds` if the server's own array was larger than
/// `CRDPQ_MAX_WINDOW_IDS` (96); see `windowIdsTruncated`. adr/0008 §4's fail-open contract:
/// a consumer must leave the relative order of any windowId NOT in this array untouched —
/// never infer it belongs at the bottom just because it was cut off.
@property (nonatomic, readonly) NSArray<NSNumber *> *windowIds;
/// MonitoredDesktop only. The wire's own `numWindowIds` — may exceed `windowIds.count`
/// when truncated; see `crdpq_monitored_desktop_t`'s own doc comment (crdpq.h).
@property (nonatomic, readonly) uint32_t numWindowIds;
/// MonitoredDesktop only. YES iff the server sent more window ids than
/// `CRDPQ_MAX_WINDOW_IDS` (96) could hold.
@property (nonatomic, readonly) BOOL windowIdsTruncated;

/// LocalMoveSize only (adr/0008 §1) — `windowId` above names the moving/sizing window.
/// `TS_RAIL_ORDER_LOCALMOVESIZE`'s own boolean: YES at the start of a local move/size
/// operation, NO when it ends (normalized from the wire's raw `BOOL`/`int` — never a
/// bit-pattern reinterpretation).
@property (nonatomic, readonly) BOOL isMoveSizeStart;
/// LocalMoveSize only. Opaque handshake value (`LMS_*` constants) — this class does not
/// interpret it; that semantic belongs to whichever future layer implements W3's
/// move/resize handshake (adr/0008 §1).
@property (nonatomic, readonly) uint16_t moveSizeType;
/// LocalMoveSize only. Position at the moment of this notification, widened from the
/// wire's `INT16` to `int32_t` purely for uniformity with `offsetX`/`offsetY` above
/// (adr/0008 §1 — not a claim that the upstream INT16 narrowing needs fixing).
@property (nonatomic, readonly) int32_t moveSizePosX;
@property (nonatomic, readonly) int32_t moveSizePosY;

/// MinMaxInfo only (adr/0008 §1) — `windowId` above names the window this applies to.
/// `TS_RAIL_ORDER_MINMAXINFO`'s eight fields verbatim, each widened from the wire's
/// `INT16` to `int32_t` for the same uniformity reason as `moveSizePosX`/`moveSizePosY`.
@property (nonatomic, readonly) int32_t maxWidth;
@property (nonatomic, readonly) int32_t maxHeight;
@property (nonatomic, readonly) int32_t maxPosX;
@property (nonatomic, readonly) int32_t maxPosY;
@property (nonatomic, readonly) int32_t minTrackWidth;
@property (nonatomic, readonly) int32_t minTrackHeight;
@property (nonatomic, readonly) int32_t maxTrackWidth;
@property (nonatomic, readonly) int32_t maxTrackHeight;

/// ZOrderSync carries no properties of its own beyond `windowId` (reused above for
/// `windowIdMarker` — see that property's doc comment for why it is NOT a real window id).

@end

/// adr/0026 lane L3: the four clipboard events (crdpq.h `CRDPQ_EVENT_CLIP_*`), posted on the cliprdr
/// channel's own thread. They are delivered to `CRSession.clipboardEventHandler`, never to a
/// `-drainEventsWithHandler:` handler, so no existing switch over `CRDPEventKind` sees them. They
/// exist only while `clipboardMode` is one of the three directed modes; under `Unmanaged` (the
/// default, every harness) and `Off` none is ever posted.
typedef NS_ENUM(NSInteger, CRClipboardEventKind) {
    /// The server's Monitor Ready (Client Capabilities have been sent): answer it with the initial
    /// announcement (`-announceClipboardFormat:`).
    CRClipboardEventKindReady = 0,
    /// A server Format List (a successful Format List Response has been sent): `flags` holds its
    /// two facts (MacdowsCore's `ClipboardRemoteFormats(flags:)` decodes them).
    CRClipboardEventKindRemoteFormats = 1,
    /// A server Format Data Response: `status` and `byteCount`. With status OK the bytes wait in
    /// the bridge's store, and the handler must call `-takeClipboardRemoteData:reader:` or
    /// `-discardClipboardRemoteData:` on the event before it returns; an entry neither taken nor
    /// discarded is discarded by the bridge and counted (`CRClipboardCounterRemoteDataUnconsumed`).
    CRClipboardEventKindRemoteData = 2,
    /// A server Format Data Request: `formatId` is the format asked for. Answer with
    /// `-respondToClipboardDataRequest:bytes:`. (Under a mode without Mac -> Windows the channel
    /// answers the server itself and this event is never posted.)
    CRClipboardEventKindDataRequest = 3,
};

/// adr/0026 lane L3: what a RemoteData event says about its bytes (crdpq.h `crdpq_clip_status_t`,
/// same numbers).
typedef NS_ENUM(NSInteger, CRClipboardDataStatus) {
    /// The server answered OK and the bytes are in the store: take or discard them.
    CRClipboardDataStatusOK = 0,
    /// The server answered with a failure. No bytes.
    CRClipboardDataStatusFailed = 1,
    /// The server answered OK but the bytes were not stored (over the byte limit, or no room in
    /// the store); `byteCount` is the length on the wire.
    CRClipboardDataStatusNotStored = 2,
};

/// adr/0026 lane L3: one clipboard event, an immutable snapshot of its POD fields. Carries no
/// clipboard content and no format name.
@interface CRClipboardEvent : NSObject
@property (nonatomic, readonly) CRClipboardEventKind kind;
/// The session generation the event was stamped with; always the current one when delivered.
@property (nonatomic, readonly) uint32_t generation;
/// RemoteFormats only: crdpq.h's `CRDPQ_CLIP_FLAG_*` bits -- 0x1 the list names CF_UNICODETEXT,
/// 0x2 it names an exclusion format (by full name, ASCII case ignored as Windows ignores it, when
/// long format names were negotiated; without them every list that names CF_UNICODETEXT carries 0x2
/// as well, crdpq.h's conservative direction).
@property (nonatomic, readonly) uint32_t flags;
/// DataRequest only: the format the server asked for (T1 answers data for 13 only).
@property (nonatomic, readonly) uint32_t formatId;
/// RemoteData only: the response's length on the wire, 0 for a failure.
@property (nonatomic, readonly) uint32_t byteCount;
/// RemoteData only.
@property (nonatomic, readonly) CRClipboardDataStatus status;
- (instancetype)init NS_UNAVAILABLE;
@end

/// ADR-0024 D-4: one certificate the bridge's callback rejected. Built on T_rdp, immutable.
@interface CRCertificateRejection : NSObject
/// The presented leaf certificate's SHA-256 (canonical, 64 lower-case hex digits), or nil when
/// FreeRDP could not parse the certificate.
@property (nonatomic, readonly, copy, nullable) NSString *sha256Fingerprint;
@property (nonatomic, readonly, copy) NSString *subject;
@property (nonatomic, readonly, copy) NSString *issuer;
/// FreeRDP's VERIFY_CERT_FLAG_* bits.
@property (nonatomic, readonly) uint32_t flags;
/// REDIRECT or GATEWAY was set: a route v1 does not support, refused whatever the fingerprint.
@property (nonatomic, readonly) BOOL unsupportedRoute;
- (instancetype)init NS_UNAVAILABLE;
@end

/// UI slice ③ (ADR-0024 D-8): one WinPR log line handed to the App (see
/// `+[CRSession setProcessLogLineSink:]`).
typedef void (^CRProcessLogLineSink)(NSInteger level, NSString *tag, NSString *message) NS_SWIFT_SENDABLE;

/// F-ja-4 m-3: what `+[CRSession clampWorkAreaLeft:top:right:bottom:toDesktopWidth:height:]`
/// returns -- the four work-area edges after the clamp (remote desktop pixels, right and bottom
/// exclusive, the same unit as the four `workArea*` properties), and whether any of them moved.
typedef struct {
    uint32_t left;
    uint32_t top;
    uint32_t right;
    uint32_t bottom;
    /// YES when at least one edge was pulled in to the desktop; the connect path logs a WARN then.
    BOOL changed;
} CRWorkAreaClamp;

/// adr/0026 (proposed; lane L1, owner rulings D3 = A and D4 = A of 2026-11-17): what one connection
/// does about sound -- the type of `CRSession.audioPlaybackMode`. Playback only: no mode ever
/// enables the microphone.
typedef NS_ENUM(NSInteger, CRAudioPlaybackMode) {
    /// The default, and what every harness under `Tools/` keeps by default by not setting the
    /// property (window-smoke sets it only under its explicit lab knob WINDOW_SMOKE_AUDIO): the
    /// connect path writes no audio setting and adds no channel, so the connection is exactly what
    /// it was before this type existed (FreeRDP's defaults: the playback flag off, and the
    /// `rdpsnd sys:fake` entries FreeRDP adds next to rdpdr).
    CRAudioPlaybackModeUnmanaged = 0,
    /// No sound: every `rdpsnd` entry already in either channel collection is removed (FreeRDP's
    /// channel loading would turn playback back on for one), and `AudioPlayback`, `AudioCapture` and
    /// `RemoteConsoleAudio` are written FALSE; FreeRDP's defaults then load the channels as they
    /// always have for this mode (the `rdpsnd sys:fake` entries next to rdpdr).
    CRAudioPlaybackModeOff = 1,
    /// The host's sound plays on this Mac: `AudioCapture` and `RemoteConsoleAudio` are written
    /// FALSE, `rdpsnd` is added as a static and as a dynamic channel with the arguments
    /// `sys:mac format:1 channel:2` (FreeRDP's macOS backend; only two-channel PCM is offered to
    /// the host), and `AudioPlayback` is written TRUE.
    CRAudioPlaybackModeOn = 2,
};

/// adr/0026 L1 offline tests only (the App never calls the method that returns it): the state of
/// a fresh client `rdpSettings` after the connect path's audio step ran on it, read back.
@interface CRAudioPlaybackSettingsProbe : NSObject
/// What the audio step returned: NO means the connect path would have refused the connection.
@property (nonatomic, readonly) BOOL applied;
@property (nonatomic, readonly) BOOL audioPlayback;
@property (nonatomic, readonly) BOOL audioCapture;
@property (nonatomic, readonly) BOOL remoteConsoleAudio;
/// Every entry of the static channel collection, in order, each as its argument vector
/// (`argv[0]` is the channel name).
@property (nonatomic, readonly, copy) NSArray<NSArray<NSString *> *> *staticChannels;
/// The same for the dynamic channel collection.
@property (nonatomic, readonly, copy) NSArray<NSArray<NSString *> *> *dynamicChannels;
- (instancetype)init NS_UNAVAILABLE;
@end

/// What `+[CRSession audioPlaybackSettingsProbeForMode:setup:]` does around the audio step.
typedef NS_OPTIONS(NSUInteger, CRAudioPlaybackProbeSetup) {
    CRAudioPlaybackProbeSetupNone = 0,
    /// Before the step: `AudioPlayback`, `AudioCapture` and `RemoteConsoleAudio` all set TRUE, so
    /// a mode that writes none of them is told apart from one that writes FreeRDP's defaults.
    CRAudioPlaybackProbeSetupSeedAudioFlags = 1 << 0,
    /// Before the step: `rdpsnd sys:fake` already in both channel collections -- the entry an
    /// earlier writer could have left, which the step's same-name check would otherwise keep.
    CRAudioPlaybackProbeSetupSeedFakeRdpsnd = 1 << 1,
    /// After the step: the `rdpsnd` add calls FreeRDP's default channel loading makes, made
    /// unconditionally -- `{rdpsnd}` dynamic, `{rdpsnd, sys:fake}` static and dynamic, `{rdpsnd}`
    /// static -- through the same two add functions. Meaningful after `On`.
    CRAudioPlaybackProbeSetupReplayUpstreamAdds = 1 << 2,
    /// Before the step: `rdpsnd sys:mac format:1 channel:1` in both channel collections -- the `On`
    /// entry with only its last argument different, which the step's entry check must refuse.
    CRAudioPlaybackProbeSetupSeedOneChannelRdpsnd = 1 << 3,
    /// After the step: the `rdpsnd` part of FreeRDP's default channel loading, with its own
    /// conditions and in its order -- `{rdpsnd}` dynamic if `AudioPlayback`; `AudioPlayback` (and
    /// `DeviceRedirection`) set TRUE if either collection holds an `rdpsnd` entry; the rdpdr step's
    /// `{rdpsnd, sys:fake}` static and dynamic if neither does; `{rdpsnd}` static if
    /// `AudioPlayback` -- so the result is what a connection would load. Use it instead of
    /// `ReplayUpstreamAdds`, not with it.
    CRAudioPlaybackProbeSetupReplayUpstreamLoad = 1 << 4,
};

/// adr/0026 lane L3 (owner rulings D1 = A, D2 = A, D4 = A of 2026-11-17; S1): what one connection
/// does with the clipboard -- the type of `CRSession.clipboardMode`. The numbers are MacdowsCore's
/// `ClipboardMode` raw values.
typedef NS_ENUM(NSInteger, CRClipboardMode) {
    /// The default, and what every harness under `Tools/` keeps by default by not setting the
    /// property (window-smoke sets it only under its explicit lab knob WINDOW_SMOKE_CLIPBOARD):
    /// the connect path writes no clipboard setting and installs no callback, so the connection is
    /// exactly what it was before this type existed (FreeRDP loads cliprdr and nobody answers it).
    CRClipboardModeUnmanaged = 0,
    /// No clipboard: `RedirectClipboard` FALSE, the feature mask 0, and any `cliprdr` entry already
    /// in the static channel collection removed -- the channel is not loaded.
    CRClipboardModeOff = 1,
    /// Plain text both ways: the channel is loaded with both plain direction bits and the bridge
    /// answers it.
    CRClipboardModeBidirectional = 2,
    /// Windows -> Mac only (reserved; the App exposes on / off). Mac text never leaves.
    CRClipboardModeRemoteToLocalOnly = 3,
    /// Mac -> Windows only (reserved; the App exposes on / off).
    CRClipboardModeLocalToRemoteOnly = 4,
};

/// adr/0026 lane L3: the bridge's clipboard counters, read with `-clipboardCounter:`. Cumulative
/// for the session object's lifetime, like every other counter on this class. Each one counts a
/// recoverable anomaly that was absorbed without ending the session (adr/0026 H-1) and logged as
/// one WARN line of numbers.
typedef NS_ENUM(NSInteger, CRClipboardCounter) {
    /// The channel thread could not send Client Capabilities.
    CRClipboardCounterCapabilitiesSendFailed = 0,
    /// The channel thread could not send a Format List Response.
    CRClipboardCounterFormatListResponseSendFailed = 1,
    /// The channel thread could not post an event (control lane sealed or full); a stored
    /// response's bytes were discarded with it.
    CRClipboardCounterEventPostFailed = 2,
    /// A server data response was not stored (over the byte limit, or no room).
    CRClipboardCounterRemoteDataNotStored = 3,
    /// A server data response carried neither or both of OK / FAIL.
    CRClipboardCounterRemoteDataFlagsUnexpected = 4,
    /// A server format list naming CF_UNICODETEXT arrived without long format names negotiated, so
    /// its names could prove nothing and it was judged excluded (crdpq.h's conservative direction:
    /// the RemoteFormats event carries 0x1 and 0x2). One per such list.
    CRClipboardCounterFormatListWithoutLongNames = 5,
    /// A server callback arrived without the argument it should carry.
    CRClipboardCounterCallbackArgumentMissing = 6,
    /// A clipboard command reached the outbound drain while the channel was not connected.
    CRClipboardCounterCommandDroppedNoChannel = 7,
    /// An answer for a request of an earlier channel instance (a reloaded channel) was dropped.
    CRClipboardCounterCommandDroppedStale = 8,
    /// An answer reached the outbound drain under a mode without Mac -> Windows and was not sent.
    CRClipboardCounterResponseWithheldByMode = 9,
    /// A format list, data request or data response send returned an error.
    CRClipboardCounterCommandSendFailed = 10,
    /// An answer's bytes could not be taken from the store; a failure was sent instead.
    CRClipboardCounterResponseBytesUnavailable = 11,
    /// A RemoteData clipboard event's bytes were neither taken nor discarded by
    /// `clipboardEventHandler` (or there was no handler).
    CRClipboardCounterRemoteDataUnconsumed = 12,
    /// `-respondToClipboardDataRequest:bytes:` could not store the bytes and posted a failure.
    CRClipboardCounterRespondStoredAsFailure = 13,
    /// A clipboard command could not be posted (outbound lane sealed or full, or no connection).
    CRClipboardCounterCommandPostFailed = 14,
    /// The three drops that stall Windows -> Mac until the next ready or connection (crdpq.h), each
    /// on its own -- also counted in the general counter above them: a RemoteData event the
    /// channel thread could not post,
    CRClipboardCounterStallRemoteDataPostFailed = 15,
    /// a data request this side could not post,
    CRClipboardCounterStallRequestPostFailed = 16,
    /// a data request the outbound drain dropped because the channel was gone.
    CRClipboardCounterStallRequestDropped = 17,
};

/// adr/0026 lane L3 offline tests only (the App never calls the method that returns it): the
/// clipboard part of a fresh client `rdpSettings` after the connect path's clipboard step ran on it.
@interface CRClipboardSettingsProbe : NSObject
/// What the step returned: NO means the connect path would have refused the connection.
@property (nonatomic, readonly) BOOL applied;
@property (nonatomic, readonly) BOOL redirectClipboard;
@property (nonatomic, readonly) uint32_t clipboardFeatureMask;
/// Whether the bridge installs its channel callbacks for the mode (the channel-connected branch's
/// condition).
@property (nonatomic, readonly) BOOL installsCallbacks;
/// Every entry of the static channel collection, in order, each as its argument vector.
@property (nonatomic, readonly, copy) NSArray<NSArray<NSString *> *> *staticChannels;
- (instancetype)init NS_UNAVAILABLE;
@end

/// What `+[CRSession clipboardSettingsProbeForMode:setup:]` does around the clipboard step.
typedef NS_OPTIONS(NSUInteger, CRClipboardProbeSetup) {
    CRClipboardProbeSetupNone = 0,
    /// Before the step: `RedirectClipboard` FALSE and the feature mask 0x22 (the two FILES bits,
    /// a value no mode writes), so a mode that writes nothing is told apart from one that writes.
    CRClipboardProbeSetupSeedClipboardSettings = 1 << 0,
    /// Before the step: a `cliprdr` entry already in the static channel collection -- what an
    /// earlier writer could have left, which FreeRDP would load whatever `RedirectClipboard` says.
    CRClipboardProbeSetupSeedCliprdrEntry = 1 << 1,
    /// After the step: the `cliprdr` part of FreeRDP's default channel loading -- step 3 of
    /// `freerdp_client_load_addins` adds `{cliprdr}` to the static collection when
    /// `RedirectClipboard` is TRUE, through the same add function (a same-name entry is not added
    /// twice) -- so the collection is what a connection would load.
    CRClipboardProbeSetupReplayUpstreamLoad = 1 << 2,
};

/// One RDP/RAIL/RDPGFX session bridging a remote Windows host into this process, per
/// adr/0005. `CRSession.mm`'s implementation links FreeRDP and CRDPQueue's C API
/// directly; none of that leaks across this header — it stays pure Objective-C so Swift
/// callers never pay a C++ interop tax (adr/0005 §5).
///
/// Threading contract (adr/0005 §1/§3/§5): every method here is safe to call from
/// whatever thread owns this CRSession instance ("T_main" in adr/0005's terms — an
/// AppKit main thread in the real app, or a CLI harness's own single thread, e.g.
/// Tools/bridge-smoke). Internally, the actual FreeRDP connection runs on its own
/// dedicated pthread ("T_rdp") that this class owns and never exposes; callers never see
/// or touch it directly.
@interface CRSession : NSObject

/// Calls `freerdp_get_version_string()` from libfreerdp3 and NSLogs the result. Kept from
/// the Phase 1 link-and-load smoke test; harmless to call at any time, independent of any
/// session instance.
+ (void)logFreeRDPVersion;

/// `host`/`user`/`passwordBytes` are supplied by the caller — this class never reads
/// environment variables or credential files itself (red line: no credential-handling
/// logic embedded in library code). `program` is the RemoteApp executable path on the
/// Windows host, e.g. `C:\Windows\System32\winver.exe`.
///
/// ADR-0024 D-2 (P-b): the password arrives as BYTES (UTF-8, no terminator), never as a string
/// this class keeps. They are copied into a buffer this instance owns for its whole life -- one
/// connection CHAIN: every `-start`, every reconnect through `-restartForReconnectPreparing:` and
/// the re-`-start` after a certificate confirmation all reuse it, so the password is fetched
/// once per chain -- and that buffer is overwritten in `-dealloc`. Each `-start` copies it into a
/// NUL-terminated scratch buffer, hands that to FreeRDP's settings (which keep their own copy and
/// zero it when the context is freed) and overwrites the scratch buffer at once. The caller should
/// overwrite its own copy as soon as this initializer returns.
- (instancetype)initWithHost:(NSString *)host
                         user:(NSString *)user
                passwordBytes:(NSData *)passwordBytes
                      program:(NSString *)program NS_DESIGNATED_INITIALIZER;
- (instancetype)init NS_UNAVAILABLE;

/// ADR-0024 D-8 (F-3): pins the process-wide WinPR log configuration and ignores every `WLOG_*`
/// environment variable. Removes the eight variables WinPR's root logger reads at its first use
/// (appender type, level, filter, prefix, file path / name, UDP target, journald id), then sets the
/// root logger's appender to CALLBACK and its level to INFO through the API. The callback (UI slice
/// ③, ADR-0024 D-8 export pipeline) does two things with every text line:
///  1. it writes the line to stdout / stderr exactly as WinPR's CONSOLE appender does with its
///     default stream (`"%s%s\n"`, prefix then text; TRACE / DEBUG / INFO to stdout, WARN and above
///     to stderr), so the stdout channel the bridge's judgement lines use (`[key-witness]` and the
///     other INFO lines) is byte-for-byte unchanged;
///  2. it hands (level, logger name, text) to the sink set with `setProcessLogLineSink:`, if any --
///     the App's diagnostics ring buffer.
/// Data / image / packet messages are dropped (the CONSOLE appender would have written them to
/// files; nothing of the stdout channel). A `WLOG_APPENDER=FILE` / `UDP` or a `WLOG_FILTER` that
/// raises a tag to DEBUG (where FreeRDP prints account names) has no effect. Call it once, as the
/// App's very first statement, before anything can create the root logger (WinPR reads the
/// variables only then). Returns NO if the root logger or a setter failed; if the callbacks could
/// not be installed the root logger is put back on the CONSOLE appender, so FreeRDP's lines still
/// reach stdout / stderr.
+ (BOOL)pinProcessLogConfiguration;

/// UI slice ③ (ADR-0024 D-8): where the process log callback hands every text line after writing
/// it to stdout / stderr. `level` is WinPR's (TRACE 0 … FATAL 5), `tag` is the logger name taken
/// from the line's prefix (empty if the prefix is not WinPR's default layout), `message` is the
/// text without the prefix. Called on whatever thread logged, while WinPR holds its appender lock:
/// the sink must be quick, must not block and must not log through WinPR. Nil detaches. Only the
/// root logger configured by `pinProcessLogConfiguration` (and loggers given the same callbacks
/// with `attachProcessLogCallbacksToLoggerNamed:`) reach it.
+ (void)setProcessLogLineSink:(nullable CRProcessLogLineSink)sink;

/// UI slice ③ offline pins: gives the named WinPR logger (created if needed) its own CALLBACK
/// appender with the same callbacks `pinProcessLogConfiguration` installs on the root logger, so a
/// test can drive the stdout + sink path through a logger of its own instead of swapping the
/// process root's appender while other threads may be logging through it. The App never calls
/// this. Returns NO if the logger or a setter failed.
+ (BOOL)attachProcessLogCallbacksToLoggerNamed:(NSString *)name;

/// ADR-0024 D-10 ③: the SHA-256 fingerprint FreeRDP computes for the FIRST certificate in `pem`
/// (`freerdp_certificate_new_from_pem` + `freerdp_certificate_get_fingerprint_by_hash_ex(cert,
/// "sha256", FALSE)`: 64 lower-case hex digits, the leaf certificate's DER digest), or nil when
/// FreeRDP cannot parse it. The certificate callback uses exactly this function.
+ (nullable NSString *)sha256FingerprintOfCertificatePEM:(NSData *)pem;

/// ADR-0024 D-10 ③: the certificate callback's whole decision, callable offline: 2 when the
/// first certificate in `pem` has the fingerprint `accepted` (compared ignoring case) and `flags`
/// carry neither REDIRECT (0x10) nor GATEWAY (0x20); 0 otherwise, with `*rejection` set. Never
/// negative (a negative answer would make FreeRDP log the whole PEM at ERROR level).
+ (int)certificateVerdictForPEM:(NSData *)pem
                          flags:(uint32_t)flags
            acceptedFingerprint:(nullable NSString *)accepted
                      rejection:(CRCertificateRejection *_Nullable *_Nullable)rejection;

/// F-ja-4 m-3 (lane E gate r1): the clamp the connect path applies to the four work-area
/// properties before it validates them -- pure arithmetic, no FreeRDP, callable offline. With a
/// desktop to clamp into (`width` and `height` both non-zero) each edge is pulled in to it: `left`
/// and `right` to at most `width`, `top` and `bottom` to at most `height`, and `changed` says
/// whether any edge moved. A zero `width` or `height` returns the four edges as given with
/// `changed == NO`: there is no desktop to clamp into (the App always sets both). All four zero
/// comes back all four zero -- "send nothing" stays "send nothing". It does NOT judge emptiness: a
/// pair of edges clamped together (`left >= right`, `top >= bottom`) is returned as it is, and the
/// connect path's own non-empty TS_RECTANGLE_16 check refuses it like any other empty rectangle.
+ (CRWorkAreaClamp)clampWorkAreaLeft:(uint32_t)left
                                 top:(uint32_t)top
                               right:(uint32_t)right
                              bottom:(uint32_t)bottom
                      toDesktopWidth:(uint32_t)width
                              height:(uint32_t)height;

/// adr/0026 L1 offline tests only; the App never calls this. Creates a fresh client `rdpSettings`
/// (`freerdp_settings_new(0)`, the defaults a connection starts from), applies `setup`'s seeds,
/// runs the connect path's audio step for `mode` on it -- the very function the pre-connect step
/// calls -- applies `setup`'s replay, reads the result back and frees the settings. Nil when the
/// settings could not be created, a seed could not be added or the replay failed; a step that
/// refuses the connection is not nil but `applied` NO. Logs what the step logs.
+ (nullable CRAudioPlaybackSettingsProbe *)audioPlaybackSettingsProbeForMode:(CRAudioPlaybackMode)mode
                                                                       setup:(CRAudioPlaybackProbeSetup)setup
    NS_SWIFT_NAME(audioPlaybackSettingsProbe(mode:setup:));

/// adr/0026 L1 offline tests only; the App never calls this. Whether the linked FreeRDP has the
/// rdpsnd playback backend `subsystem` (for example `mac`) for the static (`dynamic` NO) or the
/// dynamic channel: the lookup rdpsnd itself makes for a `sys:` argument
/// (`freerdp_channels_load_static_addin_entry`, the provider FreeRDP registers for client
/// contexts), and the one the `On` mode checks before it adds `sys:mac`. Given a `sys:` argument
/// rdpsnd tries no other backend, and a static channel whose backend cannot load reports a channel
/// error that ends the session -- which is why `On` falls back to no playback when this is NO.
+ (BOOL)rdpsndPlaybackBackendIsLinked:(NSString *)subsystem dynamic:(BOOL)dynamic
    NS_SWIFT_NAME(rdpsndPlaybackBackendIsLinked(_:dynamic:));

/// adr/0026 lane L3 offline tests only; the App never calls this. Creates a fresh client
/// `rdpSettings` (`freerdp_settings_new(0)`), applies `setup`'s seeds, runs the connect path's
/// clipboard step for `mode` on it -- the very function the pre-connect step calls -- applies
/// `setup`'s replay when the step did not refuse, reads the result back and frees the settings. Nil
/// when the settings could not be created or a seed could not be written; a step that refuses the
/// connection is not nil but `applied` NO. Logs what the step logs.
+ (nullable CRClipboardSettingsProbe *)clipboardSettingsProbeForMode:(CRClipboardMode)mode
                                                               setup:(CRClipboardProbeSetup)setup
    NS_SWIFT_NAME(clipboardSettingsProbe(mode:setup:));

/// ADR-0024 D-4 (Y-b): the trust snapshot the certificate callback judges against -- the ONE
/// SHA-256 fingerprint (canonical, 64 hex digits) this connection may accept, or nil to accept
/// none. Set on T_main before `-start` (the callback reads it on T_rdp, after the thread was
/// spawned) and again before the re-`-start` that follows a Trust / Replace. With
/// `ExternalCertificateManagement` on, FreeRDP asks nothing else: known-hosts, the system
/// `certificates.json` and OpenSSL chain + host-name validation are never consulted.
@property (copy, nullable) NSString *acceptedCertificateFingerprint;

/// ADR-0024 D-4 (Y-b): what the certificate callback rejected on the most recent `-start`, or nil.
/// Published from T_rdp inside the TLS handshake, i.e. BEFORE `-lastConnectError` and before the
/// DISCONNECTED sentinel; cleared at the start of each `-start`, like `-lastConnectError`. When
/// both this and a decode-path refusal could be set, this one is the cause (a certificate is
/// rejected before any channel exists).
@property (readonly, nullable) CRCertificateRejection *lastCertificateRejection;

/// The RDP port (`FreeRDP_ServerPort`); 0 leaves FreeRDP's default, 3389. Set before `-start`.
@property (nonatomic) uint16_t port;

/// Remote session desktop size. Set BOTH before `-start` (read once by the connect path on
/// T_rdp; unsynchronized afterwards) or leave at 0/0 for FreeRDP's default (1024x768). The
/// caller passes its screen size here -- this class deliberately knows nothing about
/// AppKit/NSScreen.
///
/// UNIT, stated unambiguously because the rest of this comment depends on it: whatever is
/// written here goes VERBATIM into FreeRDP's `FreeRDP_DesktopWidth`/`FreeRDP_DesktopHeight`
/// settings (see this class's connect path in CRSession.mm), so the unit is fixed by the
/// protocol rather than chosen by this class -- it is **REMOTE DESKTOP PIXELS**, the one
/// coordinate space every RAIL window offset/size and every GFX `mapped*`/`target*` value on
/// this session is already expressed in, and the space the RAIL server performs its
/// window-position clamp in. It is NOT macOS points, and it is NOT this Mac's backing-pixel
/// count; those are local units that happen to be numerically comparable today.
///
/// KNOWN CALLER MISMATCH -- OPEN, and deliberately NOT resolved here (phase3 M1 "U3"). Both
/// callers today assign a value measured in macOS POINTS: each reads `NSScreen.frame` (a
/// points rect) for the primary screen -- see `AppDelegate`'s session-setup path and
/// Tools/window-smoke/main.swift's matching one. On a 1x display points and backing pixels are
/// numerically identical, so the mismatch is currently UNOBSERVABLE, which is exactly why it
/// must not be "fixed" by whichever call site is being edited at the time: which local
/// measurement is the right thing to put here once a scale factor exists -- the screen union
/// measured in points, or the union measured in backing pixels -- is a single decision that
/// also pre-commits this client's `DesktopScaleFactor` posture, and it is routed to ADR-0015.
/// The wave that answers it changes the callers, in one place, on purpose. Until then this
/// property's own contract is the sentence above (remote pixels) and the callers are known to
/// be supplying an approximation of it that is exact only at 1x.
///
/// Sizing this correctly matters regardless of the open unit question: the RAIL server clamps
/// remote window positions to this desktop, so an undersized value shows up as an "invisible
/// wall" mid-screen that windows cannot be dragged past (established live 2026-08-21: the
/// 1024-wide default against a 2560pt-wide display put that wall exactly at the screen's
/// midpoint, and the server-side clamp desynced local window frames from remote reality,
/// breaking visually-aimed clicks after a drag).
@property (nonatomic) uint32_t desktopWidth;
@property (nonatomic) uint32_t desktopHeight;

/// W3 lane E (ADR-0018 §2): what this client advertises in TS_UD_CS_CORE's
/// `desktopScaleFactor` / `deviceScaleFactor` (percent; FreeRDP's `DesktopScaleFactor` /
/// `DeviceScaleFactor` settings, written unconditionally by `gcc_write_client_core_data`).
/// Same contract as `desktopWidth`: set BOTH before `-start` (read once by the connect path on
/// T_rdp; unsynchronized afterwards). 0 (the default) means "leave FreeRDP's own defaults untouched"
/// -- the connect path sets NEITHER setting unless both are non-zero, so a caller that leaves the
/// pair at 0 gets FreeRDP's own defaults (100/100). Validation (desktop 100...500, device one of
/// 100/140/180 -- MacdowsCore's `ScaleAdvertisement`) is the caller's. Since ADR-0018 U-1 was
/// ruled D (2026-09-08), the App's session setup assigns the pair from
/// `ScaleAdvertisement.productDefault(rasterScale:)` right after freezing the topology (2x ->
/// 200/100; 1x -> 100/100, wire-identical to the pre-ruling default), and window-smoke's knob-unset
/// path does the same through the same function; the fixture knob can force `none` or try DD.
@property (nonatomic) uint32_t advertisedDesktopScaleFactor;
@property (nonatomic) uint32_t advertisedDeviceScaleFactor;

/// F-ja-4 lane E: the RAIL work area this client reports to the server (`SPI_SET_WORK_AREA`, a
/// TS_RECTANGLE_16: left / top / right / bottom, right and bottom EXCLUSIVE). Same contract as
/// `desktopWidth`: the unit is REMOTE DESKTOP PIXELS, set all four before `-start` (the connect
/// path reads them once on T_rdp; unsynchronized afterwards). All four 0 (the default) means "send
/// nothing": the server then keeps the work area the vendored start command reports, which is the
/// WHOLE desktop `(0, 0, desktopWidth, desktopHeight)` -- the pre-lane wire, byte for byte.
///
/// When set, every ARC_COMPLETED sends one sysparam carrying only this work area, right after the
/// start command (whose own sysparam reports the whole desktop first), so the server snaps,
/// maximises and restores RemoteApp windows inside it instead of under the Mac menu bar and Dock --
/// the same path the upstream X11 client takes since FreeRDP 3.31.0.
///
/// At connect the four edges are first CLAMPED into the advertised desktop -- `desktopWidth` /
/// `desktopHeight`, when both are non-zero (with either at 0 the connect path leaves FreeRDP's own
/// desktop default and clamps nothing) -- by `+clampWorkAreaLeft:top:right:bottom:toDesktopWidth:height:`:
/// left and right to at most `desktopWidth`, top and bottom to at most `desktopHeight`. A clamp that
/// moved any edge is logged as one WARN carrying only numbers (the edges as given, the desktop, the
/// edges as clamped). Then a value that is not a non-empty TS_RECTANGLE_16 (right <= left,
/// bottom <= top, or an edge past 65535) -- a rectangle the clamp emptied included -- is refused with
/// a WARN and nothing is sent. For the App the clamp is a no-op: it assigns MacdowsCore's
/// `DisplayTopology.workAreaInRemotePixels` from the same topology freeze the desktop size comes from
/// (the primary display's `visibleFrame`, already clipped to that desktop). The clamp exists for a
/// caller whose advertised desktop is SMALLER than the real one -- today window-smoke under
/// `WINDOW_SMOKE_DECLARED_DESKTOP`, whose work area is still derived from the real topology (lane E
/// gate r1 m-3). Callers zero all four when the freeze has no usable display -- a reconnect reuses
/// this object, so a previous freeze's values would otherwise reach the next `-start`. A mid-session
/// Dock or menu-bar change is NOT followed (adr/0015 §5.A.3's discipline, owner ruling 2026-10-22).
@property (nonatomic) uint32_t workAreaLeft;
@property (nonatomic) uint32_t workAreaTop;
@property (nonatomic) uint32_t workAreaRight;
@property (nonatomic) uint32_t workAreaBottom;

/// Command-line arguments for the initial `program` launch — MS-RDPERP's Exec order
/// `RemoteApplicationArguments`, carried via FreeRDP's `RemoteApplicationCmdLine` setting
/// (the vendored RAIL channel reads that setting itself when it sends the connect-time
/// Exec order — `client_rail_server_start_cmd` in channels/rail/client/client_rails.c). Same
/// contract as `desktopWidth`: set before `-start` (read once by the connect path on T_rdp;
/// unsynchronized afterwards), or leave nil for no arguments. Windows-side quoting is the
/// caller's responsibility — this string is passed through verbatim.
@property (nonatomic, copy, nullable) NSString *programArguments;

/// adr/0026 (proposed) lane L1: whether this connection plays the host's sound on this Mac (see
/// `CRAudioPlaybackMode`). Same contract as `desktopWidth`: set it on T_main before `-start`; the
/// connect path reads it ONCE, on T_rdp, in its pre-connect step (the thread spawn orders the
/// write before the read) and never again for that connection, so a change while a connection is
/// up takes effect at the next `-start` -- including the one inside
/// `-restartForReconnectPreparing:`, which reads whatever the property holds by then: a caller
/// that wants a reconnect to follow a changed preference writes it again in the `prepare` block
/// (the App does, from the same preference it reads at every session start).
///
/// `CRAudioPlaybackModeUnmanaged` (0, the default) writes nothing and logs nothing: the harnesses
/// under `Tools/` do not set this property by default and connect exactly as before (window-smoke
/// sets it only under its explicit lab knob WINDOW_SMOKE_AUDIO). `Off` and `On` first write
/// `AudioCapture` and `RemoteConsoleAudio` FALSE -- the microphone backend is linked into FreeRDP
/// and the App declares no microphone use -- and a failure to write either refuses the connection,
/// like the other security settings of the pre-connect step. `Off` then removes every `rdpsnd`
/// entry already in the channel collections -- FreeRDP's channel loading turns `AudioPlayback`
/// back on for any it finds, so one that cannot be removed refuses the connection -- and writes
/// `AudioPlayback` FALSE. `On` checks that the `mac` playback backend is linked, adds `rdpsnd` with
/// fixed arguments to both channel collections before FreeRDP loads its channels, checks that what
/// the collections hold under that name is exactly those arguments, and writes `AudioPlayback`
/// TRUE. If any of that fails, the connection goes on exactly as under `Off` -- the `rdpsnd`
/// entries removed and `AudioPlayback` FALSE, so the host is told not to send audio (FreeRDP then
/// adds its `rdpsnd sys:fake` next to rdpdr, as it does for `Off`) -- with one WARN that carries no
/// host data, rather than refusing the connection; only if that rollback itself fails is the
/// connection refused. A value outside the three is treated as `Off`, with a WARN. `Off` and `On`
/// each log one INFO line naming the mode.
@property (nonatomic) CRAudioPlaybackMode audioPlaybackMode;

/// adr/0026 lane L3: what this connection does with the clipboard (see `CRClipboardMode`). Same
/// contract as `desktopWidth` and `audioPlaybackMode`: set it on T_main before `-start`; the
/// connect path reads it ONCE, on T_rdp, in its pre-connect step (the thread spawn orders the
/// write before the read) and never again for that connection, so a change while a connection is
/// up takes effect at the next `-start` -- including the one inside
/// `-restartForReconnectPreparing:`, whose `prepare` block is where a caller writes it again.
///
/// `CRClipboardModeUnmanaged` (0, the default) writes nothing, installs nothing and logs nothing on
/// the connect path: the harnesses under `Tools/` do not set this property by default and connect
/// exactly as before (window-smoke sets it only under its explicit lab knob WINDOW_SMOKE_CLIPBOARD).
/// (A clipboard command posted through the senders below on such a connection -- or under
/// `Off` -- is dropped by T_rdp, counted as `CRClipboardCounterCommandDroppedNoChannel` and logged
/// in a WARN line of numbers; a data request is also counted as
/// `CRClipboardCounterStallRequestDropped` and logged in a second line, so two lines for a data
/// request, one for an announcement or an answer. Nothing in the App posts one today.) Every other
/// value writes the clipboard settings in the pre-connect step, before FreeRDP loads its channels,
/// and a failure to write any of them refuses the connection -- a mask that could not be written
/// could leave a wider data flow than the mode says. A value outside the five is treated as `Off`,
/// with a WARN. The three directed modes also need `clipboardByteLimit` (the connection is refused
/// without it) and install the bridge's callbacks when the channel connects.
@property (nonatomic) CRClipboardMode clipboardMode;

/// adr/0026 lane L3: the clipboard byte limit (adr/0026 S6) -- the most bytes one clipboard
/// transfer may carry, UTF-16LE with its terminating NUL. The caller sets it from MacdowsCore's
/// `ClipboardLimits.defaultMaxBytes`, the one place the number lives; the bridge has no copy of
/// it. Read by `-start` on T_main: a non-zero value creates the bridge's byte store with this
/// block limit (and twice it in total), once, and again only when the value changes. 0 (the
/// default), or a value over half the address space, leaves no store -- one an earlier `-start`
/// created is destroyed; a directed `clipboardMode` without a store refuses the connection.
/// A Windows response over the limit is never copied: its event arrives as NotStored with the
/// length on the wire.
@property (nonatomic) NSUInteger clipboardByteLimit;

/// adr/0021 lane CA-2 (owner ruling 2026-10-06 on P-CA1-1): the client-side key witness switch,
/// OBSERVATION ONLY. Process-wide and default `NO`. When `YES`, every connection started AFTER it
/// was set prints one `[key-witness]` INFO line per keyboard event the outbound lane actually
/// hands to FreeRDP (scancode path: flags, scancode and return code; Unicode path: flags and
/// return code, never the code unit), in send order, on T_rdp. Nothing that is sent, its order,
/// its timing or any drop decision depends on it. `-start` copies the value into the new
/// connection once, so set it on T_main before the first `-start` (the App sets it from
/// `MACDOWS_KEY_WITNESS` at the end of launch, before any connect press); a change while a
/// connection is up takes effect at the next `-start`.
@property (class, nonatomic) BOOL keyWitnessEnabled;

/// Starts a fresh connection attempt: spawns T_rdp, which connects and (on success) runs
/// the RAIL/RDPGFX event loop until told to stop. Returns immediately — connection
/// progress and results surface as drained events (HandshakeFlags/ExecResult/...) or via
/// `-lastConnectError` after a failure. Safe to call again after a prior
/// `-shutdownAndWait` has completed (that pairing *is* adr/0005 §4's "reconnect = walk
/// steps 1-5 fully, then build a new context" — the same CRSession instance and its control-lane generation counter
/// persist across a reconnect; only the FreeRDP context/thread and the outbound queue are
/// torn down and recreated).
- (void)start;

/// adr/0005 §4's 5-step shutdown protocol, run synchronously on the calling thread:
/// seals the outbound queue and signals T_rdp to disconnect (step 1); waits for T_rdp to
/// run `freerdp_disconnect` and post `DISCONNECTED` (steps 2–3); drains the control queue
/// looking for that sentinel (step 4); joins T_rdp, frees the FreeRDP context, and bumps
/// the generation counter (step 5). Idempotent — calling this when already idle is a
/// harmless no-op. Returns YES iff the DISCONNECTED sentinel was actually observed before
/// the join (a clean shutdown, not a timeout-forced one).
///
/// adr/0019 §2 lane B: "observed" means observed by ANY drain on this connection, not only
/// by step 4's own loop. An unexpected disconnect posts the sentinel while the owner's
/// ordinary drain is still running, so the owner's drain consumes it and step 4 would
/// otherwise poll its full 100 x 50 ms budget and then report a timeout-forced shutdown for
/// a connection that had in fact ended cleanly. The session therefore remembers, for the
/// lifetime of one connection, that the sentinel arrived (`-start` clears that memory), and
/// step 4 starts from it. The clean/forced meaning of the return value is unchanged — only
/// where the evidence may come from.
- (BOOL)shutdownAndWait;

/// adr/0019 §2 lane B: one reconnect, with the order of its three parts fixed by this
/// method's shape rather than by a caller's discipline — `-shutdownAndWait`, then `prepare`
/// (if non-nil), then `-start`. `prepare` runs synchronously on the calling thread, between
/// a completed shutdown and the next connect attempt: that is the one moment at which a
/// caller may re-take anything frozen per connection (the reconnect re-take point
/// `RemoteWindowRegistry.prepareForReconnect()` documents, and any display-topology re-take
/// that must reach the server in the same connect). Nothing here times, retries or backs
/// off: this is a single reconnect step, and the policy that decides whether and when to
/// take it lives above the bridge (adr/0019 §2 lane A/B) — this class never reconnects on
/// its own.
///
/// Returns YES iff BOTH halves succeeded: the shutdown was clean (`-shutdownAndWait`
/// returned YES) AND the following `-start` left this session connected. NO therefore does
/// not say which half failed; `-lastConnectError` (cleared by that `-start`) distinguishes a
/// refused connect from a merely unclean shutdown.
/// `NS_NOESCAPE` is load-bearing, not decoration: it is the compiler-checked half of "runs
/// synchronously, on this thread, between the two halves". It also makes the Swift import
/// non-escaping, which is what lets a `@MainActor` caller hand this block a closure that
/// touches its own actor-isolated state (the whole point of the block) under Swift 6's
/// concurrency rules.
///
/// `NS_SWIFT_NAME` only because the importer's default for this selector is
/// `restart(forReconnectPreparing:)`, which reads as though "reconnect-preparing" were a kind of
/// restart. The Objective-C selector is unchanged.
- (BOOL)restartForReconnectPreparing:(nullable NS_NOESCAPE void (^)(void))prepare
    NS_SWIFT_NAME(restartForReconnect(preparing:));

/// YES from the moment `-shutdownAndWait` starts its work until the next `-start` clears it
/// — i.e. "this session's teardown was asked for from this side".
///
/// adr/0019 §2 lane B: the one piece of intent a `DISCONNECTED` event cannot carry.
/// `CRDPQ_EVENT_DISCONNECTED` has no payload and no reason (crdpq.h), and the same sentinel
/// is posted for a server-side drop, a failed connect and a locally requested shutdown, so a
/// reconnect driver that treats every drained `.disconnected` as unexpected would fight its
/// own owner's `-shutdownAndWait` (including the one `-dealloc` runs). Read this first, and
/// reconnect only when it is NO. Idle before the first `-start`: NO.
@property (nonatomic, readonly) BOOL teardownInitiated;

/// Cumulative count of reconnects this instance has actually performed — one per
/// `-restartForReconnectPreparing:` call whose `-shutdownAndWait` really tore a connection
/// down, whether or not the `-start` that follows goes on to connect (it counts attempts to
/// reconnect, which is what a back-off policy's attempt index is about, not successes).
/// Survives reconnects and is never reset: the same cumulative-for-this-instance lifetime
/// contract as `-staleEventsDiscardedCount`.
///
/// It moves in lock-step with the generation counter by construction, and the construction is
/// literal: `-restartForReconnectPreparing:` reads `-currentGeneration` either side of its
/// shutdown and increments only if that value actually changed. The path this rules out is
/// `-restartForReconnectPreparing:` on an ALREADY IDLE session, where `-shutdownAndWait`
/// early-returns without bumping anything — that call reconnects nothing and is not counted
/// (gate r1 I-3).
@property (nonatomic, readonly) uint64_t reconnectAttemptCount;

/// Drains the control lane once. adr/0005 §3: "the one comparison point is at the drain()
/// entry point" — this method
/// reads the current generation exactly once at entry and silently discards (counting
/// them into `-staleEventsDiscardedCount`, never handing them to `handler`) any drained
/// event whose stamped generation doesn't match. Calls `handler` once per surviving
/// event, in FIFO order, synchronously on the calling thread. Returns the number of
/// events delivered to `handler` (not counting discards).
- (NSUInteger)drainEventsWithHandler:(void (^)(CRDPEvent *event))handler;

/// W4c review: push-style event-availability notification, replacing 0.2s/0.05s-interval
/// Timer polling as this class's callers' way of knowing when to call
/// `-drainEventsWithHandler:` -- a real user-reported bug this round (observed ~5 FPS
/// end-to-end; the fixed poll interval, not anything in the render pipeline itself, was
/// the bottleneck: with a 0.2s Timer, the *average* wait before a ready frame's next drain
/// is ~half the interval, ~100ms, and 1000ms / 200ms is exactly the observed ~5 FPS
/// ceiling). Set this once, any time; invoked on the main queue (always, regardless of
/// which thread's `crdpq_post` actually triggered the underlying `schedule_drain` --
/// T_rdp, for every real production caller) whenever new control-lane events (including
/// FRAME_READY) become available. Coalesced: `crdpq_control_t`'s own `schedule_drain`
/// contract fires "at most once per drain cycle", so several events posted back-to-back
/// before a caller has had a chance to drain collapse into a single call here, not one per
/// event -- "one burst, one dispatch". Call `-drainEventsWithHandler:` from inside the
/// handler. `nil` (the default) is a safe no-op: nothing here requires this ever being
/// set, matching every pre-existing caller's behavior (e.g. a headless test that only
/// polls manually).
@property (nonatomic, copy, nullable) void (^onEventsAvailable)(void);

/// adr/0026 lane L3: where the clipboard events go (see `CRClipboardEventKind`). Called from
/// inside `-drainEventsWithHandler:`, synchronously, on the draining thread, once per clipboard
/// event, at that event's FIFO position among the others -- after the generation check, and
/// instead of the drain's own handler (which never sees a clipboard event, and whose return count
/// does not include them). Read once per drain call. `nil` (the default) means no consumer: the
/// events are dropped, and a RemoteData event's bytes are discarded and counted
/// (`CRClipboardCounterRemoteDataUnconsumed`), so nothing is left to hold the store.
///
/// Take or discard a RemoteData event's bytes synchronously, inside the very call of this block
/// that received the event: as soon as the block returns, an event nobody settled is discarded and
/// counted, so a block that hands the event on to another execution context (another actor, a
/// `Task`, a later run-loop turn) to deal with it there finds the bytes gone -- Windows -> Mac then
/// fails without a word. The drain inside `-shutdownAndWait` calls this block too, after the
/// outbound lane is sealed: a request or an answer the block posts then is not sent, only counted
/// (`CRClipboardCounterCommandPostFailed`; a request also as `CRClipboardCounterStallRequestPostFailed`).
@property (nonatomic, copy, nullable) void (^clipboardEventHandler)(CRClipboardEvent *event);

/// The control lane's current generation (adr/0005 §3's `sessionGeneration`). Bumped by
/// exactly one, atomically, as the last step of `-shutdownAndWait`.
@property (nonatomic, readonly) uint32_t currentGeneration;

/// Cumulative count of drained events discarded by the generation gate described on
/// `-drainEventsWithHandler:`, across this instance's whole lifetime (survives
/// reconnects — it is exactly the "reject count" adr/0005's reconnect protocol exists to
/// produce).
@property (nonatomic, readonly) uint64_t staleEventsDiscardedCount;

/// Cumulative count of drained `CrdpEvent`s whose `type` this class doesn't recognize (any
/// future crdpq_event_type_t addition this file hasn't been taught about yet) — silently
/// skipped rather than delivered to a drain handler as a fabricated event.
@property (nonatomic, readonly) uint64_t unknownEventCount;

/// Passthrough of the control lane's own `crdpq_dropped_count` (adr/0005 §7's
/// dropped-frame-style alerting, extended to this lane by W3's M4 fix batch) — posts
/// rejected because the lane was at its capacity ceiling and full, or OOM. Does not
/// count anything related to sealing/shutdown.
@property (nonatomic, readonly) uint64_t droppedEventsCount;

/// adr/0013 §1: passthrough of the notify-icon pixel side-store's own overflow counter —
/// tray icons refused because all `CRDPQ_ICON_SLOTS` (16) slots were already held by other
/// `(windowId, notifyIconId)` keys. Same dropped-count-for-alerting shape as
/// `droppedEventsCount` above, and cumulative for this instance's whole lifetime in the same
/// way (a reconnect clears the slots but never this counter). Consumed by
/// `TrayStatusController.Diagnostics.storeOverflowCount`.
@property (nonatomic, readonly) uint64_t iconStoreOverflowCount;
/// W3 lane G (ADR-0018 §2 / U-6 first step): passthrough of the side-store's cumulative count of
/// notify-icon bitmaps refused because an axis exceeded `CRDPQ_ICON_MAX_DIM` (48) -- the ONE
/// cause ADR-0015 §7 (b) wants countable on its own, separated from bad-bpp / bad-`cb*` refusals
/// that share the `iconSkipped` bit. Same lifetime semantics as `iconStoreOverflowCount`.
@property (nonatomic, readonly) uint64_t iconStoreOversizeRefusalCount;

/// Cumulative count of OUTBOUND commands `crb_outbound_visitor` threw away because the RAIL
/// channel wasn't connected when T_rdp drained them (W4a review M3 — it has counted and
/// `WLog_WARN`ed this since then; adr/0014 §5 is simply the first reader). Real, visible data
/// loss, not a soft signal: a whole batch posted before RAIL connects drops every command in
/// it. Cumulative for this instance's whole lifetime, same shape and same
/// survives-a-reconnect semantics as `droppedEventsCount`/`iconStoreOverflowCount` above.
/// An acceptance gate that asserts a send actually reached the wire layer must read this
/// before and after and require a zero delta — a `crdpq_outbound_post` returning true only
/// says the command was enqueued, never that RAIL was there to receive it.
@property (nonatomic, readonly) uint64_t outboundDroppedNoRailCount;

/// Passthrough of the outbound lane's own `crdpq_outbound_dropped_count` — the POST-side
/// counterpart to `outboundDroppedNoRailCount` above (which is a DRAIN-side count). Counts
/// `crdpq_outbound_post` calls rejected because the back buffer was at its configured
/// capacity ceiling and full, or because growth failed under memory pressure. Cumulative and
/// monotonic, same dropped-count-for-alerting shape as `droppedEventsCount` on the inbound
/// lane.
///
/// Deliberately does NOT count posts rejected for having already been sealed
/// (`crdpq_outbound_seal`, i.e. after `-shutdownAndWait`) — crdpq.h treats that as expected
/// post-shutdown behavior rather than an overflow. Such a send is invisible to this counter
/// and to `outboundDroppedNoRailCount` (it was never enqueued, so the drain side never sees
/// it); it lands in `outboundSealRejectedCount` below instead. Only the two live-session
/// causes above are visible here.
///
/// Every outbound method on this interface is `void`: a caller cannot otherwise tell an
/// enqueued command from a rejected one. Reading this before and after a send and requiring a
/// zero delta establishes that the command was not rejected for capacity or allocation — the
/// strongest post-side claim available, given the seal exclusion above — which is what makes
/// it the necessary companion to `outboundDroppedNoRailCount`: the two counters bracket the
/// queue, and a gate that checks only the drain-side one passes green on zero commands ever
/// having been enqueued at all.
@property (nonatomic, readonly) uint64_t outboundPostDroppedCount;

/// Passthrough of the outbound lane's own `crdpq_outbound_seal_rejected_count` — the third
/// and last post-side rejection cause, and the one `outboundPostDroppedCount` above
/// deliberately excludes: commands refused because the queue was already sealed, i.e. issued
/// after `-shutdownAndWait` began. Together the two post-side counters partition every
/// rejected `crdpq_outbound_post` (crdpq.h states the same partition from the C side), so a
/// send that never reached the wire is now always attributable to a named cause instead of
/// vanishing from every counter, which is what it did before this one existed.
///
/// Expected to be 0 in a healthy session: a nonzero value means this process kept issuing
/// outbound commands after teardown started — harmless (they are refused, exactly as
/// designed) but a real signal that some AppKit-side path is still driving a dead session.
///
/// Same pass-through caveat as `outboundPostDroppedCount` — the queue owns the counter, so
/// once `-shutdownAndWait` has destroyed it (CRSession.mm step 5) this property reads 0
/// rather than the session's total. For THIS counter that caveat is total rather than
/// partial, and callers need to know it: the seal happens in step 1 of the same method, so
/// an external reader sees 0 before the call (nothing sealed yet) and 0 after it (no queue
/// left). There is no instant outside `-shutdownAndWait` at which a nonzero value is
/// observable; a real total has to be sampled from inside that sequence, between the seal
/// and the destroy. Tools/window-smoke deliberately does not print it for this reason.
@property (nonatomic, readonly) uint64_t outboundSealRejectedCount;

/// Set (non-nil) if the most recent `-start` call's connection attempt failed before any
/// protocol traffic occurred (DNS/TCP/TLS/NLA/activation failure) — read this after
/// observing no HandshakeFlags event within a reasonable timeout — OR if the bridge itself
/// refused the session once the RDPGFX channel came up without its decode path
/// (ADR-0017 §4 A2, code -5): that refusal happens deep inside protocol traffic and is
/// published from T_rdp's epilogue just before the DISCONNECTED sentinel, so a drain that
/// checks this property first (as the App's does) reports it instead of a silent
/// disconnect. Cleared at the start of each `-start` call. Deliberately not `nonatomic`:
/// written from T_rdp (`crb_rdp_thread_main`'s connect-failure path and its epilogue),
/// read from T_main — see the class extension's redeclaration in CRSession.mm for the
/// cross-thread publish rationale.
@property (readonly, nullable) NSError *lastConnectError;

/// DIAGNOSTICS ONLY (ADR-0018 §5.2 ②) — the bridge's own per-surfaceId frame counters, read
/// out for `surfaceId`. Returns `NO`, leaving every out-parameter untouched, when this
/// session has never seen that surface id at all.
///
/// WHAT EACH NUMBER MEASURES, and why the lane needs all seven. `updates` counts entries into
/// the GFX `UpdateWindowFromSurface` hook for that surface; since the gdi pipeline calls it
/// for EVERY windowMapped surface at every frame end, dirty or not, it says only "frames were
/// ending while this surface existed". `dirty` counts the subset that arrived carrying a
/// non-empty invalid region — that is the server's own statement that it drew into this
/// surface, and it is available nowhere else on the client. (The hook consumes that region on
/// every entry, accepted write or not — gate r1 B-1 — so `dirty` keeps meaning "rects arrived
/// since the previous entry" and ADR-0018 §5.2 ②'s `dirty == 0` fork is read the same way
/// before and after lane fix/w3-remap-slot-erase.) `publishes` counts the hook's exit (frame
/// lane write plus readiness doorbell), which since that lane happens only for an ACCEPTED
/// slot write: `updates > publishes` is therefore exactly `refused` — frames the slot table
/// DECLINED and the bridge deliberately did not announce — and never "accepted and not
/// forwarded", which is unreachable. `stale` counts the published readiness events that
/// `-drainEventsWithHandler:`'s generation filter then threw away (adr/0005 §4) — the last exit
/// before any consumer runs, and the term that would otherwise be missing from
/// `publishes = stale + delivered + still-in-flight`.
///
/// `writes` and `erased` are the two the 2026-09-15 guard trace showed were indispensable
/// (ADR-0018 §5.2 ②b). `writes` counts the frame-slot writes that were ACCEPTED. `erased` counts
/// the teardowns of that surface's slot (a delete of the surface, a window teardown, a remap or a
/// resize — the registry is told about none of them), which is what leaves a mapped surface with
/// nothing to lease; `erased > 0` beside a run of `drop-noslot` is the direct reading the trace
/// could previously reach only by elimination. Together they decide the question a
/// re-mapped window poses: `dirty == 0` means the server only mapped the new surface (nothing
/// to show), while `dirty > 0` with no frame on screen means the loss is on this side.
///
/// `refused` is the seventh, added with the fix (lane fix/w3-remap-slot-erase): the hook no longer
/// publishes a frame whose slot write was declined, so `writes == publishes` now holds by
/// construction and `refused` is where the declined frames are counted instead —
/// `updates == writes + refused` per surface. Before the fix those frames were published anyway
/// and died one guard later as `drop-noslot`, which is the shape the 2026-09-15 About window's
/// last mapping period consists of.
///
/// Cumulative and monotonic for this instance's whole lifetime — a reconnect does not reset
/// them, same contract as `staleEventsDiscardedCount`. `NO` is deliberately NOT reported as
/// zeros: zero-drawn is itself one of the verdicts above, so "never measured" (an unseen id,
/// or one that appeared after the fixed-capacity table was full) has to stay distinguishable
/// from "measured, and nothing was drawn". Safe to call from any thread, at any time,
/// including mid-session while the GFX thread is writing.
- (BOOL)gfxSurfaceCounters:(uint32_t)surfaceId
                   updates:(uint64_t *)updates
                     dirty:(uint64_t *)dirty
                    writes:(uint64_t *)writes
                   refused:(uint64_t *)refused
                 publishes:(uint64_t *)publishes
                     stale:(uint64_t *)stale
                    erased:(uint64_t *)erased;

/// DIAGNOSTICS ONLY (ADR-0018 §5.2 ②b) -- why `-copyPublishedSurface:reason:` handed back
/// nothing.
///
/// The two causes are the SAME `nil` to every production caller, and deliberately so: neither
/// gives a caller anything to do differently (adr/0005 §1 -- a frame is state, the next one
/// supersedes it). They are, however, different failures of the SESSION, and the 2026-09-15
/// About window is the case that needs them apart: 12 of its frame-ready events died on this
/// `nil` with no way to say whether the bridge's slot was simply already drained
/// (`CRPublishedSurfaceMissNoSlot`, an ordinary double-doorbell) or whether the generation
/// protocol refused a frame belonging to the pre-reconnect connection
/// (`CRPublishedSurfaceMissStaleGeneration`, a reconnect eating a frame the server did draw).
/// `CRPublishedSurfaceMissNone` is the value written when a surface IS returned, so the
/// out-parameter always carries a defined answer.
typedef NS_ENUM(NSInteger, CRPublishedSurfaceMiss) {
    /// A surface was returned; nothing was missed.
    CRPublishedSurfaceMissNone = 0,
    /// NO SLOT for that surface id in the bridge's surface table -- it was never mapped, or its
    /// slot was ERASED since. The teardown that erases it is the delete of THAT surface
    /// (`crsurface_table_erase_surface`, the bridge's normal path since lane
    /// fix/w3-remap-slot-erase), a whole-window sweep taken defensively when an unmap arrives
    /// with no delete in flight, or the disconnect clear; the registry is told about none of
    /// them (see `CRSurfaceSlots.h`'s erase-observer comment). Every later frame for that
    /// surface dies here. The 2026-09-15 trace ended on this branch because the sweep was then
    /// the NORMAL path and took down a surface the window had just been re-mapped to -- that
    /// particular cause is what the lane removed.
    CRPublishedSurfaceMissNoSlot,
    /// The slot exists and NOTHING HAS EVER BEEN PUBLISHED into it -- no write has landed yet,
    /// or a teardown that kept the slot (a remap to another window, a size change) reset it.
    /// Distinct from `NoSlot` in what it says about the mapping: the bridge still has the
    /// surface, it just has no pixels for it.
    CRPublishedSurfaceMissNeverWritten,
    /// A published frame exists but T_main ALREADY HOLDS IT -- the ordinary "two doorbells, one
    /// frame" case, and the only one of the four that means nothing is wrong.
    CRPublishedSurfaceMissAlreadyLeased,
    /// A frame WAS leased and then immediately returned to its pool unshown, because it was
    /// published under a connection generation older than `-currentGeneration` (adr/0005 §4).
    /// Distinct from the three above in exactly the way the lane cares about: the server did
    /// draw this frame, and a reconnect is what discarded it.
    CRPublishedSurfaceMissStaleGeneration,
};

/// `-copyPublishedSurface:` plus the reason it returned nothing -- the identical lease, the
/// identical generation check and the identical +1-retained result (that method is now a
/// call to this one with a NULL `outReason`, so there is ONE implementation of the frame
/// hand-off and the two entry points cannot drift). MEASUREMENT is the only thing added: the
/// registry calls this variant so its two `nil` sub-causes can be counted apart
/// (`RemoteWindowRegistry.handleFrameReady`), and nothing branches on `outReason`.
///
/// `outReason` is written on EVERY return -- `CRPublishedSurfaceMissNone` when a surface comes
/// back -- and may be NULL for a caller that does not want it. A caller that reads it without
/// checking the return value learns nothing: the reason describes the miss, not the frame.
- (nullable IOSurfaceRef)copyPublishedSurface:(uint32_t)surfaceId
                                       reason:(nullable CRPublishedSurfaceMiss *)outReason CF_RETURNS_RETAINED;

/// W4b frame pathway (adr/0005 §2). Call after observing a `CRDPEventKindFrameReady` event
/// for `surfaceId`: returns a +1-retained `IOSurfaceRef` (caller must `CFRelease`,
/// typically after handing it to a `CALayer`, which retains its own stake) holding that
/// surface's most recently published frame, or `nil` if nothing is available — either
/// because `surfaceId` isn't currently tracked, or because the frame that was published is
/// stale (from a connection generation prior to `-currentGeneration`, e.g. after a
/// reconnect — adr/0005 §4's generation protocol applies to frames exactly as it does to
/// control-lane events). Safe to call even if nothing new has been published since the
/// last call for the same `surfaceId` (returns `nil` — the caller already holds the
/// current frame, there's nothing newer to hand out). Which of those two reasons applied is
/// available -- to diagnostics only -- from `-copyPublishedSurface:reason:`, which this method
/// is a NULL-reason call to.
- (nullable IOSurfaceRef)copyPublishedSurface:(uint32_t)surfaceId CF_RETURNS_RETAINED;

/// Returns a surface previously obtained from `-copyPublishedSurface:` back to its
/// triple-buffer pool once it's no longer needed — call this from a `CATransaction`
/// completion block, once the surface has actually stopped being read by CoreAnimation
/// (adr/0005 §2: "the recycle point is CATransaction completion, not the moment contents
/// is swapped"), never
/// immediately after assigning `layer.contents`. `CF_RELEASES_ARGUMENT`: this call consumes
/// the caller's retain (mirrors `CFRelease`'s own contract, and — critically — tells
/// Swift's importer this method releases `surface` rather than borrowing it, so a Swift
/// caller's own bridged `IOSurface` doesn't *also* get independently released, which would
/// double-release the same object) — do not also `CFRelease`/drop `surface` separately
/// after calling this. Safe to call with a surface whose originating slot has since been
/// unmapped, resized, or torn down by a disconnect; in that case this simply releases the
/// reference without touching any pool state.
- (void)recycleSurface:(IOSurfaceRef CF_RELEASES_ARGUMENT)surface;

/// W4b review round 2's Activate-repaint experiment: posts a RAIL ClientActivate command
/// for `windowId` onto the outbound lane (already-existing plumbing -- `crb_outbound_visitor`
/// has handled `CRDPQ_CMD_ACTIVATE` since W4a; this method is simply the first public,
/// Swift-facing way to actually post one). Drained by T_rdp at the top of its next loop
/// iteration (adr/0005 §3), fire-and-forget -- there is no synchronous confirmation the
/// server actually did anything in response. Intended for diagnostics (does bringing a
/// window to the foreground make the server resend content it never painted for us as a
/// background window?), not as a real focus-management feature yet; a real one belongs to
/// whatever phase does full RAIL window-management/focus sync. Safe to call at any time
/// after `-start`; silently does nothing if the session isn't connected.
- (void)activateWindow:(uint32_t)windowId;

/// Launches an additional RemoteApp program in the already-connected session (RAIL
/// ClientExecute over the outbound lane -- Phase 1 acceptance's multi-window scenarios
/// exercise several apps in one session; Phase 0.5's S3 established the server honors
/// repeat ClientExecute on a live connection). Fire-and-forget like `-activateWindow:`:
/// silently dropped if the RAIL channel isn't connected yet; the launch's outcome
/// arrives as an ExecResult event (execResult != 0 = server-side failure, e.g.
/// RAIL_EXEC_E_FILE_NOT_FOUND). `program` is a full Windows path, same convention as
/// the initializer's `program`.
- (void)executeProgram:(NSString *)program;

/// ADR-0025 (the Dock start panel's launch path, a-1): launches `program` with `arguments` in the
/// already-connected session -- the same RAIL ClientExecute over the same outbound lane as
/// `-executeProgram:`, and just as fire-and-forget: silently dropped if the RAIL channel isn't
/// connected yet, the outcome arriving later as an ExecResult event whose `program` echoes what
/// the server ran. A separate method rather than an argument added to `-executeProgram:`, which
/// stays the unattended knob's program-only send, body unchanged (ADR-0025 §2, S-5).
///
/// `program` is a full Windows path or a bare name and `arguments` the rest of the command line,
/// both passed through verbatim: no quoting, no expansion, flags always 0. nil or empty
/// `arguments` sends the program alone, byte-for-byte the payload `-executeProgram:` sends. The
/// two share the execute payload's one text buffer (crdpq.h, `crdpq_cmd_execute_t`), so their
/// UTF-8 byte counts plus one separator may not exceed 255. An empty `program`, a NUL inside
/// either string, or a pair over that limit is REFUSED -- nothing is sent, never a truncated
/// command -- with one WARN line that reports a byte count and never either string (ADR-0025
/// §3.2 S-2). Callers that want to tell the user why should check first: MacdowsCore's
/// `RunCommandParser` applies the same limit.
- (void)launchProgram:(NSString *)program arguments:(nullable NSString *)arguments;

/// W2 (docs/plans/phase2.md §2 W2 task item 4): posts a RAIL ClientSystemCommand for
/// `windowId` onto the outbound lane -- already-existing plumbing (`crb_outbound_visitor`
/// has handled `CRDPQ_CMD_SYS_COMMAND` since it was implemented, this method is simply the
/// first public, Swift-facing way to actually post one, exactly mirroring `-activateWindow:`'s
/// own doc comment above for `CRDPQ_CMD_ACTIVATE`). `command` is an MS-RDPERP `TS_RAIL_ORDER_
/// SYSCOMMAND` `SC_*` value (freerdp/rail.h) -- this header intentionally stays agnostic
/// about which `SC_*` constant means what (a raw, undecorated `uint16_t` pipe, like every
/// other outbound method on this interface); the caller (`RemoteWindowRegistry`) owns that
/// mapping, matching how it already owns e.g. `WindowOrderField`'s bit-flag semantics rather
/// than this AppKit-free header knowing about them. Fire-and-forget like `-activateWindow:`
/// -- silently does nothing if the session isn't connected. Server authority: this call
/// alone never changes anything locally: the actual close/minimize/maximize only happens
/// once `RemoteWindowRegistry` later observes the server's own `WindowDelete`/`WindowUpdate`
/// in response (see `RemoteWindow`'s traffic-light doc comments for the full loop).
- (void)sendSysCommand:(uint32_t)windowId command:(uint16_t)command;

/// W3 (docs/plans/phase2.md §2 W3): posts a RAIL ClientWindowMove for `windowId` onto the
/// outbound lane -- already-existing plumbing (`crb_outbound_visitor` has handled
/// `CRDPQ_CMD_WINDOW_MOVE` since the outbound lane was implemented, this method is simply
/// the first public, Swift-facing way to actually post one, exactly mirroring
/// `-sendSysCommand:command:`'s own doc comment above). RECT semantics, NOT x/y/width/
/// height: `left`/`top`/`right`/`bottom` mirror `RAIL_WINDOW_MOVE_ORDER` (freerdp/rail.h)
/// exactly -- verified directly against that header, not assumed -- and
/// `crdpq_cmd_window_move_t`'s own field names already match 1:1, so this method does no
/// coordinate math of its own, the same "dumb pipe" contract every other outbound method on
/// this header already has. The caller (`RemoteWindowRegistry`) computes these four values
/// from the local `NSWindow` frame via `MacdowsCore.WindowGeometry.windowsRect(from:in:)`
/// (the exact inverse of the conversion `handleWindowOrder` already
/// applies inbound), then `right = left + width` / `bottom = top + height` -- never handed
/// a width/height pair directly, so a caller can't accidentally reintroduce the classic
/// RECT-vs-x/y/w/h off-by-frame bug this method's own signature is shaped to avoid.
/// Fire-and-forget like `-sendSysCommand:command:` -- silently does nothing if the session
/// isn't connected.
- (void)sendWindowMove:(uint32_t)windowId left:(int32_t)left top:(int32_t)top right:(int32_t)right bottom:(int32_t)bottom;

/// adr/0014 §1 (Phase 2 W6's outbound tray-click lane): posts a RAIL ClientNotifyEvent for
/// one notification-area icon onto the outbound lane -- `RAIL_NOTIFY_EVENT_ORDER
/// { windowId, notifyIconId, message }` (freerdp/rail.h), sent via
/// `RailClientContext.ClientNotifyEvent` (`pcRailClientNotifyEvent` in freerdp/client/rail.h) by
/// `crb_outbound_visitor` when T_rdp drains it, exactly like every other outbound method on
/// this header. `windowId`/`notifyIconId` are the icon's own wire identity, verbatim from the
/// `NotifyIconCreate`/`Update` order that introduced it -- a notify event is SELF-ADDRESSED
/// (the server routes it by this pair), which is why sending one requires no activation or
/// focus change of any kind.
///
/// **`message` is `uint32_t`, NOT `uint16_t`.** Its `-sendSysCommand:command:` sibling above
/// takes a `uint16_t` because `RAIL_SYSCOMMAND_ORDER.command` is UINT16 (freerdp/rail.h); this
/// wire field is UINT32 (freerdp/rail.h). The two methods are otherwise near-identical, so the
/// width is called out here rather than left to be rediscovered: a `NIN_*` message
/// (NIN_SELECT = 0x400, freerdp/rail.h) still fits 16 bits, but nothing about the protocol
/// promises that for future values, and silently narrowing a wire UINT32 is not this
/// transport's call to make. Constant-agnostic like `-sendSysCommand:command:` -- the caller
/// (`RemoteWindowRegistry`, via `MacdowsCore.TrayNotifyEvent`) owns which `WM_*`/`NIN_*`
/// value means what.
///
/// Fire-and-forget, and more emphatically so than its siblings: MS-RDPERP 3.3.5.2.5.4 gives
/// the Client Notification Event PDU **zero delivery acknowledgement** -- no response PDU, no
/// error code, no ExecResult-style late verdict. There is no observable difference between
/// "the server acted on it" and "the server discarded it"; a caller may only ever conclude
/// that it was SENT. Silently does nothing if the session isn't connected, and (like every
/// other outbound command) is dropped and counted in `outboundDroppedNoRailCount` if the RAIL
/// channel isn't up yet.
- (void)sendNotifyEvent:(uint32_t)windowId notifyIconId:(uint32_t)notifyIconId message:(uint32_t)message;

// MARK: adr/0026 lane L3 -- the clipboard commands and the clipboard store
//
// Threads: every method below runs on the thread that owns this session (T_main), like every
// other outbound method here. The three senders post one command on the outbound lane, which T_rdp
// drains; that a post succeeded says the command was queued, not that it reached the server (the
// channel may be gone by then; the drain counts what it drops). None of them makes a clipboard
// decision: the caller's state machine (MacdowsCore's `ClipboardSession`) has made it already.

/// Posts one announcement: `formatId` 13 (CF_UNICODETEXT) sends a Format List naming plain text,
/// 0 sends an empty Format List (only ever as the initial list). Any other value is refused (T1
/// moves plain text only) and nothing is posted. Returns whether a command was posted.
- (BOOL)announceClipboardFormat:(uint32_t)formatId;

/// Posts one Format Data Request for `formatId`, which must be 13; anything else is refused and
/// nothing is posted. Returns whether a command was posted. A request the caller's state machine
/// counts as sent but that was not posted leaves Windows -> Mac waiting until the next ready.
- (BOOL)requestClipboardFormat:(uint32_t)formatId;

/// Posts the one answer to `request`, a DataRequest clipboard event of this connection: `bytes`
/// (the encoded text, UTF-16LE with its NUL) or nil for a failure. The bridge copies `bytes` into
/// its store -- the caller's own copy stays the caller's -- and posts the answer; T_rdp sends it
/// and wipes its copy. If the bytes cannot be stored (over the byte limit, no room) a failure is
/// posted instead, so the server still gets exactly one answer, and that is counted
/// (`CRClipboardCounterRespondStoredAsFailure`). Returns NO, posting nothing, when `request` is not
/// a DataRequest event of the current connection, when `bytes` are given and the store says the
/// request belongs to a cliprdr channel instance that is gone (an answer without bytes for such a
/// request is posted and then dropped and counted by T_rdp), or when the outbound lane refuses the
/// post (sealed or full; counted as `CRClipboardCounterCommandPostFailed`) -- the bytes stored for
/// it are discarded again, and the server gets no answer from this call. Never call this when the
/// caller's decision is "no answer" (Mac -> Windows not allowed): the channel has answered then.
- (BOOL)respondToClipboardDataRequest:(CRClipboardEvent *)request bytes:(nullable NSData *)bytes;

/// Takes the bytes of a RemoteData clipboard event with status OK out of the store, hands them to
/// `reader` (valid only during the call; copy what you keep) and wipes the bridge's copy. Call it
/// from the `clipboardEventHandler` call that received `event`. The entry is gone afterwards whether or not this
/// returns YES; NO (and `reader` not called) for any other event, a second call, or bytes that are
/// no longer there.
- (BOOL)takeClipboardRemoteData:(CRClipboardEvent *)event
                         reader:(NS_NOESCAPE void (^)(const uint8_t *_Nullable bytes, NSUInteger length))reader;

/// Removes the bytes of a RemoteData clipboard event without reading them -- for a response the
/// caller drops anyway (MacdowsCore's `ClipboardSession.expectsRemoteData` is false), so the bytes
/// never reach memory that cannot be wiped. No-op for any other event or a second call.
- (void)discardClipboardRemoteData:(CRClipboardEvent *)event;

/// One of the bridge's clipboard counters (see `CRClipboardCounter`); 0 for an unknown value.
- (uint64_t)clipboardCounter:(CRClipboardCounter)counter;

/// W4c: one physical mouse button, in RDP's own PTR_FLAGS_BUTTON1/2/3 numbering (left/
/// right/middle) -- deliberately not NSEvent.buttonNumber's own scheme (0/1/2), so this
/// header never has to explain an off-by-one to a Swift caller. Extended/side buttons
/// (NSEvent.buttonNumber >= 3, RDP's separate PTR_XFLAGS_BUTTON1/2 wire message) are a
/// documented, deliberate W4c gap -- rare for a RemoteApp session, and out of scope for
/// this input-plumbing pass; a caller that only ever constructs one of the three cases
/// below simply never triggers it.
typedef NS_ENUM(NSInteger, CRMouseButton) {
    CRMouseButtonLeft = 1,
    CRMouseButtonRight = 2,
    CRMouseButtonMiddle = 3,
};

/// W4c: the eight modifier keys FreeRDP's own Mac reference client
/// (ThirdParty/FreeRDP/client/Mac/MRDPView.m's updateFlagState) distinguishes for
/// `-flagsChanged:` handling. Named after the *physical Mac key*, not any RDP-side
/// semantic -- `-sendModifierKey:down:` sends that key's own literal scancode
/// uninterpreted. A Cmd<->Ctrl remap for Mac users reaching for Windows-standard
/// shortcuts is explicitly deferred to Phase 2; this round is a straight passthrough
/// (matching the W4c task spec's own wording).
///
/// W4c review M4: `CRModifierKeyHelp`/`CRModifierKeyFunction` mirror `updateFlagState`'s two
/// separate switch cases in client/Mac/MRDPView.m for
/// `NSEventModifierFlagHelp`/`NSEventModifierFlagFunction` -- two distinct AppKit bits that
/// both resolve to `RDP_SCANCODE_HELP` on the wire. Kept as two separate enum cases (not
/// collapsed into one) so this type stays a 1:1 mirror of `MacdowsCore.ModifierKeySet`, which
/// a caller diffs `NSEvent.modifierFlags` against before ever constructing one of these.
typedef NS_ENUM(NSInteger, CRModifierKey) {
    CRModifierKeyCapsLock,
    CRModifierKeyShift,
    CRModifierKeyControl,
    CRModifierKeyOption,
    CRModifierKeyCommand,
    CRModifierKeyNumericPad,
    CRModifierKeyHelp,
    CRModifierKeyFunction,
};

/// W4c: mouse/keyboard input forwarding -- Phase 1's "clickable/interactive" acceptance
/// milestone (adr/0005). Every method below is a "dumb pipe" exactly like
/// `-activateWindow:` above: this class does no coordinate math and no keycode
/// translation *policy* of its own (the WinPR calls inside `-sendKeyDown:`/`-sendKeyUp:`
/// are a direct, undecorated port of what FreeRDP's own Mac client already does for the
/// same input, not a design choice made here). The caller (`RemoteWindowRegistry`) is
/// responsible for converting a mac-screen point to Windows-space absolute desktop
/// coordinates via `MacdowsCore.WindowGeometry.windowsPoint(from:in:)`
/// before calling any of the coordinate-taking methods here -- RAIL mouse input always
/// targets the *whole remote desktop's* absolute coordinate space, not a window-local one,
/// even though each RAIL window is rendered here as its own separate NSWindow. All six
/// methods are fire-and-forget, like `-activateWindow:` -- silently do nothing if the
/// session isn't connected.

/// PTR_FLAGS_MOVE. Also correct for a drag in progress: RDP tracks button state
/// independently of pointer motion on the wire, so a plain move event while a button is
/// already down is the right encoding (matches FreeRDP's own Mac client, which sends this
/// exact same event for both `-mouseMoved:` and `-mouseDragged:`).
- (void)sendMouseMoveToX:(int32_t)x y:(int32_t)y;

/// PTR_FLAGS_BUTTON1/2/3, ORed with PTR_FLAGS_DOWN when `down` is YES.
- (void)sendMouseButton:(CRMouseButton)button down:(BOOL)down atX:(int32_t)x y:(int32_t)y;

/// PTR_FLAGS_WHEEL / PTR_FLAGS_HWHEEL. `delta`: a raw NSEvent scroll delta (`deltaY`/
/// `deltaX`) -- the 120-units-per-notch scaling and the wire's 9-bit signed step encoding
/// are this method's own job (matches ThirdParty/FreeRDP/client/Mac/MRDPView.m's
/// `-scrollWheel:`); the caller passes the event's delta through unscaled. A delta of
/// exactly 0 is a no-op.
- (void)sendMouseVerticalWheelDelta:(double)deltaY atX:(int32_t)x y:(int32_t)y;
- (void)sendMouseHorizontalWheelDelta:(double)deltaX atX:(int32_t)x y:(int32_t)y;

/// `macKeyCode`: a raw, untranslated `[NSEvent keyCode]` value. Internally calls WinPR's
/// public `GetVirtualKeyCodeFromKeycode(_, WINPR_KEYCODE_TYPE_APPLE)` +
/// `GetVirtualScanCodeFromVirtualKeyCode` -- the same exported functions
/// ThirdParty/FreeRDP/client/Mac/MRDPView.m's own `-keyDown:`/`-keyUp:` call, already
/// linked into this target via winpr3 -- so no keycode table needed porting here.
///
/// Does not implement `fixKeyCode()`'s ISO-keyboard Section/Grave swap here -- that
/// correction now lives in `MacdowsCore.IsoKeyCodeCorrection` (adr/0011 §4), applied by
/// `RemoteWindowRegistry` to `macKeyCode` BEFORE it ever reaches this method, not inside
/// this "dumb pipe" translation layer. adr/0011 §0a corrects this comment's own prior
/// claim (W4c review M5), which was wrong: `fixKeyCode(DWORD keyCode, unichar keyChar,
/// enum APPLE_KEYBOARD_TYPE type)`'s `keyChar` parameter does NOT drive the correction --
/// the only branch of `fixKeyCode()` that's actually live in the vendored source is the
/// pure `type == APPLE_KEYBOARD_TYPE_ISO` Grave<->Section swap (`fixKeyCode` in
/// client/Mac/MRDPView.m); the Hungarian branch that reads `keyChar` is `#if 0`'d out entirely
/// (the `#if 0` block in `fixKeyCode`), so `keyChar` there only ever gates "is this call worth
/// making at all" (non-empty `characters`), never which correction to apply. The ISO gap is closed
/// by keyboard *type* alone, never by character data -- adr/0011 §2 still adds `characters`/
/// `charactersIgnoringModifiers` to `RemoteWindowInputEvent.keyDown`/`.keyUp`
/// (App/RemoteWindowRendering/RemoteWindowInput.swift), but that pipeline change's real
/// third consumer is adr/0011 §3's Cmd-chord recognition, not this ISO correction.
- (void)sendKeyDown:(uint16_t)macKeyCode;
- (void)sendKeyUp:(uint16_t)macKeyCode;

/// adr/0011 §2: sends `text` as a sequence of Unicode keyboard events -- one down/release
/// pair per UTF-16 code unit (adr/0011 §0b/§1: FreeRDP's own unicode wire message carries
/// exactly one UTF-16 code unit per event, so a surrogate pair, e.g. an emoji, becomes two
/// pairs, never one), posted through the same outbound lane every other input method here
/// uses. Fire-and-forget, silently does nothing if the session isn't connected or `text`
/// is empty -- same contract as every other method on this interface. This is the v1
/// "local IME composition, Unicode-only commit" path (adr/0011 §2): callers only ever pass
/// an already-fully-composed string here (an `NSTextInputClient -insertText:` commit), not
/// per-keystroke romanization input. Does nothing to check `-unicodeInputSupported` itself
/// -- degradation policy (adr/0011 §2: "为假时IME通路整体停用、告警一次") belongs to the
/// caller (`RemoteWindowRegistry`), which is also where every other input-forwarding
/// *policy* decision on this interface already lives; this method stays the same kind of
/// undecorated pipe `-sendKeyDown:`/`-sendModifierKey:down:` already are.
- (void)sendUnicodeText:(NSString *)text;

/// adr/0011 §2's degradation gate: `FreeRDP_UnicodeInput`, read from the server's
/// negotiated Input Capability Set exactly once, immediately after a successful
/// `-start` connection attempt (adr/0011 §2: "连接建立后读一次"). `NO` before the first
/// successful connect and reset to `NO` at the top of every `-start` call, so a caller
/// never sees a stale answer from a prior connection generation. When this is `NO`,
/// `-sendUnicodeText:` would otherwise silently fail per-event (FreeRDP's own
/// `freerdp_input_send_unicode_keyboard_event` just `WLog_WARN`s and returns `FALSE`,
/// adr/0011 §0b) -- this property exists so `RemoteWindowRegistry` can check it ONCE and
/// disable the whole IME lane with a single visible warning instead (adr/0011 §2: "不静默
/// 丢字, §0b的默认行为不可接受").
@property (nonatomic, readonly) BOOL unicodeInputSupported;

/// Test-harness override for the property above: when `YES`, the connect path forces
/// `-unicodeInputSupported` to `NO` no matter what the server actually negotiated (and
/// logs one line saying it did). Same contract as `desktopWidth`: set before `-start`
/// (read once by the connect path on T_rdp; unsynchronized afterwards), default `NO`.
///
/// Exists because adr/0011 §5 item 7's acceptance ("服务端 caps 缺 INPUT_FLAG_UNICODE 时，
/// 降级告警恰好一次且无静默丢字") otherwise requires a Windows host reconfigured to drop
/// `INPUT_FLAG_UNICODE` from its Input Capability Set -- a host-side change neither an
/// offline test nor an ordinary live run can make, which would leave adr/0011 §2's entire
/// degradation path ("IME通路整体停用、告警一次") permanently unexercised on the very
/// pipeline it exists to protect. With this, the whole path is constructible against any
/// host: set it, connect, type through an IME, observe exactly one warning and a nonzero
/// drop count.
///
/// Can only ever *narrow* what reaches the wire -- forcing this on disables the Unicode
/// lane; it can never enable one the server didn't advertise, so a harness that leaves it
/// set cannot manufacture a protocol violation. This class still reads no environment
/// variables of its own (the same red line `-initWithHost:user:password:program:` states
/// for credentials): a harness that wants this behavior sets the property itself.
@property (nonatomic) BOOL forceUnicodeInputUnsupported;

/// One `CRModifierKey`'s pressed state changed (from diffing
/// `NSEvent.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask` against its
/// previous value -- mirrors MRDPView.m's own updateFlagState/updateFlagStates, one call
/// per bit that actually flipped). `CRModifierKeyCapsLock` and `CRModifierKeyNumericPad`
/// are toggle keys on RDP's wire, not hold keys: every call for either of those two always
/// sends both a DOWN and a RELEASE back to back (matching updateFlagState's
/// `release = press = TRUE` special case), so `down` is meaningless for them beyond "the
/// toggle just fired"; for the other six (including Help/Function), `down` selects DOWN
/// vs. RELEASE normally.
- (void)sendModifierKey:(CRModifierKey)key down:(BOOL)down;

@end

NS_ASSUME_NONNULL_END
