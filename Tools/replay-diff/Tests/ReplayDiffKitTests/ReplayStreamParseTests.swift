import Foundation
import Testing
@testable import ReplayDiffKit

/// `ReplayStream.parse` joins MacdowsCore's typed parse and its own structural re-read on line
/// number. These pin that a blank line still counts toward the line numbers on both halves, that
/// `ev` is moved out of `fields`, that a typed failure keeps its line and a fixed reason, and
/// that a file's label is its base name only.
@Suite("ReplayStream parse join")
struct ReplayStreamParseTests {
    static let first = #"{"t_ms":0,"tid":"0x1f6be3540","ev":"PreConnect"}"#
    static let channel = #"{"t_ms":220,"tid":"0x1f6be3540","ev":"ChannelConnected","name":"rdpdr"}"#
    static let malformed = #"{"t_ms":1,"tid":"0x1f6be3540","ev":"WindowIcon","windowId":"NOT-A-NUMBER-RSP"}"#

    @Test("a blank line counts toward line numbers and ev is moved out of the fields")
    func blankLineCountsAndEvIsRemoved() {
        let stream = ReplayStream.parse(contents: Self.first + "\n" + "\n" + Self.channel + "\n", label: "blank")
        #expect(stream.parseFailures.isEmpty)
        #expect(stream.records.map(\.lineNumber) == [1, 3])
        #expect(stream.records.map(\.eventName) == ["PreConnect", "ChannelConnected"])
        #expect(stream.records.map { $0.fields["ev"] } == [nil, nil])
        #expect(stream.records.map { $0.fields["name"] } == [nil, JSONValue.string("rdpdr")])
        #expect(stream.records.map { $0.fields["tid"] } == [JSONValue.string("0x1f6be3540"), JSONValue.string("0x1f6be3540")])
    }

    @Test("a line that is not a well-formed event fails on its own line with a fixed reason")
    func malformedLineFailsWithAFixedReason() {
        let stream = ReplayStream.parse(
            contents: Self.first + "\n" + Self.malformed + "\n" + Self.channel + "\n",
            label: "malformed"
        )
        #expect(stream.parseFailures == [ReplayParseFailure(lineNumber: 2, reason: "not a well-formed RailEvent")])
        #expect(stream.records.map(\.lineNumber) == [1, 3])
        #expect(!String(describing: stream.parseFailures).contains("NOT-A-NUMBER-RSP"))
    }

    @Test("a file read from disk is labelled with its base name only")
    func fileLabelIsTheBaseNameOnly() throws {
        let root = try TemporaryDirectory()
        let nested = try root.makeSubdirectory("nested")
        let file = nested.appendingPathComponent("capture.jsonl")
        try (Self.first + "\n" + Self.channel + "\n").write(to: file, atomically: true, encoding: .utf8)

        let stream = try ReplayStream.parse(fileAt: file)
        #expect(stream.label == "capture.jsonl")
        #expect(!stream.label.contains("/"))
        #expect(stream.records.map(\.lineNumber) == [1, 2])
        #expect(stream.parseFailures.isEmpty)
    }
}
