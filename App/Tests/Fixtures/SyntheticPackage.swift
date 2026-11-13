import Foundation
import CryptoKit

/// Builds a synthetic NSP holding one synthetic Program NCA.
///
/// Nothing here comes from a game. The bytes are constructed so that every rule
/// the reader relies on is exercised for real: a 0xC00 header encrypted with
/// AES-XTS, a 0x40-byte key area encrypted with AES-ECB, a HierarchicalSha256
/// table whose master hash covers it, and a PFS0 whose data blocks are hashed
/// individually. Because the fixture is encrypted with the same primitives the
/// reader decrypts with, a test can prove the reader end to end rather than
/// restating its assumptions.
///
/// The layout it writes follows switchbrew (NCA § Header, FsHeader,
/// HierarchicalSha256Data) and hactool's `nca.c`, and is documented inline so a
/// reader can check it against those sources.
enum SyntheticPackage {

    /// Which crypto arrangement the NCA uses.
    enum Mode {
        /// Standard crypto, AES-XTS section key from the key area's entries 0+1.
        case standardXTS
        /// Standard crypto, AES-CTR section key from the key area's entry 2.
        case standardCTR
        /// A rights-ID NCA: the section key is the ticket's title key, used as an
        /// AES-CTR key, exactly as hactool does. The key area holds a decoy.
        case rightsIDCTR
    }

    struct Built {
        var nca: [UInt8]
        var nsp: [UInt8]
        var headerKey: [UInt8]
        var areaKey: [UInt8]
        var titlekek: [UInt8]
        var titleKey: [UInt8]
        var rightsID: [UInt8]
        var sectionKey: [UInt8]
        var sectionOffset: Int
        var sectionCiphertext: [UInt8]
        /// The section's plaintext, exactly as it was encrypted. A test can
        /// compare a decryption against this to see where it diverged.
        var sectionPlaintext: [UInt8]
        var hashTableOffset: Int
        var hashTableSize: Int
        var pfs0Offset: Int
        var pfs0Size: Int
        var blockSize: Int
        var ctrValue: UInt64
        /// Where the NCA starts inside the NSP. A test that reads the NCA must
        /// read from here, not from 0: offset 0 of the container is the PFS0
        /// header, so reading there decrypts a container header as if it were an
        /// NCA header. `UInt64` because `NCAHeader.read(offset:)` takes one.
        var ncaOffsetInNSP: UInt64
        var files: [(name: String, bytes: [UInt8])]
        var mode: Mode

        /// A `prod.keys` file in the format `KeySet` reads.
        ///
        /// `hex` is written out with its type because a nested type cannot call an
        /// enclosing type's static method unqualified.
        func keyText(omitting: [String] = []) -> String {
            var lines: [String] = []
            if !omitting.contains("header_key") {
                lines.append("header_key = \(SyntheticPackage.hex(headerKey))")
            }
            if !omitting.contains("key_area_key_application_00") {
                lines.append("key_area_key_application_00 = \(SyntheticPackage.hex(areaKey))")
            }
            if !omitting.contains("titlekek_00") {
                lines.append("titlekek_00 = \(SyntheticPackage.hex(titlekek))")
            }
            return lines.joined(separator: "\n")
        }

        func keySet(omitting: [String] = []) throws -> KeySet {
            try KeySet.parse(keyText(omitting: omitting))
        }

        /// Writes the NSP to a temporary file and returns its URL.
        func write(to directory: URL, name: String = "synthetic.nsp") throws -> URL {
            let url = directory.appendingPathComponent(name)
            try Data(nsp).write(to: url)
            return url
        }
    }

    // MARK: - Building

    static func build(
        files: [(name: String, bytes: [UInt8])],
        mode: Mode = .standardXTS,
        blockSize: Int = 0x200,
        hashType: UInt8 = 2,
        hashTableSizeOverride: Int? = nil,
        hashTableOffsetOverride: UInt64? = nil,
        pfs0OffsetOverride: UInt64? = nil,
        sectionEndOverride: UInt64? = nil,
        corruptCiphertextByteAt: Int? = nil,
        corruptDataByteAt: Int? = nil,
        corruptLastDataByte: Bool = false,
        corruptMasterHash: Bool = false,
        includeTicket: Bool = true
    ) throws -> Built {
        // Fixed, distinct key material. These are test values, not real keys.
        let headerKey = Array(0..<32).map { UInt8(0x40 &+ $0) }
        let areaKey = Array(0..<16).map { UInt8(0x80 &+ $0) }
        let titlekek = Array(0..<16).map { UInt8(0xC0 &+ $0) }
        let titleKey = Array(0..<16).map { UInt8(0x10 &+ $0) }
        // A decoy that no fixture's content is encrypted with: it proves the test
        // is not passing by accident on some other candidate.
        let decoy = [UInt8](repeating: 0x5A, count: 16)

        let pfs0Image = makePFS0(files: files)
        let pfs0Size = pfs0Image.count

        // Block hashes over the PFS0 region, the last block short.
        let blocks = (pfs0Size + blockSize - 1) / blockSize
        var hashTable: [UInt8] = []
        for index in 0..<blocks {
            let start = index * blockSize
            let end = min(pfs0Size, start + blockSize)
            hashTable.append(contentsOf: SHA256.hash(data: Data(pfs0Image[start..<end])))
        }
        // Corrupt the data *after* its hashes are taken, so the hash table stays
        // intact and the master hash still matches. Only the per-block check can
        // catch this, which is exactly why it is tested separately.
        var sectionPFS0 = pfs0Image
        if let at = corruptDataByteAt, at >= 0, at < sectionPFS0.count {
            sectionPFS0[at] ^= 0xFF
        }
        // The last byte of the container is always inside the last file's data,
        // never in the header or the entry table, so damaging it exercises the
        // block check without also breaking the container's structure.
        if corruptLastDataByte, !sectionPFS0.isEmpty {
            sectionPFS0[sectionPFS0.count - 1] ^= 0xFF
        }
        // The table region is padded to a sector, and the master hash covers the
        // whole region including that padding — the same region hactool hashes.
        let naturalTableSize = max(0x200, roundUp(hashTable.count, to: 0x200))
        let hashTableSize = hashTableSizeOverride ?? naturalTableSize
        var hashTableRegion = hashTable
        if hashTableSize > hashTableRegion.count {
            hashTableRegion.append(contentsOf: [UInt8](repeating: 0, count: hashTableSize - hashTableRegion.count))
        } else if hashTableSize < hashTableRegion.count {
            hashTableRegion = Array(hashTableRegion.prefix(hashTableSize))
        }
        let masterHash = corruptMasterHash
            ? [UInt8](repeating: 0x11, count: 0x20)
            : Array(SHA256.hash(data: Data(hashTableRegion)))

        let hashTableOffset = Int(hashTableOffsetOverride ?? 0)
        let pfs0Offset = Int(pfs0OffsetOverride ?? UInt64(roundUp(hashTableOffset + hashTableSize, to: 0x200)))

        // Section plaintext: the hash table at its offset, the PFS0 at its own.
        var section = [UInt8](repeating: 0, count: max(pfs0Offset, hashTableOffset + hashTableSize) + pfs0Size)
        section.replaceSubrange(hashTableOffset..<(hashTableOffset + hashTableRegion.count), with: hashTableRegion)
        if pfs0Offset + pfs0Size <= section.count {
            section.replaceSubrange(pfs0Offset..<(pfs0Offset + pfs0Size), with: sectionPFS0)
        }
        let padded = roundUp(section.count, to: 0x200)
        section.append(contentsOf: [UInt8](repeating: 0, count: padded - section.count))

        let rightsID = mode == .rightsIDCTR ? (0..<16).map { UInt8(0xA0 &+ $0) } : [UInt8](repeating: 0, count: 16)
        let encryptionType: UInt8 = mode == .standardXTS ? 2 : 3
        let ctrValue: UInt64 = 0x0102_0304_0506_0708
        let sectionOffset = 0xC00

        // The section key, per arrangement.
        let sectionKey: [UInt8]
        switch mode {
        case .standardXTS: sectionKey = Array(0..<32).map { UInt8(0x20 &+ $0) }
        case .standardCTR: sectionKey = Array(0..<16).map { UInt8(0x30 &+ $0) }
        case .rightsIDCTR: sectionKey = titleKey
        }

        // Key area: four 16-byte entries. XTS uses 0+1, CTR uses 2.
        var areaPlain = [UInt8](repeating: 0, count: 0x40)
        switch mode {
        case .standardXTS:
            areaPlain.replaceSubrange(0..<0x20, with: sectionKey)
            areaPlain.replaceSubrange(0x20..<0x30, with: decoy)
        case .standardCTR:
            areaPlain.replaceSubrange(0..<0x20, with: [UInt8](repeating: 0x6B, count: 0x20))
            areaPlain.replaceSubrange(0x20..<0x30, with: sectionKey)
        case .rightsIDCTR:
            // A decoy everywhere: only the ticket can produce the right key.
            areaPlain.replaceSubrange(0..<0x20, with: [UInt8](repeating: 0x6B, count: 0x20))
            areaPlain.replaceSubrange(0x20..<0x30, with: decoy)
        }
        var keyArea: [UInt8] = []
        for i in 0..<4 {
            keyArea.append(contentsOf: try AESXTS.ECB.encryptBlock(Array(areaPlain[(i * 16)..<(i * 16 + 16)]), key: areaKey))
        }

        // The NCA's members, worked out before the section is encrypted.
        let memberNames = (mode == .rightsIDCTR && includeTicket)
            ? ["synthetic.nca", "synthetic.tik"]
            : ["synthetic.nca"]
        let memberNamesLength = memberNames.reduce(0) { $0 + $1.utf8.count + 1 }
        let ncaOffsetInNSP = UInt64(0x10 + memberNames.count * 0x18 + memberNamesLength)

        // The section, encrypted.
        //
        // **A CTR section's counter counts 16-byte blocks from the section's place in
        // the NCA, not from its place in the NSP.** This fixture used to encrypt with
        // `ncaOffsetInNSP + sectionOffset`, and the reader decrypted with the same
        // number, so the two agreed and every test passed — while a real NSP failed on
        // a phone, because there the NCA sits at a package offset the counter must
        // ignore. hactool's `nca_section_fseek` keys the counter on `ctx->offset`,
        // which is `media_to_real(media_start_offset)` — an NCA-relative number.
        //
        // XTS never cared: its tweak counts sectors from the section's own start.
        // Only the CTR modes can catch this, which is why they are the regression.
        var sectionCiphertext: [UInt8]
        if encryptionType == 2 {
            sectionCiphertext = try AESXTS.encrypt(section, key: sectionKey, startSector: 0)
        } else {
            sectionCiphertext = try AESCTR.decrypt(
                section,
                key: sectionKey,
                counter: ctrCounter(value: ctrValue, offsetInNCA: UInt64(sectionOffset))
            )
        }
        if let at = corruptCiphertextByteAt, at >= 0, at < sectionCiphertext.count {
            sectionCiphertext[at] ^= 0xFF
        }

        let totalSize = sectionOffset + sectionCiphertext.count
        var header = makeHeader(
            contentSize: UInt64(totalSize),
            programID: 0x0100_0000_0000_0001,
            rightsID: rightsID,
            masterHash: masterHash,
            hashType: hashType,
            encryptionType: encryptionType,
            blockSize: blockSize,
            hashTableOffset: UInt64(hashTableOffset),
            hashTableSize: UInt64(hashTableSize),
            pfs0Offset: UInt64(pfs0Offset),
            pfs0Size: UInt64(pfs0Size),
            ctrValue: ctrValue,
            sectionStart: UInt64(sectionOffset) / 0x200,
            sectionEnd: sectionEndOverride ?? UInt64(totalSize) / 0x200,
            keyArea: keyArea
        )
        header = try AESXTS.encrypt(header, key: headerKey, startSector: 0)

        var nca = header
        nca.append(contentsOf: sectionCiphertext)

        var members: [(name: String, bytes: [UInt8])] = [("synthetic.nca", nca)]
        if mode == .rightsIDCTR, includeTicket {
            members.append(("synthetic.tik", try makeTicket(titleKey: titleKey, titlekek: titlekek, rightsID: rightsID)))
        }
        let nsp = makePFS0(files: members)

        return Built(
            nca: nca,
            nsp: nsp,
            headerKey: headerKey,
            areaKey: areaKey,
            titlekek: titlekek,
            titleKey: titleKey,
            rightsID: rightsID,
            sectionKey: sectionKey,
            sectionOffset: sectionOffset,
            sectionCiphertext: sectionCiphertext,
            sectionPlaintext: section,
            hashTableOffset: hashTableOffset,
            hashTableSize: hashTableSize,
            pfs0Offset: pfs0Offset,
            pfs0Size: pfs0Size,
            blockSize: blockSize,
            ctrValue: ctrValue,
            ncaOffsetInNSP: ncaOffsetInNSP,
            files: files,
            mode: mode
        )
    }

    // MARK: - Pieces

    /// The 0xC00 header, plaintext. Offsets are switchbrew (NCA § Header).
    private static func makeHeader(
        contentSize: UInt64,
        programID: UInt64,
        rightsID: [UInt8],
        masterHash: [UInt8],
        hashType: UInt8,
        encryptionType: UInt8,
        blockSize: Int,
        hashTableOffset: UInt64,
        hashTableSize: UInt64,
        pfs0Offset: UInt64,
        pfs0Size: UInt64,
        ctrValue: UInt64,
        sectionStart: UInt64,
        sectionEnd: UInt64,
        keyArea: [UInt8]
    ) -> [UInt8] {
        var h = [UInt8](repeating: 0, count: 0xC00)

        put(&h, 0x200, Array("NCA3".utf8))
        h[0x204] = 0                                  // distribution: download
        h[0x205] = 0                                  // content type: Program
        h[0x206] = 0                                  // KeyGenerationOld
        h[0x207] = 0                                  // KeyAreaEncryptionKeyIndex: application
        put(&h, 0x208, u64(contentSize))
        put(&h, 0x210, u64(programID))
        put(&h, 0x218, u32(0))                        // content index
        h[0x220] = 1                                  // KeyGeneration: revision 0
        h[0x221] = 0                                  // SignatureKeyGeneration
        put(&h, 0x230, rightsID)

        // Section entries: start and end in 0x200-byte blocks.
        put(&h, 0x240, u32(UInt32(sectionStart)))
        put(&h, 0x244, u32(UInt32(sectionEnd)))

        put(&h, 0x300, keyArea)

        // FS header 0 at 0x400.
        let base = 0x400
        put(&h, base + 0x0, [0x02, 0x00])             // version 2
        h[base + 0x2] = 1                             // FsType: PartitionFS
        h[base + 0x3] = hashType                      // 2 = HierarchicalSha256
        h[base + 0x4] = encryptionType
        put(&h, base + 0x8, masterHash)               // HierarchicalSha256Data.MasterHash
        put(&h, base + 0x28, u32(UInt32(blockSize)))  // HierarchicalSha256Data.BlockSize
        put(&h, base + 0x2C, u32(2))                  // LayerCount
        // The two LayerRegions follow LayerCount, so they start at +0x30, not
        // +0x28: writing them at +0x28 would land on top of BlockSize.
        put(&h, base + 0x30, u64(hashTableOffset))    // LayerRegions[0].Offset
        put(&h, base + 0x38, u64(hashTableSize))      // LayerRegions[0].Size
        put(&h, base + 0x40, u64(pfs0Offset))         // LayerRegions[1].Offset
        put(&h, base + 0x48, u64(pfs0Size))           // LayerRegions[1].Size
        put(&h, base + 0x140, u64(ctrValue))          // section CTR
        return h
    }

    /// A common ticket whose title key decrypts to `titleKey` under `titlekek`.
    ///
    /// The rights ID is found by matching the NCA header's, so its offset is
    /// written where switchbrew (Ticket) puts it: after the signature, padded to
    /// 0x40, at data + 0x160.
    private static func makeTicket(titleKey: [UInt8], titlekek: [UInt8], rightsID: [UInt8]) throws -> [UInt8] {
        var t = [UInt8](repeating: 0, count: 0x400)
        put(&t, 0, u32(0x010000))                     // RSA-2048-PSS signature
        let data = 0x240                              // 4 + 0x200, aligned to 0x40
        put(&t, data + 0x40, try AESXTS.ECB.encryptBlock(titleKey, key: titlekek))
        t[data + 0x141] = 0                           // title key type: common
        t[data + 0x145] = 0                           // master key revision
        put(&t, data + 0x160, rightsID)
        return t
    }

    /// A PFS0 container: header, entry table, name table, then the file data.
    static func makePFS0(files: [(name: String, bytes: [UInt8])]) -> [UInt8] {
        var names = ""
        var nameOffsets: [Int] = []
        for file in files {
            nameOffsets.append(names.utf8.count)
            names += file.name
            names += "\u{0}"
        }
        let nameBytes = Array(names.utf8)

        var out: [UInt8] = []
        out.append(contentsOf: Array("PFS0".utf8))
        out.append(contentsOf: u32(UInt32(files.count)))
        out.append(contentsOf: u32(UInt32(nameBytes.count)))
        out.append(contentsOf: u32(0))

        var dataOffset = 0
        for (index, file) in files.enumerated() {
            out.append(contentsOf: u64(UInt64(dataOffset)))
            out.append(contentsOf: u64(UInt64(file.bytes.count)))
            out.append(contentsOf: u32(UInt32(nameOffsets[index])))
            out.append(contentsOf: u32(0))
            dataOffset += file.bytes.count
        }
        out.append(contentsOf: nameBytes)
        for file in files { out.append(contentsOf: file.bytes) }
        return out
    }

    /// The AES-CTR counter an NCA's section uses: the FS header's 8 bytes over the
    /// block's offset **within the NCA** in 16-byte blocks, big-endian, as hactool
    /// builds it. The CTR tests in `CTRCounterTests` do not use this helper for their
    /// ground truth; they carry their own.
    static func ctrCounter(value: UInt64, offsetInNCA: UInt64) -> [UInt8] {
        var counter = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { counter[i] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(7 - i))) }
        let block = offsetInNCA / 16
        for i in 0..<8 { counter[8 + i] = UInt8(truncatingIfNeeded: block >> (8 * UInt64(7 - i))) }
        return counter
    }

    // MARK: - Little-endian helpers

    static func u32(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * UInt32($0))) }
    }

    static func u64(_ value: UInt64) -> [UInt8] {
        (0..<8).map { UInt8(truncatingIfNeeded: value >> (8 * UInt64($0))) }
    }

    static func put(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
    }

    static func roundUp(_ value: Int, to multiple: Int) -> Int {
        guard multiple > 0 else { return value }
        return ((value + multiple - 1) / multiple) * multiple
    }

    static func hex(_ bytes: [UInt8]) -> String {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
