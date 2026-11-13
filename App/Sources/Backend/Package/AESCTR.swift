import Foundation

/// AES-CTR, as an NCA's PartitionFS sections use it.
///
/// The counter does not start at zero. An NCA's CTR sections build it from two
/// places: the 8 bytes at +0x140 of the section's FS header (the top half of the
/// 128-bit counter, last header byte first) and the block's offset **within the
/// NCA** in 16-byte blocks (the bottom half). That is what hactool's
/// `nca_update_ctr` assembles. It is neither the offset in the section nor the
/// offset in the NSP that stores the NCA. Getting it wrong decrypts to noise, so
/// the counter is passed in rather than assumed; see `SectionReader.ctrCounter`.
enum AESCTR {

    enum Error: LocalizedError {
        case badCounter(Int)

        var errorDescription: String? {
            switch self {
            case .badCounter(let count):
                return "An AES-CTR counter must be 16 bytes; this one is \(count)."
            }
        }
    }

    /// Decrypts `data`, whose first block uses `counter`.
    static func decrypt(_ data: [UInt8], key: [UInt8], counter: [UInt8]) throws -> [UInt8] {
        guard key.count == 16 || key.count == 32 else { throw AESXTS.Error.badKeyLength(key.count) }
        guard counter.count == 16 else { throw Error.badCounter(counter.count) }
        let ecb = try AESXTS.ECB(key: key)

        var out = [UInt8]()
        out.reserveCapacity(data.count)
        var block = counter
        var offset = 0
        while offset < data.count {
            let stream = try ecb.encrypt(block)
            let count = min(16, data.count - offset)
            for i in 0..<count { out.append(data[offset + i] ^ stream[i]) }
            offset += count
            increment(&block)
        }
        return out
    }

    /// Adds one to the whole 128-bit counter, big-endian, carrying upwards.
    private static func increment(_ counter: inout [UInt8]) {
        var index = 15
        while index >= 0 {
            if counter[index] == 0xFF {
                counter[index] = 0
                index -= 1
            } else {
                counter[index] += 1
                return
            }
        }
    }
}
