import Testing
@testable import MacdowsCore

/// `RailEvent.parseJSONL(_:)` on its string entry point: the line number that events and failures carry
/// (blank lines count), the failure record (parsing goes on), the trimming of a line, and an unrecognised
/// `ev` name (an event, not a failure). Inputs are joined with "\n" so no raw-string escape is involved.
@Suite("RailEvent.parseJSONL line numbers, failures and unknown event names")
struct RailEventParseJSONLTests {
    static let preConnect = #"{"t_ms":1,"tid":"0x1","ev":"PreConnect"}"#
    static let postConnect = #"{"t_ms":2,"tid":"0x1","ev":"PostConnect"}"#
    /// Cut off after a comma: not valid JSON, so it never decodes.
    static let truncated = #"{"t_ms":3,"#
    /// A JSON object, but the envelope has no `tid`.
    static let noTid = #"{"t_ms":4,"ev":"PreConnect"}"#

    @Test("a blank line still counts towards the line number of the events after it")
    func blankLineCountsTowardsLineNumbers() {
        let parsed = RailEvent.parseJSONL([Self.preConnect, "", Self.postConnect].joined(separator: "\n"))
        #expect(parsed.failures.isEmpty)
        #expect(parsed.events.map(\.kind) == [.preConnect, .postConnect])
        #expect(parsed.events.map(\.lineNumber) == [1, 3])
    }

    @Test("a line of only spaces and tabs is skipped, is not a failure, and still counts")
    func whitespaceOnlyLineIsSkippedAndCounted() {
        let parsed = RailEvent.parseJSONL([Self.preConnect, "  \t ", Self.postConnect].joined(separator: "\n"))
        #expect(parsed.failures.isEmpty)
        #expect(parsed.events.map(\.lineNumber) == [1, 3])
    }

    @Test("a line that does not decode is recorded with its line number and text, and parsing goes on")
    func failureIsRecordedAndParsingGoesOn() {
        let parsed = RailEvent.parseJSONL([Self.preConnect, Self.truncated, Self.postConnect].joined(separator: "\n"))
        #expect(parsed.events.map(\.lineNumber) == [1, 3])
        #expect(parsed.failures.map(\.lineNumber) == [2])
        #expect(parsed.failures.map(\.line) == [Self.truncated])
        #expect(parsed.failures.map { $0.error.isEmpty } == [false])
    }

    @Test("a failure's line number counts the blank lines before it, and a missing envelope field is a failure")
    func failureLineNumberCountsBlankLines() {
        let parsed = RailEvent.parseJSONL(["", Self.noTid, "", Self.preConnect].joined(separator: "\n"))
        #expect(parsed.failures.map(\.lineNumber) == [2])
        #expect(parsed.failures.map(\.line) == [Self.noTid])
        #expect(parsed.events.map(\.lineNumber) == [4])
    }

    @Test("a line is trimmed first: a padded good line decodes and a padded bad line is kept without the padding")
    func linesAreTrimmed() {
        let paddedGood = " \t" + Self.postConnect + "  "
        let paddedBad = "\t  " + Self.truncated + " \t"
        let parsed = RailEvent.parseJSONL([paddedGood, paddedBad].joined(separator: "\n"))
        #expect(parsed.events.map(\.kind) == [.postConnect])
        #expect(parsed.events.map(\.lineNumber) == [1])
        #expect(parsed.failures.map(\.line) == [Self.truncated])
        #expect(parsed.failures.map(\.lineNumber) == [2])
    }

    @Test("an unrecognised ev name is an event of kind unknown with its line number, not a failure")
    func unknownEventNameIsAnEventNotAFailure() {
        let unknown = #"{"t_ms":7,"tid":"0x2","ev":"SomeFutureEvent","extra":1}"#
        let parsed = RailEvent.parseJSONL([Self.preConnect, unknown].joined(separator: "\n"))
        #expect(parsed.failures.isEmpty)
        #expect(parsed.events.map(\.kind) == [.preConnect, .unknown("SomeFutureEvent")])
        #expect(parsed.events.map(\.lineNumber) == [1, 2])
    }

    @Test("empty and blank-only input gives no events and no failures; a trailing newline adds nothing")
    func emptyAndBlankInputGiveNothing() {
        for text in ["", "\n", "\n\n\n", " \t \n  "] {
            let parsed = RailEvent.parseJSONL(text)
            #expect(parsed.events.isEmpty && parsed.failures.isEmpty)
        }
        let parsed = RailEvent.parseJSONL(Self.preConnect + "\n")
        #expect(parsed.events.map(\.lineNumber) == [1] && parsed.failures.isEmpty)
    }
}
