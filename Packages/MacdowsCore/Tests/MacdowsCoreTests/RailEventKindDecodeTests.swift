import Testing
@testable import MacdowsCore

/// `RailEventKind.init(ev:decoder:)` on the ev names whose fields this file decodes from a synthesized line:
/// each line goes through `RailEvent.parseJSONL(_:)` and the kind is compared whole, case and fields. In a line
/// no two fields share a value, so two fields read the wrong way round show up. The expectations follow the
/// payload structs and the `switch` in RailEvent.swift; the envelope is the same on each line and is not checked.
@Suite("RailEventKind decodes the fields of RAIL, server, graphics, channel and lifecycle events")
struct RailEventKindDecodeTests {
    /// Decodes one line; the caller checks the failure count and compares the kinds.
    static func kinds(_ line: String) -> (kinds: [RailEventKind], failures: Int) {
        let parsed = RailEvent.parseJSONL(line)
        return (parsed.events.map(\.kind), parsed.failures.count)
    }

    @Test("WindowDelete, WindowIcon and WindowCachedIcon decode the window id into their own case")
    func windowIdEvents() {
        let delete = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"WindowDelete","windowId":11}"#)
        #expect(delete.failures == 0)
        #expect(delete.kinds == [.windowDelete(windowId: 11)])
        let icon = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"WindowIcon","windowId":12}"#)
        #expect(icon.failures == 0)
        #expect(icon.kinds == [.windowIcon(windowId: 12)])
        let cached = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"WindowCachedIcon","windowId":13}"#)
        #expect(cached.failures == 0)
        #expect(cached.kinds == [.windowCachedIcon(windowId: 13)])
    }

    @Test("the notify icon, desktop and server start command events decode their fields in place")
    func notifyIconAndDesktopEvents() {
        let create = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"NotifyIconCreate","windowId":21,"notifyIconId":22}"#)
        #expect(create.failures == 0)
        #expect(create.kinds == [.notifyIconCreate(windowId: 21, notifyIconId: 22)])
        let update = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"NotifyIconUpdate","windowId":23,"notifyIconId":24}"#)
        #expect(update.failures == 0)
        #expect(update.kinds == [.notifyIconUpdate(windowId: 23, notifyIconId: 24)])
        let delete = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"NotifyIconDelete","windowId":25,"notifyIconId":26}"#)
        #expect(delete.failures == 0)
        #expect(delete.kinds == [.notifyIconDelete(windowId: 25, notifyIconId: 26)])
        let monitored = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"MonitoredDesktop","fieldFlags":31,"activeWindowId":32,"numWindowIds":33}"#
        )
        #expect(monitored.failures == 0)
        #expect(monitored.kinds == [.monitoredDesktop(fieldFlags: 31, activeWindowId: 32, numWindowIds: 33)])
        let nonMonitored = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"NonMonitoredDesktop"}"#)
        #expect(nonMonitored.failures == 0)
        #expect(nonMonitored.kinds == [.nonMonitoredDesktop])
        let startCmd = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ClientRailServerStartCmd","rc":34}"#)
        #expect(startCmd.failures == 0)
        #expect(startCmd.kinds == [.clientRailServerStartCmd(rc: 34)])
    }

    @Test("the handshake, execute result, system parameter, z-order and app id events decode their fields in place")
    func serverReplyEvents() {
        let handshake = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ServerHandshake","buildNumber":41}"#)
        #expect(handshake.failures == 0)
        #expect(handshake.kinds == [.serverHandshake(buildNumber: 41)])
        let handshakeEx = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ServerHandshakeEx","buildNumber":42,"railHandshakeFlags":43}"#)
        #expect(handshakeEx.failures == 0)
        #expect(handshakeEx.kinds == [.serverHandshakeEx(buildNumber: 42, railHandshakeFlags: 43)])
        let execute = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"ServerExecuteResult","flags":44,"execResult":45,"rawResult":46,"exeOrFile":"exe-value"}"#
        )
        #expect(execute.failures == 0)
        #expect(execute.kinds == [.serverExecuteResult(flags: 44, execResult: 45, rawResult: 46, exeOrFile: "exe-value")])
        let systemParam = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ServerSystemParam","param":47,"params":48}"#)
        #expect(systemParam.failures == 0)
        #expect(systemParam.kinds == [.serverSystemParam(param: 47, params: 48)])
        let zOrder = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ServerZOrderSync","windowIdMarker":49}"#)
        #expect(zOrder.failures == 0)
        #expect(zOrder.kinds == [.serverZOrderSync(windowIdMarker: 49)])
        let appId = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ServerGetAppIdResponse","windowId":50,"applicationId":"app-id-value"}"#)
        #expect(appId.failures == 0)
        #expect(appId.kinds == [.serverGetAppIdResponse(windowId: 50, applicationId: "app-id-value")])
    }

    @Test("ServerLocalMoveSize and ServerMinMaxInfo decode signed positions and a JSON boolean in place")
    func moveSizeAndMinMaxEvents() {
        let start = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"ServerLocalMoveSize","windowId":51,"isMoveSizeStart":true,"moveSizeType":52,"posX":-53,"posY":54}"#
        )
        #expect(start.failures == 0)
        let expectedStart: RailEventKind = .serverLocalMoveSize(
            windowId: 51, isMoveSizeStart: true, moveSizeType: 52, posX: -53, posY: 54
        )
        #expect(start.kinds == [expectedStart])
        let end = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"ServerLocalMoveSize","windowId":55,"isMoveSizeStart":false,"moveSizeType":56,"posX":57,"posY":-58}"#
        )
        #expect(end.failures == 0)
        let expectedEnd: RailEventKind = .serverLocalMoveSize(
            windowId: 55, isMoveSizeStart: false, moveSizeType: 56, posX: 57, posY: -58
        )
        #expect(end.kinds == [expectedEnd])
        let minMax = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"ServerMinMaxInfo","windowId":61,"maxWidth":62,"maxHeight":63,"maxPosX":-64,"maxPosY":-65,"#
                + #""minTrackWidth":66,"minTrackHeight":67,"maxTrackWidth":68,"maxTrackHeight":69}"#
        )
        #expect(minMax.failures == 0)
        let expectedMinMax: RailEventKind = .serverMinMaxInfo(
            windowId: 61, maxWidth: 62, maxHeight: 63, maxPosX: -64, maxPosY: -65,
            minTrackWidth: 66, minTrackHeight: 67, maxTrackWidth: 68, maxTrackHeight: 69
        )
        #expect(minMax.kinds == [expectedMinMax])
    }

    @Test("the graphics map, reset and codec statistics events decode their fields, window ids above 32 bits included")
    func graphicsEvents() {
        let map = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"GfxMapSurfaceToWindow","surfaceId":71,"windowId":4294967297,"mappedWidth":72,"mappedHeight":73}"#
        )
        #expect(map.failures == 0)
        #expect(map.kinds == [.gfxMapSurfaceToWindow(surfaceId: 71, windowId: 4_294_967_297, mappedWidth: 72, mappedHeight: 73)])
        let scaled = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"GfxMapSurfaceToScaledWindow","surfaceId":74,"windowId":4294967298,"mappedWidth":75,"#
                + #""mappedHeight":76,"targetWidth":77,"targetHeight":78}"#
        )
        #expect(scaled.failures == 0)
        let expectedScaled: RailEventKind = .gfxMapSurfaceToScaledWindow(
            surfaceId: 74, windowId: 4_294_967_298, mappedWidth: 75, mappedHeight: 76, targetWidth: 77, targetHeight: 78
        )
        #expect(scaled.kinds == [expectedScaled])
        let reset = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"GfxResetGraphics","width":-79,"height":80,"monitorCount":81}"#)
        #expect(reset.failures == 0)
        #expect(reset.kinds == [.gfxResetGraphics(width: -79, height: 80, monitorCount: 81)])
        let stats = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"CodecStats","counts":{"first":82,"second":4294967299}}"#)
        #expect(stats.failures == 0)
        #expect(stats.kinds == [.codecStats(counts: ["first": 82, "second": 4_294_967_299])])
    }

    @Test("the channel, certificate and logon error events decode each string field in place")
    func channelCertificateAndLogonEvents() {
        let connected = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ChannelConnected","name":"channel-a"}"#)
        #expect(connected.failures == 0)
        #expect(connected.kinds == [.channelConnected(name: "channel-a")])
        let disconnected = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"ChannelDisconnected","name":"channel-b"}"#)
        #expect(disconnected.failures == 0)
        #expect(disconnected.kinds == [.channelDisconnected(name: "channel-b")])
        let certificate = Self.kinds(
            #"{"t_ms":0,"tid":"0x0","ev":"VerifyCertificateEx","host":"host-value","port":91,"commonName":"cn-value","#
                + #""subject":"subject-value","issuer":"issuer-value","fingerprint":"fp-value","flags":92}"#
        )
        #expect(certificate.failures == 0)
        let expectedCertificate: RailEventKind = .verifyCertificateEx(
            host: "host-value", port: 91, commonName: "cn-value", subject: "subject-value", issuer: "issuer-value",
            fingerprint: "fp-value", flags: 92
        )
        #expect(certificate.kinds == [expectedCertificate])
        let logon = Self.kinds(#"{"t_ms":0,"tid":"0x0","ev":"LogonErrorInfo","data":"data-value","type":"type-value"}"#)
        #expect(logon.failures == 0)
        #expect(logon.kinds == [.logonErrorInfo(data: "data-value", type: "type-value")])
    }

    @Test("the lifecycle events decode into their own case, a duration above 32 bits included")
    func lifecycleEvents() {
        let lines = [
            #"{"t_ms":0,"tid":"0x0","ev":"PostDisconnect"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"PostFinalDisconnect"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"SecondExecBegin","program":"program-a"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"SecondExecEnd","program":"program-b","rc":101}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"ConnectFailed","error":102,"errorString":"error-value"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"ConnectSucceeded"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"EventHandlesFailed"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"WaitFailed"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"CheckEventHandlesFailed"}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"DurationElapsed","sinceConnectMs":4294967396}"#,
            #"{"t_ms":0,"tid":"0x0","ev":"DecodePathRefused","reason":"reason-value"}"#,
        ]
        let expected: [RailEventKind] = [
            .postDisconnect,
            .postFinalDisconnect,
            .secondExecBegin(program: "program-a"),
            .secondExecEnd(program: "program-b", rc: 101),
            .connectFailed(error: 102, errorString: "error-value"),
            .connectSucceeded,
            .eventHandlesFailed,
            .waitFailed,
            .checkEventHandlesFailed,
            .durationElapsed(sinceConnectMs: 4_294_967_396),
            .decodePathRefused(reason: "reason-value"),
        ]
        #expect(lines.count == expected.count)
        for (line, kind) in zip(lines, expected) {
            let decoded = Self.kinds(line)
            #expect(decoded.failures == 0)
            #expect(decoded.kinds == [kind])
        }
    }
}
