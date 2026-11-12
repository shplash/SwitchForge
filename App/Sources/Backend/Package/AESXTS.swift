import Foundation
import CommonCrypto

/// AES-XTS, built on CommonCrypto's AES-ECB rather than on its XTS mode.
///
/// Why not `kCCModeXTS` directly: Switch content uses a "non-standard tweak
/// (endianness is reversed)" (switchbrew, NCA § Encryption), and CommonCrypto's
/// XTS gives no control over how the sector number is written into the tweak.
/// Building XTS from ECB makes the tweak layout explicit and testable, at the
/// cost of a little speed.
///
/// XTS with a 256-bit key is two AES-128 keys: the data key and the tweak key.
///
/// ## The tweak layout is the whole trick
///
/// XTS encrypts a 16-byte block by xoring a tweak, running AES, and xoring the
/// same tweak again. The tweak is `AES(tweakKey, T)`, where `T` comes from the
/// data unit's index (the "sector"), and it is multiplied by x in GF(2^128)
/// between blocks of the data unit.
///
/// The Switch writes the sector into the **last** eight bytes of the 16-byte
/// `T`, most-significant byte at index 8, leaving the first eight bytes zero —
/// hactool's `get_tweak` in `aes.c`:
///
///     for (int i = 0xF; i >= 0; i--) { tweak[i] = sector & 0xFF; sector >>= 8; }
///
/// An earlier version of this file wrote the sector into the *first* eight bytes
/// instead, which is invisible at sector 0 (zero either way) and wrong for every
/// sector after it. That is exactly why the first 0x200 bytes of an NCA header
/// decrypted while the `NCA3` magic at 0x200 did not.
///
/// `tweakBlock(sector:)` is the single place that layout is decided, and
/// `AESXTSKnownAnswerTests` checks the result against published IEEE 1619
/// vectors rather than against this file's own encryptor.
enum AESXTS {

    /// The XTS data unit Switch content uses: 0x200 bytes, one NCA sector.
    static let dataUnitSize = 0x200

    enum Error: LocalizedError {
        case badKeyLength(Int)
        case cryptorFailed(Int32)
        case dataNotAligned(Int)
        case badTweakBlock(Int)
        case dataLongerThanOneUnit(Int)

        var errorDescription: String? {
            switch self {
            case .badKeyLength(let n):
                return "An AES-XTS key must be 32 bytes (two AES-128 keys); this one is \(n)."
            case .cryptorFailed(let status):
                return "The system AES implementation failed (status \(status))."
            case .dataNotAligned(let n):
                return "AES-XTS works in 16-byte blocks; the data is \(n) bytes."
            case .badTweakBlock(let n):
                return "An AES-XTS tweak is one 16-byte block; this one is \(n) bytes."
            case .dataLongerThanOneUnit(let n):
                return "A single-data-unit AES-XTS call takes at most "
                    + "\(AESXTS.dataUnitSize) bytes; this one is \(n)."
            }
        }
    }

    /// The 16-byte `T` for a data unit, as the Switch lays it out: the sector in
    /// bytes 8…15, most-significant byte first, bytes 0…7 zero.
    static func tweakBlock(sector: UInt64) -> [UInt8] {
        var t = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            t[8 + i] = UInt8(truncatingIfNeeded: sector >> (8 * UInt64(7 - i)))
        }
        return t
    }

    // MARK: - Whole buffers

    /// Decrypts `data`, which starts at data unit `startSector`.
    static func decrypt(_ data: [UInt8], key: [UInt8], startSector: UInt64 = 0) throws -> [UInt8] {
        try process(data, key: key, startSector: startSector, decrypting: true)
    }

    /// Encrypts `data`, the exact inverse of `decrypt`.
    ///
    /// The app itself only ever decrypts content. This exists so a synthetic
    /// fixture can be encrypted and then read back through the production path.
    /// It is **not** an independent implementation: a fixture encrypted here and
    /// decrypted here proves the plumbing, not the cipher. That is what
    /// `AESXTSKnownAnswerTests` is for.
    static func encrypt(_ data: [UInt8], key: [UInt8], startSector: UInt64 = 0) throws -> [UInt8] {
        try process(data, key: key, startSector: startSector, decrypting: false)
    }

    // MARK: - One data unit, with an explicit tweak

    /// Decrypts at most one data unit, starting from an explicit 16-byte tweak
    /// block instead of a sector number.
    ///
    /// Published XTS vectors (IEEE 1619, OpenSSL, NIST) give the tweak block
    /// itself, not a Switch sector number, so they can only be checked through
    /// this entry point. It is otherwise the same code path.
    static func decrypt(_ data: [UInt8], key: [UInt8], tweak: [UInt8]) throws -> [UInt8] {
        try processOneUnit(data, key: key, tweak: tweak, decrypting: true)
    }

    /// Encrypts at most one data unit from an explicit 16-byte tweak block.
    static func encrypt(_ data: [UInt8], key: [UInt8], tweak: [UInt8]) throws -> [UInt8] {
        try processOneUnit(data, key: key, tweak: tweak, decrypting: false)
    }

    // MARK: - The core

    private static func process(
        _ data: [UInt8],
        key: [UInt8],
        startSector: UInt64,
        decrypting: Bool
    ) throws -> [UInt8] {
        guard key.count == 32 else { throw Error.badKeyLength(key.count) }
        guard data.count % 16 == 0 else { throw Error.dataNotAligned(data.count) }

        let dataKey = Array(key[0..<16])
        let tweakKey = Array(key[16..<32])
        let tweakAES = try ECB(key: tweakKey)

        var out = [UInt8]()
        out.reserveCapacity(data.count)

        // Each data unit gets a tweak seeded from its own sector number, and the
        // tweak is multiplied by x for every 16-byte block inside it.
        let blocksPerUnit = dataUnitSize / 16
        var sector = startSector
        var blockInUnit = 0
        var tweak = try tweakAES.encrypt(tweakBlock(sector: sector))

        var offset = 0
        while offset < data.count {
            if blockInUnit == blocksPerUnit {
                sector += 1
                blockInUnit = 0
                tweak = try tweakAES.encrypt(tweakBlock(sector: sector))
            }

            var block = Array(data[offset..<(offset + 16)])
            for i in 0..<16 { block[i] ^= tweak[i] }
            var result: [UInt8]
            if decrypting {
                result = try ECB.decryptBlock(block, key: dataKey)
            } else {
                result = try ECB.encryptBlock(block, key: dataKey)
            }
            for i in 0..<16 { result[i] ^= tweak[i] }
            out.append(contentsOf: result)

            tweak = multiplyByX(tweak)
            blockInUnit += 1
            offset += 16
        }
        return out
    }

    private static func processOneUnit(
        _ data: [UInt8],
        key: [UInt8],
        tweak: [UInt8],
        decrypting: Bool
    ) throws -> [UInt8] {
        guard key.count == 32 else { throw Error.badKeyLength(key.count) }
        guard tweak.count == 16 else { throw Error.badTweakBlock(tweak.count) }
        guard data.count % 16 == 0 else { throw Error.dataNotAligned(data.count) }
        guard data.count <= dataUnitSize else { throw Error.dataLongerThanOneUnit(data.count) }

        let dataKey = Array(key[0..<16])
        let tweakAES = try ECB(key: Array(key[16..<32]))
        var running = try tweakAES.encrypt(tweak)

        var out = [UInt8]()
        out.reserveCapacity(data.count)

        var offset = 0
        while offset < data.count {
            var block = Array(data[offset..<(offset + 16)])
            for i in 0..<16 { block[i] ^= running[i] }
            var result: [UInt8]
            if decrypting {
                result = try ECB.decryptBlock(block, key: dataKey)
            } else {
                result = try ECB.encryptBlock(block, key: dataKey)
            }
            for i in 0..<16 { result[i] ^= running[i] }
            out.append(contentsOf: result)

            running = multiplyByX(running)
            offset += 16
        }
        return out
    }

    /// Multiplication by x in GF(2^128), the XTS tweak advance.
    private static func multiplyByX(_ t: [UInt8]) -> [UInt8] {
        var out = [UInt8](repeating: 0, count: 16)
        var carry: UInt8 = 0
        for i in 0..<16 {
            out[i] = (t[i] << 1) | carry
            carry = t[i] >> 7
        }
        if carry != 0 { out[0] ^= 0x87 }
        return out
    }

    /// One AES block, ECB. Used for XTS internals and for the ticket's title key.
    struct ECB {
        private let key: [UInt8]

        init(key: [UInt8]) throws {
            guard key.count == 16 || key.count == 32 else { throw Error.badKeyLength(key.count) }
            self.key = key
        }

        func encrypt(_ block: [UInt8]) throws -> [UInt8] {
            try Self.encryptBlock(block, key: key)
        }

        static func encryptBlock(_ block: [UInt8], key: [UInt8]) throws -> [UInt8] {
            try run(block, key: key, operation: CCOperation(kCCEncrypt))
        }

        static func decryptBlock(_ block: [UInt8], key: [UInt8]) throws -> [UInt8] {
            try run(block, key: key, operation: CCOperation(kCCDecrypt))
        }

        private static func run(_ block: [UInt8], key: [UInt8], operation: CCOperation) throws -> [UInt8] {
            guard block.count == 16 else { throw Error.dataNotAligned(block.count) }
            var out = [UInt8](repeating: 0, count: 16)
            var moved = 0
            let status = key.withUnsafeBytes { keyBytes in
                block.withUnsafeBytes { dataBytes in
                    CCCrypt(
                        operation,
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyBytes.baseAddress, key.count,
                        nil,
                        dataBytes.baseAddress, 16,
                        &out, 16,
                        &moved
                    )
                }
            }
            guard status == CCCryptorStatus(kCCSuccess), moved == 16 else {
                throw Error.cryptorFailed(status)
            }
            return out
        }
    }
}
