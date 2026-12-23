import Foundation
import Testing

@testable import MacdowsCore

/// ADR-0024 D-10 ②: fingerprint normalisation, display form and preset parsing.
@Suite("CertificateFingerprint (ADR-0024 D-3)")
struct CertificateFingerprintTests {
    static let lower = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

    @Test("colons, spaces, hyphens and mixed case all normalise to the 64-digit lower-case form")
    func separatorsAndCaseNormalise() throws {
        let colon = "00:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00:11:22:33:44:55:66:77:88:99:aa:BB:cc:DD:ee:FF"
        let spaced = "0011 2233 4455 6677 8899 AABB CCDD EEFF\n0011-2233-4455-6677-8899-aabb-ccdd-eeff"
        for input in [Self.lower, Self.lower.uppercased(), colon, spaced] {
            let parsed = try CertificateFingerprint.parse(input).get()
            #expect(parsed.canonical == Self.lower, "\(input)")
        }
    }

    @Test("equality is canonical equality: case never matters")
    func equalityIgnoresInputCase() throws {
        let a = try CertificateFingerprint.parse(Self.lower).get()
        let b = try CertificateFingerprint.parse(Self.lower.uppercased()).get()
        #expect(a == b)
        #expect(CertificateFingerprint(canonical: Self.lower.uppercased()) == a)
    }

    @Test("20 bytes is refused as SHA-1; other lengths, odd digit counts, stray characters and empty input are refused")
    func refusals() {
        let sha1 = String(repeating: "ab", count: 20)
        #expect(CertificateFingerprint.parse(sha1) == .failure(.sha1Length))
        #expect(CertificateFingerprint.parse(String(repeating: "ab", count: 31)) == .failure(.wrongLength(bytes: 31)))
        #expect(CertificateFingerprint.parse(String(repeating: "ab", count: 33)) == .failure(.wrongLength(bytes: 33)))
        #expect(CertificateFingerprint.parse(String(Self.lower.dropLast())) == .failure(.oddDigitCount))
        #expect(CertificateFingerprint.parse(Self.lower.replacingOccurrences(of: "ff", with: "fg")) == .failure(.invalidCharacter))
        #expect(CertificateFingerprint.parse(" : - ") == .failure(.empty))
        #expect(CertificateFingerprint.parse("") == .failure(.empty))
        #expect(CertificateFingerprint(canonical: "00:11") == nil)
        #expect(CertificateFingerprint(canonical: String(Self.lower.dropLast(2))) == nil)
    }

    @Test("display form: upper case, colon separated, eight bytes per line, four lines")
    func displayForm() throws {
        let fp = try CertificateFingerprint.parse(Self.lower).get()
        #expect(fp.displayLines == [
            "00:11:22:33:44:55:66:77",
            "88:99:AA:BB:CC:DD:EE:FF",
            "00:11:22:33:44:55:66:77",
            "88:99:AA:BB:CC:DD:EE:FF",
        ])
        #expect(fp.shortDisplay == "00:11:22:33:44:55:66:77")
        #expect(try CertificateFingerprint.parse(fp.displayString).get() == fp, "the display form parses back")
    }

    @Test("Codable round-trips the canonical form and rejects anything else")
    func codable() throws {
        let fp = try CertificateFingerprint.parse(Self.lower).get()
        let data = try JSONEncoder().encode([fp])
        #expect(String(decoding: data, as: UTF8.self) == "[\"\(Self.lower)\"]")
        #expect(try JSONDecoder().decode([CertificateFingerprint].self, from: data) == [fp])
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode([CertificateFingerprint].self, from: Data("[\"00:11\"]".utf8))
        }
    }

    // MARK: separators beyond colon, space and hyphen

    /// `lower` as 32 two-digit bytes joined by `separator`.
    static func bytes(joinedBy separator: String) -> String {
        let digits = Array(lower)
        return stride(from: 0, to: digits.count, by: 2)
            .map { String(digits[$0..<$0 + 2]) }
            .joined(separator: separator)
    }

    // Guards the `parse` doc sentence that lists tab, CR, LF and CR LF as separators. Each one is
    // named here on purpose, so shrinking `acceptedSeparators` cannot make this test shrink with it.
    @Test("tab, CR, LF and CR LF each separate the digits, and may pad both ends, like a colon does",
          arguments: ["\t", "\r", "\n", "\r\n"])
    func controlSeparatorsNormalise(separator: String) throws {
        let between = Self.bytes(joinedBy: separator)
        for input in [between, separator + between + separator] {
            let parsed = try CertificateFingerprint.parse(input).get()
            #expect(parsed.canonical == Self.lower, "\(input.debugDescription)")
        }
    }

    // Guards the Windows paste path: the four display lines arrive with CR LF line ends, and Swift
    // reads each CR LF as one Character that has to be in `acceptedSeparators` by itself.
    @Test("the four display lines pasted with Windows line endings parse back to the same fingerprint")
    func displayFormWithCRLFLinesParsesBack() throws {
        let fp = try CertificateFingerprint.parse(Self.lower).get()
        let pasted = fp.displayLines.joined(separator: "\r\n") + "\r\n"
        #expect(pasted.contains("\r\n"))
        #expect(try CertificateFingerprint.parse(pasted).get() == fp)
    }

    // Guards the `acceptedSeparators` doc sentence for every member, including any added later.
    @Test("every accepted separator, between the digits or around them, normalises to the canonical form",
          arguments: CertificateFingerprint.acceptedSeparators.sorted())
    func everyAcceptedSeparatorNormalises(separator: Character) throws {
        let text = String(separator)
        let between = Self.bytes(joinedBy: text)
        for input in [between, text + between + text] {
            let parsed = try CertificateFingerprint.parse(input).get()
            #expect(parsed.canonical == Self.lower, "\(input.debugDescription)")
        }
    }

    // Guards the other side of the same sentence: a character that merely looks like a separator
    // is still an invalid character, so the set is not widened by accident.
    @Test("a lookalike that is not an accepted separator is an invalid character",
          arguments: [".", "_", ",", "\u{00A0}", "\u{2003}", "\u{000B}", "\u{000C}"])
    func lookalikeSeparatorsAreRefused(lookalike: String) throws {
        let character = try #require(lookalike.first)
        try #require(!CertificateFingerprint.acceptedSeparators.contains(character))
        let input = String(Self.lower.prefix(2)) + lookalike + String(Self.lower.dropFirst(2))
        #expect(CertificateFingerprint.parse(input) == .failure(.invalidCharacter), "\(input.debugDescription)")
    }

    // Guards the `ParseError.empty` doc sentence ("Nothing but separators") for every separator.
    @Test("input made only of separators, CR LF included, is empty")
    func separatorOnlyInputIsEmpty() {
        // The sweeps over `acceptedSeparators` (here and in the parameterised test above) run zero times
        // on an empty set, so the seven members are named: a shrunken set cannot pass unseen.
        #expect(CertificateFingerprint.acceptedSeparators.isSuperset(of: [":", " ", "-", "\t", "\n", "\r", "\r\n"]))
        for separator in CertificateFingerprint.acceptedSeparators {
            #expect(CertificateFingerprint.parse(String(separator)) == .failure(.empty), "\(String(reflecting: separator))")
        }
        // One string with a lone CR, a lone LF and two CR LF, so removing any of the three is seen.
        #expect(CertificateFingerprint.parse("\t\r\n \n\r:-\r\n") == .failure(.empty))
    }

    // Guards the second clause of the `init?(canonical:)` guard: each value below is 64
    // characters long, so the length clause holds and only the character clause can refuse it.
    @Test("a full-length canonical value with a non-hex character is refused, also when decoded")
    func fullLengthNonHexCanonicalIsRefused() {
        let allG = String(repeating: "g", count: 64)
        let colonFirst = ":" + String(Self.lower.dropFirst())
        #expect(allG.count == 64 && colonFirst.count == 64)
        #expect(CertificateFingerprint(canonical: allG) == nil)
        #expect(CertificateFingerprint(canonical: colonFirst) == nil)
        let json = Data("[\"\(allG)\"]".utf8)
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode([CertificateFingerprint].self, from: json)
        }
    }

    // Guards the `isASCII` half of the `parse` guard. `Character.isHexDigit` is taken to be true
    // for FULLWIDTH DIGIT ZERO; the first `#require` checks that, and if it fails this test fails
    // on the unchanged code: the input then cannot tell `isASCII` apart and the test is removed.
    @Test("a fullwidth digit is an invalid character for parse")
    func fullwidthDigitIsInvalidForParse() throws {
        try #require(Character("\u{FF10}").isHexDigit)
        let input = "\u{FF10}" + String(Self.lower.dropFirst())
        try #require(input.count == 64)
        #expect(CertificateFingerprint.parse(input) == .failure(.invalidCharacter))
    }

    // Guards the `isASCII` half of the character clause of `init?(canonical:)`; same premise
    // and same removal rule as the test above.
    @Test("a fullwidth digit is refused by the canonical initialiser")
    func fullwidthDigitIsRefusedAsCanonical() throws {
        try #require(Character("\u{FF10}").isHexDigit)
        let value = "\u{FF10}" + String(Self.lower.dropFirst())
        try #require(value.count == 64)
        #expect(CertificateFingerprint(canonical: value) == nil)
    }

    @Test("description and string interpolation give the canonical form")
    func descriptionIsTheCanonicalForm() throws {
        let fp = try CertificateFingerprint.parse(Self.lower.uppercased()).get()
        #expect(fp.description == Self.lower)
        #expect("\(fp)" == Self.lower)
    }

    @Test("decoding an upper-case canonical value folds it to lower case")
    func decodingUpperCaseFoldsToLowerCase() throws {
        let data = Data("[\"\(Self.lower.uppercased())\"]".utf8)
        let decoded = try JSONDecoder().decode([CertificateFingerprint].self, from: data)
        let expected = try CertificateFingerprint.parse(Self.lower).get()
        #expect(decoded.map(\.canonical) == [Self.lower])
        #expect(decoded == [expected])
    }
}

