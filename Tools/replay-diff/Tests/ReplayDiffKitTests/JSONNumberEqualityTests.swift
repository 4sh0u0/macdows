import Foundation
import Testing
@testable import ReplayDiffKit

/// `JSONNumber` equality and hashing from hand-made values: no decoder, no file, no shared state.
/// Both go through `canonical`, so an integral value must compare and hash alike whichever arm holds
/// it, while two distinct 64-bit integers, a fraction and a large floating value must stay apart.
@Suite("JSONNumber canonical equality and hashing")
struct JSONNumberEqualityTests {
    @Test("an integral value is equal across the signed, unsigned and floating arms and hashes alike")
    func integralValueIsEqualAcrossArms() {
        let signed = JSONNumber.signed(5)
        let unsigned = JSONNumber.unsigned(5)
        let floating = JSONNumber.floating(5)
        #expect(signed.canonical == "5")
        #expect(unsigned.canonical == "5")
        #expect(floating.canonical == "5")
        #expect(signed == unsigned)
        #expect(signed == floating)
        #expect(unsigned == floating)
        #expect(signed.hashValue == unsigned.hashValue)
        #expect(signed.hashValue == floating.hashValue)
        #expect(Set([signed, unsigned, floating]).count == 1)
        #expect(Set([JSONValue.number(signed), .number(unsigned), .number(floating)]).count == 1)
    }

    @Test("integers that Double cannot tell apart stay unequal in both integer arms")
    func largeIntegersStayDistinct() {
        let unsignedMax = JSONNumber.unsigned(18_446_744_073_709_551_615)
        let unsignedBelow = JSONNumber.unsigned(18_446_744_073_709_551_614)
        #expect(unsignedMax.canonical == "18446744073709551615")
        #expect(unsignedBelow.canonical == "18446744073709551614")
        #expect(unsignedMax != unsignedBelow)
        let signedMax = JSONNumber.signed(9_223_372_036_854_775_807)
        let signedBelow = JSONNumber.signed(9_223_372_036_854_775_806)
        #expect(signedMax.canonical == "9223372036854775807")
        #expect(signedBelow.canonical == "9223372036854775806")
        #expect(signedMax != signedBelow)
    }

    @Test("a sign or a fraction keeps values apart, and negative zero equals integer zero")
    func signFractionAndNegativeZero() {
        #expect(JSONNumber.signed(-7).canonical == "-7")
        #expect(JSONNumber.signed(-7) != .unsigned(7))
        #expect(JSONNumber.floating(1.5).canonical == "1.5")
        #expect(JSONNumber.floating(1.5) != .signed(1))
        #expect(JSONNumber.floating(1.5) != .signed(2))
        let negativeZero: Double = -0.0
        #expect(negativeZero.sign == .minus)
        #expect(JSONNumber.floating(negativeZero).canonical == "0")
        #expect(JSONNumber.floating(negativeZero) == .signed(0))
        #expect(JSONNumber.floating(negativeZero) == .unsigned(0))
    }

    @Test("an integral floating value beyond the range where Double holds every integer is not equal to the same integer")
    func integralFloatingBeyondExactRangeIsNotAnInteger() {
        let floating = JSONNumber.floating(4_611_686_018_427_387_904)
        #expect(floating != .signed(4_611_686_018_427_387_904))
        #expect(floating != .unsigned(4_611_686_018_427_387_904))
    }

    @Test("a floating value beyond the integer arms keeps the spelling of Double")
    func floatingBeyondTheIntegerArmsKeepsItsSpelling() {
        #expect(JSONNumber.floating(1e20).canonical == "1e+20")
    }
}
