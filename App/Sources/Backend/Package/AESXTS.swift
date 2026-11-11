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
enum AESXTS {

    enum Error: LocalizedError {
        case badKeyLength(Int)
        case cryptorFailed(Int32)
        case dataNotAligned(Int)

        var errorDescription: String? {
            switch self {
            case .badKeyLength(let n):
                return "An AES-XTS key must be 32 bytes (two AES-128 keys); this one is \(n)."
            case .cryptorFailed(let status):
                return "The system AES implementation failed (status \(status))."
            case .dataNotAligned(let n):
                return "AES-XTS works in 16-byte blocks; the data is \(n) bytes."
            }
        }
    }

    /// How the 128-bit sector tweak is laid out. Switch content reverses the
    /// usual order, but rather than trust that from memory, `decryptHeader`
    /// tries both and keeps the one that produces a valid NCA magic.
    enum TweakOrder: String, CaseIterable {
        case littleEndian
        case bigEndian

        func tweak(sector: UInt64) -> [UInt8] {
            var t = [UInt8](repeating: 0, count: 16)
            for i in 0..<8 {
                switch self {
                case .littleEndian:
                    t[i] = UInt8(truncatingIfNeeded: sector >> (8 * UInt64(i)))
                case .bigEndian:
                    t[i] = UInt8(truncatingIfNeeded: sector >> (8 * UInt64(7 - i)))
                }
            }
            return t
        }
    }

    /// Decrypts `data` (which starts at `sector`) with AES-XTS.
    static func decrypt(
        _ data: [UInt8],
        key: [UInt8],
        startSector: UInt64 = 0,
        order: TweakOrder = .littleEndian
    ) throws -> [UInt8] {
        guard key.count == 32 else { throw Error.badKeyLength(key.count) }
        guard data.count % 16 == 0 else { throw Error.dataNotAligned(data.count) }

        let dataKey = Array(key[0..<16])
        let tweakKey = Array(key[16..<32])
        let tweakAES = try ECB(key: tweakKey)

        var out = [UInt8]()
        out.reserveCapacity(data.count)

        // XTS works per 512-byte data unit here (the NCA sector size), each with
        // its own tweak, but because the tweak only depends on the absolute
        // sector and the blocks are contiguous, one running tweak is enough as
        // long as we re-seed it at every 512-byte boundary.
        var sector = startSector
        var blockInSector = 0
        var tweak = try tweakAES.encrypt(order.tweak(sector: sector))

        var offset = 0
        while offset < data.count {
            if blockInSector == 32 {   // 32 × 16 = 512 bytes
                sector += 1
                blockInSector = 0
                tweak = try tweakAES.encrypt(order.tweak(sector: sector))
            }

            var block = Array(data[offset..<(offset + 16)])
            for i in 0..<16 { block[i] ^= tweak[i] }
            var plain = try ECB.decryptBlock(block, key: dataKey)
            for i in 0..<16 { plain[i] ^= tweak[i] }
            out.append(contentsOf: plain)

            tweak = multiplyByX(tweak)
            blockInSector += 1
            offset += 16
        }
        return out
    }

    /// Encrypts `data`, the exact inverse of `decrypt`.
    ///
    /// The app itself only ever decrypts content. This exists so a synthetic
    /// fixture can be encrypted with the same tweak rules and then read back
    /// through the production path, which is how the tests prove the decryptor
    /// rather than restating it.
    static func encrypt(
        _ data: [UInt8],
        key: [UInt8],
        startSector: UInt64 = 0,
        order: TweakOrder = .littleEndian
    ) throws -> [UInt8] {
        guard key.count == 32 else { throw Error.badKeyLength(key.count) }
        guard data.count % 16 == 0 else { throw Error.dataNotAligned(data.count) }

        let dataKey = Array(key[0..<16])
        let tweakKey = Array(key[16..<32])
        let tweakAES = try ECB(key: tweakKey)

        var out = [UInt8]()
        out.reserveCapacity(data.count)

        var sector = startSector
        var blockInSector = 0
        var tweak = try tweakAES.encrypt(order.tweak(sector: sector))

        var offset = 0
        while offset < data.count {
            if blockInSector == 32 {   // 32 × 16 = 512 bytes
                sector += 1
                blockInSector = 0
                tweak = try tweakAES.encrypt(order.tweak(sector: sector))
            }

            var block = Array(data[offset..<(offset + 16)])
            for i in 0..<16 { block[i] ^= tweak[i] }
            var cipher = try ECB.encryptBlock(block, key: dataKey)
            for i in 0..<16 { cipher[i] ^= tweak[i] }
            out.append(contentsOf: cipher)

            tweak = multiplyByX(tweak)
            blockInSector += 1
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
