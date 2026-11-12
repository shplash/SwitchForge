import XCTest

/// Known-answer tests for AES-XTS and AES-ECB.
///
/// Every other crypto test in this project is a round trip: a fixture encrypts
/// with `AESXTS.encrypt` and the reader decrypts with `AESXTS.decrypt`. Two
/// mutually wrong functions pass that, and an earlier version of this code did
/// exactly that — its tweak block was in the wrong eight bytes, and every
/// round-trip test still went green while real NCA headers failed on a device.
///
/// So the expected values here come from **outside this repository**:
///
/// - XTS: the test vectors of IEEE Std 1619-2007 itself, as published in
///   OpenSSL's `test/recipes/30-test_evp_data/evpciph_aes_common.txt` under
///   "AES XTS test vectors from IEEE Std 1619-2007". OpenSSL's `IV` is the
///   16-byte XTS tweak block, which is why they go through
///   `AESXTS.decrypt(_:key:tweak:)`.
/// - ECB: NIST SP 800-38A F.1.1 (AES-128-ECB), also as published there.
///
/// None of these were produced by SwitchForge's own code. Do not "fix" a failure
/// here by changing the expected value.
final class AESXTSKnownAnswerTests: XCTestCase {

    private func bytes(_ hex: String) -> [UInt8] {
        var out: [UInt8] = []
        var i = hex.startIndex
        while i < hex.endIndex {
            let next = hex.index(i, offsetBy: 2)
            guard let b = UInt8(hex[i..<next], radix: 16) else {
                XCTFail("not hex: \(hex)")
                return []
            }
            out.append(b)
            i = next
        }
        return out
    }

    // MARK: - AES-XTS, IEEE 1619-2007

    /// IEEE 1619 vector 1: two 16-byte blocks in one data unit.
    func testIEEEXTSVectorOne() throws {
        let key = bytes("11111111111111111111111111111111"
            + "22222222222222222222222222222222")
        let tweak = bytes("33333333330000000000000000000000")
        let plain = bytes(String(repeating: "44", count: 32))
        let cipher = bytes("c454185e6a16936e39334038acef838b"
            + "fb186fff7480adc4289382ecd6d394f0")

        XCTAssertEqual(plain.count, 32)
        XCTAssertEqual(cipher.count, 32)

        XCTAssertEqual(try AESXTS.decrypt(cipher, key: key, tweak: tweak), plain)
        XCTAssertEqual(try AESXTS.encrypt(plain, key: key, tweak: tweak), cipher)
    }

    /// IEEE 1619 vector 2: the same tweak and plaintext under a different key, so
    /// a pass cannot come from the tweak alone.
    func testIEEEXTSVectorTwo() throws {
        let key = bytes("fffefdfcfbfaf9f8f7f6f5f4f3f2f1f0"
            + "22222222222222222222222222222222")
        let tweak = bytes("33333333330000000000000000000000")
        let plain = bytes(String(repeating: "44", count: 32))
        let cipher = bytes("af85336b597afc1a900b2eb21ec949d2"
            + "92df4c047e0b21532186a5971a227a89")

        XCTAssertEqual(try AESXTS.decrypt(cipher, key: key, tweak: tweak), plain)
        XCTAssertEqual(try AESXTS.encrypt(plain, key: key, tweak: tweak), cipher)
    }

    /// A wrong key must not decrypt the vector. If this ever passes, the cipher is
    /// not doing anything and the tests above are meaningless.
    func testIEEEXTSVectorRejectsAWrongKey() throws {
        let key = bytes("11111111111111111111111111111111"
            + "22222222222222222222222222222222")
        let wrongKey = bytes("11111111111111111111111111111111"
            + "22222222222222222222222222222223")
        let tweak = bytes("33333333330000000000000000000000")
        let plain = bytes(String(repeating: "44", count: 32))
        let cipher = bytes("c454185e6a16936e39334038acef838b"
            + "fb186fff7480adc4289382ecd6d394f0")

        XCTAssertNotEqual(try AESXTS.decrypt(cipher, key: wrongKey, tweak: tweak), plain)
    }

    // MARK: - The tweak block, which is what was wrong

    /// hactool's `get_tweak` writes the sector into bytes 8…15 of the 16-byte
    /// block, most-significant byte first, leaving bytes 0…7 zero. An earlier
    /// version of this file wrote it into bytes 0…7, which is indistinguishable at
    /// sector 0 and wrong everywhere else.
    func testTweakBlockPutsTheSectorInTheLastEightBytes() {
        XCTAssertEqual(AESXTS.tweakBlock(sector: 0), [UInt8](repeating: 0, count: 16))

        var one = [UInt8](repeating: 0, count: 16)
        one[15] = 1
        XCTAssertEqual(AESXTS.tweakBlock(sector: 1), one)

        // The most significant byte belongs at index 8, not index 0.
        XCTAssertEqual(
            AESXTS.tweakBlock(sector: 0x0102_0304_0506_0708),
            [0, 0, 0, 0, 0, 0, 0, 0, 1, 2, 3, 4, 5, 6, 7, 8]
        )

        // A sector that only fits in the high half must not be truncated away.
        XCTAssertEqual(
            AESXTS.tweakBlock(sector: 0x8000_0000_0000_0000),
            [0, 0, 0, 0, 0, 0, 0, 0, 0x80, 0, 0, 0, 0, 0, 0, 0]
        )
    }

    /// Ties the two entry points together: sector 0 must mean an all-zero tweak
    /// block, so the IEEE vectors above really do exercise the path the app uses
    /// when it decrypts a header or a section.
    func testSectorZeroIsTheSameAsAnAllZeroTweakBlock() throws {
        let key = bytes("11111111111111111111111111111111"
            + "22222222222222222222222222222222")
        let data = (0..<0x40).map { UInt8($0) }

        XCTAssertEqual(
            try AESXTS.encrypt(data, key: key, startSector: 0),
            try AESXTS.encrypt(data, key: key, tweak: [UInt8](repeating: 0, count: 16))
        )
    }

    /// Sector 1 must equal an explicit tweak of `00…00 01`, which is the same
    /// statement from the other direction.
    func testSectorOneMatchesItsTweakBlock() throws {
        let key = bytes("11111111111111111111111111111111"
            + "22222222222222222222222222222222")
        let data = (0..<0x20).map { UInt8(0x80 &+ $0) }

        var expectedTweak = [UInt8](repeating: 0, count: 16)
        expectedTweak[15] = 1

        XCTAssertEqual(
            try AESXTS.encrypt(data, key: key, startSector: 1),
            try AESXTS.encrypt(data, key: key, tweak: expectedTweak)
        )
    }

    // MARK: - Refusals

    func testOneDataUnitRefusesMoreThanASector() {
        let key = [UInt8](repeating: 0x11, count: 32)
        let data = [UInt8](repeating: 0, count: AESXTS.dataUnitSize + 16)
        XCTAssertThrowsError(try AESXTS.decrypt(data, key: key, tweak: [UInt8](repeating: 0, count: 16)))
    }

    func testATweakThatIsNotOneBlockIsRefused() {
        let key = [UInt8](repeating: 0x11, count: 32)
        XCTAssertThrowsError(try AESXTS.decrypt([UInt8](repeating: 0, count: 16), key: key, tweak: [0, 1, 2]))
    }

    func testAKeyThatIsNotTwoAES128KeysIsRefused() {
        XCTAssertThrowsError(try AESXTS.decrypt([UInt8](repeating: 0, count: 16), key: [UInt8](repeating: 0, count: 16)))
    }

    // MARK: - AES-ECB, NIST SP 800-38A F.1.1

    /// The block cipher underneath XTS and underneath the ticket's title key.
    func testNISTAES128ECBVector() throws {
        let key = bytes("2B7E151628AED2A6ABF7158809CF4F3C")
        let plain = bytes("6BC1BEE22E409F96E93D7E117393172A")
        let cipher = bytes("3AD77BB40D7A3660A89ECAF32466EF97")

        XCTAssertEqual(try AESXTS.ECB.encryptBlock(plain, key: key), cipher)
        XCTAssertEqual(try AESXTS.ECB.decryptBlock(cipher, key: key), plain)
    }

    /// The second NIST block, so a pass cannot come from one lucky block.
    func testNISTAES128ECBSecondBlock() throws {
        let key = bytes("2B7E151628AED2A6ABF7158809CF4F3C")
        let plain = bytes("AE2D8A571E03AC9C9EB76FAC45AF8E51")
        let cipher = bytes("F5D3D58503B9699DE785895A96FDBAAF")

        XCTAssertEqual(try AESXTS.ECB.encryptBlock(plain, key: key), cipher)
        XCTAssertEqual(try AESXTS.ECB.decryptBlock(cipher, key: key), plain)
    }
}
