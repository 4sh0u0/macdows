import Foundation
import Testing
@testable import ReplayDiffKit

/// `FieldPolicy.render` from hand-made values: the exact redaction and truncation strings, and
/// that redaction is decided before the length cap. A string value renders with its two quotes,
/// so `.string("abcdef")` is 8 characters.
@Suite("FieldPolicy render redaction and truncation")
struct FieldPolicyRenderTests {
    static let value = JSONValue.string("abcdef")

    @Test("a value longer than the cap keeps the first characters and reports the full length")
    func longValueIsCutAtTheCap() {
        #expect(FieldPolicy.default.render(Self.value, field: "title", maxLength: 4) == "\"abc\u{2026}(8 chars)")
    }

    @Test("a value exactly as long as the cap is not cut")
    func valueAtTheCapIsNotCut() {
        #expect(FieldPolicy.default.render(Self.value, field: "title", maxLength: 8) == "\"abcdef\"")
    }

    @Test("a cap of zero means no cap")
    func zeroCapMeansNoCap() {
        #expect(FieldPolicy.default.render(Self.value, field: "title", maxLength: 0) == "\"abcdef\"")
    }

    @Test("a redacted value longer than the cap is reported by its length only")
    func redactedLongValueReportsLengthOnly() {
        #expect(FieldPolicy.default.render(Self.value, field: "subject", maxLength: 4) == "<redacted:8 chars>")
    }

    @Test("a redacted value shorter than the cap is still redacted")
    func redactedShortValueIsStillRedacted() {
        #expect(FieldPolicy.default.render(Self.value, field: "subject", maxLength: 120) == "<redacted:8 chars>")
    }

    @Test("an absent value renders as absent, also in a redacted field")
    func absentValueInARedactedField() {
        #expect(FieldPolicy.default.render(nil, field: "subject", maxLength: 120) == "<absent>")
    }
}
