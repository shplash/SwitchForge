import Foundation

/// Reads byte ranges from a file without loading it. A 601 MB NSP, or a 26 GB
/// RomFS image, must never be held in memory on a phone.
struct FileRangeReader {
    private let handle: FileHandle

    init(url: URL) throws {
        handle = try FileHandle(forReadingFrom: url)
    }

    func close() { try? handle.close() }

    var size: UInt64 {
        (try? handle.seekToEnd()) ?? 0
    }

    /// Exactly `length` bytes at `offset`, or fewer at end of file.
    func read(_ offset: UInt64, _ length: Int) throws -> [UInt8] {
        try handle.seek(toOffset: offset)
        let data = try handle.read(upToCount: length) ?? Data()
        return [UInt8](data)
    }

    func reader() -> (UInt64, Int) throws -> [UInt8] {
        { offset, length in try read(offset, length) }
    }
}

/// A Nintendo Content Archive header, decrypted.
///
/// The NCA header is **not** plaintext: the first 0xC00 bytes are AES-XTS
/// encrypted with `header_key` (switchbrew, NCA § Encryption). So reading a
/// content type or a title ID is already proof that the user's keys are real,
/// not merely well-formed — which is exactly the distinction the app has to make.
struct NCAHeader {

    /// Content types, switchbrew NCA § Header offset 0x205.
    ///
    /// **An unrecognised value is its own case, not `Program`.** This used to be
    /// `ContentType(rawValue:) ?? .program`, which silently promoted any value this
    /// project has never seen — a new content type in a later system version, or a
    /// corrupted byte — into the one kind of NCA the extractors act on. A wrong
    /// Program NCA is then chosen and its sections are read as game code and game
    /// data. The raw byte is kept so the log can say what was actually there.
    enum ContentType: Equatable {
        case program
        case meta
        case control
        case manual
        case data
        case publicData
        case unknown(UInt8)

        /// The byte this case came from, which is what a log should print.
        var raw: UInt8 {
            switch self {
            case .program: return 0
            case .meta: return 1
            case .control: return 2
            case .manual: return 3
            case .data: return 4
            case .publicData: return 5
            case .unknown(let value): return value
            }
        }

        /// The only place a byte becomes a case. Never returns a guess.
        init(raw: UInt8) {
            switch raw {
            case 0: self = .program
            case 1: self = .meta
            case 2: self = .control
            case 3: self = .manual
            case 4: self = .data
            case 5: self = .publicData
            default: self = .unknown(raw)
            }
        }

        var label: String {
            switch self {
            case .program: return "Program"
            case .meta: return "Meta"
            case .control: return "Control"
            case .manual: return "Manual"
            case .data: return "Data"
            case .publicData: return "PublicData"
            case .unknown(let value): return String(format: "unknown type 0x%02x", value)
            }
        }
    }

    var magic: String
    var distributionType: UInt8
    var contentType: ContentType
    var keyGenerationOld: UInt8
    var keyAreaEncryptionKeyIndex: UInt8
    var contentSize: UInt64
    var programId: UInt64
    var contentIndex: UInt32
    var keyGeneration: UInt8
    /// 0x221, SignatureKeyGeneration. It selects the key the header's own
    /// signature is checked with and does **not** select the content's crypto
    /// keys. Kept because it is a real field, and deliberately not used to pick a
    /// key: an earlier version of this file did, which was wrong.
    var signatureKeyGeneration: UInt8
    var rightsId: [UInt8]
    var sectionStartOffsets: [(start: UInt32, end: UInt32)]
    /// Where this NCA begins inside the file it was read from. An NCA inside an
    /// NSP starts after the PFS0 header, entry table and name table, so its own
    /// section offsets are relative to *this*, not to the start of the file. A
    /// reader that forgets it decrypts bytes from the middle of nowhere, and the
    /// master hash is what catches it.
    var baseOffset: UInt64
    /// The decrypted 0xC00-byte header. The section headers and the key area live
    /// in here. It holds no plaintext key: the key area inside it is still
    /// encrypted with the key area key.
    var raw: [UInt8]

    /// The master key revision this header's content needs.
    ///
    /// switchbrew (NCA § Header) gives the key index as the larger of
    /// KeyGenerationOld (0x206) and KeyGeneration (0x220), and notes that
    /// generations 0 and 1 are both revision 0. hactool's `nca_process` does
    /// exactly that before subtracting one. Content from 3.0.0 itself uses a
    /// shifted index instead; that era's NCAs are not handled here, and the
    /// master-hash check refuses rather than guessing a key.
    var masterKeyRevision: Int { max(Int(max(keyGenerationOld, keyGeneration)) - 1, 0) }

    var hasRightsId: Bool { rightsId.contains { $0 != 0 } }

    enum Error: LocalizedError {
        case notAnNCA(found: String)
        case tooShort
        /// The AES call itself failed, which is a different thing from a key that
        /// decrypts to the wrong bytes: the first is a cryptographic error, the
        /// second is a wrong key or a file that is not an NCA.
        case decryptionFailed(String)

        var errorDescription: String? {
            switch self {
            case .notAnNCA(let found):
                return "The header did not decrypt to an NCA (it began \(found)); either this is not an NCA or the header_key is wrong."
            case .tooShort:
                return "This member is smaller than an NCA header (0xC00 bytes), so it cannot be one."
            case .decryptionFailed(let why):
                return "The header could not be decrypted at all: \(why)"
            }
        }
    }

    /// Decrypts and parses the header at `offset` within `reader`.
    ///
    /// `declaredSize` is the length the container says this member has. It is
    /// checked first: a member shorter than 0xC00 cannot be an NCA, and reading
    /// 0xC00 bytes out of one would take bytes from whatever follows it. When the
    /// size is not known (a bare `.nca` file, say) pass nil and the file's own
    /// end is the only limit.
    ///
    /// There is exactly one tweak layout here. An earlier version tried both byte
    /// orders and kept whichever produced an `NCAx` magic; that was wrong twice
    /// over — it hid a real bug behind a coin flip, and neither order was the
    /// Switch's, so on real content both failed.
    static func read(
        reader: FileRangeReader,
        offset: UInt64,
        headerKey: [UInt8],
        declaredSize: UInt64? = nil
    ) throws -> NCAHeader {
        if let declaredSize, declaredSize < 0xC00 { throw Error.tooShort }

        let encrypted = try reader.read(offset, 0xC00)
        guard encrypted.count == 0xC00 else { throw Error.tooShort }

        let h: [UInt8]
        do {
            h = try AESXTS.decrypt(encrypted, key: headerKey, startSector: 0)
        } catch {
            throw Error.decryptionFailed(error.localizedDescription)
        }
        guard isValidMagic(h) else {
            // The magic is the first thing the decryption has to get right. Report
            // what is actually there, so a wrong key and a wrong layout can be told
            // apart from a file that is simply not an NCA.
            let magic = Array(h[0x200..<0x204]).map { String(format: "%02X", $0) }.joined(separator: " ")
            throw Error.notAnNCA(found: magic)
        }

        let magic = String(bytes: h[0x200..<0x204].filter { $0 >= 0x20 && $0 < 0x7F }, encoding: .utf8) ?? "?"

        var sections: [(UInt32, UInt32)] = []
        for i in 0..<4 {
            let base = 0x240 + i * 0x10
            let start = PFS0.readU32(h, base)
            let end = PFS0.readU32(h, base + 4)
            sections.append((start, end))
        }

        return NCAHeader(
            magic: magic,
            distributionType: h[0x204],
            contentType: ContentType(raw: h[0x205]),
            keyGenerationOld: h[0x206],
            keyAreaEncryptionKeyIndex: h[0x207],
            contentSize: PFS0.readU64(h, 0x208),
            programId: PFS0.readU64(h, 0x210),
            contentIndex: PFS0.readU32(h, 0x218),
            keyGeneration: h[0x220],
            signatureKeyGeneration: h[0x221],
            rightsId: Array(h[0x230..<0x240]),
            sectionStartOffsets: sections,
            baseOffset: offset,
            raw: h
        )
    }

    private static func isValidMagic(_ h: [UInt8]) -> Bool {
        guard h.count >= 0x204 else { return false }
        return h[0x200] == 0x4E && h[0x201] == 0x43 && h[0x202] == 0x41   // "NCA"
    }

    /// Sections this NCA actually uses, as (index, start offset, byte length).
    ///
    /// The offsets are **absolute in the file the NCA was read from**, so a caller
    /// holding one handle on the package can read them directly. The NCA's own
    /// section table counts 0x200-byte blocks from the start of the NCA.
    var enabledSections: [(index: Int, offset: UInt64, length: UInt64)] {
        sectionStartOffsets.enumerated().compactMap { index, entry in
            guard entry.end > entry.start else { return nil }
            let start = baseOffset + UInt64(entry.start) * 0x200
            let end = baseOffset + UInt64(entry.end) * 0x200
            return (index, start, end - start)
        }
    }
}
