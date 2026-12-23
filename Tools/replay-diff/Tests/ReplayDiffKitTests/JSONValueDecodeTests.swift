import Foundation
import Testing
@testable import ReplayDiffKit

/// `JSONValue` decoding and display from JSON lines held in memory: no file, no shared state.
/// Each scalar of a line must land in its own case (an integer above `Int64.max` in the unsigned arm,
/// not in `Double`), a nested array and object must decode and render on a single line with sorted keys,
/// and a line that is not a JSON object must be rejected. Number equality itself is not pinned here.
@Suite("JSONValue decoding and display")
struct JSONValueDecodeTests {
    @Test("each scalar value of a line decodes into its own case")
    func scalarValuesDecodeIntoTheirOwnCases() throws {
        let line = #"{"a":true,"b":-5,"c":18446744073709551615,"d":1.5,"e":null,"f":"x"}"#
        let fields = try JSONValue.decodeObject(from: Data(line.utf8))
        #expect(fields.count == 6)
        #expect(fields["a"] == JSONValue.bool(true))
        var signedValue: Int64?
        if case .number(.signed(let value))? = fields["b"] { signedValue = value }
        #expect(signedValue == -5)
        var unsignedValue: UInt64?
        if case .number(.unsigned(let value))? = fields["c"] { unsignedValue = value }
        #expect(unsignedValue == 18_446_744_073_709_551_615)
        var floatingValue: Double?
        if case .number(.floating(let value))? = fields["d"] { floatingValue = value }
        #expect(floatingValue == 1.5)
        #expect(fields["e"] == JSONValue.null)
        #expect(fields["f"] == JSONValue.string("x"))
    }

    @Test("a nested array and object decode, and render on a single line with sorted unquoted keys")
    func nestedArrayAndObjectDecodeAndRender() throws {
        let fields = try JSONValue.decodeObject(from: Data(#"{"z":[1,"a",{"y":2,"x":null}]}"#.utf8))
        let inner = JSONValue.object(["y": .number(.signed(2)), "x": .null])
        #expect(fields["z"] == JSONValue.array([.number(.signed(1)), .string("a"), inner]))
        #expect(fields["z"]?.displayString == #"[1,"a",{x:null,y:2}]"#)
    }

    @Test("a line that is an array or a bare number is not decoded as a field map")
    func nonObjectLinesAreRejected() {
        #expect(throws: (any Error).self) { try JSONValue.decodeObject(from: Data("[1,2]".utf8)) }
        #expect(throws: (any Error).self) { try JSONValue.decodeObject(from: Data("5".utf8)) }
    }

    @Test("a bool renders as a bare true or false, alone and inside an array")
    func boolRendersAsBareWord() throws {
        #expect(JSONValue.bool(true).displayString == "true")
        #expect(JSONValue.bool(false).displayString == "false")
        let fields = try JSONValue.decodeObject(from: Data(#"{"k":[false,true]}"#.utf8))
        #expect(fields["k"]?.displayString == "[false,true]")
    }
}
