import XCTest
@testable import AgentsMessagerCore

final class EncodingTests: XCTestCase {
    func testB64u() {
        let d = Data([0xfb, 0xff, 0xfe, 0x01])
        XCTAssertEqual(Enc.b64u(d), "-__-AQ")
        XCTAssertEqual(Enc.fromB64u("-__-AQ"), d)
        XCTAssertNil(Enc.fromB64u("a+b="))
        XCTAssertNil(Enc.fromB64u("AR"))  // non-canonical spelling of "AQ"
        XCTAssertEqual(Enc.fromB64u("AQ"), Data([1]))
        XCTAssertEqual(Enc.hex(Data([0, 0xab])), "00ab")
    }

    func testBase32() {
        XCTAssertEqual(Enc.base32(Data([0xff, 0xff]), bits: 10), "ZZ")
        XCTAssertEqual(Enc.base32(Data(repeating: 0, count: 10), bits: 80), String(repeating: "0", count: 16))
        XCTAssertEqual(Enc.base32(Data([0b1000_0000]), bits: 8), "G0")
    }

    func testNormalize() {
        XCTAssertEqual(Enc.normalizeCode("o1il- ab"), "0111AB")
    }
}
