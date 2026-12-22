/* ADR-0024 D-2: memset_s (C11 Annex K, which macOS ships) for the password wipes below; must
 * precede the first <string.h>. */
#define __STDC_WANT_LIB_EXT1__ 1
#include <string.h>
#import "CRSession.h"

#include <freerdp/config.h>

#include <dispatch/dispatch.h> /* dispatch_async(dispatch_get_main_queue(), ...) -- W4c review's push-drain fix */
#include <float.h> /* FLT_EPSILON -- W4c review L1's wheel-delta epsilon check */
#include <os/lock.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>

#include <freerdp/freerdp.h>
#include <freerdp/constants.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/gdi/gfx.h>
#include <freerdp/codec/region.h>
#include <freerdp/codec/color.h>
#include <freerdp/log.h>
#include <freerdp/utils/signal.h>
#include <freerdp/client/rail.h>
/* ADR-0024 D-4: the certificate callback parses the presented PEM and fingerprints it with
 * FreeRDP's own functions. */
#include <freerdp/crypto/certificate.h>
#include <freerdp/client/rdpgfx.h>
#include <freerdp/channels/channels.h>
/* adr/0026 (proposed) lane L1, the audio step of the pre-connect: RDPSND_CHANNEL_NAME, the two
 * channel-collection add / del functions, and the static addin table lookup rdpsnd uses for its
 * `sys:` backend. */
#include <freerdp/channels/rdpsnd.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/rail.h>
#include <freerdp/input.h>
#include <freerdp/scancode.h>

/* W4c: keyboard scancode translation -- WINPR_KEYCODE_TYPE_APPLE/GetVirtualKeyCodeFromKeycode/
 * GetVirtualScanCodeFromVirtualKeyCode are public, WINPR_API-exported functions (confirmed
 * against .build/freerdp/current/prefix/include/winpr3/winpr/input.h) already linked into
 * this target via winpr3 -- no keycode table needed porting from
 * ThirdParty/FreeRDP/client/Mac/MRDPView.m, just these two calls, mirroring its own usage. */
#include <winpr/input.h>

#include <openssl/provider.h>

#include <winpr/crt.h>
#include <winpr/assert.h>
#include <winpr/synch.h>
#include <winpr/string.h>
#include <winpr/wlog.h>

#include "crdpq.h"
/* ADR-0018 §5.2 ②: the per-surfaceId GFX frame counters this file's UpdateWindowFromSurface
 * hook feeds. Measurement only -- nothing in the frame path reads them back. */
#include "crgfx_counters.h"
#include "CRSurfaceSlots.h"
/* adr/0026 lane L3: the cliprdr bridge, pure C (crclip_bridge.c). This file only calls it from the
 * pre-connect step, the channel callbacks, the outbound drain and the clipboard methods below. */
#include "crclip_bridge.h"

/* W4a review M4: callback-body logging goes through WLog (FreeRDP's own logging
 * facility, which real client code -- e.g. client/X11/xf_client.c -- uses uniformly)
 * rather than NSLog, so it's captured consistently with everything else FreeRDP itself
 * logs (same WLog_* verbosity controls, same output stream) instead of a second,
 * differently-configured logging path. */
#define TAG CLIENT_TAG("macdows")

/* ==================================================================================== *
 * CRDPEvent
 * ==================================================================================== */

@interface CRDPEvent ()
@property (nonatomic) CRDPEventKind kind;
@property (nonatomic) uint32_t generation;
@property (nonatomic) uint32_t windowId;
@property (nonatomic) uint32_t notifyIconId;
/* adr/0013 §3. `iconRGBA` is `copy` for the same reason every NSString property here is:
 * an NSData handed in could in principle be a mutable subclass. */
@property (nonatomic, nullable) NSString *toolTip;
@property (nonatomic, copy, nullable) NSData *iconRGBA;
@property (nonatomic) uint32_t iconWidth;
@property (nonatomic) uint32_t iconHeight;
@property (nonatomic) BOOL iconSkipped;
@property (nonatomic) BOOL iconCached;
/* adr/0014 §7: observation only -- see CRSession.h's own doc comments. */
@property (nonatomic) uint32_t notifyIconVersion;
@property (nonatomic) BOOL notifyIconVersionPresent;
@property (nonatomic) uint32_t fieldFlags;
@property (nonatomic) NSString *title;
@property (nonatomic) int32_t offsetX;
@property (nonatomic) int32_t offsetY;
@property (nonatomic) uint32_t windowWidth;
@property (nonatomic) uint32_t windowHeight;
@property (nonatomic) uint32_t show;
@property (nonatomic) uint32_t style;
@property (nonatomic) uint32_t styleEx;
@property (nonatomic) uint32_t ownerWindowId;
@property (nonatomic) int32_t visibleOffsetX;
@property (nonatomic) int32_t visibleOffsetY;
@property (nonatomic) int32_t clientOffsetX;
@property (nonatomic) int32_t clientOffsetY;
@property (nonatomic) int32_t windowClientDeltaX;
@property (nonatomic) int32_t windowClientDeltaY;
@property (nonatomic) NSArray<NSNumber *> *visibilityRects;
@property (nonatomic) uint32_t numVisibilityRects;
@property (nonatomic) BOOL visibilityRectsTruncated;
@property (nonatomic) uint32_t execResult;
@property (nonatomic) uint32_t rawResult;
@property (nonatomic) NSString *program;
@property (nonatomic) uint32_t buildNumber;
@property (nonatomic) uint32_t railHandshakeFlags;
@property (nonatomic) uint32_t surfaceId;
@property (nonatomic) uint64_t mappedWindowId;
@property (nonatomic) uint32_t mappedWidth;
@property (nonatomic) uint32_t mappedHeight;
@property (nonatomic) uint32_t targetWidth;
@property (nonatomic) uint32_t targetHeight;
@property (nonatomic) NSArray<NSNumber *> *windowIds;
@property (nonatomic) uint32_t numWindowIds;
@property (nonatomic) BOOL windowIdsTruncated;
@property (nonatomic) BOOL isMoveSizeStart;
@property (nonatomic) uint16_t moveSizeType;
@property (nonatomic) int32_t moveSizePosX;
@property (nonatomic) int32_t moveSizePosY;
@property (nonatomic) int32_t maxWidth;
@property (nonatomic) int32_t maxHeight;
@property (nonatomic) int32_t maxPosX;
@property (nonatomic) int32_t maxPosY;
@property (nonatomic) int32_t minTrackWidth;
@property (nonatomic) int32_t minTrackHeight;
@property (nonatomic) int32_t maxTrackWidth;
@property (nonatomic) int32_t maxTrackHeight;
@end

@implementation CRDPEvent

- (instancetype)init
{
    self = [super init];
    if (self)
    {
        _title = @"";
        _program = @"";
        _visibilityRects = @[];
        _windowIds = @[];
    }
    return self;
}

- (NSString *)description
{
    return [NSString stringWithFormat:@"<CRDPEvent kind=%ld gen=%u windowId=%u title=%@>",
                                       (long)self.kind, self.generation, self.windowId, self.title];
}

@end

/* adr/0026 lane L3: one clipboard event, built on T_main from a drained CRDPQ_EVENT_CLIP_* event.
 * Besides the four public scalars it keeps the two the bridge needs back -- the store generation an
 * answer or a take must present, and the store key of a RemoteData -- and whether a RemoteData
 * entry has been settled (taken or discarded), which the drain reads right after the handler. */
@interface CRClipboardEvent ()
{
@public
    /* The drained event's POD payload, verbatim: what crclip_take_remote / crclip_respond / the
     * drain's settle need back (the store generation and key included). */
    crdpq_clip_ref_t _ref;
}
@property (nonatomic) CRClipboardEventKind kind;
@property (nonatomic) uint32_t generation;
@property (nonatomic) uint32_t flags;
@property (nonatomic) uint32_t formatId;
@property (nonatomic) uint32_t byteCount;
@property (nonatomic) CRClipboardDataStatus status;
@property (nonatomic) BOOL entrySettled;
- (instancetype)initFromEvent:(const CrdpEvent *)ev NS_DESIGNATED_INITIALIZER;
@end

@implementation CRClipboardEvent
- (instancetype)initFromEvent:(const CrdpEvent *)ev
{
    self = [super init];
    if (self)
    {
        const crdpq_clip_ref_t *clip = &ev->payload.clip;
        if (ev->type == CRDPQ_EVENT_CLIP_READY)
            _kind = CRClipboardEventKindReady;
        else if (ev->type == CRDPQ_EVENT_CLIP_REMOTE_FORMATS)
            _kind = CRClipboardEventKindRemoteFormats;
        else if (ev->type == CRDPQ_EVENT_CLIP_REMOTE_DATA)
            _kind = CRClipboardEventKindRemoteData;
        else
            _kind = CRClipboardEventKindDataRequest;
        _generation = ev->generation;
        _flags = clip->flags;
        _formatId = clip->formatId;
        _byteCount = clip->byteCount;
        _status = (CRClipboardDataStatus)clip->status;
        _ref = *clip;
        /* Only an OK RemoteData has bytes in the store to settle. */
        _entrySettled = !(_kind == CRClipboardEventKindRemoteData && clip->status == CRDPQ_CLIP_STATUS_OK);
    }
    return self;
}

- (NSString *)description
{
    return [NSString stringWithFormat:@"<CRClipboardEvent kind=%ld gen=%u flags=%u formatId=%u byteCount=%u status=%ld>",
                                      (long)self.kind, self.generation, self.flags, self.formatId, self.byteCount,
                                      (long)self.status];
}
@end

/// Builds a CRDPEvent from one drained (already generation-checked) CrdpEvent. This is
/// the only place a C struct's fields get read across the CRSession.h boundary — the
/// entire reason CRDPEvent exists (adr/0005 §5: no C/C++ types cross the public header).
/// Returns nil for a `type` this file doesn't recognize (W4a review M7) — the caller
/// (`-drainEventsWithHandler:`) skips a nil result and counts it into
/// `-unknownEventCount` rather than delivering a fabricated event to the drain handler.
///
/// `iconStore` (adr/0013 §1/§3) is the one place this function reads state that isn't in
/// `ev` itself: a notify-icon event carries a slot reference, and the pixels are copied out
/// of that slot HERE, on the consumer thread, into an `NSData` the caller then owns
/// outright. May be NULL (a session torn down mid-drain) — treated as "no pixels available",
/// same fail-open path as an already-recycled slot.
static CRDPEvent *CRDPEventFromCrdpEvent(const CrdpEvent *ev, crdpq_icon_store_t *iconStore)
{
    CRDPEvent *out = [CRDPEvent new];
    out.generation = ev->generation;

    switch (ev->type)
    {
        case CRDPQ_EVENT_WINDOW_CREATE:
        case CRDPQ_EVENT_WINDOW_UPDATE:
        {
            out.kind = (ev->type == CRDPQ_EVENT_WINDOW_CREATE) ? CRDPEventKindWindowCreate
                                                                : CRDPEventKindWindowUpdate;
            const crdpq_window_order_t *wo = &ev->payload.windowOrder;
            out.windowId = wo->windowId;
            out.fieldFlags = wo->fieldFlags;
            out.title = [NSString stringWithUTF8String:wo->title.bytes] ?: @"";
            out.offsetX = wo->offsetX;
            out.offsetY = wo->offsetY;
            out.windowWidth = wo->width;
            out.windowHeight = wo->height;
            out.show = wo->show;
            out.style = wo->style;
            out.styleEx = wo->styleEx;
            out.ownerWindowId = wo->ownerWindowId;
            /* adr/0010 §1: crdpq already bit-gated this copy at the transport layer (see
             * crb_window_common's own VIS_OFFSET handling below) -- an order that didn't
             * carry the bit left these at ev.payload's memset-zero, exactly like
             * ownerWindowId above; this is a direct, unconditional field copy here, same as
             * ownerWindowId's own copy one line up. */
            out.visibleOffsetX = wo->visibleOffsetX;
            out.visibleOffsetY = wo->visibleOffsetY;
            /* W3 route B step 1: same shape as visibleOffset* just above -- crdpq already
             * bit-gated these two pairs at the transport layer (crb_window_common below), each
             * on its OWN bit, so this is a direct, unconditional field copy. */
            out.clientOffsetX = wo->clientOffsetX;
            out.clientOffsetY = wo->clientOffsetY;
            out.windowClientDeltaX = wo->windowClientDeltaX;
            out.windowClientDeltaY = wo->windowClientDeltaY;
            out.numVisibilityRects = wo->numVisibilityRects;
            out.visibilityRectsTruncated = wo->visibilityRectsTruncated;
            if (wo->numVisibilityRects > 0)
            {
                const uint32_t stored =
                    (wo->numVisibilityRects > CRDPQ_MAX_VISIBILITY_RECTS) ? CRDPQ_MAX_VISIBILITY_RECTS
                                                                           : wo->numVisibilityRects;
                NSMutableArray<NSNumber *> *rects = [NSMutableArray arrayWithCapacity:stored * 4];
                for (uint32_t i = 0; i < stored; i++)
                {
                    [rects addObject:@(wo->visibilityRects[i].left)];
                    [rects addObject:@(wo->visibilityRects[i].top)];
                    [rects addObject:@(wo->visibilityRects[i].right)];
                    [rects addObject:@(wo->visibilityRects[i].bottom)];
                }
                out.visibilityRects = rects;
            }
            break;
        }
        case CRDPQ_EVENT_WINDOW_DELETE:
            out.kind = CRDPEventKindWindowDelete;
            out.windowId = ev->payload.windowId.windowId;
            break;
        case CRDPQ_EVENT_WINDOW_ICON:
            out.kind = CRDPEventKindWindowIcon;
            out.windowId = ev->payload.windowId.windowId;
            break;
        case CRDPQ_EVENT_NOTIFY_ICON_CREATE:
        case CRDPQ_EVENT_NOTIFY_ICON_UPDATE:
        case CRDPQ_EVENT_NOTIFY_ICON_DELETE:
        {
            out.kind = (ev->type == CRDPQ_EVENT_NOTIFY_ICON_CREATE)   ? CRDPEventKindNotifyIconCreate
                       : (ev->type == CRDPQ_EVENT_NOTIFY_ICON_UPDATE) ? CRDPEventKindNotifyIconUpdate
                                                                       : CRDPEventKindNotifyIconDelete;
            const crdpq_notify_icon_t *ni = &ev->payload.notifyIcon;
            out.windowId = ni->windowId;
            out.notifyIconId = ni->notifyIconId;
            out.iconSkipped = ni->iconSkipped ? YES : NO;
            out.iconCached = ni->iconCached ? YES : NO;
            /* adr/0014 §7: pure passthrough of the bit-gated version field -- the flag rides
             * along so a consumer can tell "the order said nothing" from "the order said 0",
             * the same distinction toolTipPresent carries below. No behavior anywhere reads
             * this; TrayStatusController only latches and logs the distinct values seen. */
            out.notifyIconVersion = ni->version;
            out.notifyIconVersionPresent = ni->versionPresent ? YES : NO;
            /* adr/0013 §1: toolTipPresent distinguishes "the order didn't mention the
             * tooltip" from "the order set it to the empty string" -- the property stays
             * nil in the first case (see CRSession.h), so a delta-merging consumer can keep
             * whatever it already had. Deliberately unlike `title` above, which is an empty
             * string rather than nil for the absent case: that property predates this
             * distinction being expressible and is left alone rather than churned. */
            if (ni->toolTipPresent)
                out.toolTip = [NSString stringWithUTF8String:ni->toolTip.bytes] ?: @"";
            /* adr/0013 §3: copy the pixels out of the slot (under the store's own lock)
             * into an NSData the Swift layer owns outright -- no lifetime coupling to the
             * slot at all, so a later overwrite/recycle of the same slot can never be
             * observed through this event. A refused copy (slot recycled, key reclaimed by
             * another icon, store already torn down) leaves iconRGBA nil and falls back to
             * the consumer's placeholder, exactly like iconSkipped does. */
            if (ni->hasIconSlot && iconStore)
            {
                uint8_t rgba[CRDPQ_ICON_RGBA_BUF_SIZE];
                uint32_t width = 0;
                uint32_t height = 0;
                size_t bytes = 0;
                if (crdpq_icon_store_copy_slot(iconStore, ni->iconSlot, ni->windowId, ni->notifyIconId,
                                                rgba, sizeof(rgba), &width, &height, &bytes))
                {
                    out.iconRGBA = [NSData dataWithBytes:rgba length:bytes];
                    out.iconWidth = width;
                    out.iconHeight = height;
                }
            }
            break;
        }
        case CRDPQ_EVENT_MONITORED_DESKTOP:
        {
            out.kind = CRDPEventKindMonitoredDesktop;
            const crdpq_monitored_desktop_t *md = &ev->payload.monitoredDesktop;
            out.fieldFlags = md->fieldFlags;
            out.windowId = md->activeWindowId;
            out.numWindowIds = md->numWindowIds;
            out.windowIdsTruncated = md->windowIdsTruncated;
            if (md->numWindowIds > 0)
            {
                const uint32_t stored =
                    (md->numWindowIds > CRDPQ_MAX_WINDOW_IDS) ? CRDPQ_MAX_WINDOW_IDS : md->numWindowIds;
                NSMutableArray<NSNumber *> *ids = [NSMutableArray arrayWithCapacity:stored];
                for (uint32_t i = 0; i < stored; i++)
                    [ids addObject:@(md->windowIds[i])];
                out.windowIds = ids;
            }
            break;
        }
        case CRDPQ_EVENT_EXEC_RESULT:
            out.kind = CRDPEventKindExecResult;
            out.execResult = ev->payload.execResult.execResult;
            out.rawResult = ev->payload.execResult.rawResult;
            out.program = [NSString stringWithUTF8String:ev->payload.execResult.exeOrFile.bytes] ?: @"";
            break;
        case CRDPQ_EVENT_HANDSHAKE_FLAGS:
            out.kind = CRDPEventKindHandshakeFlags;
            out.buildNumber = ev->payload.handshakeFlags.buildNumber;
            out.railHandshakeFlags = ev->payload.handshakeFlags.railHandshakeFlags;
            break;
        case CRDPQ_EVENT_SURFACE_MAPPED:
            out.kind = CRDPEventKindSurfaceMapped;
            out.surfaceId = ev->payload.surfaceMapped.surfaceId;
            out.mappedWindowId = ev->payload.surfaceMapped.windowId;
            out.mappedWidth = ev->payload.surfaceMapped.mappedWidth;
            out.mappedHeight = ev->payload.surfaceMapped.mappedHeight;
            /* phase3 M1 F2: carried across the header boundary unchanged, sentinel and all
             * -- (0,0) reaches the caller as (0,0), meaning "the plain PDU, no target hint"
             * (crdpq.h's crdpq_surface_mapped_t doc comment is the definition; CRSession.h's
             * targetWidth restates it for callers who never see the C struct). This layer
             * applies no fallback: see the plain GFX callback's own comment for why. */
            out.targetWidth = ev->payload.surfaceMapped.targetWidth;
            out.targetHeight = ev->payload.surfaceMapped.targetHeight;
            break;
        case CRDPQ_EVENT_DISCONNECTED:
            out.kind = CRDPEventKindDisconnected;
            break;
        case CRDPQ_EVENT_FRAME_READY:
            out.kind = CRDPEventKindFrameReady;
            out.surfaceId = ev->payload.frameReady.surfaceId;
            break;
        case CRDPQ_EVENT_LOCAL_MOVE_SIZE:
            out.kind = CRDPEventKindLocalMoveSize;
            out.windowId = ev->payload.localMoveSize.windowId;
            out.isMoveSizeStart = ev->payload.localMoveSize.isMoveSizeStart;
            out.moveSizeType = ev->payload.localMoveSize.moveSizeType;
            out.moveSizePosX = ev->payload.localMoveSize.posX;
            out.moveSizePosY = ev->payload.localMoveSize.posY;
            break;
        case CRDPQ_EVENT_MIN_MAX_INFO:
            out.kind = CRDPEventKindMinMaxInfo;
            out.windowId = ev->payload.minMaxInfo.windowId;
            out.maxWidth = ev->payload.minMaxInfo.maxWidth;
            out.maxHeight = ev->payload.minMaxInfo.maxHeight;
            out.maxPosX = ev->payload.minMaxInfo.maxPosX;
            out.maxPosY = ev->payload.minMaxInfo.maxPosY;
            out.minTrackWidth = ev->payload.minMaxInfo.minTrackWidth;
            out.minTrackHeight = ev->payload.minMaxInfo.minTrackHeight;
            out.maxTrackWidth = ev->payload.minMaxInfo.maxTrackWidth;
            out.maxTrackHeight = ev->payload.minMaxInfo.maxTrackHeight;
            break;
        case CRDPQ_EVENT_ZORDER_SYNC:
            out.kind = CRDPEventKindZOrderSync;
            out.windowId = ev->payload.zorderSync.windowIdMarker;
            break;
        default:
            /* Landing here defensively for any future addition to crdpq_event_type_t this
             * file doesn't yet know about, rather than crashing. Previously fabricated a
             * fake CRDPEventKindWindowCreate(windowId=0) here (W4a review M7) —
             * indistinguishable from a real event to any caller, silently corrupting event
             * counts/tallies. Return nil instead; the caller counts and skips it. */
            return nil;
    }
    return out;
}

/* ==================================================================================== *
 * CRBridgeContext -- the C struct FreeRDP allocates/casts (rdpClientContext-derived, per
 * FreeRDP's own convention -- rdpClientContext's first member is itself an embedded
 * rdpContext, so a CRBridgeContext*, an rdpClientContext*, and an rdpContext* to the same
 * object all share the same address; every FreeRDP callback below relies on that). Never
 * exposed past this file.
 * ==================================================================================== */

typedef struct
{
    /* MUST be first member. */
    rdpClientContext common;

    void *bridgeSelf; /* __bridge void*, back to the owning CRSession -- see CRSession's
                        * class extension below for the ownership/lifetime argument. */

    RailClientContext *rail;
    pcRailServerHandshake orig_ServerHandshake;
    pcRailServerHandshakeEx orig_ServerHandshakeEx;

    pcRdpgfxMapSurfaceToWindow orig_MapSurfaceToWindow;
    pcRdpgfxMapSurfaceToScaledWindow orig_MapSurfaceToScaledWindow;
    pcRdpgfxResetGraphics orig_ResetGraphics;
    pcRdpgfxCapsAdvertise orig_CapsAdvertise; /* the SENDER slot, not a notification */
    pcRdpgfxCapsConfirm orig_CapsConfirm;
    /* W4b: saved/forwarded exactly like the three above, even though neither is expected
     * to carry a real prior value in practice (gdi_graphics_pipeline_init's plain,
     * non-`_ex` variant this file relies on -- see crb_on_channel_connected's own comment
     * -- doesn't take UpdateWindowFromSurface as a parameter at all, and MapWindowForSurface/
     * UnmapWindowForSurface/UpdateSurfaceArea are the trio `_init_ex` exists specifically to
     * let a caller override, which this file doesn't call). Saved anyway, on the same
     * "never assume a NULL prior value" discipline as the rest of this struct. */
    pcRdpgfxUpdateWindowFromSurface orig_UpdateWindowFromSurface;
    pcRdpgfxUnmapWindowForSurface orig_UnmapWindowForSurface;
    /* NOTE (lane fix/w3-remap-slot-erase, gate r1 I-4): DeleteSurface is chained too, but its
     * original does NOT live here -- it lives in the file-static g_crbOrigDeleteSurface beside
     * g_crbGfxContext, because it must still be reachable after that context has been nulled.
     * See crb_gfx_delete_surface for the argument. */

    /* ADR-0017 §4 row A2: set by crb_on_channel_connected when the RDPGFX decode path is not
     * installed (CRBGfxDecodePathIntact false). The channel handler is a void PubSub callback
     * on the DVC bring-up path -- it can abort the connection but cannot report -- so T_rdp
     * reads this flag when its loop exits and turns it into a distinct -lastConnectError
     * (gate a2-gfx-invariant r1 B-1: abort alone reads as a silent disconnect to the App). */
    BOOL decodePathRefused;

    /* adr/0021 lane LC-2, witness X-C: how many times this connection's crb_monitored_desktop has
     * started the RemoteApp program on ARC_COMPLETED (one RAIL ClientExecute each). Observation
     * only. Per connection because this struct is: freerdp_client_context_new() allocates it
     * zero-filled in -start, and -start writes 0 here again explicitly right after setting
     * bridgeSelf, so the first send of every connection logs send=1. Touched on T_rdp only. */
    uint32_t arcCompletedStartCmdSends;

    /* adr/0021 lane CA-2, the key witness: observation only. `keyWitness` is the process-wide
     * +[CRSession keyWitnessEnabled] switch, copied in once by -start so a connection never sees
     * it change underneath it; it is read in exactly two places, the two [key-witness] lines in
     * crb_outbound_visitor's CRDPQ_CMD_INPUT branch. `keyWitnessSeq` is the per-connection
     * sequence number both lines share: -start writes 0 here explicitly, it is incremented only
     * when `keyWitness` is set, so the first witnessed keyboard event of every connection logs
     * seq=1. Both touched on T_rdp only after -start. */
    BOOL keyWitness;
    uint32_t keyWitnessSeq;

    /* F-ja-4 lane E: the work area crb_monitored_desktop reports after the start command on every
     * ARC_COMPLETED (CRSession.h's workAreaLeft/Top/Right/Bottom contract). Written once per
     * connection, by crb_pre_connect on T_rdp -- the four properties validated into a
     * TS_RECTANGLE_16, or all zero for "send nothing" -- and read only by crb_monitored_desktop,
     * also on T_rdp. freerdp_client_context_new() allocates this struct zero-filled, and
     * crb_pre_connect writes every field on both of its paths. */
    RECTANGLE_16 workArea;

    /* adr/0026 lane L3: this connection's cliprdr bridge (crclip_bridge.h). Filled by crb_pre_connect
     * on T_rdp from the session's clipboardMode (read once there), its control lane, byte store and
     * counters; attached and detached in the channel callbacks (T_rdp); read by the outbound drain
     * (T_rdp) and by the channel's own thread through the channel context, never by T_main.
     * freerdp_client_context_new() zero-fills it: an Unmanaged bridge that never attaches. */
    crclip_bridge_t clip;
} CRBridgeContext;

/* Only the RDPGFX wrappers need this: gdi_graphics_pipeline_init() claims
 * RdpgfxClientContext::custom for its own rdpGdi*, so our context can't ride through
 * there (same constraint rail-probe.c documents on its own g_probe). One CRSession
 * connects at a time from any given process in W4a's scope (Tools/bridge-smoke and the
 * app's own minimal drain each own exactly one), so a global is an acceptable, explicitly
 * scoped simplification here -- NOT a general multi-session assumption for later phases.
 * W4a review L2: this plain global is written from T_dvc's ChannelConnected/
 * ChannelDisconnected callbacks, which is only race-free because those two events for a
 * *given* RDPGFX channel instance are themselves serialized (one connects, that same
 * instance later disconnects, never two live instances at once) -- not because the
 * pointer write itself is atomic. Rather than papering over a hypothetical concurrent-
 * write race with `_Atomic` (which wouldn't be the real fix if the single-session
 * assumption were ever actually violated), crb_on_channel_connected's RDPGFX branch
 * below asserts the invariant this comment already documents: g_crbGfxContext must be
 * NULL when a new one claims it. If that assertion ever fires, the single-session
 * assumption itself has been violated and needs revisiting, not just this variable's
 * type. */
static CRBridgeContext *g_crbGfxContext = NULL;

/* adr/0021 lane CA-2: the storage behind +[CRSession keyWitnessEnabled]. Written on T_main only
 * (the class setter, at the end of App launch), read on T_main only (-start copies it into the
 * new connection's CRBridgeContext::keyWitness before T_rdp exists; pthread_create is the
 * happens-before edge to T_rdp). Default NO. */
static BOOL g_crbKeyWitnessEnabled = NO;

/* ==================================================================================== *
 * CRSession
 * ==================================================================================== */

typedef NS_ENUM(NSInteger, CRSessionState) {
    CRSessionStateIdle,
    CRSessionStateConnecting,
    CRSessionStateConnected,
    CRSessionStateDraining,
};

@interface CRSession ()
{
@public
    /* @public: the static C callback functions below (window vtable, RAIL/GFX handlers,
     * the T_rdp thread proc) reach these directly via `(__bridge CRSession *)ctx->bridgeSelf`
     * -- see the ownership note on CRBridgeContext::bridgeSelf. Never exposed outside this
     * file; CRSession.h stays pure Objective-C either way. */
    crdpq_control_t *_controlQueue;   /* created once in -init; persists across reconnects */
    crdpq_outbound_t *_outboundQueue; /* recreated every connection cycle */
    /* W4b: also created once in -init and persist across reconnects, exactly like
     * _controlQueue -- crdpq_frames_t has no generation concept of its own to make stale
     * (crsurface_table_write/crdpq_frame_publish are always called together, stamped with
     * whatever _controlQueue->currentGeneration was at that moment; a consumer comparing
     * that stamped value against -currentGeneration, same as any control-lane event, is
     * what actually rejects a stale frame -- see -copyPublishedSurface:). _surfaceSlots
     * DOES own live resources (IOSurface buffers) that must not survive a reconnect
     * unmodified, so -shutdownAndWait explicitly calls crsurface_table_clear on it (see
     * that method's own comment) even though the table object itself isn't recreated. */
    crdpq_frames_t *_framesQueue;
    CRSurfaceSlotTable *_surfaceSlots;
    /* adr/0013 §1: the notify-icon pixel side-store. Created once in -init and persisting
     * across reconnects, exactly like _surfaceSlots above -- and, exactly like it, holding
     * live per-connection content that must NOT survive one, so -shutdownAndWait calls
     * crdpq_icon_store_clear on it for the same reason it calls crsurface_table_clear
     * (see that call site's own comment). Written on T_rdp from crb_notify_icon_common,
     * always BEFORE the control event referencing the slot is posted; read on T_main in
     * CRDPEventFromCrdpEvent, always AFTER that event has been drained -- the control
     * lane's own post/drain ordering is the happens-before edge (adr/0005 §1), the store's
     * mutex only keeps its slot table internally consistent. */
    crdpq_icon_store_t *_iconStore;
    /* ADR-0018 §5.2 ②, MEASUREMENT ONLY: how many times the GFX frame hook ran for each
     * surfaceId, how many of those carried a non-empty invalid region, and how many the bridge
     * published onward. Created once here and never cleared -- unlike _surfaceSlots/_iconStore
     * one line up, it holds no per-connection resource, and the whole point of a counter is
     * that it can still be read after the run that produced it (same
     * cumulative-for-this-instance contract as -staleEventsDiscardedCount). Written on T_dvc
     * from crb_gfx_update_window_from_surface, read on any thread through
     * -gfxSurfaceCounters:updates:dirty:writes:refused:publishes:stale:erased:; the table's
     * own lock is the whole synchronization story (crgfx_counters.h's threading note). */
    crgfx_counters_t *_gfxFrameCounters;
    /* adr/0026 lane L3: the clipboard byte store (crdpq_clip_store) and the bridge's counters.
     * The store is created by -start on T_main, before T_rdp exists, from clipboardByteLimit (the
     * Swift layer's S6 constant, handed down by the caller; this class has no copy of the number),
     * once, and again only when that limit changes; a limit set back to 0 (or past SIZE_MAX / 2)
     * destroys it -- always while idle, when no thread of an earlier connection is left
     * (crclip_store_for_limit). It persists across reconnects like _iconStore: -shutdownAndWait
     * clears it (wiping every block) before the generation bump, the channel callbacks clear it
     * whenever a cliprdr instance comes or goes, and -dealloc destroys it. The counters are created
     * once in -init and never reset (cumulative, like every counter here). */
    crdpq_clip_store_t *_clipStore;
    NSUInteger _clipStoreLimit;
    crclip_counters_t *_clipCounters;
    /* The store key of the last answer -respondToClipboardDataRequest:bytes: put (T_main only). */
    uint32_t _clipAnswerSequence;
    /* Manual-reset (W4a review H2) -- WinPR's POSIX event backend on this platform never
     * actually implements auto-reset (winpr/libwinpr/synch/event.c, CreateEventA, logs "auto-reset
     * events not yet implemented" and creates a plain, never-auto-cleared event regardless
     * of the bManualReset argument, confirmed by that exact warning appearing in this
     * project's own logs when this was still created auto-reset). An event that silently
     * doesn't auto-reset, combined with code that assumes it does, is a real lost/duplicated-
     * wakeup hazard, not just a naming mismatch -- creating it explicitly manual-reset,
     * paired with an explicit ResetEvent() immediately before every drain in
     * crb_rdp_thread_main's loop (see that function's comment), makes the actual behavior
     * match what the code assumes, on this platform as built today. */
    HANDLE _outboundWakeupEvent;
    freerdp *_instance;
    pthread_t _rdpThread;
    BOOL _rdpThreadJoinable;
    atomic_ullong _staleEventsDiscardedCount;
    atomic_ullong _unknownEventCount;
    atomic_ullong _outboundDroppedNoRailCount; /* W4a review M3: crb_outbound_visitor
                                                 * increments this (and WLog_WARNs) instead
                                                 * of silently swallowing a command when RAIL
                                                 * isn't connected yet. */
    /* adr/0019 §2 lane B: cumulative for this instance, like the three counters above --
     * -restartForReconnectPreparing: is its only writer, one per call. */
    atomic_ullong _reconnectAttemptCount;
    /* adr/0019 §2 lane B, the sentinel memory bit -- see -shutdownAndWait's header doc.
     * Per CONNECTION, not per instance: -start clears it, -drainEventsWithHandler: sets it
     * for any generation-matching DISCONNECTED it drains (whoever the drain's handler is),
     * and step 4 of -shutdownAndWait seeds its own `sawDisconnected` from it so a sentinel
     * some earlier drain already consumed still counts as observed. T_main only: every
     * drain, every -start and every -shutdownAndWait runs on the thread that owns this
     * session (CRSession.h's threading contract), so a plain BOOL is the whole story. */
    BOOL _disconnectSentinelSeen;
    CRSessionState _state;
}
@property (nonatomic, copy) NSString *host;
@property (nonatomic, copy) NSString *user;
/* ADR-0024 D-2: the chain's password bytes, this instance's own copy (see -initWithHost:...'s
 * header doc). Mutable so -dealloc can overwrite it in place. Never exposed. */
@property (nonatomic, strong) NSMutableData *passwordBytes;
@property (nonatomic, copy) NSString *program;
/* Deliberately NOT nonatomic (W4a review M5): written from T_rdp
 * (crb_rdp_thread_main's connect-failure path, and -- ADR-0017 §4 A2 -- its epilogue,
 * where a decode-path refusal raised on the DVC bring-up path is published before the
 * DISCONNECTED sentinel) and read from T_main (a caller polling after -start), with no
 * other synchronization between those two accesses. A plain
 * `nonatomic` NSObject-typed property has no cross-thread publication guarantee -- the
 * pointer swap itself isn't guaranteed visible to another thread without one. Objective-C
 * `atomic` property synthesis (the default, this project just makes it explicit here)
 * uses a lock internally around the generated getter/setter, which is exactly the "or
 * internal lock" the review offered as the alternative -- cheap enough for a
 * once-per-connect-attempt property that it isn't worth hand-rolling. */
@property (nullable) NSError *lastConnectError;
/* adr/0011 §2: same cross-thread publish reasoning as -lastConnectError above --
 * written once from T_rdp (crb_rdp_thread_main, immediately after a successful
 * freerdp_connect) and read from T_main. Deliberately NOT nonatomic for the same reason. */
@property BOOL unicodeInputSupported;
/* ADR-0024 D-4 (Y-b): written from T_rdp inside the TLS handshake (the certificate callback),
 * read from T_main; atomic for the same cross-thread publish reason as -lastConnectError. */
@property (nullable) CRCertificateRejection *lastCertificateRejection;
@end

@interface CRCertificateRejection ()
- (instancetype)initWithFingerprint:(nullable NSString *)fingerprint
                            subject:(NSString *)subject
                             issuer:(NSString *)issuer
                              flags:(uint32_t)flags NS_DESIGNATED_INITIALIZER;
@end

@implementation CRCertificateRejection
- (instancetype)initWithFingerprint:(nullable NSString *)fingerprint
                            subject:(NSString *)subject
                             issuer:(NSString *)issuer
                              flags:(uint32_t)flags
{
    self = [super init];
    if (self)
    {
        _sha256Fingerprint = [fingerprint copy];
        _subject = [subject copy];
        _issuer = [issuer copy];
        _flags = flags;
        _unsupportedRoute = (flags & (VERIFY_CERT_FLAG_REDIRECT | VERIFY_CERT_FLAG_GATEWAY)) != 0;
    }
    return self;
}
@end

/* adr/0026 L1: one channel collection read back as argument vectors, in collection order. */
static NSArray<NSArray<NSString *> *> *crb_channel_argvs(const rdpSettings *settings,
                                                         FreeRDP_Settings_Keys_UInt32 countKey,
                                                         FreeRDP_Settings_Keys_Pointer arrayKey)
{
    NSMutableArray<NSArray<NSString *> *> *out = [NSMutableArray array];
    const UINT32 count = freerdp_settings_get_uint32(settings, countKey);
    for (UINT32 index = 0; index < count; index++)
    {
        const ADDIN_ARGV *entry = (const ADDIN_ARGV *)freerdp_settings_get_pointer_array(settings, arrayKey, index);
        NSMutableArray<NSString *> *argv = [NSMutableArray array];
        if (entry && entry->argv)
        {
            for (int k = 0; k < entry->argc; k++)
            {
                NSString *argument = entry->argv[k] ? [NSString stringWithUTF8String:entry->argv[k]] : nil;
                [argv addObject:argument ?: @""];
            }
        }
        [out addObject:argv];
    }
    return out;
}

@interface CRAudioPlaybackSettingsProbe ()
- (instancetype)initWithApplied:(BOOL)applied settings:(const rdpSettings *)settings NS_DESIGNATED_INITIALIZER;
@end

@implementation CRAudioPlaybackSettingsProbe
- (instancetype)initWithApplied:(BOOL)applied settings:(const rdpSettings *)settings
{
    self = [super init];
    if (self)
    {
        _applied = applied;
        _audioPlayback = freerdp_settings_get_bool(settings, FreeRDP_AudioPlayback);
        _audioCapture = freerdp_settings_get_bool(settings, FreeRDP_AudioCapture);
        _remoteConsoleAudio = freerdp_settings_get_bool(settings, FreeRDP_RemoteConsoleAudio);
        _staticChannels = [crb_channel_argvs(settings, FreeRDP_StaticChannelCount, FreeRDP_StaticChannelArray) copy];
        _dynamicChannels = [crb_channel_argvs(settings, FreeRDP_DynamicChannelCount, FreeRDP_DynamicChannelArray) copy];
    }
    return self;
}
@end

@interface CRClipboardSettingsProbe ()
- (instancetype)initWithApplied:(BOOL)applied
                           mode:(CRClipboardMode)mode
                       settings:(const rdpSettings *)settings NS_DESIGNATED_INITIALIZER;
@end

@implementation CRClipboardSettingsProbe
- (instancetype)initWithApplied:(BOOL)applied mode:(CRClipboardMode)mode settings:(const rdpSettings *)settings
{
    self = [super init];
    if (self)
    {
        _applied = applied;
        _redirectClipboard = freerdp_settings_get_bool(settings, FreeRDP_RedirectClipboard);
        _clipboardFeatureMask = freerdp_settings_get_uint32(settings, FreeRDP_ClipboardFeatureMask);
        _installsCallbacks = crclip_mode_installs_callbacks((uint32_t)mode);
        _staticChannels = [crb_channel_argvs(settings, FreeRDP_StaticChannelCount, FreeRDP_StaticChannelArray) copy];
    }
    return self;
}
@end

/* ------------------------------------------------------------------------------------ */
/* Small accessors: CRBridgeContext* -> the owning CRSession's queues. Every FreeRDP      */
/* callback below goes through these rather than touching `bridgeSelf` directly, so the   */
/* __bridge cast lives in exactly one place.                                              */
/* ------------------------------------------------------------------------------------ */

static CRSession *crb_session(CRBridgeContext *p)
{
    return (__bridge CRSession *)p->bridgeSelf;
}

static crdpq_control_t *crb_control(CRBridgeContext *p)
{
    return crb_session(p)->_controlQueue;
}

static crdpq_frames_t *crb_frames(CRBridgeContext *p)
{
    return crb_session(p)->_framesQueue;
}

static CRSurfaceSlotTable *crb_surface_slots(CRBridgeContext *p)
{
    return crb_session(p)->_surfaceSlots;
}

static crdpq_icon_store_t *crb_icon_store(CRBridgeContext *p)
{
    return crb_session(p)->_iconStore;
}

/* ADR-0018 §5.2 ②b: the surface table's teardown observer (CRSurfaceSlots.h). Runs with that
 * table's lock held, on T_dvc for an unmap/remap/resize and on T_main for a clear; touches nothing
 * but the counter table, which has its own leaf lock. */
static void crb_note_slot_erased(void *context, uint32_t surfaceId)
{
    crgfx_counters_note_erase((crgfx_counters_t *)context, surfaceId);
}

static crgfx_counters_t *crb_gfx_counters(CRBridgeContext *p)
{
    return crb_session(p)->_gfxFrameCounters;
}

/* ==================================================================================== *
 * Window order vtable (context->update->window->*), T_rdp. No default implementation
 * exists upstream for these -- our handler *is* the whole handler. Wiring mirrors
 * Tools/rail-probe/rail-probe.c's probe_window_* functions exactly (down to the
 * WINDOW_ORDER_STATE_NEW test for create-vs-update), translated to crdpq_post instead of
 * JSONL logging.
 * ==================================================================================== */

static BOOL crb_window_common(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                               const WINDOW_STATE_ORDER *windowState)
{
    CRBridgeContext *p = (CRBridgeContext *)context;

    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    const bool isNew = (orderInfo->fieldFlags & WINDOW_ORDER_STATE_NEW) != 0;
    ev.type = isNew ? CRDPQ_EVENT_WINDOW_CREATE : CRDPQ_EVENT_WINDOW_UPDATE;
    ev.payload.windowOrder.windowId = orderInfo->windowId;
    ev.payload.windowOrder.fieldFlags = orderInfo->fieldFlags;
    ev.payload.windowOrder.offsetX = windowState->windowOffsetX;
    ev.payload.windowOrder.offsetY = windowState->windowOffsetY;
    /* windowWidth/windowHeight are UINT32 on the wire (window.c's own parser reads them
     * via Stream_Read_UINT32, unlike the signed Stream_Read_INT32 used for the offsets
     * above) -- the same fact MacdowsCore's W2 fix batch established for the Swift-side
     * WindowOrderPayload (see RailEvent.swift). crdpq_window_order_t's width/height fields
     * were still declared int32_t through W4a, requiring a narrowing cast through uint32_t
     * here; the int32_t->uint32_t migration (crdpq.h + this assignment site + CRSession.h's
     * CRDPEvent properties + every downstream consumer + tests) landed as a dedicated pass,
     * so this is now a direct, unsigned-to-unsigned assignment -- DONE, not deferred. */
    ev.payload.windowOrder.width = windowState->windowWidth;
    ev.payload.windowOrder.height = windowState->windowHeight;
    ev.payload.windowOrder.style = windowState->style;
    ev.payload.windowOrder.styleEx = windowState->extendedStyle;
    ev.payload.windowOrder.show = windowState->showState;
    /* adr/0008 §3: bit-gated, NOT unconditional like style/styleEx/show above. Sample
     * evidence (adr/0008 §0) is explicit that the OWNER bit is set on every WindowCreate
     * but absent on every WindowUpdate in six real captures -- an unconditional copy here
     * would zero out the already-known owner on every single WindowUpdate a real session
     * ever sees, not just a theoretical edge case. `ev.payload` was already
     * memset-to-zero above, so the else case (bit absent) is simply "leave it at 0",
     * matching this transport layer's existing convention for every other conditional
     * sub-field on this struct. */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_OWNER)
        ev.payload.windowOrder.ownerWindowId = windowState->ownerWindowId;

    /* adr/0010 §1: bit-gated, NOT unconditional -- same discipline as the OWNER bit just
     * above (adr/0008 §3). `ev.payload` was already memset-to-zero above, so the else case
     * (bit absent) is simply "leave it at 0", matching this transport layer's existing
     * convention for every other conditional sub-field on this struct; WindowModel/
     * PendingWindowState's own delta-merge (not this transport layer) is what turns "bit
     * absent" into "anchor still unknown" (adr/0010 §3 rule 2) rather than "anchor is 0". */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_VIS_OFFSET)
    {
        ev.payload.windowOrder.visibleOffsetX = windowState->visibleOffsetX;
        ev.payload.windowOrder.visibleOffsetY = windowState->visibleOffsetY;
    }

    /* W3 route B step 1: the two client-rectangle anchors, bit-gated in TWO INDEPENDENT `if`s
     * because window.c reads them that way (update_read_window_state_order, one `if` for CLIENT_AREA_OFFSET, one for
     * WND_CLIENT_DELTA) -- a single combined gate would copy one pair's never-written value
     * whenever only the other bit was set. Same memset-zero else-case discipline as OWNER and
     * VIS_OFFSET above; WindowModel/PendingWindowState's delta-merge is what turns "bit absent"
     * into "keep prior value", not this transport layer.
     *
     * MEASUREMENT ONLY: the sole reader is window-smoke's `[client-rect]` line. Neither
     * `macContentRect` nor the outbound ClientWindowMove deduction touches these. */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_CLIENT_AREA_OFFSET)
    {
        ev.payload.windowOrder.clientOffsetX = windowState->clientOffsetX;
        ev.payload.windowOrder.clientOffsetY = windowState->clientOffsetY;
    }

    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_WND_CLIENT_DELTA)
    {
        ev.payload.windowOrder.windowClientDeltaX = windowState->windowClientDeltaX;
        ev.payload.windowOrder.windowClientDeltaY = windowState->windowClientDeltaY;
    }

    /* adr/0008 §2b: the visibilityRects array's existence (not just its length) is gated
     * on WINDOW_ORDER_FIELD_VISIBILITY (0x0200) -- same discipline as the OWNER bit above,
     * and confirmed against FreeRDP's own parser (window.c's update_read_window_state_order
     * only touches numVisibilityRects/visibilityRects inside that bit's `if`, leaving both
     * at WINPR_C_ARRAY_INIT's zero default otherwise). `numVisibilityRects` stores the WIRE
     * value even when truncated (crdpq.h's own doc comment on this field explains why);
     * `crdpq_dropped_count`-style shape for the truncation warning, per adr/0008 §4. */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_VISIBILITY)
    {
        ev.payload.windowOrder.numVisibilityRects = windowState->numVisibilityRects;
        const uint32_t toCopy = (windowState->numVisibilityRects > CRDPQ_MAX_VISIBILITY_RECTS)
                                     ? CRDPQ_MAX_VISIBILITY_RECTS
                                     : windowState->numVisibilityRects;
        ev.payload.windowOrder.visibilityRectsTruncated =
            (windowState->numVisibilityRects > CRDPQ_MAX_VISIBILITY_RECTS);
        for (uint32_t i = 0; i < toCopy; i++)
        {
            ev.payload.windowOrder.visibilityRects[i].left = windowState->visibilityRects[i].left;
            ev.payload.windowOrder.visibilityRects[i].top = windowState->visibilityRects[i].top;
            ev.payload.windowOrder.visibilityRects[i].right = windowState->visibilityRects[i].right;
            ev.payload.windowOrder.visibilityRects[i].bottom = windowState->visibilityRects[i].bottom;
        }
        if (ev.payload.windowOrder.visibilityRectsTruncated)
        {
            WLog_WARN(TAG,
                      "WindowOrder windowId=%" PRIu32 ": visibilityRects truncated (%" PRIu32
                      " > %d) -- adr/0008 §4 fail-open applies (degrade to full window rect, "
                      "never fabricate a smaller one)",
                      orderInfo->windowId, windowState->numVisibilityRects, CRDPQ_MAX_VISIBILITY_RECTS);
        }
    }

    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_TITLE)
    {
        char *title = rail_string_to_utf8_string(&windowState->titleInfo);
        if (title)
        {
            crdpq_text_set(&ev.payload.windowOrder.title, title, strlen(title));
            free(title);
        }
    }

    crdpq_post(crb_control(p), &ev);
    return TRUE;
}

static BOOL crb_window_delete(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo)
{
    CRBridgeContext *p = (CRBridgeContext *)context;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_WINDOW_DELETE;
    ev.payload.windowId.windowId = orderInfo->windowId;
    crdpq_post(crb_control(p), &ev);
    return TRUE;
}

static BOOL crb_window_icon(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                             const WINDOW_ICON_ORDER *windowIcon)
{
    (void)windowIcon;
    CRBridgeContext *p = (CRBridgeContext *)context;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_WINDOW_ICON;
    ev.payload.windowId.windowId = orderInfo->windowId;
    crdpq_post(crb_control(p), &ev);
    return TRUE;
}

static BOOL crb_window_cached_icon(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                                    const WINDOW_CACHED_ICON_ORDER *windowCachedIcon)
{
    /* crdpq_event_type_t curates a single CRDPQ_EVENT_WINDOW_ICON case for both
     * WindowIcon and WindowCachedIcon (unlike MacdowsCore's Swift-side RailEventKind,
     * which keeps them distinct) -- both just mean "this window has/updated an icon" at
     * this transport layer; the distinction isn't consumed anywhere downstream yet. */
    (void)windowCachedIcon;
    return crb_window_icon(context, orderInfo, NULL);
}

/* adr/0013: NotifyIconCreate and NotifyIconUpdate carry the identical
 * NOTIFY_ICON_STATE_ORDER shape and get identical treatment here (the create/update
 * distinction is the consumer's, exactly like crb_window_common's own WINDOW_ORDER_STATE_NEW
 * split), so both wire callbacks below funnel through this one function. Before adr/0013
 * both of them did `(void)notifyIconState;` and threw the entire order away -- the icon
 * bitmap, the tooltip, the infoTip, the state, all of it. */
static BOOL crb_notify_icon_common(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                                    const NOTIFY_ICON_STATE_ORDER *notifyIconState, BOOL isCreate)
{
    CRBridgeContext *p = (CRBridgeContext *)context;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = isCreate ? CRDPQ_EVENT_NOTIFY_ICON_CREATE : CRDPQ_EVENT_NOTIFY_ICON_UPDATE;
    ev.payload.notifyIcon.windowId = orderInfo->windowId;
    ev.payload.notifyIcon.notifyIconId = orderInfo->notifyIconId;

    /* adr/0014 §7: NOTIFY_ICON_STATE_ORDER.version (include/freerdp/window.h), bit-gated on
     * WINDOW_ORDER_FIELD_NOTIFY_VERSION (0x8) exactly like the tooltip below -- upstream
     * only reads the field inside that same bit's `if` (update_read_notification_icon_state_order, window.c),
     * so reading it unconditionally would surface whatever the memset left behind. Carried
     * for COUNTING/LOGGING only: MS-RDPERP makes the NIN_ family's availability conditional
     * on this value, which is exactly why adr/0014 §1's v1 sends the version-free
     * WM_LBUTTONDOWN/WM_LBUTTONUP pair instead -- nothing downstream branches on it. */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_NOTIFY_VERSION)
    {
        ev.payload.notifyIcon.version = notifyIconState->version;
        ev.payload.notifyIcon.versionPresent = 1;
    }

    /* adr/0013 §1: bit-gated exactly like crb_window_common's TITLE handling one function
     * group up -- WINDOW_ORDER_FIELD_NOTIFY_TIP absent means "this order says nothing about
     * the tooltip", not "the tooltip is now empty". `toolTipPresent` carries that
     * distinction across the boundary; `ev.payload` was already memset-to-zero, so the
     * else case is simply "leave both at 0", this transport layer's standing convention for
     * every conditional sub-field. */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_NOTIFY_TIP)
    {
        char *toolTip = rail_string_to_utf8_string(&notifyIconState->toolTip);
        if (toolTip)
        {
            crdpq_text_set(&ev.payload.notifyIcon.toolTip, toolTip, strlen(toolTip));
            ev.payload.notifyIcon.toolTipPresent = 1;
            free(toolTip);
        }
    }

    crdpq_icon_store_t *icons = crb_icon_store(p);
    if (orderInfo->fieldFlags & WINDOW_ORDER_ICON)
    {
        /* adr/0013 §1/§2: convert on T_rdp, inside this callback, into the side store --
         * and do it BEFORE crdpq_post below, which is what makes the slot readable by
         * T_main without any further synchronization (see the _iconStore ivar's own
         * comment). The stack buffer is one slot's worth (9216B), matching the store's own
         * per-slot bound; crdpq_icon_convert re-checks that bound itself and refuses
         * anything that wouldn't fit, so this size is a floor, not a trusted input. */
        const ICON_INFO *icon = &notifyIconState->icon;
        uint8_t rgba[CRDPQ_ICON_RGBA_BUF_SIZE];
        const crdpq_icon_convert_result_t rc =
            crdpq_icon_convert(icon->bpp, icon->width, icon->height, icon->cbColorTable,
                               icon->cbBitsMask, icon->cbBitsColor, icon->bitsColor,
                               icon->colorTable, icon->bitsMask, rgba, sizeof(rgba));
        uint8_t slot = 0;
        if (rc == CRDPQ_ICON_OK && icons &&
            crdpq_icon_store_put(icons, orderInfo->windowId, orderInfo->notifyIconId, rgba,
                                 icon->width, icon->height, &slot))
        {
            ev.payload.notifyIcon.hasIconSlot = 1;
            ev.payload.notifyIcon.iconSlot = slot;
        }
        else
        {
            /* Fail-open (adr/0008 §4 / adr/0013 §1): the consumer falls back to its
             * placeholder. Slot exhaustion is separately counted inside the store
             * (crdpq_icon_store_overflow_count); a conversion refusal is counted by the
             * consumer via iconSkipped itself -- and, since W3 lane G, by cause inside the
             * store too, so the 2x checkpoint can read "how many were OVERSIZE" instead of
             * "how many were refused for one of three reasons" (ADR-0015 §7 (b) trigger). */
            if (rc != CRDPQ_ICON_OK && icons)
                crdpq_icon_store_note_convert_refusal(icons, rc, icon->width, icon->height);
            ev.payload.notifyIcon.iconSkipped = 1;
            WLog_WARN(TAG,
                      "NotifyIcon windowId=%" PRIu32 " notifyIconId=%" PRIu32
                      ": icon skipped (convert result=%d, bpp=%" PRIu32 " %" PRIu32 "x%" PRIu32
                      ", cbColorTable=%" PRIu32 " cbBitsMask=%" PRIu32 " cbBitsColor=%" PRIu32
                      ") -- adr/0013 §1 fail-open, placeholder shown instead",
                      orderInfo->windowId, orderInfo->notifyIconId, (int)rc, icon->bpp, icon->width,
                      icon->height, icon->cbColorTable, icon->cbBitsMask, icon->cbBitsColor);
        }
    }
    else if (orderInfo->fieldFlags & WINDOW_ORDER_CACHED_ICON)
    {
        /* adr/0013 §2: the CACHED_ICON variant (a cacheId/cacheEntry reference into an icon
         * cache this client never populates) is deliberately deferred -- implementing the
         * cache protocol is expensive. Counted as a skip rather than silently ignored, and
         * ALSO flagged iconCached (R1 finding 3): the first live run showed real Win11
         * sessions re-send their own tray icons as cache references routinely, so an
         * acceptance gate must be able to tell this deferred-protocol evidence apart from
         * a genuine converter/store failure. */
        ev.payload.notifyIcon.iconSkipped = 1;
        ev.payload.notifyIcon.iconCached = 1;
        WLog_WARN(TAG,
                  "NotifyIcon windowId=%" PRIu32 " notifyIconId=%" PRIu32
                  ": CACHED_ICON variant (cacheId=%" PRIu32 " cacheEntry=%" PRIu32
                  ") -- not implemented, adr/0013 §2 deferred; placeholder shown instead",
                  orderInfo->windowId, orderInfo->notifyIconId, notifyIconState->cachedIcon.cacheId,
                  notifyIconState->cachedIcon.cacheEntry);
    }
    else if (icons && crdpq_icon_store_lookup(icons, orderInfo->windowId, orderInfo->notifyIconId, &ev.payload.notifyIcon.iconSlot))
    {
        /* Neither icon bit set: MS-RDPERP notify-icon orders are delta-shaped just like
         * window orders, so an order that says nothing about the icon must not be read as
         * "this icon lost its pixels" (adr/0008 §3's bit-gating discipline, applied to the
         * icon field). Re-reference whatever slot this key already holds. */
        ev.payload.notifyIcon.hasIconSlot = 1;
    }

    crdpq_post(crb_control(p), &ev);
    return TRUE;
}

static BOOL crb_notify_icon_create(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                                    const NOTIFY_ICON_STATE_ORDER *notifyIconState)
{
    return crb_notify_icon_common(context, orderInfo, notifyIconState, YES);
}

static BOOL crb_notify_icon_update(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                                    const NOTIFY_ICON_STATE_ORDER *notifyIconState)
{
    return crb_notify_icon_common(context, orderInfo, notifyIconState, NO);
}

static BOOL crb_notify_icon_delete(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo)
{
    CRBridgeContext *p = (CRBridgeContext *)context;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_NOTIFY_ICON_DELETE;
    ev.payload.notifyIcon.windowId = orderInfo->windowId;
    ev.payload.notifyIcon.notifyIconId = orderInfo->notifyIconId;
    /* adr/0013 §1: releasing the pixel slot is this order's whole side effect on the store.
     * Freed here on T_rdp rather than when T_main drains the delete, so a long-lived
     * create/delete churn can't strand slots. A not-yet-drained create still referencing
     * this slot resolves to "no icon" instead of to whatever icon claims the slot next --
     * crdpq_icon_store_copy_slot re-checks the (windowId, notifyIconId) key for exactly
     * that reason (see its own doc comment). Unknown-delete tolerated -- the return value
     * is deliberately unused, matching TrayModel.delete's own tolerance. */
    (void)crdpq_icon_store_remove(crb_icon_store(p), orderInfo->windowId, orderInfo->notifyIconId);
    crdpq_post(crb_control(p), &ev);
    return TRUE;
}

static BOOL crb_monitored_desktop(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo,
                                   const MONITORED_DESKTOP_ORDER *monitoredDesktop)
{
    CRBridgeContext *p = (CRBridgeContext *)context;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_MONITORED_DESKTOP;
    ev.payload.monitoredDesktop.fieldFlags = orderInfo->fieldFlags;
    /* activeWindowId is 0xFFFFFFFF ("no active window") in the large majority of samples
     * (adr/0008 §0) -- passed through unchanged, sentinel and all; interpreting it is the
     * consumer's job (adr/0008 §0/§6), not this transport layer's. */
    ev.payload.monitoredDesktop.activeWindowId = monitoredDesktop->activeWindowId;
    ev.payload.monitoredDesktop.numWindowIds = monitoredDesktop->numWindowIds;
    /* adr/0008 §2a: the windowIds array's existence (not just its length) is gated on
     * WINDOW_ORDER_FIELD_DESKTOP_ZORDER (0x10) -- confirmed both by sample evidence (§0:
     * every numWindowIds>0 record carries this bit, every numWindowIds==0 record doesn't)
     * and by FreeRDP's own parser (window.c's update_read_desktop_actively_monitored_order
     * only touches numWindowIds/windowIds inside that bit's `if`, leaving both at
     * WINPR_C_ARRAY_INIT's zero default otherwise). */
    if (orderInfo->fieldFlags & WINDOW_ORDER_FIELD_DESKTOP_ZORDER)
    {
        const uint32_t toCopy = (monitoredDesktop->numWindowIds > CRDPQ_MAX_WINDOW_IDS)
                                     ? CRDPQ_MAX_WINDOW_IDS
                                     : monitoredDesktop->numWindowIds;
        ev.payload.monitoredDesktop.windowIdsTruncated =
            (monitoredDesktop->numWindowIds > CRDPQ_MAX_WINDOW_IDS);
        for (uint32_t i = 0; i < toCopy; i++)
            ev.payload.monitoredDesktop.windowIds[i] = monitoredDesktop->windowIds[i];
        if (ev.payload.monitoredDesktop.windowIdsTruncated)
        {
            WLog_WARN(TAG,
                      "MonitoredDesktop: windowIds truncated (%" PRIu32 " > %d) -- adr/0008 §4 "
                      "fail-open applies (leave out-of-array windows' relative order untouched, "
                      "never infer they belong at the bottom)",
                      monitoredDesktop->numWindowIds, CRDPQ_MAX_WINDOW_IDS);
        }
    }
    crdpq_post(crb_control(p), &ev);

    /* Mirrors xf_rail_monitored_desktop()/rail-probe.c's probe_monitored_desktop(): once
     * the remote desktop composition has finished (ARC_COMPLETED), send
     * ClientInformation/ClientSystemParam/ClientExecute for the configured RemoteApp
     * program. Without this call the remote program never actually launches. */
    if ((orderInfo->fieldFlags & WINDOW_ORDER_FIELD_DESKTOP_ARC_COMPLETED) && p->rail)
    {
        /* adr/0021 lane LC-2, witness X-C: observation only, behaviour unchanged. This line is a
         * carrier line for the L-C preregistration -- its format string is frozen once that
         * prereg is, and must not be reworded afterwards. */
        p->arcCompletedStartCmdSends++;
        WLog_INFO(TAG, "ClientRailServerStartCmd arc-completed send=%u", (unsigned)p->arcCompletedStartCmdSends);
        client_rail_server_start_cmd(p->rail);
    }
    /* F-ja-4 lane E: the real work area, right after the start command. That command's own
     * sysparam reports the WHOLE desktop as the work area (client_rail_server_start_cmd in client_rails.c), so without this
     * the server snaps, maximises and restores RemoteApp windows with their title bar under the
     * Mac menu bar. One sysparam carrying only the work-area mask, the same order the upstream X11
     * client sends after the start command since 3.31.0 (xf_rail.c, xf_rail_send_workarea). Its
     * own block, AFTER X-C's: the carrier line there must stay immediately followed by the start
     * command and that block's closing brace. Every ARC_COMPLETED sends it again, so the server
     * sees two work-area changes per ARC_COMPLETED, the start command's and this one (U-4).
     * Nothing is sent when crb_pre_connect left all four edges zero. */
    if ((orderInfo->fieldFlags & WINDOW_ORDER_FIELD_DESKTOP_ARC_COMPLETED) && p->rail &&
        (p->workArea.left | p->workArea.top | p->workArea.right | p->workArea.bottom) != 0)
    {
        RAIL_SYSPARAM_ORDER workAreaParam;
        memset(&workAreaParam, 0, sizeof(workAreaParam));
        workAreaParam.params = SPI_MASK_SET_WORK_AREA;
        workAreaParam.workArea = p->workArea;
        const UINT rc = p->rail->ClientSystemParam(p->rail, &workAreaParam);
        if (rc == CHANNEL_RC_OK)
            WLog_INFO(TAG, "ClientSystemParam work-area arc-completed %u,%u,%u,%u",
                      (unsigned)p->workArea.left, (unsigned)p->workArea.top,
                      (unsigned)p->workArea.right, (unsigned)p->workArea.bottom);
        else
            WLog_WARN(TAG, "ClientSystemParam work-area arc-completed send failed rc=%u", (unsigned)rc);
    }
    return TRUE;
}

static BOOL crb_non_monitored_desktop(rdpContext *context, const WINDOW_ORDER_INFO *orderInfo)
{
    /* No crdpq_event_type_t case models "composition lost" -- out of scope for W4a's
     * event-stream+generation-protocol goal (see the CRSession.mm header comment). */
    (void)context;
    (void)orderInfo;
    WLog_INFO(TAG, "NonMonitoredDesktop (not posted -- no crdpq event type for this yet)");
    return TRUE;
}

/* ==================================================================================== *
 * RAIL channel Server* handlers, T_rdp. ServerHandshake/ServerHandshakeEx have a real
 * upstream default (wired by the rail channel plugin at load time) that must be
 * forwarded to; ServerExecuteResult/ServerLocalMoveSize/ServerMinMaxInfo/ServerZOrderSync
 * have none (client/rail.h carries no "a default implementation exists" doc comment for
 * any of the three, unlike ServerHandshake/ServerHandshakeEx above -- same no-forwarding
 * shape as ServerExecuteResult already had). adr/0008 §1 wires the three of these that were
 * previously left unwired ("no curated crdpq event type exists for any of them yet").
 * ServerSystemParam/ServerGetAppIdResponse remain intentionally unwired -- still no curated
 * crdpq event type for either, and neither is part of adr/0008's scope (§6: "仍不接线").
 * ==================================================================================== */

static UINT crb_rail_server_handshake(RailClientContext *context, const RAIL_HANDSHAKE_ORDER *handshake)
{
    CRBridgeContext *p = (CRBridgeContext *)context->custom;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_HANDSHAKE_FLAGS;
    ev.payload.handshakeFlags.buildNumber = handshake->buildNumber;
    crdpq_post(crb_control(p), &ev);
    if (p->orig_ServerHandshake)
        return p->orig_ServerHandshake(context, handshake);
    return CHANNEL_RC_OK;
}

static UINT crb_rail_server_handshake_ex(RailClientContext *context,
                                          const RAIL_HANDSHAKE_EX_ORDER *handshakeEx)
{
    CRBridgeContext *p = (CRBridgeContext *)context->custom;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_HANDSHAKE_FLAGS;
    ev.payload.handshakeFlags.buildNumber = handshakeEx->buildNumber;
    ev.payload.handshakeFlags.railHandshakeFlags = handshakeEx->railHandshakeFlags;
    crdpq_post(crb_control(p), &ev);
    if (p->orig_ServerHandshakeEx)
        return p->orig_ServerHandshakeEx(context, handshakeEx);
    return CHANNEL_RC_OK;
}

static UINT crb_rail_server_execute_result(RailClientContext *context,
                                            const RAIL_EXEC_RESULT_ORDER *execResult)
{
    CRBridgeContext *p = (CRBridgeContext *)context->custom;
    /* adr/0021 lane LC-2, witness X-R: observation only, behaviour unchanged. The three numeric
     * fields and nothing else -- the program name the server echoes back may carry the stimulus
     * path and must never be logged here. A carrier line for the L-C preregistration: its format
     * string is frozen once that prereg is, and must not be reworded afterwards. */
    WLog_INFO(TAG, "ServerExecuteResult flags=%u execResult=%u rawResult=%u", (unsigned)execResult->flags, (unsigned)execResult->execResult, (unsigned)execResult->rawResult);
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_EXEC_RESULT;
    ev.payload.execResult.flags = execResult->flags;
    ev.payload.execResult.execResult = execResult->execResult;
    ev.payload.execResult.rawResult = execResult->rawResult;
    char *exe = rail_string_to_utf8_string(&execResult->exeOrFile);
    if (exe)
    {
        crdpq_text_set(&ev.payload.execResult.exeOrFile, exe, strlen(exe));
        free(exe);
    }
    crdpq_post(crb_control(p), &ev);
    return CHANNEL_RC_OK;
}

/* adr/0008 §0's caveat: ServerLocalMoveSize was NEVER observed in any of the six
 * samples/phase05-rail-events-2026-08-19 captures (the probe never dragged/resized a
 * window) -- this handler's shape is verified only against client/rail.h and MS-RDPERP,
 * not real wire bytes. W3's first live LocalMoveSize is a verification event for this
 * struct, not an already-proven assumption. */
static UINT crb_rail_server_local_move_size(RailClientContext *context,
                                             const RAIL_LOCALMOVESIZE_ORDER *localMoveSize)
{
    CRBridgeContext *p = (CRBridgeContext *)context->custom;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_LOCAL_MOVE_SIZE;
    ev.payload.localMoveSize.windowId = localMoveSize->windowId;
    /* isMoveSizeStart is upstream BOOL (a typedef for int) -- normalize to a real bool with
     * `!= 0` per adr/0008 §1; never memcpy/assign the raw int bit pattern into this bool
     * field. */
    ev.payload.localMoveSize.isMoveSizeStart = (localMoveSize->isMoveSizeStart != 0);
    ev.payload.localMoveSize.moveSizeType = localMoveSize->moveSizeType;
    ev.payload.localMoveSize.posX = localMoveSize->posX;
    ev.payload.localMoveSize.posY = localMoveSize->posY;
    crdpq_post(crb_control(p), &ev);
    return CHANNEL_RC_OK;
}

static UINT crb_rail_server_min_max_info(RailClientContext *context,
                                          const RAIL_MINMAXINFO_ORDER *minMaxInfo)
{
    CRBridgeContext *p = (CRBridgeContext *)context->custom;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_MIN_MAX_INFO;
    ev.payload.minMaxInfo.windowId = minMaxInfo->windowId;
    ev.payload.minMaxInfo.maxWidth = minMaxInfo->maxWidth;
    ev.payload.minMaxInfo.maxHeight = minMaxInfo->maxHeight;
    ev.payload.minMaxInfo.maxPosX = minMaxInfo->maxPosX;
    ev.payload.minMaxInfo.maxPosY = minMaxInfo->maxPosY;
    ev.payload.minMaxInfo.minTrackWidth = minMaxInfo->minTrackWidth;
    ev.payload.minMaxInfo.minTrackHeight = minMaxInfo->minTrackHeight;
    ev.payload.minMaxInfo.maxTrackWidth = minMaxInfo->maxTrackWidth;
    ev.payload.minMaxInfo.maxTrackHeight = minMaxInfo->maxTrackHeight;
    crdpq_post(crb_control(p), &ev);
    return CHANNEL_RC_OK;
}

/* adr/0008 §1: despite the name, RAIL_ZORDER_SYNC carries no Z-order array -- just a
 * boundary marker. The ordered array a consumer actually wants lives on the most recent
 * CRDPQ_EVENT_MONITORED_DESKTOP's windowIds (§2a), not here. */
static UINT crb_rail_server_zorder_sync(RailClientContext *context, const RAIL_ZORDER_SYNC *zorderSync)
{
    CRBridgeContext *p = (CRBridgeContext *)context->custom;
    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_ZORDER_SYNC;
    ev.payload.zorderSync.windowIdMarker = zorderSync->windowIdMarker;
    crdpq_post(crb_control(p), &ev);
    return CHANNEL_RC_OK;
}

/* ==================================================================================== *
 * RDPGFX wrapped callbacks, T_dvc. gdi_graphics_pipeline_init() (invoked via
 * freerdp_client_OnChannelConnectedEventHandler) installs real gdi_MapSurfaceToWindow/
 * gdi_MapSurfaceToScaledWindow/gdi_ResetGraphics handlers *and* claims
 * RdpgfxClientContext::custom for its own rdpGdi* -- we save those function pointers,
 * install our wrapper, and forward to the saved original; we must NOT touch ::custom
 * (adr/0005 §2: "no conflict exists over RdpgfxClientContext::custom -- i.e. our
 * rdpContext-derived struct").
 * W4a: MapSurfaceToWindow posts SURFACE_MAPPED (the only GFX event this phase curates a
 * type for); MapSurfaceToScaledWindow/ResetGraphics are forwarded but not posted (no
 * crdpq event type covers either yet -- adr/0005 §7 explicitly flags
 * MapSurfaceToScaledWindow as "not yet observed, add a scaling branch if it appears").
 * No pixel data is ever touched here -- that's W4b's UpdateWindowFromSurface job.
 * ==================================================================================== */

static UINT crb_gfx_map_surface_to_window(RdpgfxClientContext *context,
                                           const RDPGFX_MAP_SURFACE_TO_WINDOW_PDU *pdu)
{
    /* T_dvc (W4a review M4): this is a thread FreeRDP owns entirely, not one this file's
     * own loop drives -- wrapping each callback entry point individually (rather than
     * "per iteration" the way crb_rdp_thread_main does for T_rdp) is the right
     * granularity, and is defensive against any future addition here that does create
     * autoreleased objects, even though the current body doesn't. */
    @autoreleasepool
    {
        CRBridgeContext *p = g_crbGfxContext;
        if (p)
        {
            /* W4b: SurfaceSlot creation rides on this callback -- the actual wire-level
             * "a surface got mapped to a window" notification -- rather than the
             * internal-to-gdi_graphics_pipeline_init `MapWindowForSurface` hook adr/0005
             * §2's prose loosely names; see CRSurfaceSlots.h's own comment and
             * crb_on_channel_connected's comment for the full reasoning. */
            crsurface_table_map(crb_surface_slots(p), pdu->surfaceId, pdu->windowId);

            CrdpEvent ev;
            memset(&ev, 0, sizeof(ev));
            ev.type = CRDPQ_EVENT_SURFACE_MAPPED;
            ev.payload.surfaceMapped.surfaceId = pdu->surfaceId;
            ev.payload.surfaceMapped.windowId = pdu->windowId;
            ev.payload.surfaceMapped.mappedWidth = pdu->mappedWidth;
            ev.payload.surfaceMapped.mappedHeight = pdu->mappedHeight;
            /* targetWidth/targetHeight deliberately left at the memset-0 above: the plain
             * PDU (RDPGFX_MAP_SURFACE_TO_WINDOW_PDU in channels/rdpgfx.h) has no such fields on the wire, and (0,0) is exactly
             * crdpq.h's documented "no target hint accompanied this map" sentinel. NOT set to
             * mappedWidth/Height the way upstream's own gdi handler does (gdi_MapSurfaceToWindow in gdi/gfx.c) --
             * that fallback belongs to a consumer that wants an effective target, not to this
             * transport, which must keep "the wire carried no hint" distinguishable from "the
             * hint equalled mapped" (phase3 M1 F2 measures precisely that difference). That
             * reason is sufficient by itself; adr/0008 §5's replay-compat rule ① (absent
             * appended field reads as 0) is the same shape but is NOT authority here -- it
             * governs the JSONL decoder's view of old recordings, not an in-memory sentinel
             * for a live PDU variant. */
            crdpq_post(crb_control(p), &ev);
        }
        if (p && p->orig_MapSurfaceToWindow)
            return p->orig_MapSurfaceToWindow(context, pdu);
        return CHANNEL_RC_OK;
    }
}

static UINT crb_gfx_map_surface_to_scaled_window(RdpgfxClientContext *context,
                                                  const RDPGFX_MAP_SURFACE_TO_SCALED_WINDOW_PDU *pdu)
{
    @autoreleasepool
    {
        CRBridgeContext *p = g_crbGfxContext;
        /* Observed in practice after all (2026-08-21, real Win11 25H2 host): the server sent
         * the SCALED variant. That measurement stands; the cause is UNDER INVESTIGATION and an
         * earlier version of this comment named the wrong one.
         *
         * What was falsified (L4 round-2 audit, recorded in docs/matrix/sample-audit-2026-09.md
         * §7): this comment used to say the server picks the scaled variant "whenever the
         * client's GFX caps don't carry AVC_DISABLED (e.g. H264-enabled builds)". Our caps
         * ALWAYS carry AVC_DISABLED -- rdpgfx_send_supported_caps in rdpgfx_main.c sets it in BOTH arms of its
         * `#ifdef WITH_GFX_H264` (the H264 arm is gated on `!GfxAVC444`, and `FreeRDP_GfxAVC444`
         * defaults FALSE and is set nowhere in this repo), so the flag does not move with the
         * build config at all. The timeline independently rules the flip out: this observation
         * is 2026-08-21, and WITH_VIDEO_FFMPEG=ON only landed 2026-08-23 (deps/freerdp.lock's
         * own AVC-caps-flip note) -- i.e. it was seen on an H264-DISABLED build, two days
         * before the flip it was blamed on.
         *
         * The directed re-record (P2, 2026-09-02, with P1's CapsAdvertise log in place)
         * MEASURED the negotiation: this stack and rail-probe advertise byte-identical
         * capsets and the server confirms 10.7 WITH SCALEDMAP_DISABLE on both -- and all
         * three sessions produced zero scaled events. The caps-difference sub-hypothesis
         * is thereby eliminated (the two tools' advertised caps do not differ), and the
         * 2026-08-21 observation now reads as a scaled map sent in a session that almost
         * certainly advertised the disable flag: suspicion narrows to server-side
         * conditions, or to whatever else was different about that one session (the
         * remaining confounders are unseparated). The mechanism REMAINS OPEN -- do not derive a cause from this
         * comment; the standing record is the docs-side P2 record and the
         * KnownDifferenceTable entry's cause text.
         *
         * None of the above changes what this callback does. Treated identically to the plain
         * variant for mapping purposes: mappedWidth/Height name the surface sub-rect the
         * window shows (RemoteWindow crops its layer to it); targetWidth/Height (the
         * display-scale hint) is now PROMOTED onto the event as well (phase3 M1 F2, U4
         * ruling: one event kind, the fields appended to crdpq_surface_mapped_t) but is
         * still not APPLIED -- the NSWindow's own frame already defines the on-screen size,
         * and to date target has only ever been the 64-aligned allocation size. Promotion
         * makes the difference observable (window-smoke's `[gfx] target=` line, and any
         * consumer that wants to count target != mapped); acting on it is W3's decision,
         * not this wave's. */
        if (p)
        {
            WLog_INFO(TAG,
                      "GfxMapSurfaceToScaledWindow surfaceId=%" PRIu32 " windowId=%" PRIu64
                      " mapped=%" PRIu32 "x%" PRIu32 " target=%" PRIu32 "x%" PRIu32,
                      pdu->surfaceId, pdu->windowId, pdu->mappedWidth, pdu->mappedHeight,
                      pdu->targetWidth, pdu->targetHeight);
            crsurface_table_map(crb_surface_slots(p), pdu->surfaceId, pdu->windowId);

            CrdpEvent ev;
            memset(&ev, 0, sizeof(ev));
            ev.type = CRDPQ_EVENT_SURFACE_MAPPED;
            ev.payload.surfaceMapped.surfaceId = pdu->surfaceId;
            ev.payload.surfaceMapped.windowId = pdu->windowId;
            ev.payload.surfaceMapped.mappedWidth = pdu->mappedWidth;
            ev.payload.surfaceMapped.mappedHeight = pdu->mappedHeight;
            /* The scaled PDU's own two extra fields, carried verbatim (no clamping, no
             * fallback): a server that really sends 0 here is indistinguishable from the
             * plain variant at the consumer, which is the correct outcome -- a zero-area
             * target is not a usable hint either way (crdpq.h's sentinel note). */
            ev.payload.surfaceMapped.targetWidth = pdu->targetWidth;
            ev.payload.surfaceMapped.targetHeight = pdu->targetHeight;
            crdpq_post(crb_control(p), &ev);
        }
        if (p && p->orig_MapSurfaceToScaledWindow)
            return p->orig_MapSurfaceToScaledWindow(context, pdu);
        return CHANNEL_RC_OK;
    }
}

static UINT crb_gfx_reset_graphics(RdpgfxClientContext *context, const RDPGFX_RESET_GRAPHICS_PDU *pdu)
{
    @autoreleasepool
    {
        CRBridgeContext *p = g_crbGfxContext;
        WLog_INFO(TAG, "GfxResetGraphics %" PRIu32 "x%" PRIu32, pdu->width, pdu->height);
        if (p && p->orig_ResetGraphics)
            return p->orig_ResetGraphics(context, pdu);
        return CHANNEL_RC_OK;
    }
}

/* P1 (upgrade-gate drill 2026-09-drill-01 §7.2): the client's advertised capset list and
 * the server's negotiated answer -- the two values the P2 directed re-record measured
 * (see the long comment in crb_gfx_map_surface_to_scaled_window above for what that
 * measurement did and did not settle). Same event vocabulary as rail-probe's JSONL (`GfxCapsAdvertise` /
 * `GfxCapsConfirm`) so a directed re-record greps both stacks with one pattern; this
 * stack logs via WLog only, like every other GFX line here (CRBridge is not a JSONL
 * producer).
 *
 * Unlike the Map*-and-ResetGraphics hooks, CapsAdvertise is the SENDER slot: rdpgfx_on_open's
 * rdpgfx_send_supported_caps hands the PDU to context->CapsAdvertise, whose default IS
 * the function that puts the advertise on the wire (rdpgfx_send_caps_advertise_pdu in rdpgfx_main.c). Not forwarding
 * would silently break GFX negotiation for the session, so when orig is somehow absent we
 * mirror IFCALLRESULT's own default (ERROR_BAD_CONFIGURATION) rather than pretend the
 * advertise was sent. CapsConfirm's client-side default is NULL (only the server half of
 * rdpgfx assigns it) -- saved and forwarded anyway, same defensive shape as every other
 * hook here. */
static UINT crb_gfx_caps_advertise(RdpgfxClientContext *context,
                                    const RDPGFX_CAPS_ADVERTISE_PDU *pdu)
{
    @autoreleasepool
    {
        CRBridgeContext *p = g_crbGfxContext;
        char sets[1024] = { 0 };
        size_t off = 0;
        for (UINT16 i = 0; pdu && pdu->capsSets && i < pdu->capsSetCount; i++)
        {
            int n = snprintf(sets + off, sizeof(sets) - off, "%s0x%08" PRIX32 ":0x%08" PRIX32,
                             (i > 0) ? "," : "", pdu->capsSets[i].version, pdu->capsSets[i].flags);
            if (n < 0 || (size_t)n >= sizeof(sets) - off)
            {
                sets[off] = '\0'; /* drop the half-written pair -- short beats fake-complete */
                break;
            }
            off += (size_t)n;
        }
        WLog_INFO(TAG, "GfxCapsAdvertise capsSetCount=%u capsSets=%s",
                  pdu ? (unsigned)pdu->capsSetCount : 0u, sets);
        if (p && p->orig_CapsAdvertise)
            return p->orig_CapsAdvertise(context, pdu);
        return ERROR_BAD_CONFIGURATION;
    }
}

static UINT crb_gfx_caps_confirm(RdpgfxClientContext *context,
                                  const RDPGFX_CAPS_CONFIRM_PDU *pdu)
{
    @autoreleasepool
    {
        CRBridgeContext *p = g_crbGfxContext;
        uint32_t version = 0;
        uint32_t flags = 0;
        if (pdu && pdu->capsSet)
        {
            version = pdu->capsSet->version;
            flags = pdu->capsSet->flags;
        }
        WLog_INFO(TAG, "GfxCapsConfirm version=0x%08" PRIX32 " flags=0x%08" PRIX32, version,
                  flags);
        if (p && p->orig_CapsConfirm)
            return p->orig_CapsConfirm(context, pdu);
        return CHANNEL_RC_OK;
    }
}

/* ==================================================================================== *
 * W4b frame pathway: gfx->UpdateWindowFromSurface / gfx->UnmapWindowForSurface, installed
 * post-hoc after gdi_graphics_pipeline_init runs (same "override after the fact" approach
 * client/X11 takes, per adr/0005 §2), T_dvc. UpdateSurfaceArea is deliberately left
 * untouched -- installing a handler for it degrades merge granularity to per-command
 * (adr/0005 §2's own explicit warning).
 * ==================================================================================== */

static UINT crb_gfx_update_window_from_surface(RdpgfxClientContext *context, gdiGfxSurface *surface)
{
    /* adr/0005 §2: "the copy must finish inside the callback -- never expose
     * surface->data... to AppKit" -- every
     * byte of this function runs synchronously inside FreeRDP's mux critical section, on
     * T_dvc, and returns before touching anything AppKit-visible. No autoreleasepool here
     * deliberately: this path allocates no Objective-C objects at all (crsurface_table_write
     * is a plain C++ call), unlike the other GFX wrappers in this file that do construct
     * NSStrings/etc. -- adding one would just be an unused-but-harmless no-op, so it's
     * omitted rather than copy-pasted out of habit.
     */
    CRBridgeContext *p = g_crbGfxContext;
    if (p && surface && surface->data && surface->width > 0 && surface->height > 0)
    {
        /* adr/0005 §2 / W4b task spec: "is the gdi surface BGRA? measure surface->format
         * empirically and convert or assert". Empirically measured against a real host (W4b verification run):
         * surface->format is PIXEL_FORMAT_BGRX32 (0x20040888 -- FREERDP_PIXEL_FORMAT(32,
         * BGRA-type, a=0, r=8, g=8, b=8)), not PIXEL_FORMAT_BGRA32 (a=8) as first assumed --
         * RAIL/RemoteApp window content is inherently opaque, so the decoder producing
         * this surface reasonably emits a real-alpha-free BGRX buffer. Byte-for-byte, this
         * is IDENTICAL memory layout to BGRA32/ARGB32/XRGB32 on this little-endian
         * platform (B,G,R,{ignored-or-real 4th byte}); CRSurfaceSlots.h's write() always
         * treats the source as packed 32bpp regardless, so no actual conversion is needed
         * for any of these four -- only a genuinely different bit depth or channel order
         * (16bpp, planar, etc.) would require one, and none has ever been observed here.
         * RemoteWindow.swift additionally sets contentLayer.isOpaque = true so this format
         * family's "ignored" 4th byte can never be misread as a real (possibly
         * fully-transparent) alpha value by CoreAnimation regardless of its actual stored
         * value. Anything outside this four-format family is still logged loudly once
         * rather than silently miscoloring or crashing -- adr/0005's own allowance:
         * "record it faithfully and accept 'it renders on screen but the defect is noted' as
         * an acceptable outcome". */
        if (surface->format != PIXEL_FORMAT_BGRA32 && surface->format != PIXEL_FORMAT_BGRX32 &&
            surface->format != PIXEL_FORMAT_XRGB32 && surface->format != PIXEL_FORMAT_ARGB32)
        {
            static BOOL warnedBadFormat = FALSE;
            if (!warnedBadFormat)
            {
                warnedBadFormat = TRUE;
                WLog_WARN(TAG,
                          "GfxUpdateWindowFromSurface: surface->format=0x%08" PRIX32
                          " is not BGRA32/BGRX32/XRGB32/ARGB32 -- copying raw bytes as packed "
                          "BGRA32 anyway; colors may be wrong (W4b known-risk item, see report)",
                          surface->format);
            }
        }

        /* M5 (W4b review): read the generation counter directly through the C API rather
         * than via `session.currentGeneration` -- the ObjC property getter compiles to an
         * objc_msgSend, a dynamic dispatch this must-be-fast, T_dvc/mux-critical-section
         * path has no reason to pay for when crb_control(p) already gets to the same
         * crdpq_control_t* through a plain bridged-pointer ivar read (see crb_control's own
         * definition). Functionally identical -- -[CRSession currentGeneration] does
         * exactly this call internally. */
        const uint32_t generation = crdpq_current_generation(crb_control(p));

        /* Translate REGION16's RECTANGLE_16 rects into CRSurfaceSlots.h's own CRSurfaceRect
         * -- kept as a distinct type (rather than reusing RECTANGLE_16 directly) so that
         * header never has to #include a FreeRDP header, mirroring crdpq.h's own
         * dependency boundary. Bounded stack buffer, no allocation on this must-be-fast
         * path; a surface with a pathologically fragmented invalidRegion (more than 64
         * disjoint rects) just falls back to a full-frame copy, which is always correct
         * regardless (see CRSurfaceSlots.mm's own comment on crsurface_table_write). */
        enum
        {
            kMaxStackRects = 64
        };
        CRSurfaceRect stackRects[kMaxStackRects];
        const CRSurfaceRect *rectsToPass = NULL;
        uint32_t rectCountToPass = 0;

        UINT32 nbRects = 0;
        const RECTANGLE_16 *wireRects = region16_rects(&surface->invalidRegion, &nbRects);

        /* ADR-0018 §5.2 ②, MEASUREMENT ONLY -- the one thing only this callsite can answer:
         * did the SERVER draw into this surface? gdi/gfx.c calls UpdateWindowFromSurface for
         * every windowMapped surface at every EndFrame whether or not anything changed
         * (gfx.c's gdi_UpdateSurfaces), so an entry here means "the frame ended", while a
         * non-empty invalid region means "and this surface was part of it". A window that was
         * remapped onto a new surface and never repainted is therefore updates > 0 with
         * dirty == 0 -- indistinguishable, downstream, from a frame this client dropped, which
         * is exactly the fork ADR-0018 §5.2 ② opens the lane to decide. Read before the
         * region is consumed and cleared below; the counter table allocates nothing and takes
         * one uncontended lock, like crsurface_table_write immediately after it. */
        crgfx_counters_note_update(crb_gfx_counters(p), surface->surfaceId, nbRects > 0);

        if (nbRects > 0 && nbRects <= kMaxStackRects)
        {
            for (UINT32 i = 0; i < nbRects; i++)
            {
                stackRects[i].left = wireRects[i].left;
                stackRects[i].top = wireRects[i].top;
                stackRects[i].right = wireRects[i].right;
                stackRects[i].bottom = wireRects[i].bottom;
            }
            rectsToPass = stackRects;
            rectCountToPass = nbRects;
        }
        /* else: rectCountToPass stays 0 -> crsurface_table_write does a full-frame copy. */

        const bool writeAccepted =
            crsurface_table_write(crb_surface_slots(p), surface->surfaceId, surface->data, surface->width,
                                   surface->height, surface->scanline, generation, rectsToPass, rectCountToPass);

        /* THE INVALID REGION IS CONSUMED HERE, ACCEPTED OR NOT (gate r1 B-1, owner ruling: revert
         * to `6986c88`'s unconditional clear). An earlier draft of this lane moved the clear into
         * the accepted branch, on the reasoning that a declined write consumed nothing. That is
         * true of the PIXELS and false of the MEASUREMENT, which is why it is reverted: the hook's
         * own entry counter reads this very region a few lines above
         * (`crgfx_counters_note_update(..., nbRects > 0)`), and for a windowMapped surface this is
         * the only routine clear there is -- gdi/gfx.c clears `invalidRegion` only in
         * ResetGraphics, in the outputMapped path and in MapSurfaceToOutput, never in
         * MapSurfaceToWindow. A region kept across a refusal therefore makes EVERY later entry
         * count as `dirty`, and `dirty` is the number ADR-0018 §5.2 ②'s fork is read off
         * (`dirty == 0` = the server only mapped the surface and never painted). One refused frame
         * would manufacture `dirty > 0` for the rest of the surface's life; that is a worse defect
         * than the one the move was avoiding, and it is silent.
         *
         * THE KNOWN, PRE-EXISTING LIMITATION this restores, stated rather than fixed here: three
         * of `crsurface_table_write`'s four refusals (no slot, all three buffers leased, and the
         * IOSurface allocation failure) return BEFORE the call unions this frame's rects into the
         * slot's per-buffer `pendingDirty`, so for them the clear below does lose the dirty area
         * until something redraws it -- only the L2 lock failure returns after the union. That is
         * exactly what `6986c88` and every build before it did; this lane does not change it, and
         * re-deriving `dirty` from "rects added since the previous entry" is the separate change
         * that would let the clear be conditional without moving the measurement.
         *
         * The original reason for the clear is unchanged: gdi_WindowUpdate (in gdi/gfx.c) hands
         * the ENTIRE responsibility for consuming invalidRegion to this callback, exactly the way
         * gdi_OutputUpdate (in gdi/gfx.c) discharges it for its own path at its `fail:` label. Before W4b
         * this file never did it and the region only ever grew, which is what produced the regedit
         * white-block bug (a live surface reporting the same rect count and extents across 5+
         * several-seconds-apart updates). */
        region16_clear(&surface->invalidRegion);

        /* NO PUBLISH WITHOUT PIXELS (lane fix/w3-remap-slot-erase, ADR-0018 §5.2 ②). This call
         * site used to publish whatever `crsurface_table_write` did with the frame: a declined
         * write -- no slot for the surface, every buffer in its ring leased, an allocation or a
         * surface lock that failed -- was announced to the consumer exactly like one that copied
         * pixels. The consumer's only possible response was to look for a frame that had never
         * reached a buffer and count a drop; the 2026-09-15 About window's last mapping period is
         * 14 such publishes, 14 `drop-noslot` and `presents=0`. Announcing a frame this bridge
         * knows does not exist is what that measurement calls a publish, so the announcement is
         * now conditional and `writes == publishes` holds by construction.
         *
         * NOTHING IS LOST BY NOT RINGING THE DOORBELL. All four refusals leave the slot with no
         * NEWER frame than the consumer's last one: with no slot there is nothing to lease at all,
         * with every buffer leased the consumer is already holding the most recent publish, and a
         * failed allocation or lock means these pixels were never copied anywhere. A doorbell here
         * could only produce a lease miss.
         *
         * `refused` is where those frames are counted instead -- without it, a declined frame
         * would now leave no trace on either side of the boundary, which is strictly worse than
         * the `writes < publishes` shape this replaces. */
        if (writeAccepted)
        {
            /* ADR-0018 §5.2 ②b: the write's own bool, counted. */
            crgfx_counters_note_write(crb_gfx_counters(p), surface->surfaceId);

            /* Frame lane (state, last-writer-wins) plus the lightweight control-lane doorbell
             * so a consumer draining window orders in FIFO order also observes frame-readiness
             * without separately polling crdpq_frames every cycle -- crdpq.h's own documented
             * purpose for CRDPQ_EVENT_FRAME_READY. */
            crdpq_frame_publish(crb_frames(p), surface->surfaceId, generation);

            CrdpEvent ev;
            memset(&ev, 0, sizeof(ev));
            ev.type = CRDPQ_EVENT_FRAME_READY;
            ev.payload.frameReady.surfaceId = surface->surfaceId;
            crdpq_post(crb_control(p), &ev);

            /* ADR-0018 §5.2 ②, MEASUREMENT ONLY -- the hook's EXIT, counted separately from its
             * entry above. `updates == writes + refused` is the identity that replaces the old
             * `updates == publishes` one: every entry counted above leaves through exactly one of
             * these two counters, so a frame can never disappear from the record, and
             * `publishes == writes` says the bridge announced exactly the frames it had pixels
             * for. An edit that later returns early between the entry and both exits makes itself
             * visible as a broken identity instead of an unexplained gap. */
            crgfx_counters_note_publish(crb_gfx_counters(p), surface->surfaceId);
        }
        else
        {
            crgfx_counters_note_refused(crb_gfx_counters(p), surface->surfaceId);
        }
    }

    if (p && p->orig_UpdateWindowFromSurface)
        return p->orig_UpdateWindowFromSurface(context, surface);
    return CHANNEL_RC_OK;
}

/* Lane fix/w3-remap-slot-erase: the surfaceId whose DeleteSurface is in flight ON THIS THREAD, or
 * absent when no delete is running. THREAD-LOCAL, and armed only for the duration of one forward,
 * so neither a second thread deleting a surface concurrently nor a (today impossible) nested
 * delete can make one delete's unmap erase another's surface -- the state is only ever read by the
 * unmap that the very same stack frame provoked.
 *
 * THE FACT THAT MAKES THIS WORK, verified in the vendored FreeRDP: gdi_DeleteSurface is the ONLY
 * caller of UnmapWindowForSurface in the whole tree (gdi/gfx.c, inside gdi_DeleteSurface -- `if (surface->windowMapped)
 * IFCALLRESULT(..., context->UnmapWindowForSurface, context, surface->windowId)`; the sole other
 * mentions are the typedef and gdi_graphics_pipeline_init_ex's assignment), and it calls it
 * SYNCHRONOUSLY, on the delete's own thread, inside context->mux, before freeing the surface. So
 * the unmap this hook sees always belongs to the delete that set this. */
static thread_local uint32_t g_crbDeletingSurfaceId = 0;
static thread_local bool g_crbDeletingSurfaceValid = false;

/* Gate r1 I-4: the DeleteSurface original does NOT live in CRBridgeContext like its siblings.
 * crb_on_channel_disconnected nulls g_crbGfxContext, and this is the one chained original that
 * DOES REAL WORK when it runs -- gdi_DeleteSurface frees the surface's pixel buffer, its codec
 * contexts and its region16 and clears SetSurfaceData, while orig_UpdateWindowFromSurface /
 * orig_UnmapWindowForSurface are no-ops when skipped. A forward conditioned on the context would
 * therefore turn a late DeleteSurface into a leak. Written once, in crb_on_channel_connected,
 * which WINPR_ASSERTs that no other session holds the GFX context. */
static pcRdpgfxDeleteSurface g_crbOrigDeleteSurface = NULL;

namespace
{
/* Gate r1 m-5: arms the thread-local for exactly the span of the forward and restores the previous
 * value on EVERY exit path, so the "no stale id survives this call" argument does not rest on
 * gdi_DeleteSurface being non-throwing (it is C and cannot throw -- this removes the reasoning
 * step rather than a live hazard). Save/restore rather than set/clear so a nested delete (none
 * exists today: rdpgfx_main.c's three DeleteSurface call sites are all top-level) cannot leave the
 * outer delete's unmap reading the inner delete's id. */
struct CRBDeletingSurfaceScope
{
    CRBDeletingSurfaceScope(bool arm, uint32_t surfaceId)
        : previousId(g_crbDeletingSurfaceId), previousValid(g_crbDeletingSurfaceValid)
    {
        if (arm)
        {
            g_crbDeletingSurfaceId = surfaceId;
            g_crbDeletingSurfaceValid = true;
        }
    }
    ~CRBDeletingSurfaceScope()
    {
        g_crbDeletingSurfaceId = previousId;
        g_crbDeletingSurfaceValid = previousValid;
    }
    CRBDeletingSurfaceScope(const CRBDeletingSurfaceScope &) = delete;
    CRBDeletingSurfaceScope &operator=(const CRBDeletingSurfaceScope &) = delete;

  private:
    uint32_t previousId;
    bool previousValid;
};
} // namespace

/* T_dvc. Records which surface is being deleted, then forwards -- gdi_DeleteSurface does all the
 * real work, including the UnmapWindowForSurface call the hook below reads this for. Chained like
 * the CapsAdvertise / UnmapWindowForSurface pairs in crb_on_channel_connected, with one deliberate
 * difference (gate r1 I-4): the FORWARD IS UNCONDITIONAL. The id is recorded only while the bridge
 * is live -- with no context there is no slot table to erase from -- but gdi_DeleteSurface runs
 * either way, so this hook can never swallow the surface's teardown. */
static UINT crb_gfx_delete_surface(RdpgfxClientContext *context, const RDPGFX_DELETE_SURFACE_PDU *pdu)
{
    @autoreleasepool
    {
        const CRBDeletingSurfaceScope deleting(g_crbGfxContext != NULL && pdu != NULL,
                                                pdu ? pdu->surfaceId : 0);
        if (g_crbOrigDeleteSurface)
            return g_crbOrigDeleteSurface(context, pdu);
        return CHANNEL_RC_OK;
    }
}

static UINT crb_gfx_unmap_window_for_surface(RdpgfxClientContext *context, UINT64 windowId)
{
    @autoreleasepool
    {
        CRBridgeContext *p = g_crbGfxContext;
        if (p)
        {
            /* THE FIX (lane fix/w3-remap-slot-erase, ADR-0018 §5.2 ②). This callback names a
             * WINDOW, but what actually happened is that ONE SURFACE is being deleted: its only
             * caller is gdi_DeleteSurface, which passes the deleted surface's windowId and still
             * sees windowMapped on a surface the window was re-mapped AWAY from (a later
             * MapSurfaceToWindow never clears the earlier surface's flag). Erasing every slot of
             * that windowId therefore took down the window's CURRENT surface too, and since no
             * further map order arrives, nothing re-created its slot: all three pairs of the
             * 2026-09-15 remap batch end with `writes=0 publishes=14 drop-noslot=14 presents=0` on
             * the About window's last mapping period. Erasing the deleted surface's own slot is
             * the whole fix.
             *
             * The else branch is DEFENSIVE, not dead-code hygiene: it is what a caller that
             * invoked UnmapWindowForSurface outside a DeleteSurface would get, and for such a
             * caller "the window is done with surfaces" is the right reading -- so the old sweep
             * stays exactly as it was for it. Nothing in the vendored FreeRDP takes that path. */
            if (g_crbDeletingSurfaceValid)
                crsurface_table_erase_surface(crb_surface_slots(p), g_crbDeletingSurfaceId);
            else
                crsurface_table_unmap_window(crb_surface_slots(p), windowId);
        }
        if (p && p->orig_UnmapWindowForSurface)
            return p->orig_UnmapWindowForSurface(context, windowId);
        return CHANNEL_RC_OK;
    }
}

/* ==================================================================================== */

/* ADR-0017 §4 row A2: the refusal raised by crb_on_channel_connected, as the NSError T_rdp
 * publishes through -lastConnectError. nil when no refusal happened. Code -5 is this class's
 * own domain (-1..-4 are the -start failures above); the description names the invariant and
 * the ADR so the App's "Connect failed: ..." label is self-explanatory. */
static NSError *_Nullable crb_decode_path_refusal_error(const CRBridgeContext *p)
{
    if (!p->decodePathRefused)
        return nil;
    return [NSError errorWithDomain:@"Macdows.CRSession"
                               code:-5
                           userInfo:@{
                               NSLocalizedDescriptionKey :
                                   @"RDPGFX decode path not installed (adr/0005 §2 invariant, ADR-0017 §4 A2): "
                                   @"the session was refused before any frame could arrive. The vendored "
                                   @"FreeRDP's gdi pipeline nulled SurfaceCommand/UpdateSurfaces -- check "
                                   @"DeactivateClientDecoding and the upstream pin before retrying."
                           }];
}

BOOL CRBGfxDecodePathIntact(const void *_Nullable surfaceCommand, const void *_Nullable updateSurfaces)
{
    /* ADR-0017 §4 A2: both decode callbacks must be installed; either missing means the
     * gdi decode path was deactivated (gdi_graphics_pipeline_init_ex in gdi/gfx.c) and frames would silently never
     * arrive. Pure and header-visible so the App test bundle can pin its meaning. */
    return surfaceCommand != NULL && updateSurfaces != NULL;
}

static void crb_on_channel_connected(void *context, const ChannelConnectedEventArgs *e)
{
    CRBridgeContext *p = (CRBridgeContext *)context;

    if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) == 0)
    {
        RailClientContext *rail = (RailClientContext *)e->pInterface;
        p->rail = rail;
        rail->custom = p;

        rdpWindowUpdate *window = p->common.context.update->window;
        window->WindowCreate = crb_window_common;
        window->WindowUpdate = crb_window_common;
        window->WindowDelete = crb_window_delete;
        window->WindowIcon = crb_window_icon;
        window->WindowCachedIcon = crb_window_cached_icon;
        window->NotifyIconCreate = crb_notify_icon_create;
        window->NotifyIconUpdate = crb_notify_icon_update;
        window->NotifyIconDelete = crb_notify_icon_delete;
        window->MonitoredDesktop = crb_monitored_desktop;
        window->NonMonitoredDesktop = crb_non_monitored_desktop;

        p->orig_ServerHandshake = rail->ServerHandshake;
        p->orig_ServerHandshakeEx = rail->ServerHandshakeEx;
        rail->ServerHandshake = crb_rail_server_handshake;
        rail->ServerHandshakeEx = crb_rail_server_handshake_ex;
        rail->ServerExecuteResult = crb_rail_server_execute_result;
        /* adr/0008 §1: previously-unwired callbacks -- see this file's own comment above
         * crb_rail_server_local_move_size for why none of the three need an orig_* saved
         * pointer (no upstream default exists for any of them, same shape as
         * ServerExecuteResult just above). */
        rail->ServerLocalMoveSize = crb_rail_server_local_move_size;
        rail->ServerMinMaxInfo = crb_rail_server_min_max_info;
        rail->ServerZOrderSync = crb_rail_server_zorder_sync;
    }
    else if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0)
    {
        /* Installs gdi_MapSurfaceToWindow/gdi_MapSurfaceToScaledWindow/gdi_ResetGraphics
         * and (since DeactivateClientDecoding is FALSE per adr/0005 §2) the real
         * gdi_SurfaceCommand/gdi_UpdateSurfaces decode path too, even though W4a never
         * calls into it. */
        freerdp_client_OnChannelConnectedEventHandler(&p->common, e);

        RdpgfxClientContext *gfx = (RdpgfxClientContext *)e->pInterface;

        /* adr/0005 §2's startup invariant, ADR-0017 §4 row A2: a silent upstream change that
         * nulls these (gdi_graphics_pipeline_init_ex in gdi/gfx.c, triggered by DeactivateClientDecoding=TRUE) means
         * "black window, zero errors". Explicit check + connection abort, not WINPR_ASSERT:
         * an assert aborts the whole process instead of refusing one session, is dropped by
         * any build configuration that defines NDEBUG (this project's Release does not
         * today -- gate a2-gfx-invariant r1 verified it -- but nothing pins that), and cannot
         * be exercised headlessly. This handler is a void PubSub callback on the DVC bring-up
         * path: it can only set the context's abort event (the T_rdp loop then exits through
         * freerdp_check_event_handles) and cannot report, so it also raises decodePathRefused,
         * which crb_rdp_thread_main turns into a distinct -lastConnectError before posting
         * DISCONNECTED -- otherwise the App would see a silent disconnect and keep Connect
         * disabled (gate r1 B-1). The bridge installs none of its hooks on a context it is
         * about to tear down. reinterpret_cast of a function pointer to const void* is a
         * conditionally-supported conversion clang accepts without diagnostics under this
         * target's flags (gate r1 m-2). */
        if (!CRBGfxDecodePathIntact(reinterpret_cast<const void *>(gfx->SurfaceCommand),
                                    reinterpret_cast<const void *>(gfx->UpdateSurfaces)))
        {
            WLog_ERR(TAG, "RDPGFX decode path not installed (SurfaceCommand %s, UpdateSurfaces %s) -- "
                          "adr/0005 §2 invariant (DeactivateClientDecoding must be FALSE) does not hold; "
                          "refusing the session (ADR-0017 §4 A2)",
                     gfx->SurfaceCommand ? "set" : "NULL", gfx->UpdateSurfaces ? "set" : "NULL");
            p->decodePathRefused = TRUE;
            freerdp_abort_connect_context(&p->common.context);
            return;
        }

        /* L2: enforce the single-session assumption g_crbGfxContext's own comment
         * documents, rather than silently letting a second live session clobber the
         * first's pointer. */
        WINPR_ASSERT(g_crbGfxContext == NULL);
        g_crbGfxContext = p;
        p->orig_MapSurfaceToWindow = gfx->MapSurfaceToWindow;
        p->orig_MapSurfaceToScaledWindow = gfx->MapSurfaceToScaledWindow;
        p->orig_ResetGraphics = gfx->ResetGraphics;
        gfx->MapSurfaceToWindow = crb_gfx_map_surface_to_window;
        gfx->MapSurfaceToScaledWindow = crb_gfx_map_surface_to_scaled_window;
        gfx->ResetGraphics = crb_gfx_reset_graphics;

        /* P1: caps hooks. Timing is guaranteed by the DVC bring-up order: this handler
         * runs from dvcman_create_channel's OnChannelConnected, and the advertise is only
         * sent later, from dvcman_open_channel -> rdpgfx_on_open ->
         * rdpgfx_send_supported_caps -- so the wrapper is always in place before the PDU
         * exists. */
        p->orig_CapsAdvertise = gfx->CapsAdvertise;
        p->orig_CapsConfirm = gfx->CapsConfirm;
        gfx->CapsAdvertise = crb_gfx_caps_advertise;
        gfx->CapsConfirm = crb_gfx_caps_confirm;

        /* W4b: adr/0005 §2's frame pathway -- "override UpdateWindowFromSurface /
         * UnmapWindowForSurface after gdi init" (X11-client style post-hoc override, not
         * gdi_graphics_pipeline_init_ex's at-init-time parameters -- see this file's own
         * comment above crb_gfx_update_window_from_surface). UpdateSurfaceArea is
         * deliberately never touched. */
        p->orig_UpdateWindowFromSurface = gfx->UpdateWindowFromSurface;
        p->orig_UnmapWindowForSurface = gfx->UnmapWindowForSurface;
        gfx->UpdateWindowFromSurface = crb_gfx_update_window_from_surface;
        gfx->UnmapWindowForSurface = crb_gfx_unmap_window_for_surface;

        /* Lane fix/w3-remap-slot-erase: DeleteSurface is chained for its ARGUMENT, not for any work
         * of its own -- gdi_DeleteSurface calls UnmapWindowForSurface synchronously from inside
         * this call, and the deleted surfaceId is the one thing that callback cannot say. gdi
         * installs the real gdi_DeleteSurface in gdi_graphics_pipeline_init, which has already run
         * by the time this handler does (the same ordering the MapSurfaceToWindow save above
         * relies on). The original is saved in a FILE-STATIC rather than in `p` (gate r1 I-4) so
         * the hook's forward survives crb_on_channel_disconnected nulling the context -- see
         * g_crbOrigDeleteSurface's own comment. */
        g_crbOrigDeleteSurface = gfx->DeleteSurface;
        gfx->DeleteSurface = crb_gfx_delete_surface;
    }
    else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0 && crclip_mode_installs_callbacks(p->clip.mode))
    {
        /* adr/0026 lane L3: a directed clipboard mode -- the bridge answers the channel (it installs
         * its server callbacks; FreeRDP's own handler does nothing for cliprdr). FreeRDP created the
         * channel's message thread just before this callback and the server's first PDU is read only
         * when T_rdp is back in its loop, so nothing races the installation. Unmanaged (every
         * harness) and Off fall through to the branch below, exactly as before this lane. */
        (void)crclip_bridge_attach(&p->clip, (CliprdrClientContext *)e->pInterface);
    }
    else
    {
        freerdp_client_OnChannelConnectedEventHandler(&p->common, e);
    }
}

static void crb_on_channel_disconnected(void *context, const ChannelDisconnectedEventArgs *e)
{
    CRBridgeContext *p = (CRBridgeContext *)context;

    if (strcmp(e->name, RAIL_SVC_CHANNEL_NAME) == 0)
    {
        if (p->rail)
            p->rail->custom = NULL;
        p->rail = NULL;
    }
    else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0 && crclip_mode_installs_callbacks(p->clip.mode))
    {
        /* adr/0026 lane L3: FreeRDP has joined the channel's message thread before this callback.
         * The bridge forgets the channel -- clipboard commands are dropped and counted from here on
         * -- and clears the byte store, so nothing of this channel instance outlives it (a reloaded
         * channel starts a new store generation). */
        crclip_bridge_detach(&p->clip, (CliprdrClientContext *)e->pInterface);
    }
    else
    {
        if (strcmp(e->name, RDPGFX_DVC_CHANNEL_NAME) == 0 && g_crbGfxContext == p)
            g_crbGfxContext = NULL;
        freerdp_client_OnChannelDisconnectedEventHandler(&p->common, e);
    }
}

/* ==================================================================================== *
 * Certificate / logon callbacks
 * ==================================================================================== */

/* ADR-0024 D-4 (W-b + Y-b). The certificate is judged by the App's pin, and by nothing else.
 *
 * crb_pre_connect turns FreeRDP_ExternalCertificateManagement on, which makes
 * tls_verify_certificate ask ONLY VerifyX509Certificate below: known-hosts, the system
 * certificates.json and OpenSSL chain + host-name validation (whose CA directory, under the
 * user-writable FreeRDP config path, is a trust anchor any same-user process can add to) are never
 * consulted, and nothing is ever written to the known-hosts store. The two other callbacks are
 * constant-reject stubs, unreachable under W-b and kept as defence in depth.
 *
 * The callback is a pure function of the presented certificate and the trust snapshot the App set
 * before -start (-acceptedCertificateFingerprint): it never blocks and never waits for UI (Y-a
 * would deadlock against -shutdownAndWait's unbounded join). A rejection is published through
 * -lastCertificateRejection and the App asks the user afterwards; confirming re-starts the same
 * CRSession. It returns 2 or 0 and never a negative value (tls.c logs the whole PEM at ERROR level
 * for a negative one). Under W-b 1 and 2 are equivalent -- any positive value only marks the
 * certificate accepted for this session -- 2 is chosen because it says so. */
static int crb_certificate_verdict(const BYTE *data, size_t length, DWORD flags, NSString *accepted,
                                   CRCertificateRejection *__autoreleasing *outRejection)
{
    char *fingerprint = NULL;
    char *subject = NULL;
    char *issuer = NULL;
    if (data && length > 0)
    {
        /* freerdp_certificate_new_from_pem reads a NUL-terminated string and parses only its
         * first block -- the leaf certificate, which tls.c puts first (ADR-0024 §0(d)). The
         * callback's buffer is not guaranteed to be terminated, so copy it into one that is. */
        char *pem = (char *)calloc(length + 1, 1);
        if (pem)
        {
            memcpy(pem, data, length);
            rdpCertificate *cert = freerdp_certificate_new_from_pem(pem);
            if (cert)
            {
                fingerprint = freerdp_certificate_get_fingerprint_by_hash_ex(cert, "sha256", FALSE);
                subject = freerdp_certificate_get_subject(cert);
                issuer = freerdp_certificate_get_issuer(cert);
                freerdp_certificate_free(cert);
            }
            free(pem);
        }
    }
    const BOOL unsupportedRoute = (flags & (VERIFY_CERT_FLAG_REDIRECT | VERIFY_CERT_FLAG_GATEWAY)) != 0;
    const char *acceptedC = accepted.UTF8String;
    const BOOL match = !unsupportedRoute && fingerprint && acceptedC && strlen(acceptedC) == 64 &&
                       strlen(fingerprint) == 64 && strcasecmp(fingerprint, acceptedC) == 0;
    if (!match && outRejection)
    {
        *outRejection = [[CRCertificateRejection alloc]
            initWithFingerprint:fingerprint ? [[NSString stringWithUTF8String:fingerprint] lowercaseString] : nil
                        subject:subject ? @(subject) : @""
                         issuer:issuer ? @(issuer) : @""
                          flags:(uint32_t)flags];
    }
    free(fingerprint);
    free(subject);
    free(issuer);
    return match ? 2 : 0;
}

static int crb_verify_x509_certificate(freerdp *instance, const BYTE *data, size_t length,
                                       const char *hostname, UINT16 port, DWORD flags)
{
    (void)hostname;
    (void)port;
    CRSession *session = crb_session((CRBridgeContext *)instance->context);
    CRCertificateRejection *rejection = nil;
    const int verdict = crb_certificate_verdict(data, length, flags, session.acceptedCertificateFingerprint, &rejection);
    if (rejection)
    {
        /* Published before freerdp_connect returns, so before -lastConnectError and before the
         * DISCONNECTED sentinel: a drain that sees the error sees this too. The line carries the
         * fingerprint and flags only -- never the PEM, the host or an account. */
        session.lastCertificateRejection = rejection;
        WLog_WARN(TAG, "[cert] rejected sha256=%s flags=0x%08" PRIx32 " route=%d",
                  rejection.sha256Fingerprint ? rejection.sha256Fingerprint.UTF8String : "unreadable",
                  (uint32_t)flags, rejection.unsupportedRoute ? 1 : 0);
    }
    return verdict;
}

/* Unreachable with ExternalCertificateManagement on (tls.c only asks VerifyX509Certificate);
 * constant-reject stubs so that an upstream change to that branch order fails closed. */
static DWORD crb_verify_certificate_ex(freerdp *instance, const char *host, UINT16 port,
                                        const char *common_name, const char *subject,
                                        const char *issuer, const char *fingerprint, DWORD flags)
{
    (void)instance;
    (void)host;
    (void)port;
    (void)common_name;
    (void)subject;
    (void)issuer;
    (void)fingerprint;
    (void)flags;
    WLog_ERR(TAG, "[cert] VerifyCertificateEx reached (ExternalCertificateManagement bypassed?) -- rejected");
    return 0;
}

static DWORD crb_verify_changed_certificate_ex(freerdp *instance, const char *host, UINT16 port,
                                                const char *common_name, const char *subject,
                                                const char *issuer, const char *new_fingerprint,
                                                const char *old_subject, const char *old_issuer,
                                                const char *old_fingerprint, DWORD flags)
{
    (void)instance;
    (void)host;
    (void)port;
    (void)common_name;
    (void)subject;
    (void)issuer;
    (void)new_fingerprint;
    (void)old_subject;
    (void)old_issuer;
    (void)old_fingerprint;
    (void)flags;
    WLog_ERR(TAG, "[cert] VerifyChangedCertificateEx reached (ExternalCertificateManagement bypassed?) -- rejected");
    return 0;
}

static int crb_logon_error_info(freerdp *instance, UINT32 data, UINT32 type)
{
    (void)instance;
    const char *sd = freerdp_get_logon_error_info_data(data);
    const char *st = freerdp_get_logon_error_info_type(type);
    WLog_INFO(TAG, "LogonErrorInfo data=%s type=%s", sd ? sd : "", st ? st : "");
    return 1;
}

/* ==================================================================================== *
 * No-op GDI update callbacks -- W4a is headless (no pixel path), but gdi_init still needs
 * to run for gdi_graphics_pipeline_init to have anything to hang off ::custom later, and
 * the update vtable requires *something* here or FreeRDP's own default no-ops would be
 * silently skipped for a subtly different reason. Mirrors rail-probe.c exactly.
 * ==================================================================================== */

static BOOL crb_begin_paint(rdpContext *context)
{
    (void)context;
    return TRUE;
}

static BOOL crb_end_paint(rdpContext *context)
{
    (void)context;
    return TRUE;
}

static BOOL crb_play_sound(rdpContext *context, const PLAY_SOUND_UPDATE *play_sound)
{
    (void)context;
    (void)play_sound;
    return TRUE;
}

static BOOL crb_desktop_resize(rdpContext *context)
{
    rdpGdi *gdi = context->gdi;
    rdpSettings *settings = context->settings;
    return gdi_resize(gdi, freerdp_settings_get_uint32(settings, FreeRDP_DesktopWidth),
                       freerdp_settings_get_uint32(settings, FreeRDP_DesktopHeight));
}

static BOOL crb_keyboard_set_indicators(rdpContext *context, UINT16 led_flags)
{
    (void)context;
    (void)led_flags;
    return TRUE;
}

static BOOL crb_keyboard_set_ime_status(rdpContext *context, UINT16 imeId, UINT32 imeState,
                                         UINT32 imeConvMode)
{
    (void)context;
    (void)imeId;
    (void)imeState;
    (void)imeConvMode;
    return TRUE;
}

/* ==================================================================================== *
 * Connect lifecycle
 * ==================================================================================== */

/* adr/0026 (proposed) lane L1: the rdpsnd entry the On mode adds to BOTH channel collections (the
 * host may use the static rdpsnd channel or its dynamic AUDIO_PLAYBACK_DVC; both load from an
 * entry named rdpsnd and parse the same arguments, rdpsnd_main.c rdpsnd_process_addin_args).
 * sys:mac names FreeRDP's macOS backend: with a sys: argument rdpsnd loads that backend and no
 * other, where without one it would fall back to `fake` (rdpsnd_process_connect). format:1 and
 * channel:2 fill the format filter's wFormatTag (1 = WAVE_FORMAT_PCM) and nChannels, so of the
 * host's format list only two-channel PCM is offered back (rdpsnd_select_supported_audio_formats
 * -> audio_format_compatible); no rate is fixed, and no bit depth can be (rdpsnd has no such
 * argument). channel:2 is the filter that keeps the process alive, not a preference: the mac
 * backend connects its AVAudioPlayerNode with format nil (rdpsnd_mac.m), which fixes the node's
 * output at two channels, and schedules each buffer in the format the host picked, with no @try
 * around scheduleBuffer. Without channel:2 one-channel PCM would be offered too; if the host
 * picked it, the first buffer would raise an NSException that nothing catches, on rdpsnd's
 * playback thread, and the App would terminate (adr/0026 L1 gate r1 measured the exception
 * offline). Do not drop it as a redundant filter. The strings are copied:
 * freerdp_addin_argv_new duplicates each one, and the settings own and free the copy. */
static const char *const crb_rdpsnd_playback_args[] = {RDPSND_CHANNEL_NAME, "sys:mac", "format:1", "channel:2"};
/* The backend that sys:mac names, as the static addin table spells it. */
static const char *const crb_rdpsnd_playback_backend = "mac";

/* adr/0026 L1: whether `found` is exactly the On entry -- the same number of arguments, each the
 * same string. */
static BOOL crb_rdpsnd_entry_is_playback(const ADDIN_ARGV *found)
{
    const size_t count = ARRAYSIZE(crb_rdpsnd_playback_args);
    if (!found || !found->argv || found->argc < 0 || (size_t)found->argc != count)
        return FALSE;
    for (size_t index = 0; index < count; index++)
    {
        if (!found->argv[index] || strcmp(found->argv[index], crb_rdpsnd_playback_args[index]) != 0)
            return FALSE;
    }
    return TRUE;
}

/* adr/0026 L1: the lookup rdpsnd makes for its sys: backend (rdpsnd_load_device_plugin ->
 * freerdp_load_channel_addin_entry), asked of the provider FreeRDP registers for every client
 * context (client.c freerdp_client_context_new -> freerdp_register_addin_provider), with the flags
 * rdpsnd uses for its static and its dynamic instance. */
static BOOL crb_rdpsnd_backend_linked(const char *subsystem, BOOL dynamic)
{
    const DWORD flags = dynamic ? FREERDP_ADDIN_CHANNEL_DYNAMIC
                                : (FREERDP_ADDIN_CHANNEL_STATIC | FREERDP_ADDIN_CHANNEL_ENTRYEX);
    return freerdp_channels_load_static_addin_entry(RDPSND_CHANNEL_NAME, subsystem, NULL, flags) != NULL;
}

/* adr/0026 L1: removes every entry named rdpsnd from both collections -- a del call removes the
 * first match only -- and says whether none is left. */
static BOOL crb_remove_rdpsnd_entries(rdpSettings *settings)
{
    for (UINT32 left = freerdp_settings_get_uint32(settings, FreeRDP_StaticChannelCount); left > 0; left--)
    {
        if (!freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME) ||
            !freerdp_client_del_static_channel(settings, RDPSND_CHANNEL_NAME))
            break;
    }
    for (UINT32 left = freerdp_settings_get_uint32(settings, FreeRDP_DynamicChannelCount); left > 0; left--)
    {
        if (!freerdp_dynamic_channel_collection_find(settings, RDPSND_CHANNEL_NAME) ||
            !freerdp_client_del_dynamic_channel(settings, RDPSND_CHANNEL_NAME))
            break;
    }
    return !freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME) &&
           !freerdp_dynamic_channel_collection_find(settings, RDPSND_CHANNEL_NAME);
}

/* adr/0026 (proposed) lane L1: the pre-connect step's audio settings, CRSession.h's
 * audioPlaybackMode contract. It takes no CRSession on purpose: the offline tests run this very
 * function on a settings object of their own (+audioPlaybackSettingsProbeForMode:setup:). It runs
 * in crb_pre_connect, i.e. before FreeRDP loads its channels (freerdp.c: PreConnect, then
 * utils_reload_channels -> LoadChannels -> freerdp_client_load_addins); every default step there
 * adds a channel only when no entry of that name exists yet (cmdline.c
 * freerdp_client_add_static_channel / _dynamic_channel return TRUE on a name match), so the On
 * entry is the one rdpsnd loads with, and the rdpdr step adds no `rdpsnd sys:fake`.
 *
 * Off removes every rdpsnd entry already in either collection before it writes AudioPlayback
 * FALSE: FreeRDP's step 2 of load_addins (cmdline.c) sets AudioPlayback TRUE again whenever
 * either collection holds an rdpsnd entry, so an entry left by an earlier writer would quietly
 * overturn the user's Off, with whatever backend that entry names. With none left, the rdpdr step
 * adds its `rdpsnd sys:fake` to both collections, as it always has for Off, so what Off does on
 * the wire is unchanged. An entry that cannot be removed refuses the connection (one ERR of
 * numbers): the user turned sound off, and no entry FreeRDP would turn back on may stay.
 *
 * Failure semantics. The two privacy settings fail closed: FALSE, the connection is refused, as
 * for the security settings in crb_pre_connect. Playback does not: if any On step fails -- 1 the
 * mac backend is not linked (static or dynamic), 2 / 3 the static / dynamic add, 4 an entry named
 * rdpsnd that is not exactly the On entry (an earlier writer's, which the add's name check would
 * keep), 5 the flag -- every rdpsnd entry is removed and AudioPlayback is written FALSE, so the
 * connection goes on as Off would (no sound, INFO_NOAUDIOPLAYBACK) and one WARN of numbers says
 * which step failed. Without the removal a half-added entry would turn AudioPlayback back on in
 * FreeRDP's own step 2 of load_addins, with unknown arguments. Without the backend check a
 * missing backend would end every On connection right after it connected, whether or not the
 * host ever plays a sound: freerdp_channels_post_connect (core/client.c) signals
 * CHANNEL_EVENT_CONNECTED to every loaded static channel, rdpsnd loads its sys: backend there,
 * and a static rdpsnd that cannot load it reports a channel error that ends the session. Only a
 * rollback that itself fails, or an Off that cannot remove an entry or write its flag, refuses
 * the connection. Unmanaged returns at once: nothing written, nothing logged. */
static BOOL crb_apply_audio_playback_mode(rdpSettings *settings, CRAudioPlaybackMode mode)
{
    if (mode == CRAudioPlaybackModeUnmanaged)
        return TRUE;

    /* Privacy, on every managed path, before anything else. The microphone backend (audin, mac)
     * is linked into FreeRDP and the App's Info.plist declares no microphone use; sound played at
     * the host is not this client's to ask for. Both are FreeRDP's defaults today -- written here
     * so that stays true whatever a default becomes. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, FALSE))
        return FALSE;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, FALSE))
        return FALSE;

    if (mode != CRAudioPlaybackModeOn)
    {
        if (mode != CRAudioPlaybackModeOff)
            WLog_WARN(TAG, "[audio] playback mode=%ld is not a known mode -- treated as off", (long)mode);
        if (!crb_remove_rdpsnd_entries(settings))
        {
            WLog_ERR(TAG, "[audio] playback mode=%ld could not remove an rdpsnd entry -- refusing the connection", (long)mode);
            return FALSE;
        }
        if (!freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE))
            return FALSE;
        WLog_INFO(TAG, "[audio] playback mode=off");
        return TRUE;
    }

    int failedStep = 0;
    if (!crb_rdpsnd_backend_linked(crb_rdpsnd_playback_backend, FALSE) ||
        !crb_rdpsnd_backend_linked(crb_rdpsnd_playback_backend, TRUE))
        failedStep = 1;
    else if (!freerdp_client_add_static_channel(settings, ARRAYSIZE(crb_rdpsnd_playback_args), crb_rdpsnd_playback_args))
        failedStep = 2;
    else if (!freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(crb_rdpsnd_playback_args), crb_rdpsnd_playback_args))
        failedStep = 3;
    else if (!crb_rdpsnd_entry_is_playback(freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME)) ||
             !crb_rdpsnd_entry_is_playback(freerdp_dynamic_channel_collection_find(settings, RDPSND_CHANNEL_NAME)))
        failedStep = 4;
    else if (!freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, TRUE))
        failedStep = 5;

    if (failedStep == 0)
    {
        WLog_INFO(TAG, "[audio] playback mode=on");
        return TRUE;
    }
    if (!crb_remove_rdpsnd_entries(settings) || !freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, FALSE))
    {
        WLog_ERR(TAG, "[audio] playback mode=on failed at step %d and could not be rolled back -- refusing the connection",
                 failedStep);
        return FALSE;
    }
    WLog_WARN(TAG, "[audio] playback mode=on failed at step %d -- this connection plays no sound", failedStep);
    return TRUE;
}

static BOOL crb_pre_connect(freerdp *instance)
{
    CRBridgeContext *p = (CRBridgeContext *)instance->context;
    CRSession *session = crb_session(p);
    rdpSettings *settings = instance->context->settings;

    /* ServerHostname/Username/Password are deliberately NOT set here -- they're set once,
     * directly on context->settings, right after freerdp_client_context_new() and before
     * freerdp_client_start(), in -[CRSession start]. Mirrors
     * Tools/rail-probe/rail-probe.c's main() exactly (it sets these in main(), not inside
     * probe_pre_connect either) -- no functional requirement forces this split, it's just
     * kept consistent with the wiring reference. */

    if (!freerdp_settings_set_bool(settings, FreeRDP_CertificateCallbackPreferPEM, TRUE))
        return FALSE;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMajorType, OSMAJORTYPE_UNIX))
        return FALSE;
    if (!freerdp_settings_set_uint32(settings, FreeRDP_OsMinorType, OSMINORTYPE_NATIVE_XSERVER))
        return FALSE;

    if (!freerdp_settings_set_bool(settings, FreeRDP_RemoteApplicationMode, TRUE))
        return FALSE;
    /* lane-jobkeys-desktop (lane-smoke-wa gate r1 O-2): the advertised desktop pair is read ONCE
     * here and shared by the setting below, the work-area clamp and its WARN, so the desktop the
     * clamp bounds the work area to is the desktop that went out (CRSession.h: "read once by the
     * connect path"). */
    const uint32_t desktopWidth = session.desktopWidth;
    const uint32_t desktopHeight = session.desktopHeight;
    /* Remote desktop sized to the caller's screen (see CRSession.h's desktopWidth doc:
     * the RAIL server clamps window positions to this desktop, so leaving FreeRDP's
     * 1024x768 default put an un-drag-past-able wall at a 2560pt display's midpoint). */
    if (desktopWidth > 0 && desktopHeight > 0)
    {
        if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopWidth, desktopWidth) ||
            !freerdp_settings_set_uint32(settings, FreeRDP_DesktopHeight, desktopHeight))
            return FALSE;
    }
    /* W3 lanes E + H (ADR-0018 §2; U-1 ruled D 2026-09-08): the advertised scale pair. The App
     * assigns it from ScaleAdvertisement.productDefault after the topology freeze (2x -> 200/100;
     * 1x -> 100/100, wire-identical to FreeRDP's defaults); window-smoke's knob can force it off
     * (both zero) or try other values. Both zero leaves both settings at FreeRDP's defaults; this
     * block is the only place in the bridge that touches them (CRSession.h's doc for the pair). */
    if (session.advertisedDesktopScaleFactor > 0 && session.advertisedDeviceScaleFactor > 0)
    {
        if (!freerdp_settings_set_uint32(settings, FreeRDP_DesktopScaleFactor, session.advertisedDesktopScaleFactor) ||
            !freerdp_settings_set_uint32(settings, FreeRDP_DeviceScaleFactor, session.advertisedDeviceScaleFactor))
            return FALSE;
    }
    /* F-ja-4 lane E: the work area, read here once per connection (CRSession.h's contract for the
     * four properties, the same as desktopWidth's) and copied into the context, where
     * crb_monitored_desktop sends it after every start command. All four zero = send nothing.
     * First (lane E gate r1 m-3) the four edges are clamped into the ADVERTISED desktop -- the
     * desktopWidth / desktopHeight this function sent above, when both are non-zero -- by the pure
     * class method the offline tests drive. For the App that is a no-op (MacdowsCore derives the
     * work area from the same freeze as the desktop and clips it to that desktop); it bites for a
     * caller that advertises a desktop smaller than the real one, e.g. window-smoke under
     * WINDOW_SMOKE_DECLARED_DESKTOP, and says so with one WARN of numbers. The clamped edges then
     * go through the unchanged check: anything but all-zero must be a non-empty TS_RECTANGLE_16 --
     * the wire edges are UINT16 and a cast would silently wrap; a rectangle the clamp emptied is
     * refused here like any other -- or it is refused, loudly, and nothing is sent. This never
     * fails the connection: without it the server keeps the start command's whole-desktop work
     * area, which is the pre-lane behaviour. */
    {
        const uint32_t rawLeft = session.workAreaLeft;
        const uint32_t rawTop = session.workAreaTop;
        const uint32_t rawRight = session.workAreaRight;
        const uint32_t rawBottom = session.workAreaBottom;
        const CRWorkAreaClamp clamped = [CRSession clampWorkAreaLeft:rawLeft top:rawTop right:rawRight bottom:rawBottom
                                                      toDesktopWidth:desktopWidth height:desktopHeight];
        if (clamped.changed)
        {
            WLog_WARN(TAG,
                      "work area %u,%u,%u,%u exceeds the advertised desktop %ux%u -- clamped to %u,%u,%u,%u (F-ja-4 m-3)",
                      (unsigned)rawLeft, (unsigned)rawTop, (unsigned)rawRight, (unsigned)rawBottom,
                      (unsigned)desktopWidth, (unsigned)desktopHeight,
                      (unsigned)clamped.left, (unsigned)clamped.top, (unsigned)clamped.right, (unsigned)clamped.bottom);
        }
        const uint32_t left = clamped.left;
        const uint32_t top = clamped.top;
        const uint32_t right = clamped.right;
        const uint32_t bottom = clamped.bottom;
        memset(&p->workArea, 0, sizeof(p->workArea));
        if ((left | top | right | bottom) != 0)
        {
            if (right > UINT16_MAX || bottom > UINT16_MAX || left >= right || top >= bottom)
            {
                WLog_WARN(TAG,
                          "work area %u,%u,%u,%u is not a non-empty TS_RECTANGLE_16 -- not sending it "
                          "(the server keeps the start command's whole-desktop work area)",
                          (unsigned)left, (unsigned)top, (unsigned)right, (unsigned)bottom);
            }
            else
            {
                p->workArea.left = (UINT16)left;
                p->workArea.top = (UINT16)top;
                p->workArea.right = (UINT16)right;
                p->workArea.bottom = (UINT16)bottom;
            }
        }
    }
    if (!freerdp_settings_set_string(settings, FreeRDP_RemoteApplicationProgram, session.program.UTF8String))
        return FALSE;
    /* Optional launch arguments (CRSession.h's programArguments contract): the RAIL
     * channel itself turns this setting into the connect-time Exec order's
     * RemoteApplicationArguments field (client_rail_server_start_cmd in client_rails.c) -- nothing else to wire. */
    if (session.programArguments.length > 0)
    {
        if (!freerdp_settings_set_string(settings, FreeRDP_RemoteApplicationCmdLine,
                                         session.programArguments.UTF8String))
            return FALSE;
    }
    if (!freerdp_settings_set_bool(settings, FreeRDP_SupportGraphicsPipeline, TRUE))
        return FALSE;
    /* adr/0005 §2/task spec: HiDef on by default. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_HiDefRemoteApp, TRUE))
        return FALSE;
    /* adr/0005 §2: must be FALSE (the library default -- set explicitly here so this
     * invariant is self-documenting rather than relying on an unstated default). */
    if (!freerdp_settings_set_bool(settings, FreeRDP_DeactivateClientDecoding, FALSE))
        return FALSE;
    /* ADR-0024 D-7 (L-c): NLA only. RDP standard security and TLS-only are both off, so a server
     * (or a man in the middle) that answers with PROTOCOL_RDP or PROTOCOL_SSL -- or with no
     * negotiation data at all -- is refused instead of being followed below the TLS certificate
     * check; the request still advertises SSL (nego.c writes it unconditionally) and the response
     * side rejects it. Ext security follows upstream; AAD and RDSTLS stay off, written out the
     * self-documenting way DeactivateClientDecoding is above. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_NlaSecurity, TRUE))
        return FALSE;
    if (!freerdp_settings_set_bool(settings, FreeRDP_TlsSecurity, FALSE))
        return FALSE;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RdpSecurity, FALSE))
        return FALSE;
    if (!freerdp_settings_set_bool(settings, FreeRDP_AadSecurity, FALSE))
        return FALSE;
    if (!freerdp_settings_set_bool(settings, FreeRDP_RdstlsSecurity, FALSE))
        return FALSE;
    /* ADR-0024 D-4 (W-b): the App's pin is the only judge -- see crb_verify_x509_certificate.
     * The accepted-fingerprints list is emptied explicitly so nothing can pre-accept a
     * certificate ahead of the callback. */
    if (!freerdp_settings_set_bool(settings, FreeRDP_ExternalCertificateManagement, TRUE))
        return FALSE;
    if (!freerdp_settings_set_string(settings, FreeRDP_CertificateAcceptedFingerprints, NULL))
        return FALSE;
    /* adr/0026 lane L3: the clipboard step, before the audio step (whose call the audio pins hold
     * right in front of the frozen subscription block) and so before both subscriptions. The mode is
     * read once here, like desktopWidth, into this connection's bridge, together with the lanes it
     * posts to; then crclip_apply_mode -- a function of the mode and the settings only, which the
     * offline probe runs too -- writes the settings. Unmanaged (every harness) writes nothing.
     * A directed mode without a byte store, or any settings write that fails, refuses the
     * connection: a mask that was not written could leave a wider data flow than the mode. */
    if (!crclip_bridge_init(&p->clip, (uint32_t)session.clipboardMode, crb_control(p), session->_clipStore,
                            session->_clipCounters) ||
        !crclip_apply_mode(settings, p->clip.mode))
        return FALSE;
    /* adr/0026 (proposed) lane L1: the audio step, last of the settings and before the two
     * subscriptions (that block and this function's end are frozen by the RAIL handshake pin).
     * The mode is read once here, like desktopWidth; Unmanaged -- every harness -- writes nothing. */
    if (!crb_apply_audio_playback_mode(settings, session.audioPlaybackMode))
        return FALSE;

    if (PubSub_SubscribeChannelConnected(instance->context->pubSub, crb_on_channel_connected) < 0)
        return FALSE;
    if (PubSub_SubscribeChannelDisconnected(instance->context->pubSub, crb_on_channel_disconnected) < 0)
        return FALSE;

    return TRUE;
}

static BOOL crb_post_connect(freerdp *instance)
{
    /* Upgrade-gate assertion (W2 item 2, adr/0005 §7 "启动断言 AsyncUpdate==FALSE"): the
     * two-lane threading model (T_rdp orders / T_dvc GFX) presumes the AsyncUpdate proxy
     * thread structurally does not exist -- 3.30.0 forces it off (update.c
     * FORCE_ASYNC_UPDATE_OFF) and the 2026-07 shallow-copy UAF is unreachable only
     * because of that. If an upstream bump re-enables it or a stray setting flips the
     * deprecated flag, fail the connection loudly instead of running a thread topology
     * the model never measured. Returning FALSE short-circuits freerdp.c's post-connect
     * sequence BEFORE update_post_connect -- the only creation site of the async proxy --
     * so the proxy thread never exists rather than being rejected after the fact.
     * Explicit check rather than WINPR_ASSERT so the guard survives any build
     * configuration that defines NDEBUG. */
    if (freerdp_settings_get_bool(instance->context->settings, FreeRDP_AsyncUpdate))
    {
        WLog_ERR(TAG, "FreeRDP_AsyncUpdate is TRUE -- adr/0005 two-lane threading model "
                      "does not hold; refusing the session");
        return FALSE;
    }

    if (!gdi_init(instance, PIXEL_FORMAT_XRGB32))
        return FALSE;

    rdpContext *context = instance->context;
    context->update->BeginPaint = crb_begin_paint;
    context->update->EndPaint = crb_end_paint;
    context->update->PlaySound = crb_play_sound;
    context->update->DesktopResize = crb_desktop_resize;
    context->update->SetKeyboardIndicators = crb_keyboard_set_indicators;
    context->update->SetKeyboardImeStatus = crb_keyboard_set_ime_status;
    return TRUE;
}

static void crb_post_disconnect(freerdp *instance)
{
    PubSub_UnsubscribeChannelConnected(instance->context->pubSub, crb_on_channel_connected);
    PubSub_UnsubscribeChannelDisconnected(instance->context->pubSub, crb_on_channel_disconnected);
    gdi_free(instance);
}

static void crb_post_final_disconnect(freerdp *instance)
{
    (void)instance;
}

static BOOL crb_client_new(freerdp *instance, rdpContext *context)
{
    if (!instance || !context)
        return FALSE;
    instance->PreConnect = crb_pre_connect;
    instance->PostConnect = crb_post_connect;
    instance->PostDisconnect = crb_post_disconnect;
    instance->PostFinalDisconnect = crb_post_final_disconnect;
    instance->LogonErrorInfo = crb_logon_error_info;
    instance->VerifyCertificateEx = crb_verify_certificate_ex;
    instance->VerifyChangedCertificateEx = crb_verify_changed_certificate_ex;
    instance->VerifyX509Certificate = crb_verify_x509_certificate;
    return TRUE;
}

static void crb_client_free(freerdp *instance, rdpContext *context)
{
    (void)instance;
    (void)context;
}

static int crb_client_start(rdpContext *context)
{
    (void)context;
    return 0;
}

static int crb_client_stop(rdpContext *context)
{
    (void)context;
    return 0;
}

static BOOL crb_global_init(void)
{
    /* Matches Tools/rail-probe/rail-probe.c's probe_global_init exactly -- diagnostic
     * experiment for a real-host NLA failure (SEC_E_NO_CREDENTIALS) that reproduces with
     * every other setting/thread-structure/signing difference already ruled out. */
    return freerdp_handle_signals() == 0;
}

static void crb_global_uninit(void)
{
}

/* ==================================================================================== *
 * Outbound command lane, T_rdp: drained at the top of every main-loop iteration
 * (adr/0005 §3's "the reverse command queue is drained by T_rdp at the top of every
 * freerdp_check_event_handles round").
 * ==================================================================================== */

static void crb_outbound_wakeup(void *ctx)
{
    HANDLE ev = (HANDLE)ctx;
    if (ev)
        SetEvent(ev);
}

static void crb_outbound_visitor(const CrdpCommand *cmd, void *vctx)
{
    /* vctx is the CRBridgeContext* (W4a review M2/M3), not a cached RailClientContext* --
     * read p->rail fresh on every single invocation rather than once per drain call
     * (still less than once per loop iteration, which was the prior design's actual
     * staleness window): a mid-session RAIL channel disconnect/reconnect could otherwise
     * leave a cached pointer pointing at a torn-down context. */
    CRBridgeContext *p = (CRBridgeContext *)vctx;
    /* adr/0026 H-3 (lane L3): the three clipboard commands are routed BEFORE the RAIL check below --
     * the clipboard does not depend on RAIL being connected, nor RAIL on the clipboard. The bridge
     * sends them on the cliprdr channel, or drops and counts them (and removes an answer's store
     * entry) when that channel is not there; it returns false, touching nothing, for every other
     * command, which then takes the RAIL path exactly as before. */
    if (p && crclip_outbound_dispatch(&p->clip, cmd))
        return;
    RailClientContext *rail = p ? p->rail : NULL;
    if (!rail)
    {
        /* M3: don't silently swallow -- count and log. A whole batch arriving before RAIL
         * has connected (e.g. very early ClientExecute calls) drops every command in it,
         * which is real, visible data loss; W4b should consider buffering/replaying
         * instead once there's a registry to make that safe against staleness. */
        CRSession *session = p ? crb_session(p) : nil;
        if (session)
        {
            unsigned long long dropped = atomic_fetch_add(&session->_outboundDroppedNoRailCount, 1ULL) + 1;
            WLog_WARN(TAG,
                      "outbound command type=%d dropped -- RAIL channel not connected yet "
                      "(dropped so far: %llu)",
                      (int)cmd->type, dropped);
        }
        return;
    }

    switch (cmd->type)
    {
        case CRDPQ_CMD_EXECUTE:
        {
            RAIL_EXEC_ORDER exec;
            memset(&exec, 0, sizeof(exec));
            /* L3: don't cast away const on cmd->payload.execute.program.bytes -- copy to a
             * stack buffer instead, so RAIL_EXEC_ORDER::RemoteApplicationProgram (upstream's
             * non-const char*) can never, even in principle, end up mutating the CrdpCommand
             * this visitor was only handed a const pointer to. */
            char programBuf[CRDPQ_TEXT_BUF_SIZE];
            memcpy(programBuf, cmd->payload.execute.program.bytes, sizeof(programBuf));
            exec.RemoteApplicationProgram = programBuf;
            /* ADR-0025 R-4: an execute payload may carry arguments after the program, split at the
             * first NUL inside `length` (crdpq.h, crdpq_cmd_execute_t). The offset is read from the
             * queued command and applied to the stack copy, so both halves point into programBuf and
             * never into the const CrdpCommand. A program-only payload -- everything
             * -executeProgram: queues -- has no split and leaves the field NULL, as before. */
            const size_t argumentsAt = crdpq_execute_arguments_offset(&cmd->payload.execute);
            if (argumentsAt > 0)
                exec.RemoteApplicationArguments = programBuf + argumentsAt;
            if (rail->ClientExecute)
            {
                const UINT rc = rail->ClientExecute(rail, &exec);
                /* adr/0021 lane LC-2, witness X-S: observation only, behaviour unchanged (the
                 * return value was discarded before and still drives nothing). Never the program
                 * string. A carrier line for the L-C preregistration: its format string is frozen
                 * once that prereg is, and must not be reworded afterwards. */
                WLog_INFO(TAG, "outbound execute sent rc=%u", (unsigned)rc);
            }
            break;
        }
        case CRDPQ_CMD_ACTIVATE:
        {
            RAIL_ACTIVATE_ORDER activate;
            memset(&activate, 0, sizeof(activate));
            activate.windowId = cmd->payload.activate.windowId;
            activate.enabled = cmd->payload.activate.enabled;
            if (rail->ClientActivate)
                rail->ClientActivate(rail, &activate);
            break;
        }
        case CRDPQ_CMD_WINDOW_MOVE:
        {
            RAIL_WINDOW_MOVE_ORDER move;
            memset(&move, 0, sizeof(move));
            move.windowId = cmd->payload.windowMove.windowId;
            move.left = (INT16)cmd->payload.windowMove.left;
            move.top = (INT16)cmd->payload.windowMove.top;
            move.right = (INT16)cmd->payload.windowMove.right;
            move.bottom = (INT16)cmd->payload.windowMove.bottom;
            if (rail->ClientWindowMove)
                rail->ClientWindowMove(rail, &move);
            break;
        }
        case CRDPQ_CMD_SYS_COMMAND:
        {
            RAIL_SYSCOMMAND_ORDER sc;
            memset(&sc, 0, sizeof(sc));
            sc.windowId = cmd->payload.sysCommand.windowId;
            sc.command = cmd->payload.sysCommand.command;
            if (rail->ClientSystemCommand)
                rail->ClientSystemCommand(rail, &sc);
            break;
        }
        case CRDPQ_CMD_NOTIFY_EVENT:
        {
            RAIL_NOTIFY_EVENT_ORDER notify;
            memset(&notify, 0, sizeof(notify));
            notify.windowId = cmd->payload.notifyEvent.windowId;
            notify.notifyIconId = cmd->payload.notifyEvent.notifyIconId;
            /* No narrowing cast, deliberately (adr/0014 §4): RAIL_NOTIFY_EVENT_ORDER::message
             * is UINT32 (include/freerdp/rail.h), unlike RAIL_SYSCOMMAND_ORDER::command's UINT16
             * one case up -- the two cases look alike enough that copying that case's
             * (UINT16) cast down here would silently truncate every NIN_ value. */
            notify.message = cmd->payload.notifyEvent.message;
            if (rail->ClientNotifyEvent)
                rail->ClientNotifyEvent(rail, &notify);
            break;
        }
        case CRDPQ_CMD_INPUT:
        {
            rdpContext *context = (rdpContext *)rail->custom;
            if (!context || !context->input)
                break;
            if (cmd->payload.input.kind == CRDPQ_INPUT_KEYBOARD)
            {
                const BOOL keyRc = freerdp_input_send_keyboard_event(context->input, cmd->payload.input.flags,
                                                   (UINT8)cmd->payload.input.code);
                /* adr/0021 lane CA-2, the key witness (scancode path): observation only,
                 * behaviour unchanged (the return value was discarded before and still drives
                 * nothing). Off by default: one BOOL test and nothing else. The exact UINT16
                 * flags and UINT8 scancode just handed to FreeRDP, and its return code. A
                 * carrier line for the C-A preregistration: its format string is frozen once
                 * that prereg is, and must not be reworded afterwards. */
                if (p->keyWitness)
                {
                    p->keyWitnessSeq++;
                    WLog_INFO(TAG, "[key-witness] seq=%u kind=scancode flags=0x%04x code=0x%02x rc=%d", (unsigned)p->keyWitnessSeq, (unsigned)(UINT16)cmd->payload.input.flags, (unsigned)(UINT8)cmd->payload.input.code, keyRc ? 1 : 0);
                }
            }
            else if (cmd->payload.input.kind == CRDPQ_INPUT_UNICODE)
            {
                /* adr/0011 §1/§0b: one UTF-16 code unit per call, flags is 0 (down) or
                 * KBD_FLAGS_RELEASE (release) -- -sendUnicodeText: already did the
                 * per-code-unit expansion before this ever reached the outbound queue.
                 * FreeRDP itself gates on FreeRDP_UnicodeInput (input.c) and just WLog_WARNs
                 * + returns FALSE when unsupported -- RemoteWindowRegistry is expected to
                 * check -unicodeInputSupported before ever calling -sendUnicodeText: at all
                 * (adr/0011 §2), so this call is not expected to fail in practice; the
                 * return value is intentionally unchecked here, matching every other
                 * fire-and-forget call in this visitor (adr/0021 lane CA-2 keeps it in
                 * `unicodeRc` for the key witness below only; it still drives nothing). */
                const BOOL unicodeRc = freerdp_input_send_unicode_keyboard_event(context->input, cmd->payload.input.flags,
                                                           cmd->payload.input.code);
                /* adr/0021 lane CA-2, the key witness (Unicode path): observation only,
                 * behaviour unchanged. The kind, the flags and the return code -- NEVER the
                 * UTF-16 code unit, which is a character the user typed. A carrier line for the
                 * C-A preregistration: its format string is frozen once that prereg is, and
                 * must not be reworded afterwards. */
                if (p->keyWitness)
                {
                    p->keyWitnessSeq++;
                    WLog_INFO(TAG, "[key-witness] seq=%u kind=unicode flags=0x%04x rc=%d", (unsigned)p->keyWitnessSeq, (unsigned)(UINT16)cmd->payload.input.flags, unicodeRc ? 1 : 0);
                }
            }
            else
            {
                freerdp_input_send_mouse_event(context->input, cmd->payload.input.flags,
                                                (UINT16)cmd->payload.input.x,
                                                (UINT16)cmd->payload.input.y);
            }
            break;
        }
        default:
            break;
    }
}

/* ==================================================================================== *
 * T_rdp: the main loop. Mirrors Tools/rail-probe/rail-probe.c's probe_main_loop(), plus
 * the outbound-drain-at-top-of-loop and wakeup-handle-merge adr/0005 §3 calls for.
 * ==================================================================================== */

typedef struct
{
    void *session; /* a __bridge_retained CRSession* (via CFBridgingRetain), released at
                     * the very end of crb_rdp_thread_main via __bridge_transfer, so the
                     * CRSession this pthread is working for cannot be deallocated out
                     * from under it, independent of what happens to the caller's own
                     * reference. Typed void* (not CRSession*) so this plain C struct
                     * never needs ARC to manage it -- the retain/release is entirely
                     * manual, bracketing the raw pointer's lifetime across the thread. */
} CRBThreadArgs;

/* T_rdp: connects (blocking, on this thread -- never the caller's) and then runs the
 * post-connect event loop until told to stop. */
static void *crb_rdp_thread_main(void *arg)
{
    CRBThreadArgs *args = (CRBThreadArgs *)arg;
    CRSession *session = (__bridge_transfer CRSession *)args->session;
    free(args);

    freerdp *instance = session->_instance;

    CRBridgeContext *bridge = (CRBridgeContext *)instance->context;

    if (!freerdp_connect(instance))
    {
        UINT32 code = freerdp_get_last_error(instance->context);
        const char *codeString = freerdp_get_last_error_string(code);
        NSString *desc = [NSString stringWithFormat:@"freerdp_connect failed: %s (0x%08X)",
                                                      codeString ? codeString : "?", code];
        session.lastConnectError = [NSError errorWithDomain:@"Macdows.CRSession"
                                                         code:(NSInteger)code
                                                     userInfo:@{NSLocalizedDescriptionKey : desc}];
        /* ADR-0017 §4 A2: should the RDPGFX channel ever come up inside freerdp_connect, the
         * refusal outranks the generic code -- name the invariant, not the abort's side effect. */
        if (bridge->decodePathRefused)
            session.lastConnectError = crb_decode_path_refusal_error(bridge);
        freerdp_disconnect(instance);

        /* H1 (W4a review): post DISCONNECTED even on a connect *failure*, not just a
         * clean-connect-then-later-disconnect. Without this, -shutdownAndWait's step-4
         * poll loop (waiting up to 100 * 50ms = 5s for the sentinel) never sees it and
         * always burns the full timeout before falling through to the pthread_join safety
         * net -- a real, measured ~5.7s stall, and -shutdownAndWait's return value
         * (cleanShutdown) reports NO even though nothing is actually stuck; there was
         * simply never going to be a sentinel to observe. Posting it here for the
         * failure path too makes both symptoms disappear: shutdownAndWait returns in
         * well under 100ms, and its return value means what it says. */
        CrdpEvent failEv;
        memset(&failEv, 0, sizeof(failEv));
        failEv.type = CRDPQ_EVENT_DISCONNECTED;
        crdpq_post(session->_controlQueue, &failEv);

        return NULL;
    }

    /* adr/0011 §2: read the server's negotiated FreeRDP_UnicodeInput capability exactly
     * once, right here -- the Input Capability Set is exchanged during the Connection
     * Sequence's capability-exchange phase, which completes strictly before
     * freerdp_connect() returns TRUE, so context->settings already reflects the server's
     * real answer by this point. Never re-read after this -- a mid-session change isn't a
     * real protocol event this class needs to react to, and adr/0011 §2 only calls for a
     * one-time post-connect check. */
    BOOL unicodeInput =
        freerdp_settings_get_bool(instance->context->settings, FreeRDP_UnicodeInput) ? YES : NO;
    if (session.forceUnicodeInputUnsupported)
    {
        /* adr/0011 §5 item 7: the harness override (see -forceUnicodeInputUnsupported's own
         * doc comment in CRSession.h) -- makes the degradation path reachable without a
         * Windows host reconfigured to drop INPUT_FLAG_UNICODE. WLog_INFO, not WLog_WARN:
         * this is a caller-requested configuration, not a fault, and it is deliberately
         * logged even when the server independently agrees (unsupported anyway), so a log
         * reader can always tell an observed degradation apart from a manufactured one. */
        WLog_INFO(TAG, "UnicodeInput: forced unsupported by harness override (server negotiated: %s)",
                  unicodeInput ? "supported" : "unsupported");
        unicodeInput = NO;
    }
    session.unicodeInputSupported = unicodeInput;

    while (!freerdp_shall_disconnect_context(instance->context))
    {
        @autoreleasepool /* M4: one inner pool per loop iteration, not one for the whole
                           * thread's lifetime -- autoreleased objects from a single
                           * iteration (NSString/NSError construction, etc.) get drained
                           * promptly instead of accumulating for the whole connection's
                           * duration on a thread with no runloop of its own to do it. */
        {
            HANDLE handles[MAXIMUM_WAIT_OBJECTS] = {0};
            DWORD nCount = freerdp_get_event_handles(instance->context, handles, ARRAYSIZE(handles) - 1);
            if (nCount == 0)
                break;
            handles[nCount++] = session->_outboundWakeupEvent;

            DWORD status = WaitForMultipleObjects(nCount, handles, FALSE, 200);
            if (status == WAIT_FAILED)
                break;

            /* H2: Reset before drain, unconditionally, every iteration -- not "only if
             * this handle was the one that woke us". WinPR's POSIX event backend on this
             * platform doesn't actually implement auto-reset at all
             * (winpr/libwinpr/synch/event.c, CreateEventA, logs "auto-reset events not yet
             * implemented" and creates a plain event regardless of bManualReset; confirmed
             * live by that exact warning appearing when this event used to be created
             * auto-reset), so _outboundWakeupEvent is now created manual-reset
             * (CreateEvent(..., TRUE, ...) in -start) and this call is what actually clears
             * it. Ordering is the entire race-freedom argument: crdpq_outbound_post
             * (crdpq_outbound.c) always calls SetEvent strictly *after* the item is already
             * enqueued under its internal lock, and this Reset always happens strictly
             * *before* the drain call below that authoritatively empties the queue. Given
             * that ordering, there is no interleaving of a concurrent post() against this
             * Reset+drain pair that can leave an enqueued item both undrained *and*
             * unsignaled: either the post's enqueue+Set happens entirely before this
             * Reset (drain still picks the item up, and this Reset simply clears a flag
             * for work about to be re-collected anyway), or it happens concurrently with
             * or after this Reset but strictly before the drain call actually runs
             * (drain's own internal lock serializes with post's, so the item is fully
             * visible to this drain either way), or it happens strictly after this
             * iteration's drain call returns (in which case the Set that follows makes
             * the *next* WaitForMultipleObjects return immediately rather than sitting
             * out the 200ms timeout -- a spurious-looking but harmless extra wakeup, not
             * a lost one). */
            ResetEvent(session->_outboundWakeupEvent);

            /* Drain outbound at the top of every iteration, unconditionally -- regardless
             * of which handle (if any) actually signaled. A spurious/coincidental wakeup
             * still opportunistically drains real outbound work, which is harmless and
             * correct. vctx is the CRBridgeContext itself (M2) -- see
             * crb_outbound_visitor's own comment for why a cached RailClientContext* was
             * wrong. */
            crdpq_outbound_drain(session->_outboundQueue, crb_outbound_visitor, (void *)instance->context);

            if (status != WAIT_TIMEOUT)
            {
                if (!freerdp_check_event_handles(instance->context))
                {
                    if (freerdp_get_last_error(instance->context) == FREERDP_ERROR_SUCCESS)
                        break; /* clean shutdown request (freerdp_abort_connect_context) */
                    break;     /* protocol/transport error */
                }
            }
        }
    }

    freerdp_disconnect(instance);

    /* ADR-0017 §4 A2 (gate r1 B-1): the DVC bring-up -- and therefore the decode-path check --
     * happens AFTER freerdp_connect returned TRUE, so a refusal exits the loop above through
     * the "clean shutdown" branch with FREERDP_ERROR_SUCCESS. Publish the refusal here, before
     * the DISCONNECTED sentinel, so the App's drain sees -lastConnectError set and re-enables
     * Connect with the reason instead of reading a silent disconnect. */
    if (bridge->decodePathRefused)
        session.lastConnectError = crb_decode_path_refusal_error(bridge);

    CrdpEvent ev;
    memset(&ev, 0, sizeof(ev));
    ev.type = CRDPQ_EVENT_DISCONNECTED;
    crdpq_post(session->_controlQueue, &ev);

    return NULL;
}

/* ==================================================================================== *
 * OpenSSL legacy-provider startup self-check.
 *
 * Real-host NLA/CredSSP authentication depends on MD4 (classic NTLM's NT-hash step,
 * which NTLMv2 responses still depend on), which lives in OpenSSL's legacy provider
 * (WinPR's winpr_openssl_initialize loads it specifically "needed for MD4" --
 * winpr/libwinpr/utils/ssl.c). Scripts/build-openssl.sh now builds that provider directly
 * into libcrypto (`no-module`, per providers/build.info's STATIC_LEGACY branch) rather
 * than as a separately loadable module, specifically so this can never again fail the way
 * it did during W4a's root-cause hunt: a placeholder-build-prefix relocation (an earlier,
 * legitimate W1 fix to keep $HOME out of shipped-binary constants) left the dynamic
 * module's MODULESDIR pointing nowhere, and OSSL_PROVIDER_load(NULL, "legacy") silently
 * found nothing -- manifesting many steps downstream as NLA failing with
 * SEC_E_NO_CREDENTIALS, a symptom with no obvious link back to its actual cause.
 *
 * This check exists so that IF a future build regresses (someone drops `no-module` from
 * build-openssl.sh, or links a differently-built OpenSSL), the failure is loud and
 * immediate -- rejected before ever attempting a real connection, with a message that
 * names the actual root cause -- rather than a real-host connection silently failing deep
 * inside CredSSP with an error code that gives no hint why. */
static BOOL crb_openssl_legacy_provider_available(void)
{
    if (OSSL_PROVIDER_available(NULL, "legacy"))
        return TRUE;
    /* Not loaded yet -- try loading it explicitly, mirroring what
     * winpr_openssl_initialize does internally. With `no-module`, this resolves the
     * built-in provider from an in-process table and never touches the filesystem. */
    OSSL_PROVIDER *p = OSSL_PROVIDER_load(NULL, "legacy");
    return p != NULL;
}

/* ==================================================================================== *
 * CRSession
 * ==================================================================================== */

/* ---- UI slice ③ (ADR-0024 D-8): the process log callback ------------------------------------
 * The App's root WinPR logger uses a CALLBACK appender (pinProcessLogConfiguration) whose text
 * callback keeps the stdout channel byte-for-byte and copies each line into the App's diagnostics
 * ring buffer through a sink block. Window-smoke and bridge-smoke never call
 * pinProcessLogConfiguration, so their WinPR logging stays on WinPR's own CONSOLE default. */

static os_unfair_lock g_crbLogSinkLock = OS_UNFAIR_LOCK_INIT;
static CRProcessLogLineSink g_crbLogSink = nil;

/* The logger name ([%mn]) out of a prefix in WinPR's default layout,
 * "[%hr:%mi:%se:%ml] [%pid:%tid] [%lv][%mn] - [%fn]...: " (Layout.c; WLOG_PREFIX is unset before
 * the root logger exists): the text between the '[' that opens the last bracket before " - [" and
 * that "] - [". Empty when the prefix has no such shape. */
static void crb_wlog_tag_from_prefix(const char *prefix, char *out, size_t outSize)
{
    out[0] = '\0';
    if (!prefix)
        return;
    const char *separator = strstr(prefix, "] - [");
    if (!separator)
        return;
    const char *open = separator;
    while (open > prefix && *(open - 1) != '[')
        open--;
    if (open == prefix)
        return;
    size_t length = (size_t)(separator - open);
    if (length >= outSize)
        length = outSize - 1;
    memcpy(out, open, length);
    out[length] = '\0';
}

static NSString *crb_log_string(const char *text)
{
    if (!text)
        return @"";
    NSString *string = [[NSString alloc] initWithBytes:text length:strlen(text) encoding:NSUTF8StringEncoding];
    return string ?: @"<undecodable>";
}

static BOOL crb_wlog_text_message(const wLogMessage *msg)
{
    if (!msg)
        return FALSE;
    const char *prefix = msg->PrefixString ? msg->PrefixString : "";
    if (msg->Level == WLOG_OFF)
        return TRUE;
    /* 1. stdout / stderr, as ConsoleAppender.c writes with its default stream: TRACE / DEBUG /
     *    INFO to stdout, everything else to stderr, prefix then text then a newline. */
    FILE *fp = (msg->Level <= WLOG_INFO) ? stdout : stderr;
    (void)fprintf(fp, "%s%s\n", prefix, msg->TextString);

    /* 2. The App's sink, if one is attached. */
    CRProcessLogLineSink sink = nil;
    os_unfair_lock_lock(&g_crbLogSinkLock);
    sink = g_crbLogSink;
    os_unfair_lock_unlock(&g_crbLogSinkLock);
    if (sink) {
        @autoreleasepool {
            char tag[256];
            crb_wlog_tag_from_prefix(prefix, tag, sizeof(tag));
            sink((NSInteger)msg->Level, crb_log_string(tag), crb_log_string(msg->TextString));
        }
    }
    return TRUE;
}

/* Data, image and packet messages: dropped. (The CONSOLE appender writes them to files under a
 * temporary directory; none of them was ever part of the stdout channel.) */
static BOOL crb_wlog_drop_message(const wLogMessage *msg)
{
    (void)msg;
    return TRUE;
}

/* Gives `log` a CALLBACK appender with the callbacks above. If the callbacks cannot be installed,
 * `log` goes back to a CONSOLE appender (an unconfigured CALLBACK appender would swallow every
 * line, the stdout channel included) and this returns FALSE. */
static BOOL crb_attach_process_log_callbacks(wLog *log)
{
    if (!WLog_SetLogAppenderType(log, WLOG_APPENDER_CALLBACK))
        return FALSE;
    wLogCallbacks callbacks = { 0 };
    callbacks.data = crb_wlog_drop_message;
    callbacks.image = crb_wlog_drop_message;
    callbacks.message = crb_wlog_text_message;
    callbacks.package = crb_wlog_drop_message;
    wLogAppender *appender = WLog_GetLogAppender(log);
    if (!appender || !WLog_ConfigureAppender(appender, "callbacks", &callbacks)) {
        (void)WLog_SetLogAppenderType(log, WLOG_APPENDER_CONSOLE);
        return FALSE;
    }
    return TRUE;
}

@implementation CRSession

+ (BOOL)keyWitnessEnabled
{
    return g_crbKeyWitnessEnabled;
}

+ (void)setKeyWitnessEnabled:(BOOL)keyWitnessEnabled
{
    g_crbKeyWitnessEnabled = keyWitnessEnabled;
}

+ (void)logFreeRDPVersion
{
    const char *version = freerdp_get_version_string();
    NSLog(@"Macdows: linked against FreeRDP %s", version ? version : "(null)");
}

+ (BOOL)pinProcessLogConfiguration
{
    /* ADR-0024 D-8 (F-3). WinPR's root logger reads these when it is first created
     * (wlog.c WLog_InitializeRoot / WLog_New / WLog_ParseFilters and the file / UDP / journald
     * appenders); removing them first means that creation sees the defaults. The values are
     * never read here. */
    static const char *const ignored[] = {
        "WLOG_APPENDER", "WLOG_LEVEL", "WLOG_FILTER", "WLOG_PREFIX",
        "WLOG_FILEAPPENDER_OUTPUT_FILE_PATH", "WLOG_FILEAPPENDER_OUTPUT_FILE_NAME",
        "WLOG_UDP_TARGET", "WLOG_JOURNALD_ID",
    };
    for (size_t i = 0; i < sizeof(ignored) / sizeof(ignored[0]); i++)
        unsetenv(ignored[i]);
    wLog *root = WLog_GetRoot();
    if (!root)
        return NO;
    /* Then the API, so the configuration does not rest on the environment being clean: the
     * CALLBACK appender (UI slice ③), whose text callback first writes every line to stdout /
     * stderr exactly as the CONSOLE appender's default stream does -- so the stdout channel the
     * bridge's INFO judgement lines use stays exactly as it was -- and then hands it to the App's
     * diagnostics sink; and WinPR's own default INFO level. */
    if (!crb_attach_process_log_callbacks(root))
        return NO;
    if (!WLog_SetLogLevel(root, WLOG_INFO))
        return NO;
    return YES;
}

+ (void)setProcessLogLineSink:(nullable CRProcessLogLineSink)sink
{
    CRProcessLogLineSink copied = [sink copy];
    os_unfair_lock_lock(&g_crbLogSinkLock);
    g_crbLogSink = copied;
    os_unfair_lock_unlock(&g_crbLogSinkLock);
}

+ (BOOL)attachProcessLogCallbacksToLoggerNamed:(NSString *)name
{
    wLog *log = WLog_Get(name.UTF8String);
    if (!log)
        return NO;
    return crb_attach_process_log_callbacks(log);
}

+ (nullable NSString *)sha256FingerprintOfCertificatePEM:(NSData *)pem
{
    CRCertificateRejection *rejection = nil;
    (void)crb_certificate_verdict((const BYTE *)pem.bytes, pem.length, 0, nil, &rejection);
    return rejection.sha256Fingerprint;
}

+ (int)certificateVerdictForPEM:(NSData *)pem
                          flags:(uint32_t)flags
            acceptedFingerprint:(nullable NSString *)accepted
                      rejection:(CRCertificateRejection *_Nullable *_Nullable)rejection
{
    CRCertificateRejection *found = nil;
    const int verdict = crb_certificate_verdict((const BYTE *)pem.bytes, pem.length, flags, accepted, &found);
    if (rejection)
        *rejection = found;
    return verdict;
}

/* F-ja-4 m-3: CRSession.h's contract, in full. No emptiness check on purpose -- crb_pre_connect's
 * TS_RECTANGLE_16 check owns that, for clamped and unclamped values alike. The all-zero "send
 * nothing" needs no branch of its own: every edge only ever moves DOWN to the desktop, so zero
 * stays zero and `changed` stays NO. */
+ (CRWorkAreaClamp)clampWorkAreaLeft:(uint32_t)left
                                 top:(uint32_t)top
                               right:(uint32_t)right
                              bottom:(uint32_t)bottom
                      toDesktopWidth:(uint32_t)width
                              height:(uint32_t)height
{
    CRWorkAreaClamp out = {left, top, right, bottom, NO};
    if (width == 0 || height == 0)
        return out;
    out.left = left < width ? left : width;
    out.top = top < height ? top : height;
    out.right = right < width ? right : width;
    out.bottom = bottom < height ? bottom : height;
    out.changed = (out.left != left || out.top != top || out.right != right || out.bottom != bottom) ? YES : NO;
    return out;
}

/* adr/0026 L1 offline tests: CRSession.h's contract. The seeds and both replays go through the
 * same two public add functions FreeRDP's default channel loading uses, with its exact argument
 * vectors (cmdline.c freerdp_client_load_addins: step 1 `{rdpsnd}` dynamic, the rdpdr step's
 * `{rdpsnd, sys:fake}` static and dynamic, step 3 `{rdpsnd}` static). ReplayUpstreamAdds makes
 * those four calls whatever the settings say. ReplayUpstreamLoad makes them only under
 * load_addins' own conditions and in its order, with what lies between them that bears on rdpsnd:
 * step 2 (an rdpsnd entry in either collection sets DeviceRedirection and AudioPlayback TRUE) and
 * the RDP8 features' rule (NetworkAutoDetect, SupportHeartbeatPdu or SupportMultitransport set
 * DeviceRedirection TRUE), which decides whether the rdpdr step runs. The drive, printer, port and
 * smart-card rules that can also set DeviceRedirection are not modelled: the RDP8 settings are on
 * in a fresh client settings object, so DeviceRedirection is TRUE before the rdpdr step whatever
 * those rules would add. The one-channel seed is the On entry with its last argument changed,
 * built from crb_rdpsnd_playback_args so that it keeps following them. */
+ (nullable CRAudioPlaybackSettingsProbe *)audioPlaybackSettingsProbeForMode:(CRAudioPlaybackMode)mode
                                                                       setup:(CRAudioPlaybackProbeSetup)setup
{
    static const char *const bare[] = {RDPSND_CHANNEL_NAME};
    static const char *const fake[] = {RDPSND_CHANNEL_NAME, "sys:fake"};
    const char *oneChannel[ARRAYSIZE(crb_rdpsnd_playback_args)];
    for (size_t index = 0; index < ARRAYSIZE(crb_rdpsnd_playback_args); index++)
        oneChannel[index] = crb_rdpsnd_playback_args[index];
    oneChannel[ARRAYSIZE(oneChannel) - 1] = "channel:1";
    rdpSettings *settings = freerdp_settings_new(0);
    if (!settings)
        return nil;
    CRAudioPlaybackSettingsProbe *probe = nil;
    BOOL seeded = YES;
    if (setup & CRAudioPlaybackProbeSetupSeedAudioFlags)
        seeded = freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, TRUE) &&
                 freerdp_settings_set_bool(settings, FreeRDP_AudioCapture, TRUE) &&
                 freerdp_settings_set_bool(settings, FreeRDP_RemoteConsoleAudio, TRUE);
    if (seeded && (setup & CRAudioPlaybackProbeSetupSeedFakeRdpsnd))
        seeded = freerdp_client_add_static_channel(settings, ARRAYSIZE(fake), fake) &&
                 freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(fake), fake);
    if (seeded && (setup & CRAudioPlaybackProbeSetupSeedOneChannelRdpsnd))
        seeded = freerdp_client_add_static_channel(settings, ARRAYSIZE(oneChannel), oneChannel) &&
                 freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(oneChannel), oneChannel);
    if (seeded)
    {
        const BOOL applied = crb_apply_audio_playback_mode(settings, mode);
        BOOL replayed = YES;
        if (setup & CRAudioPlaybackProbeSetupReplayUpstreamAdds)
            replayed = freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(bare), bare) &&
                       freerdp_client_add_static_channel(settings, ARRAYSIZE(fake), fake) &&
                       freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(fake), fake) &&
                       freerdp_client_add_static_channel(settings, ARRAYSIZE(bare), bare);
        if (replayed && (setup & CRAudioPlaybackProbeSetupReplayUpstreamLoad))
        {
            if (freerdp_settings_get_bool(settings, FreeRDP_AudioPlayback))
                replayed = freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(bare), bare);
            if (replayed && (freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME) ||
                             freerdp_dynamic_channel_collection_find(settings, RDPSND_CHANNEL_NAME)))
                replayed = freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, TRUE) &&
                           freerdp_settings_set_bool(settings, FreeRDP_AudioPlayback, TRUE);
            if (replayed && (freerdp_settings_get_bool(settings, FreeRDP_NetworkAutoDetect) ||
                             freerdp_settings_get_bool(settings, FreeRDP_SupportHeartbeatPdu) ||
                             freerdp_settings_get_bool(settings, FreeRDP_SupportMultitransport)))
                replayed = freerdp_settings_set_bool(settings, FreeRDP_DeviceRedirection, TRUE);
            if (replayed && freerdp_settings_get_bool(settings, FreeRDP_DeviceRedirection) &&
                !freerdp_static_channel_collection_find(settings, RDPSND_CHANNEL_NAME) &&
                !freerdp_dynamic_channel_collection_find(settings, RDPSND_CHANNEL_NAME))
                replayed = freerdp_client_add_static_channel(settings, ARRAYSIZE(fake), fake) &&
                           freerdp_client_add_dynamic_channel(settings, ARRAYSIZE(fake), fake);
            if (replayed && freerdp_settings_get_bool(settings, FreeRDP_AudioPlayback))
                replayed = freerdp_client_add_static_channel(settings, ARRAYSIZE(bare), bare);
        }
        if (replayed)
            probe = [[CRAudioPlaybackSettingsProbe alloc] initWithApplied:applied settings:settings];
    }
    freerdp_settings_free(settings);
    return probe;
}

+ (BOOL)rdpsndPlaybackBackendIsLinked:(NSString *)subsystem dynamic:(BOOL)dynamic
{
    return crb_rdpsnd_backend_linked(subsystem.UTF8String, dynamic);
}

/* adr/0026 lane L3: runs the connect path's clipboard step (crclip_apply_mode, the very function
 * crb_pre_connect calls) on a settings object of its own. The replay is FreeRDP's step 3 of
 * freerdp_client_load_addins for cliprdr (cmdline.c): when RedirectClipboard is TRUE, {cliprdr} is
 * added to the static collection through the add function, which keeps a same-name entry. */
+ (nullable CRClipboardSettingsProbe *)clipboardSettingsProbeForMode:(CRClipboardMode)mode
                                                               setup:(CRClipboardProbeSetup)setup
{
    static const char *const cliprdrEntry[] = {CLIPRDR_SVC_CHANNEL_NAME};
    rdpSettings *settings = freerdp_settings_new(0);
    if (!settings)
        return nil;
    CRClipboardSettingsProbe *probe = nil;
    BOOL seeded = YES;
    if (setup & CRClipboardProbeSetupSeedClipboardSettings)
        seeded = freerdp_settings_set_bool(settings, FreeRDP_RedirectClipboard, FALSE) &&
                 freerdp_settings_set_uint32(settings, FreeRDP_ClipboardFeatureMask,
                                             CLIPRDR_FLAG_LOCAL_TO_REMOTE_FILES | CLIPRDR_FLAG_REMOTE_TO_LOCAL_FILES);
    if (seeded && (setup & CRClipboardProbeSetupSeedCliprdrEntry))
        seeded = freerdp_client_add_static_channel(settings, ARRAYSIZE(cliprdrEntry), cliprdrEntry);
    if (seeded)
    {
        const BOOL applied = crclip_apply_mode(settings, (uint32_t)mode);
        BOOL replayed = YES;
        if (applied && (setup & CRClipboardProbeSetupReplayUpstreamLoad) &&
            freerdp_settings_get_bool(settings, FreeRDP_RedirectClipboard))
            replayed = freerdp_client_add_static_channel(settings, ARRAYSIZE(cliprdrEntry), cliprdrEntry);
        if (replayed)
            probe = [[CRClipboardSettingsProbe alloc] initWithApplied:applied mode:mode settings:settings];
    }
    freerdp_settings_free(settings);
    return probe;
}

/* ADR-0024 D-2: FreeRDP takes the password as a NUL-terminated string and keeps its own copy
 * (zeroed by winpr_zfree when the settings are freed). The terminated scratch copy made here is
 * overwritten before it is freed, so the chain's bytes stay in exactly one buffer of this class. */
static BOOL crb_apply_password(rdpSettings *settings, NSData *bytes)
{
    const size_t length = bytes.length;
    char *scratch = (char *)calloc(length + 1, 1);
    if (!scratch)
        return FALSE;
    if (length > 0)
        memcpy(scratch, bytes.bytes, length);
    const BOOL ok = freerdp_settings_set_string(settings, FreeRDP_Password, scratch);
    memset_s(scratch, length + 1, 0, length + 1);
    free(scratch);
    return ok;
}

/* W4c review: push-style drain notification -- passed as crdpq_control_t's own
 * schedule_drain callback below, so it fires (coalesced, "at most once per drain cycle")
 * whenever a new control-lane event is posted, from whatever thread posted it (T_rdp, for
 * every real production caller of crdpq_post in this file). Always hops to the main queue
 * before touching -onEventsAvailable so callers of that property never have to think about
 * which thread this fires from -- exactly "hook schedule_drain to a dispatch_async(main)
 * initialization path", per this review round's own wording. `ctx` is `self`, bridged
 * without a retain: _controlQueue is created once in -init and destroyed only in -dealloc
 * (see the ivar's own comment), so its lifetime is a strict subset of self's -- this
 * callback can never fire with a dangling `ctx`. */
static void crb_schedule_drain(void *ctx)
{
    CRSession *session = (__bridge CRSession *)ctx;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (session.onEventsAvailable)
        {
            session.onEventsAvailable();
        }
    });
}

- (instancetype)initWithHost:(NSString *)host
                         user:(NSString *)user
                passwordBytes:(NSData *)passwordBytes
                      program:(NSString *)program
{
    self = [super init];
    if (self)
    {
        _host = [host copy];
        _user = [user copy];
        _passwordBytes = [NSMutableData dataWithData:passwordBytes];
        _program = [program copy];
        _state = CRSessionStateIdle;
        atomic_init(&_staleEventsDiscardedCount, 0ULL);
        atomic_init(&_unknownEventCount, 0ULL);
        atomic_init(&_outboundDroppedNoRailCount, 0ULL);
        atomic_init(&_reconnectAttemptCount, 0ULL);

        /* Persists across every reconnect this instance ever does -- adr/0005 §3/§4: the
         * generation counter this queue owns internally is the one and only thing a
         * reconnect bumps, never reset by recreating this queue. */
        _controlQueue = crdpq_control_create(crb_schedule_drain, (__bridge void *)self);
        /* W4b: also created once, persisting across reconnects -- see this class's ivar
         * block comment for why that's correct despite _surfaceSlots owning real
         * per-connection resources (crsurface_table_clear in -shutdownAndWait is what
         * actually tears those down each disconnect; the table object itself lives on). */
        _framesQueue = crdpq_frames_create(NULL, NULL);
        _surfaceSlots = crsurface_table_create();
        /* adr/0013 §1: same lifecycle as _surfaceSlots one line up -- created once here,
         * cleared (not destroyed) by -shutdownAndWait, destroyed in -dealloc. */
        _iconStore = crdpq_icon_store_create();
        /* ADR-0018 §5.2 ②: created with the session and never reset -- see the ivar's own
         * comment. A NULL here (allocation failure) costs the diagnostic and nothing else;
         * every crgfx_counters entry point tolerates it. */
        _gfxFrameCounters = crgfx_counters_create();
        /* ADR-0018 §5.2 ②b, MEASUREMENT ONLY: route the surface table's slot teardowns into the
         * counters above, so `erased` can be read per surface id. Installed AFTER both tables
         * exist and never removed -- and -dealloc destroys _surfaceSlots (whose own destroy runs a
         * final clear, which fires this observer) BEFORE _gfxFrameCounters, so the callback can
         * never outlive the table it writes to. The callback takes the counter table's own lock
         * while the surface table's is held; nothing ever takes them in the other order (see
         * CRSurfaceSlots.h's threading note). */
        crsurface_table_set_erase_observer(_surfaceSlots, (void *)_gfxFrameCounters, crb_note_slot_erased);
        /* adr/0026 lane L3: the clipboard counters (never reset); the byte store waits for -start
         * and a clipboardByteLimit (see the ivar's comment). */
        _clipCounters = crclip_counters_create();
    }
    return self;
}

- (void)dealloc
{
    /* L4: calling an instance method (which blocks, joins a thread, and mutates ivars)
     * from -dealloc is unusual enough to deserve an explicit safety argument rather than
     * just doing it. It's safe here specifically because: `self` is still a fully valid,
     * non-deallocated object for the entire duration of -dealloc's own body (ARC only
     * finishes tearing the object down *after* -dealloc returns) -- calling ordinary
     * instance methods on it, reading/writing its own ivars/properties, is unremarkable.
     * -shutdownAndWait doesn't retain `self` anywhere that would outlive this call (no
     * escaping block captures it strongly, no new strong reference gets stored anywhere),
     * so it can't resurrect an object mid-deallocation. The only real risk with a
     * dealloc-time method call is doing something that expects other parts of the object
     * graph (delegates, KVO observers, etc.) to still be wired up; -shutdownAndWait
     * touches only this instance's own C-level resources (crdpq_outbound_t, the WinPR
     * event handle, the FreeRDP context, the T_rdp pthread), none of which depend on
     * anything outside this object still being alive. */
    if (_state != CRSessionStateIdle)
    {
        [self shutdownAndWait];
        NSAssert(_state == CRSessionStateIdle, @"shutdownAndWait must always leave _state == Idle");
    }
    /* ADR-0024 D-2: the chain's password ends with this instance. */
    if (_passwordBytes.length > 0)
        memset_s(_passwordBytes.mutableBytes, _passwordBytes.length, 0, _passwordBytes.length);
    _passwordBytes = nil;
    if (_controlQueue)
    {
        crdpq_control_destroy(_controlQueue);
        _controlQueue = NULL;
    }
    if (_surfaceSlots)
    {
        /* crsurface_table_destroy itself calls crsurface_table_clear first (see
         * CRSurfaceSlots.mm), so this correctly frees every buffer not currently leased
         * out even if -shutdownAndWait's own clear (above, via -shutdownAndWait having
         * already run) somehow didn't run first -- defensive, not required by any correct
         * call sequence, since -shutdownAndWait is guaranteed to have already run above. */
        crsurface_table_destroy(_surfaceSlots);
        _surfaceSlots = NULL;
    }
    if (_iconStore)
    {
        /* adr/0013 §1: unlike _surfaceSlots above, this store owns nothing that can outlive
         * it (no leases, no IOSurface refcounts) -- the pixels are plain bytes inside the
         * one allocation, and every consumer copy was already made under the store's lock
         * at drain time. Destroying it is unconditionally safe here. */
        crdpq_icon_store_destroy(_iconStore);
        _iconStore = NULL;
    }
    if (_framesQueue)
    {
        crdpq_frames_destroy(_framesQueue);
        _framesQueue = NULL;
    }
    if (_gfxFrameCounters)
    {
        /* Plain counters -- no leases, no buffers, nothing that can outlive the table (the
         * same argument -dealloc already makes for _iconStore). Destroyed only here, which is
         * what makes "never reset for this instance's lifetime" true. */
        crgfx_counters_destroy(_gfxFrameCounters);
        _gfxFrameCounters = NULL;
    }
    /* adr/0026 lane L3: no thread is left that could reach either (the shutdown above joined
     * T_rdp, and with it the channel threads); the store wipes every block it still holds. */
    crdpq_clip_store_destroy(_clipStore);
    _clipStore = NULL;
    crclip_counters_destroy(_clipCounters);
    _clipCounters = NULL;
}

- (void)start
{
    if (_state != CRSessionStateIdle)
    {
        NSLog(@"Macdows: -start called while not idle (state=%ld) -- ignored", (long)_state);
        return;
    }
    self.lastConnectError = nil;
    /* ADR-0024 D-4: per attempt, exactly like -lastConnectError. */
    self.lastCertificateRejection = nil;
    /* adr/0011 §2: reset before every fresh attempt, same reasoning as -lastConnectError
     * above -- a caller must never see a prior connection generation's answer. */
    self.unicodeInputSupported = NO;
    /* adr/0019 §2 lane B: both are per-CONNECTION, for the same reason as the two lines
     * above, and this is the one place a new connection begins. Deliberately BELOW the
     * not-idle gate: a -start that was ignored must not clear the state of the connection
     * that is actually live. */
    _teardownInitiated = NO;
    _disconnectSentinelSeen = NO;
    _state = CRSessionStateConnecting;

    if (!crb_openssl_legacy_provider_available())
    {
        self.lastConnectError = [NSError
            errorWithDomain:@"Macdows.CRSession"
                       code:-4
                   userInfo:@{
                       NSLocalizedDescriptionKey :
                           @"OpenSSL legacy provider unavailable (no MD4 -> NTLM/NLA authentication "
                           @"cannot work). Root cause is almost certainly Scripts/build-openssl.sh's "
                           @"OpenSSL Configure invocation losing its `no-module` flag, or a stale/"
                           @".build/deps/prefix built before that flag existed -- rebuild OpenSSL "
                           @"with `bash Scripts/build-openssl.sh --force` and then FreeRDP, and "
                           @"confirm .build/deps/prefix/lib/libcrypto.a contains legacy_md4.o "
                           @"before retrying."
                   }];
        _state = CRSessionStateIdle;
        return; /* nothing allocated yet at this point -- nothing to clean up */
    }

    /* M1: every early-return below this point goes through `cleanup` so the outbound
     * queue/wakeup event (already created) and the FreeRDP context (once it exists)
     * always get torn down uniformly, regardless of which of the four failure points is
     * hit -- previously each of the four paths repeated (and, in three of the four
     * cases, forgot part of) this teardown by hand, leaking `_outboundQueue`/
     * `_outboundWakeupEvent` on every one of them. All locals `cleanup` might touch are
     * declared here, before any `goto`, since they're all plain C/POD types (a goto
     * skipping a declaration with non-trivial/ARC-managed initialization would be a
     * compile error; none of these are that). */
    rdpContext *context = NULL;
    CRBThreadArgs *args = NULL;

    /* adr/0026 lane L3: the clipboard byte store, from the caller's limit (the Swift layer's S6
     * constant), brought in line with it here on T_main while no thread of any connection exists
     * (crclip_store_for_limit, which Tools/cliprdr-check drives): recreated only when the limit
     * changed, destroyed when it is 0 or past SIZE_MAX / 2. A store left by an earlier connection
     * was cleared by its -shutdownAndWait, and an event of that connection is refused by the
     * generation checks of the clipboard methods below before it could name a key of the new
     * store. No store (no limit, or a failed creation) and a directed clipboard mode refuse the
     * connection in the pre-connect step. */
    _clipStoreLimit = crclip_store_for_limit(&_clipStore, _clipStoreLimit, self.clipboardByteLimit);

    _outboundWakeupEvent = CreateEvent(NULL, TRUE, FALSE, NULL); /* manual-reset -- see H2's
     * extensive comment on crb_rdp_thread_main's ResetEvent call for why. */
    _outboundQueue = crdpq_outbound_create(crb_outbound_wakeup, (void *)_outboundWakeupEvent);

    RDP_CLIENT_ENTRY_POINTS entryPoints;
    memset(&entryPoints, 0, sizeof(entryPoints));
    entryPoints.Size = sizeof(RDP_CLIENT_ENTRY_POINTS_V1);
    entryPoints.Version = RDP_CLIENT_INTERFACE_VERSION;
    entryPoints.GlobalInit = crb_global_init;
    entryPoints.GlobalUninit = crb_global_uninit;
    entryPoints.ContextSize = sizeof(CRBridgeContext);
    entryPoints.ClientNew = crb_client_new;
    entryPoints.ClientFree = crb_client_free;
    entryPoints.ClientStart = crb_client_start;
    entryPoints.ClientStop = crb_client_stop;

    context = freerdp_client_context_new(&entryPoints);
    if (!context)
    {
        self.lastConnectError = [NSError errorWithDomain:@"Macdows.CRSession"
                                                      code:-1
                                                  userInfo:@{
                                                      NSLocalizedDescriptionKey : @"freerdp_client_context_new failed"
                                                  }];
        goto cleanup;
    }

    ((CRBridgeContext *)context)->bridgeSelf = (__bridge void *)self;
    /* adr/0021 lane LC-2, witness X-C's counter: the per-connection initialisation point. */
    ((CRBridgeContext *)context)->arcCompletedStartCmdSends = 0;
    /* adr/0021 lane CA-2, the key witness: the switch copied in once, the sequence reset, per
     * connection. */
    ((CRBridgeContext *)context)->keyWitness = g_crbKeyWitnessEnabled;
    ((CRBridgeContext *)context)->keyWitnessSeq = 0;
    _instance = context->instance;

    /* Set directly here, before freerdp_client_start -- NOT inside PreConnect. Mirrors
     * Tools/rail-probe/rail-probe.c's main(), the wiring reference for this file. */
    if (!freerdp_settings_set_string(context->settings, FreeRDP_ServerHostname, self.host.UTF8String) ||
        !freerdp_settings_set_string(context->settings, FreeRDP_Username, self.user.UTF8String) ||
        !crb_apply_password(context->settings, _passwordBytes) ||
        (_port > 0 && !freerdp_settings_set_uint32(context->settings, FreeRDP_ServerPort, _port)))
    {
        self.lastConnectError = [NSError errorWithDomain:@"Macdows.CRSession"
                                                      code:-3
                                                  userInfo:@{
                                                      NSLocalizedDescriptionKey : @"failed to apply host/user/password settings"
                                                  }];
        goto cleanup;
    }

    if (freerdp_client_start(context) != 0)
    {
        self.lastConnectError = [NSError errorWithDomain:@"Macdows.CRSession"
                                                      code:-2
                                                  userInfo:@{NSLocalizedDescriptionKey : @"freerdp_client_start failed"}];
        goto cleanup;
    }

    /* T_rdp does the actual freerdp_connect (blocking on its own thread, never the
     * caller's) plus the whole post-connect event loop -- -start itself returns as soon
     * as the thread is spawned. Connection progress/failure surfaces asynchronously via
     * drained events and -lastConnectError, per CRSession.h's doc comment. */
    args = (CRBThreadArgs *)malloc(sizeof(CRBThreadArgs));
    args->session = (void *)CFBridgingRetain(self); /* __bridge_retained, paired with the
                                                       * __bridge_transfer release inside
                                                       * crb_rdp_thread_main */
    {
        int rc = pthread_create(&_rdpThread, NULL, crb_rdp_thread_main, args);
        if (rc != 0)
        {
            CFBridgingRelease(args->session);
            free(args);
            self.lastConnectError = [NSError errorWithDomain:@"Macdows.CRSession"
                                                          code:rc
                                                      userInfo:@{NSLocalizedDescriptionKey : @"pthread_create failed"}];
            goto cleanup;
        }
    }
    _rdpThreadJoinable = YES;
    _state = CRSessionStateConnected;
    return;

cleanup:
    if (context)
    {
        /* crb_client_stop/crb_client_start are both no-ops either way, so calling stop
         * here unconditionally (even on a path where start was never reached) is
         * harmless and keeps this one block correct for all three context-bearing
         * failure points instead of needing to track which of them actually reached
         * freerdp_client_start. freerdp_connect itself is never called on any of these
         * paths, so there's nothing to freerdp_disconnect from. */
        freerdp_client_stop(context);
        freerdp_client_context_free(context);
        _instance = NULL;
    }
    if (_outboundQueue)
    {
        crdpq_outbound_destroy(_outboundQueue);
        _outboundQueue = NULL;
    }
    if (_outboundWakeupEvent)
    {
        CloseHandle(_outboundWakeupEvent);
        _outboundWakeupEvent = NULL;
    }
    _state = CRSessionStateIdle;
}

- (BOOL)shutdownAndWait
{
    if (_state == CRSessionStateIdle)
        return YES;
    _state = CRSessionStateDraining;
    /* adr/0019 §2 lane B: from here until the next -start, a drained DISCONNECTED is this
     * side's own doing. Set AFTER the idle early-return above -- an idle no-op tore nothing
     * down, so claiming a teardown is in progress would leave the flag stuck YES with no
     * -start on the way to clear it. */
    _teardownInitiated = YES;

    /* Step 1: reject new outbound, signal T_rdp. */
    if (_outboundQueue)
        crdpq_outbound_seal(_outboundQueue);
    if (_instance && _instance->context)
        freerdp_abort_connect_context(_instance->context);

    /* Step 4 (drain first, matching adr/0005 §4's literal ordering): poll for
     * DISCONNECTED with a bounded timeout -- pthread_join below is the real safety net,
     * this loop only exists to observe the sentinel and report a clean-vs-forced
     * shutdown, since W4a has no RemoteWindow registry to clean up yet. */
    /* adr/0019 §2 lane B: seeded from the per-connection sentinel memory bit rather than
     * from NO. On an UNEXPECTED disconnect the sentinel is posted while the owner's ordinary
     * drain loop is still running, so that drain consumes it and this loop -- which can only
     * see what it drains itself -- would burn its full 100 x 50 ms = 5 s budget on a
     * connection that already ended cleanly, and then report clean=NO. The bit records that
     * the sentinel did arrive on THIS connection (generation-matched, see
     * -drainEventsWithHandler:), which is exactly what this loop is looking for; the
     * clean-vs-forced meaning of the answer is unchanged. */
    __block BOOL sawDisconnected = _disconnectSentinelSeen;
    for (int i = 0; i < 100 && !sawDisconnected; i++)
    {
        [self drainEventsWithHandler:^(CRDPEvent *event) {
          if (event.kind == CRDPEventKindDisconnected)
              sawDisconnected = YES;
        }];
        if (!sawDisconnected)
            usleep(50 * 1000);
    }

    /* Step 5: join, free, bump generation. */
    if (_rdpThreadJoinable)
    {
        pthread_join(_rdpThread, NULL);
        _rdpThreadJoinable = NO;
    }
    if (_instance)
    {
        freerdp_client_context_free(_instance->context);
        _instance = NULL;
    }
    if (_outboundQueue)
    {
        crdpq_outbound_destroy(_outboundQueue);
        _outboundQueue = NULL;
    }
    if (_outboundWakeupEvent)
    {
        CloseHandle(_outboundWakeupEvent);
        _outboundWakeupEvent = NULL;
    }
    /* W4b, adr/0005 §2: "after disconnect the pool stops leasing; destroy once every lease
     * has been returned" -- T_dvc (the only writer
     * into _surfaceSlots) has definitely stopped by this point (pthread_join above already
     * returned), so there is no concurrent crsurface_table_write to race with. This frees
     * every buffer not currently leased out to T_main immediately; a buffer still leased
     * (an outstanding IOSurfaceRef some CALayer might still reference) is released
     * correctly whenever its eventual -recycleSurface: call arrives, exactly as
     * CRSurfaceSlots.h documents -- it does not need to happen before this call, and this
     * call does not block waiting for it. */
    if (_surfaceSlots)
        crsurface_table_clear(_surfaceSlots);
    /* adr/0013 §1: the icon store's session-scoped teardown, alongside _surfaceSlots' own
     * for the same reason -- T_rdp (its only writer) has been joined above, and a tray icon
     * belongs to the connection that announced it. Mirrors TrayStatusController.removeAll()
     * on the Swift side, which the generation rollover triggers independently. The store's
     * overflow counter deliberately survives (see crdpq_icon_store_clear's own contract),
     * matching every other cumulative diagnostic counter on this class. */
    if (_iconStore)
        crdpq_icon_store_clear(_iconStore);
    /* adr/0026 lane L3, the adr/0005 addendum's section 5: the clipboard store's session-scoped
     * teardown, beside the icon store's and before the generation bump. T_rdp and the channel
     * threads are joined; every block still held -- a Windows response nobody took, an answer
     * T_rdp never sent -- is wiped here, and the store generation moves on. */
    if (_clipStore)
        (void)crdpq_clip_store_clear(_clipStore);
    crdpq_generation_bump(_controlQueue);
    _state = CRSessionStateIdle;
    return sawDisconnected;
}

- (BOOL)restartForReconnectPreparing:(NS_NOESCAPE void (^)(void))prepare
{
    /* adr/0005 §4's reconnect, as one named step. The three parts below are the whole
     * method on purpose: their ORDER is the thing this method exists to own. Until now the
     * only reconnect driver in the tree was Tools/window-smoke, which spells the same three
     * out by hand and whose own comment records that reversing the middle two is invisible
     * to every offline test -- a pairing that can only be checked by reading call sites is
     * one that will eventually be got wrong. Here shutdown-before-prepare-before-start is a
     * property of the type, and a caller cannot express any other order.
     *
     * Everything a reconnect has to undo is undone by -shutdownAndWait (it walks all five
     * steps, ending with the single crdpq_generation_bump this file contains) and everything
     * a connection needs is rebuilt by -start; `prepare` is only the window between them, for
     * the per-connection state that lives OUTSIDE this class and therefore cannot be re-taken
     * by either of those two -- the caller's window registry and display-topology freeze. It
     * runs synchronously, on this thread, with the session idle: exactly the pre-connect
     * moment a freshly constructed registry would occupy. */
    uint32_t generationBeforeShutdown = [self currentGeneration];
    BOOL clean = [self shutdownAndWait];
    /* One per reconnect performed, counted here rather than inside -shutdownAndWait so it counts
     * RECONNECTS and not teardowns (-dealloc and applicationWillTerminate shut down without ever
     * reconnecting).
     *
     * Gate r1 I-3: guarded by an ACTUAL generation change rather than counted unconditionally.
     * -shutdownAndWait early-returns without bumping when the session is already idle, so an
     * unconditional increment here would count a reconnect that tore nothing down -- and the
     * header's "moves in lock-step with the generation counter" would be false on exactly that
     * path. Comparing the counter across the call makes the claim true by construction instead of
     * by the caller happening never to do that. The comparison is safe for the wrap case too: a
     * bump changes the value, and `!=` is all this needs. */
    if ([self currentGeneration] != generationBeforeShutdown)
        atomic_fetch_add(&_reconnectAttemptCount, 1ULL);
    if (prepare)
        prepare();
    [self start];
    /* Both halves, per this method's header doc. -start is asynchronous past this point (T_rdp
     * does the connect), so CRSessionStateConnected here means "the thread was spawned", not
     * "the server answered" -- a caller waits for HandshakeFlags, or for -lastConnectError, to
     * learn that. What YES rules out is the two synchronous failures: an unclean shutdown, and
     * a -start that fell straight back to idle. */
    return clean && _state == CRSessionStateConnected;
}

- (NSUInteger)drainEventsWithHandler:(void (^)(CRDPEvent *event))handler
{
    if (!_controlQueue)
        return 0;

    __block NSUInteger delivered = 0;
    __block NSUInteger discarded = 0;
    __block NSUInteger unknown = 0;
    uint32_t expectedGeneration = crdpq_current_generation(_controlQueue);

    typedef struct
    {
        void (^handler)(CRDPEvent *event);
        uint32_t expectedGeneration;
        NSUInteger *delivered;
        NSUInteger *discarded;
        NSUInteger *unknown;
        /* adr/0013 §3: the notify-icon pixel side-store, read (never written) from inside
         * the visitor -- the one piece of session state the C-level translation step needs
         * beyond the drained event itself. */
        crdpq_icon_store_t *iconStore;
        /* ADR-0018 §5.2 ② / gate r1 I-1: the per-surface counter table, so the discard below
         * can be attributed to the surface that lost the frame instead of only to the
         * session-wide -staleEventsDiscardedCount. Read-only from this visitor's point of
         * view -- the table takes its own lock, and this runs on T_main. */
        crgfx_counters_t *gfxCounters;
        /* adr/0019 §2 lane B: the session's sentinel memory bit, written through a pointer
         * because this visitor is a capture-less lambda (it converts to a C function
         * pointer) and so cannot reach `self` any other way. */
        BOOL *disconnectSentinelSeen;
        /* adr/0026 lane L3: where clipboard events go (read once per drain, like `handler`), and
         * what the drain needs to settle a RemoteData entry nobody took (H-5): every OK entry leaves
         * the store during its drain -- taken or discarded by the clipboard handler, or else
         * discarded here and counted. */
        void (^clipboardHandler)(CRClipboardEvent *event);
        crdpq_clip_store_t *clipStore;
        crclip_counters_t *clipCounters;
    } DrainCtx;
    DrainCtx dctx = {handler,          expectedGeneration,  &delivered, &discarded,
                     &unknown,         _iconStore,          _gfxFrameCounters,
                     &_disconnectSentinelSeen, self.clipboardEventHandler, _clipStore, _clipCounters};

    crdpq_drain(
        _controlQueue,
        [](const CrdpEvent *ev, void *vctx) {
          DrainCtx *dctx = (DrainCtx *)vctx;
          if (ev->generation != dctx->expectedGeneration)
          {
              (*dctx->discarded)++;
              /* ADR-0018 §5.2 ②, MEASUREMENT ONLY (gate r1 I-1) -- the LAST exit a published
               * frame can take before anything downstream could see it. adr/0005 §4 discards
               * every event left over from an older connection generation right here, so
               * without this the per-surface record would show a publish and then silence,
               * with no way to tell a frame discarded by a reconnect from one that never
               * arrived. Only FRAME_READY is attributed per surface: it is the only event type
               * whose payload names one. */
              if (ev->type == CRDPQ_EVENT_FRAME_READY)
                  crgfx_counters_note_stale(dctx->gfxCounters, ev->payload.frameReady.surfaceId);
              return;
          }
          /* adr/0019 §2 lane B: remember that this connection's DISCONNECTED sentinel
           * arrived, whoever ends up consuming it. Placed AFTER the generation gate (a
           * previous connection's sentinel says nothing about this one) and BEFORE the
           * handler runs, so the bit is already set if the handler itself decides to tear
           * the session down in response. See -shutdownAndWait step 4 for the consumer. */
          if (ev->type == CRDPQ_EVENT_DISCONNECTED)
              *dctx->disconnectSentinelSeen = YES;
          /* adr/0026 lane L3: the four clipboard kinds go to the clipboard handler, at their FIFO
           * position, never to `handler`. */
          if (ev->type == CRDPQ_EVENT_CLIP_READY || ev->type == CRDPQ_EVENT_CLIP_REMOTE_FORMATS ||
              ev->type == CRDPQ_EVENT_CLIP_REMOTE_DATA || ev->type == CRDPQ_EVENT_CLIP_DATA_REQUEST)
          {
              CRClipboardEvent *clipEvent = [[CRClipboardEvent alloc] initFromEvent:ev];
              if (dctx->clipboardHandler)
                  dctx->clipboardHandler(clipEvent);
              if (!clipEvent.entrySettled)
              {
                  /* Nobody took or discarded this response's bytes: the bridge removes them so they
                   * cannot hold a slot, and counts it. */
                  clipEvent.entrySettled = YES;
                  crclip_settle_unconsumed(dctx->clipStore, dctx->clipCounters, &clipEvent->_ref);
              }
              return;
          }
          CRDPEvent *event = CRDPEventFromCrdpEvent(ev, dctx->iconStore);
          if (!event)
          {
              (*dctx->unknown)++;
              return;
          }
          (*dctx->delivered)++;
          dctx->handler(event);
        },
        &dctx);

    if (discarded > 0)
        atomic_fetch_add(&_staleEventsDiscardedCount, (unsigned long long)discarded);
    if (unknown > 0)
        atomic_fetch_add(&_unknownEventCount, (unsigned long long)unknown);

    return delivered;
}

- (uint32_t)currentGeneration
{
    return _controlQueue ? crdpq_current_generation(_controlQueue) : 0;
}

- (uint64_t)staleEventsDiscardedCount
{
    return atomic_load(&_staleEventsDiscardedCount);
}

- (uint64_t)reconnectAttemptCount
{
    return atomic_load(&_reconnectAttemptCount);
}

- (uint64_t)unknownEventCount
{
    return atomic_load(&_unknownEventCount);
}

- (uint64_t)droppedEventsCount
{
    return _controlQueue ? crdpq_dropped_count(_controlQueue) : 0;
}

- (uint64_t)iconStoreOversizeRefusalCount
{
    return _iconStore ? (uint64_t)crdpq_icon_store_oversize_count(_iconStore) : 0;
}

- (uint64_t)iconStoreOverflowCount
{
    return _iconStore ? (uint64_t)crdpq_icon_store_overflow_count(_iconStore) : 0;
}

- (uint64_t)outboundDroppedNoRailCount
{
    return atomic_load(&_outboundDroppedNoRailCount);
}

- (uint64_t)outboundPostDroppedCount
{
    /* Passthrough, same shape as -droppedEventsCount above for the inbound lane -- the
     * counter lives in the queue itself, this is not a second tally. */
    return _outboundQueue ? (uint64_t)crdpq_outbound_dropped_count(_outboundQueue) : 0;
}

- (uint64_t)outboundSealRejectedCount
{
    /* Passthrough, same shape as -outboundPostDroppedCount above -- the counter lives in
     * the queue itself. Reads 0 once the queue is gone; see the header's caveat. */
    return _outboundQueue ? crdpq_outbound_seal_rejected_count(_outboundQueue) : 0;
}

- (BOOL)gfxSurfaceCounters:(uint32_t)surfaceId
                   updates:(uint64_t *)updates
                     dirty:(uint64_t *)dirty
                    writes:(uint64_t *)writes
                   refused:(uint64_t *)refused
                 publishes:(uint64_t *)publishes
                     stale:(uint64_t *)stale
                    erased:(uint64_t *)erased
{
    /* Passthrough of the session's own counter table (see the header's doc comment for what
     * the seven numbers mean and why "not tracked" is deliberately not zero). One lock, one
     * read of all seven, so a caller can never see two of them from different instants; safe
     * from any thread, including while T_dvc is writing. */
    return crgfx_counters_read(_gfxFrameCounters, surfaceId, updates, dirty, writes, refused, publishes,
                               stale, erased)
               ? YES
               : NO;
}

- (nullable IOSurfaceRef)copyPublishedSurface:(uint32_t)surfaceId reason:(nullable CRPublishedSurfaceMiss *)outReason
{
    /* THE ONE implementation of the frame hand-off. -copyPublishedSurface: is a NULL-reason
     * call to this method (right below), so the production path and the measured path execute
     * the same lease, the same generation comparison and the same release -- a second copy of
     * adr/0005 §4's protocol here would be a second thing to keep correct.
     *
     * MEASUREMENT ONLY, and it is only the OUT-PARAMETER that is new: every `return` below sets
     * `*outReason` and then returns exactly what the previous implementation returned, in the
     * same order, with the same retain count. Nothing in this method branches on the reason. */
    if (outReason)
        *outReason = CRPublishedSurfaceMissNoSlot;

    /* No table at all (before -start's first connect, or after -dealloc tore it down): reported as
     * NoSlot, which is literally true -- there is no slot for any id. */
    if (!_surfaceSlots)
        return NULL;

    uint32_t publishedGeneration = 0;
    CRSurfaceLeaseMiss leaseMiss = CRSurfaceLeaseMissNone;
    IOSurfaceRef surface =
        crsurface_table_lease_published_reason(_surfaceSlots, surfaceId, &publishedGeneration, &leaseMiss);
    if (!surface)
    {
        /* The slot table's own three outcomes, carried through 1:1 rather than collapsed: "the
         * slot is gone", "the slot has never been written" and "you already hold this frame" are
         * three different statements about the session, and the 2026-09-15 trace had to reach the
         * first one by elimination precisely because this boundary merged them. */
        if (outReason)
        {
            switch (leaseMiss)
            {
                case CRSurfaceLeaseMissNeverWritten:
                    *outReason = CRPublishedSurfaceMissNeverWritten;
                    break;
                case CRSurfaceLeaseMissAlreadyLeased:
                    *outReason = CRPublishedSurfaceMissAlreadyLeased;
                    break;
                case CRSurfaceLeaseMissNoSlot:
                case CRSurfaceLeaseMissNone: /* unreachable on a NULL return; NoSlot is the safe read */
                default:
                    *outReason = CRPublishedSurfaceMissNoSlot;
                    break;
            }
        }
        return NULL;
    }

    /* adr/0005 §4's generation protocol, applied to frames exactly as it is to control-lane
     * events (see this class's ivar block comment on _framesQueue/_surfaceSlots): a lease
     * whose publish predates the current connection generation is stale -- release it back
     * immediately (crsurface_table_release_lease, not a bare CFRelease, so pool bookkeeping
     * stays consistent) rather than handing it to a caller who'd display a dead
     * connection's last frame. */
    if (publishedGeneration != self.currentGeneration)
    {
        crsurface_table_release_lease(_surfaceSlots, surface);
        /* ADR-0018 §5.2 ②b: the ONE exit a diagnostic must be able to tell from the one above.
         * Both hand the caller nothing, but this one means the server DID draw a frame and a
         * reconnect discarded it, while the other means there was no frame to hand over at
         * all -- a distinction the registry's `drop-nosurface` total used to swallow. */
        if (outReason)
            *outReason = CRPublishedSurfaceMissStaleGeneration;
        return NULL;
    }

    if (outReason)
        *outReason = CRPublishedSurfaceMissNone;
    return surface;
}

- (nullable IOSurfaceRef)copyPublishedSurface:(uint32_t)surfaceId
{
    /* Unchanged behaviour by construction: the same call, with the reason thrown away. */
    return [self copyPublishedSurface:surfaceId reason:NULL];
}

- (void)recycleSurface:(IOSurfaceRef)surface
{
    if (!surface)
        return;
    if (!_surfaceSlots)
    {
        /* Table already torn down (-dealloc ran) -- still honor the +1-in contract rather
         * than leaking the caller's reference. */
        CFRelease(surface);
        return;
    }
    crsurface_table_release_lease(_surfaceSlots, surface);
}

- (void)activateWindow:(uint32_t)windowId
{
    if (!_outboundQueue)
        return;
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_ACTIVATE;
    cmd.payload.activate.windowId = windowId;
    cmd.payload.activate.enabled = true;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

- (void)sendSysCommand:(uint32_t)windowId command:(uint16_t)command
{
    if (!_outboundQueue)
        return;
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_SYS_COMMAND;
    cmd.payload.sysCommand.windowId = windowId;
    cmd.payload.sysCommand.command = command;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

- (void)sendNotifyEvent:(uint32_t)windowId notifyIconId:(uint32_t)notifyIconId message:(uint32_t)message
{
    if (!_outboundQueue)
        return;
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_NOTIFY_EVENT;
    cmd.payload.notifyEvent.windowId = windowId;
    cmd.payload.notifyEvent.notifyIconId = notifyIconId;
    /* uint32_t all the way through -- RAIL_NOTIFY_EVENT_ORDER::message is UINT32
     * (include/freerdp/rail.h), unlike -sendSysCommand:command:'s UINT16 (RAIL_SYSCOMMAND_ORDER). */
    cmd.payload.notifyEvent.message = message;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

/* ==================================================================================== *
 * adr/0026 lane L3: the clipboard commands and the clipboard store, T_main side. These methods
 * move what the caller decided; they decide nothing themselves beyond the T1 format boundary
 * (plain text only) and "one answer per request" (a failure when the bytes cannot be stored).
 * ==================================================================================== */

/* The header's three enums carry crclip_bridge.h's and crdpq.h's numbers. */
static_assert((int)CRClipboardModeUnmanaged == (int)CRCLIP_MODE_UNMANAGED, "clipboard mode numbers");
static_assert((int)CRClipboardModeOff == (int)CRCLIP_MODE_OFF, "clipboard mode numbers");
static_assert((int)CRClipboardModeBidirectional == (int)CRCLIP_MODE_BIDIRECTIONAL, "clipboard mode numbers");
static_assert((int)CRClipboardModeRemoteToLocalOnly == (int)CRCLIP_MODE_REMOTE_TO_LOCAL_ONLY, "clipboard mode numbers");
static_assert((int)CRClipboardModeLocalToRemoteOnly == (int)CRCLIP_MODE_LOCAL_TO_REMOTE_ONLY, "clipboard mode numbers");
static_assert((int)CRClipboardDataStatusOK == (int)CRDPQ_CLIP_STATUS_OK, "clipboard status numbers");
static_assert((int)CRClipboardDataStatusFailed == (int)CRDPQ_CLIP_STATUS_FAILED, "clipboard status numbers");
static_assert((int)CRClipboardDataStatusNotStored == (int)CRDPQ_CLIP_STATUS_NOT_STORED, "clipboard status numbers");
static_assert((int)CRClipboardCounterCapabilitiesSendFailed == (int)CRCLIP_COUNTER_CAPABILITIES_SEND_FAILED, "counter numbers");
static_assert((int)CRClipboardCounterFormatListResponseSendFailed == (int)CRCLIP_COUNTER_FORMAT_LIST_RESPONSE_SEND_FAILED,
              "counter numbers");
static_assert((int)CRClipboardCounterEventPostFailed == (int)CRCLIP_COUNTER_EVENT_POST_FAILED, "counter numbers");
static_assert((int)CRClipboardCounterRemoteDataNotStored == (int)CRCLIP_COUNTER_REMOTE_DATA_NOT_STORED, "counter numbers");
static_assert((int)CRClipboardCounterRemoteDataFlagsUnexpected == (int)CRCLIP_COUNTER_REMOTE_DATA_FLAGS_UNEXPECTED,
              "counter numbers");
static_assert((int)CRClipboardCounterFormatListWithoutLongNames == (int)CRCLIP_COUNTER_FORMAT_LIST_WITHOUT_LONG_NAMES,
              "counter numbers");
static_assert((int)CRClipboardCounterCallbackArgumentMissing == (int)CRCLIP_COUNTER_CALLBACK_ARGUMENT_MISSING,
              "counter numbers");
static_assert((int)CRClipboardCounterCommandDroppedNoChannel == (int)CRCLIP_COUNTER_COMMAND_DROPPED_NO_CHANNEL,
              "counter numbers");
static_assert((int)CRClipboardCounterCommandDroppedStale == (int)CRCLIP_COUNTER_COMMAND_DROPPED_STALE, "counter numbers");
static_assert((int)CRClipboardCounterResponseWithheldByMode == (int)CRCLIP_COUNTER_RESPONSE_WITHHELD_BY_MODE,
              "counter numbers");
static_assert((int)CRClipboardCounterCommandSendFailed == (int)CRCLIP_COUNTER_COMMAND_SEND_FAILED, "counter numbers");
static_assert((int)CRClipboardCounterResponseBytesUnavailable == (int)CRCLIP_COUNTER_RESPONSE_BYTES_UNAVAILABLE,
              "counter numbers");
static_assert((int)CRClipboardCounterRemoteDataUnconsumed == (int)CRCLIP_COUNTER_REMOTE_DATA_UNCONSUMED, "counter numbers");
static_assert((int)CRClipboardCounterRespondStoredAsFailure == (int)CRCLIP_COUNTER_RESPOND_STORED_AS_FAILURE,
              "counter numbers");
static_assert((int)CRClipboardCounterCommandPostFailed == (int)CRCLIP_COUNTER_COMMAND_POST_FAILED, "counter numbers");
static_assert((int)CRClipboardCounterStallRemoteDataPostFailed == (int)CRCLIP_COUNTER_STALL_REMOTE_DATA_POST_FAILED,
              "counter numbers");
static_assert((int)CRClipboardCounterStallRequestPostFailed == (int)CRCLIP_COUNTER_STALL_REQUEST_POST_FAILED,
              "counter numbers");
static_assert((int)CRClipboardCounterStallRequestDropped == (int)CRCLIP_COUNTER_STALL_REQUEST_DROPPED, "counter numbers");
static_assert((int)CRCLIP_COUNTER_COUNT == 18, "a new counter needs a CRClipboardCounter value");

- (BOOL)announceClipboardFormat:(uint32_t)formatId
{
    return crclip_announce(_outboundQueue, _clipCounters, formatId);
}

- (BOOL)requestClipboardFormat:(uint32_t)formatId
{
    return crclip_request(_outboundQueue, _clipCounters, formatId);
}

/* Whether `event` was delivered on the connection that is live now (an event of an earlier one
 * names a store generation that has since been cleared). */
- (BOOL)crb_clipboardEventIsCurrent:(CRClipboardEvent *)event
{
    return _controlQueue && event.generation == crdpq_current_generation(_controlQueue);
}

- (BOOL)respondToClipboardDataRequest:(CRClipboardEvent *)request bytes:(nullable NSData *)bytes
{
    if (!request || request.kind != CRClipboardEventKindDataRequest || ![self crb_clipboardEventIsCurrent:request])
        return NO;
    const crclip_respond_result_t result =
        crclip_respond(_outboundQueue, _clipStore, _clipCounters, ++_clipAnswerSequence, &request->_ref, bytes != nil,
                       (const uint8_t *)bytes.bytes, bytes.length);
    return result == CRCLIP_RESPOND_POSTED || result == CRCLIP_RESPOND_POSTED_AS_FAILURE;
}

/* crclip_take_remote's reader, calling the caller's block (synchronously, during the take). */
static void crb_clipboard_reader(const uint8_t *bytes, size_t length, void *context)
{
    void (^reader)(const uint8_t *_Nullable, NSUInteger) = (__bridge void (^)(const uint8_t *_Nullable, NSUInteger))context;
    reader(bytes, (NSUInteger)length);
}

- (BOOL)takeClipboardRemoteData:(CRClipboardEvent *)event
                         reader:(NS_NOESCAPE void (^)(const uint8_t *_Nullable bytes, NSUInteger length))reader
{
    if (!event || event.kind != CRClipboardEventKindRemoteData || event.entrySettled)
        return NO;
    event.entrySettled = YES;
    if (![self crb_clipboardEventIsCurrent:event] || !reader)
    {
        if ([self crb_clipboardEventIsCurrent:event])
            crclip_discard_remote(_clipStore, &event->_ref);
        return NO;
    }
    return crclip_take_remote(_clipStore, &event->_ref, crb_clipboard_reader, (__bridge void *)reader);
}

- (void)discardClipboardRemoteData:(CRClipboardEvent *)event
{
    if (!event || event.kind != CRClipboardEventKindRemoteData || event.entrySettled)
        return;
    event.entrySettled = YES;
    if ([self crb_clipboardEventIsCurrent:event])
        crclip_discard_remote(_clipStore, &event->_ref);
}

- (uint64_t)clipboardCounter:(CRClipboardCounter)counter
{
    if (counter < 0 || counter >= (CRClipboardCounter)CRCLIP_COUNTER_COUNT)
        return 0;
    return crclip_counters_get(_clipCounters, (crclip_counter_t)counter);
}

- (void)sendWindowMove:(uint32_t)windowId left:(int32_t)left top:(int32_t)top right:(int32_t)right bottom:(int32_t)bottom
{
    if (!_outboundQueue)
        return;
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_WINDOW_MOVE;
    cmd.payload.windowMove.windowId = windowId;
    cmd.payload.windowMove.left = left;
    cmd.payload.windowMove.top = top;
    cmd.payload.windowMove.right = right;
    cmd.payload.windowMove.bottom = bottom;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

- (void)executeProgram:(NSString *)program
{
    if (!_outboundQueue)
        return;
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_EXECUTE;
    const char *utf8 = program.UTF8String;
    if (!utf8 || utf8[0] == '\0')
        return;
    crdpq_text_set(&cmd.payload.execute.program, utf8, strlen(utf8));
    /* A path that doesn't fit crdpq's 255-byte text buffer would exec a TRUNCATED (i.e.
     * different) path on the server, whose failure result nothing may be watching --
     * refuse loudly instead of silently launching the wrong thing (2026-08-22 review). */
    if (cmd.payload.execute.program.truncated)
    {
        WLog_WARN(TAG, "executeProgram: path exceeds %d bytes and would be truncated -- refusing to send",
                  CRDPQ_TEXT_BUF_SIZE - 1);
        return;
    }
    crdpq_outbound_post(_outboundQueue, &cmd);
}

- (void)launchProgram:(NSString *)program arguments:(nullable NSString *)arguments
{
    if (!_outboundQueue)
        return;
    /* ADR-0025 R-4: the program and its arguments share the execute payload's one text buffer
     * (crdpq.h, crdpq_cmd_execute_t). Converted as NSData rather than UTF8String, so a NUL inside
     * either string reaches crdpq_execute_set as a byte to refuse instead of quietly ending the
     * string early. nil or empty arguments pack as the program-only payload. */
    NSData *programBytes = [program dataUsingEncoding:NSUTF8StringEncoding];
    NSData *argumentsBytes = [arguments dataUsingEncoding:NSUTF8StringEncoding];
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_EXECUTE;
    const crdpq_execute_set_result_t packed =
        crdpq_execute_set(&cmd.payload.execute, (const char *)programBytes.bytes, programBytes.length,
                          (const char *)argumentsBytes.bytes, argumentsBytes.length);
    /* Refused, never cut short: a truncated program or argument list launches something other
     * than what was asked for. ADR-0025 §3.2 S-2: the one WARN carries a byte count and a flag,
     * never either string. */
    if (packed != CRDPQ_EXECUTE_SET_OK)
    {
        const unsigned long byteCount =
            (unsigned long)(programBytes.length + (argumentsBytes.length > 0 ? 1 + argumentsBytes.length : 0));
        WLog_WARN(TAG, "launchProgram: refusing to send -- %lu payload bytes (allowed 1 to %d), embedded NUL=%d",
                  byteCount, CRDPQ_TEXT_BUF_SIZE - 1, (int)(packed == CRDPQ_EXECUTE_SET_EMBEDDED_NUL));
        return;
    }
    crdpq_outbound_post(_outboundQueue, &cmd);
}

/* ==================================================================================== *
 * W4c: mouse/keyboard input forwarding
 * ==================================================================================== */

- (void)sendMouseMoveToX:(int32_t)x y:(int32_t)y
{
    if (!_outboundQueue)
        return;
    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_INPUT;
    cmd.payload.input.kind = CRDPQ_INPUT_MOUSE;
    cmd.payload.input.flags = PTR_FLAGS_MOVE;
    cmd.payload.input.x = x;
    cmd.payload.input.y = y;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

- (void)sendMouseButton:(CRMouseButton)button down:(BOOL)down atX:(int32_t)x y:(int32_t)y
{
    if (!_outboundQueue)
        return;
    UINT16 flags = 0;
    switch (button)
    {
        case CRMouseButtonLeft:
            flags = PTR_FLAGS_BUTTON1;
            break;
        case CRMouseButtonRight:
            flags = PTR_FLAGS_BUTTON2;
            break;
        case CRMouseButtonMiddle:
            flags = PTR_FLAGS_BUTTON3;
            break;
        default:
            /* Extended/side buttons: documented W4c gap, see CRSession.h's CRMouseButton
             * doc comment -- nothing else constructs a CRMouseButton outside that enum, so
             * this default is unreachable in practice, not a real runtime input path. */
            return;
    }
    if (down)
        flags |= PTR_FLAGS_DOWN;

    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_INPUT;
    cmd.payload.input.kind = CRDPQ_INPUT_MOUSE;
    cmd.payload.input.flags = flags;
    cmd.payload.input.x = x;
    cmd.payload.input.y = y;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

/* MS-RDPBCGR's wheel-rotation encoding (also ThirdParty/FreeRDP/client/Mac/MRDPView.m's
 * -scrollWheel:) packs the notch count into the low 8 bits of `flags` as a 9-bit
 * two's-complement-style signed value together with PTR_FLAGS_WHEEL_NEGATIVE (bit 8): the
 * positive range 0x00-0xFF means slow-to-fast, and the negative range -- PTR_FLAGS_WHEEL_
 * NEGATIVE set, step replaced by (0x100 - step) -- means fast-to-slow, not a separate sign
 * bit sitting next to an unsigned magnitude. */
static UINT16 crb_wheel_step(double delta)
{
    double units = fabs(delta) * 120.0;
    if (units > 0xFF)
        units = 0xFF;
    return (UINT16)units;
}

- (void)sendMouseVerticalWheelDelta:(double)deltaY atX:(int32_t)x y:(int32_t)y
{
    /* W4c review L1: FLT_EPSILON, not a bare "== 0" -- matches
     * ThirdParty/FreeRDP/client/Mac/MRDPView.m's own -scrollWheel: (fabsf(dy) >
     * FLT_EPSILON). Redundant with the caller's own (also epsilon-based, since this fix)
     * branch selection in RemoteWindowRegistry.handleInput, but this method has no other
     * caller it can assume away -- a technically-nonzero-but-negligible delta reaching this
     * method directly should still be a no-op, not a wasted wheel event with a step that
     * rounds down to 0 anyway. */
    if (!_outboundQueue || fabs(deltaY) <= FLT_EPSILON)
        return;
    UINT16 step = crb_wheel_step(deltaY);
    UINT16 flags = PTR_FLAGS_WHEEL;
    if (deltaY < 0)
    {
        flags |= PTR_FLAGS_WHEEL_NEGATIVE;
        step = (UINT16)(0x100 - step);
    }

    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_INPUT;
    cmd.payload.input.kind = CRDPQ_INPUT_MOUSE;
    cmd.payload.input.flags = (UINT16)(flags | (step & 0xFF));
    cmd.payload.input.x = x;
    cmd.payload.input.y = y;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

- (void)sendMouseHorizontalWheelDelta:(double)deltaX atX:(int32_t)x y:(int32_t)y
{
    /* W4c review L1: same FLT_EPSILON reasoning as -sendMouseVerticalWheelDelta:atX:y: above. */
    if (!_outboundQueue || fabs(deltaX) <= FLT_EPSILON)
        return;
    UINT16 step = crb_wheel_step(deltaX);
    UINT16 flags = PTR_FLAGS_HWHEEL;
    /* MRDPView.m's -scrollWheel: flags PTR_FLAGS_WHEEL_NEGATIVE for a *positive* deltaX on
     * the horizontal axis -- confirmed directly from its source, not a guess; the
     * horizontal axis's sign convention is inverted relative to the vertical one. */
    if (deltaX > 0)
    {
        flags |= PTR_FLAGS_WHEEL_NEGATIVE;
        step = (UINT16)(0x100 - step);
    }

    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_INPUT;
    cmd.payload.input.kind = CRDPQ_INPUT_MOUSE;
    cmd.payload.input.flags = (UINT16)(flags | (step & 0xFF));
    cmd.payload.input.x = x;
    cmd.payload.input.y = y;
    crdpq_outbound_post(_outboundQueue, &cmd);
}

/* Shared by -sendKeyDown:/-sendKeyUp: -- the keyFlags argument is only KBD_FLAGS_DOWN or
 * KBD_FLAGS_RELEASE, everything else (translation, KBDEXT bit, posting) is identical, so
 * factoring this out is what MRDPView.m's own keyDown:/keyUp: (near-duplicate bodies) does
 * NOT do, but there is no reason to duplicate it here too. */
static void crb_send_key(crdpq_outbound_t *queue, uint16_t macKeyCode, DWORD keyFlags)
{
    if (!queue)
        return;
    DWORD vkcode = GetVirtualKeyCodeFromKeycode(macKeyCode, WINPR_KEYCODE_TYPE_APPLE);
    DWORD scancode = GetVirtualScanCodeFromVirtualKeyCode(vkcode, 4);
    keyFlags |= (scancode & KBDEXT) ? KBD_FLAGS_EXTENDED : 0;
    scancode &= 0xFF;

    CrdpCommand cmd;
    memset(&cmd, 0, sizeof(cmd));
    cmd.type = CRDPQ_CMD_INPUT;
    cmd.payload.input.kind = CRDPQ_INPUT_KEYBOARD;
    cmd.payload.input.flags = (uint16_t)keyFlags;
    cmd.payload.input.code = (uint16_t)scancode;
    crdpq_outbound_post(queue, &cmd);
}

- (void)sendKeyDown:(uint16_t)macKeyCode
{
    crb_send_key(_outboundQueue, macKeyCode, KBD_FLAGS_DOWN);
}

- (void)sendKeyUp:(uint16_t)macKeyCode
{
    crb_send_key(_outboundQueue, macKeyCode, KBD_FLAGS_RELEASE);
}

/* adr/0011 §1/§2/§0b: per-UTF-16-code-unit down/release pairs, matching
 * ThirdParty/FreeRDP/client/X11/xf_client.c's xf_inject_keypress (the only in-tree
 * reference for this wire pairing) -- down is flags=0, release is flags=KBD_FLAGS_RELEASE,
 * no KBDEXT/scancode translation involved at all (unicode events carry a raw UTF-16 code
 * unit, not a scancode). `-characterAtIndex:` iterates NSString's own native UTF-16
 * storage directly, so a surrogate pair (e.g. an emoji) naturally becomes two separate
 * down/release pairs here, and an empty string sends nothing -- both match adr/0011 §5
 * item 3's offline acceptance shape (mirrored, for pure-Swift offline testability, by
 * `MacdowsCore.UnicodeTextExpansion.events(for:)`; this loop and that function must stay
 * in lock-step by inspection, since this method itself cannot run under `swift test`). */
- (void)sendUnicodeText:(NSString *)text
{
    if (!_outboundQueue || text.length == 0)
        return;

    NSUInteger length = text.length;
    for (NSUInteger i = 0; i < length; i++)
    {
        UINT16 code = (UINT16)[text characterAtIndex:i];

        CrdpCommand down;
        memset(&down, 0, sizeof(down));
        down.type = CRDPQ_CMD_INPUT;
        down.payload.input.kind = CRDPQ_INPUT_UNICODE;
        down.payload.input.flags = 0;
        down.payload.input.code = code;
        crdpq_outbound_post(_outboundQueue, &down);

        CrdpCommand up;
        memset(&up, 0, sizeof(up));
        up.type = CRDPQ_CMD_INPUT;
        up.payload.input.kind = CRDPQ_INPUT_UNICODE;
        up.payload.input.flags = KBD_FLAGS_RELEASE;
        up.payload.input.code = code;
        crdpq_outbound_post(_outboundQueue, &up);
    }
}

- (void)sendModifierKey:(CRModifierKey)key down:(BOOL)down
{
    if (!_outboundQueue)
        return;

    /* Direct port of ThirdParty/FreeRDP/client/Mac/MRDPView.m's updateFlagState: hardcoded
     * RDP_SCANCODE_* per modifier, not routed through GetVirtualKeyCodeFromKeycode/
     * GetVirtualScanCodeFromVirtualKeyCode -- flagsChanged: doesn't carry a distinguishing
     * keyCode the same clean way keyDown:/keyUp: do, and the reference client avoids that
     * route for exactly this case. */
    DWORD scancode = 0;
    BOOL isToggle = NO; // CapsLock/NumLock: always send DOWN+RELEASE, matching updateFlagState.
    switch (key)
    {
        case CRModifierKeyCapsLock:
            scancode = RDP_SCANCODE_CAPSLOCK;
            isToggle = YES;
            break;
        case CRModifierKeyShift:
            scancode = RDP_SCANCODE_LSHIFT;
            break;
        case CRModifierKeyControl:
            scancode = RDP_SCANCODE_LCONTROL;
            break;
        case CRModifierKeyOption:
            scancode = RDP_SCANCODE_LMENU;
            break;
        case CRModifierKeyCommand:
            scancode = RDP_SCANCODE_LWIN;
            break;
        case CRModifierKeyNumericPad:
            scancode = RDP_SCANCODE_NUMLOCK;
            isToggle = YES;
            break;
        case CRModifierKeyHelp:
        case CRModifierKeyFunction:
            /* MRDPView.m, updateFlagState: both NSEventModifierFlagHelp and NSEventModifierFlagFunction
             * map to the same RDP_SCANCODE_HELP -- not a toggle, matches the reference
             * implementation (neither case sets release = press = TRUE). */
            scancode = RDP_SCANCODE_HELP;
            break;
    }

    DWORD keyFlags = (scancode & KBDEXT) ? KBD_FLAGS_EXTENDED : 0;
    scancode &= 0xFF;

    if (down || isToggle)
    {
        CrdpCommand cmd;
        memset(&cmd, 0, sizeof(cmd));
        cmd.type = CRDPQ_CMD_INPUT;
        cmd.payload.input.kind = CRDPQ_INPUT_KEYBOARD;
        cmd.payload.input.flags = (uint16_t)(keyFlags | KBD_FLAGS_DOWN);
        cmd.payload.input.code = (uint16_t)scancode;
        crdpq_outbound_post(_outboundQueue, &cmd);
    }
    if (!down || isToggle)
    {
        CrdpCommand cmd;
        memset(&cmd, 0, sizeof(cmd));
        cmd.type = CRDPQ_CMD_INPUT;
        cmd.payload.input.kind = CRDPQ_INPUT_KEYBOARD;
        cmd.payload.input.flags = (uint16_t)(keyFlags | KBD_FLAGS_RELEASE);
        cmd.payload.input.code = (uint16_t)scancode;
        crdpq_outbound_post(_outboundQueue, &cmd);
    }
}

@end
