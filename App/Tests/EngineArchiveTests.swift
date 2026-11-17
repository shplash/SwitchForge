import XCTest
import Foundation

/// Tests for `EngineArchive`: the readers that open a game's engine-specific archive so the
/// shader scan can look inside it.
///
/// **Every fixture is built from the format's own field order**, written out one field at a
/// time, and each test names the field it exercises. A fixture built to match the reader
/// would prove only that the two agree — the mistake that let the CTR counter bug ship — so
/// where a field order matters (a pak's footer, a bundle's block list, a node record) the
/// test states it and the fixture follows the format rather than this file.
///
/// What they cannot prove is that a real game's archive is read: that needs a dump, and no
/// game content may be in this repository.
final class EngineArchiveTests: XCTestCase {

    // MARK: - Recognising a container

    func testEachContainerIsRecognisedByItsOwnBytes() {
        XCTAssertEqual(EngineArchive.recognise(Array("UnityFS\u{0}".utf8) + [0, 0, 0]), .unityBundle)
        XCTAssertEqual(EngineArchive.recognise(Array("CPK ".utf8) + [0, 0, 0, 0]), .cpk)
        XCTAssertEqual(EngineArchive.recognise(Array("KPKA".utf8) + [0, 0, 0, 0]), .capcomPak)
        // A pak has no magic at its start: its footer is at the end. The index cannot sit at
        // offset zero, so the fixture carries one byte of data rather than none.
        XCTAssertEqual(EngineArchive.recognise(pak(entries: [(name: "a.bin", bytes: [0])])), .unrealPak)
        // Bytes that are none of them.
        XCTAssertNil(EngineArchive.recognise(Array("plain text".utf8)))
        XCTAssertNil(EngineArchive.recognise([]))
    }

    /// A container that is recognised and cannot be read is a refusal **with a name**, never a
    /// silent miss: that is the difference between "this game has no shaders" and "this game's
    /// shaders are in a CPK".
    func testACPCOrCapcomPakIsNamedRatherThanSilentlySkipped() {
        for kind in [EngineArchive.Kind.cpk, .capcomPak] {
            let listing = EngineArchive.unpack([0, 0, 0, 0], kind: kind)
            XCTAssertTrue(listing.entries.isEmpty)
            XCTAssertEqual(listing.refusals.count, 1, "\(kind.rawValue) must say why it was not read")
            XCTAssertTrue(
                listing.refusals[0].contains(kind.rawValue),
                "the refusal names the container: \(listing.refusals[0])"
            )
            XCTAssertNotNil(kind.missing, "a container that is not read says what it needs")
            XCTAssertFalse(kind.readsEntries)
        }
    }

    // MARK: - LZ4

    /// A block of nothing but literals: a token whose high nibble is the count, then the bytes.
    func testAnLZ4BlockOfLiteralsIsCopiedThrough() {
        let source: [UInt8] = [0x40, 0xAA, 0xBB, 0xCC, 0xDD]
        XCTAssertEqual(EngineArchive.lz4Block(source, to: 4), [0xAA, 0xBB, 0xCC, 0xDD])
    }

    /// A match is a distance back into the output and a length, and it may overlap itself —
    /// which is how LZ4 encodes a run. `abcd` then a distance-4 match of 4 gives `abcdabcd`.
    func testAnLZ4MatchCopiesBackwardsAndMayOverlapItself() {
        let source: [UInt8] = [0x40, 0x61, 0x62, 0x63, 0x64, 0x04, 0x00]
        XCTAssertEqual(
            Array("abcdabcd".utf8), EngineArchive.lz4Block(source, to: 8),
            "a distance-4 match of length 4 reads the bytes it has just written"
        )
    }

    /// A nibble of 15 means "read more, adding 255 for each 255 until one is below it".
    func testALongLiteralRunAddsTheExtensionBytes() {
        var source: [UInt8] = [0xF0, 20]      // 15 + 20 = 35 literals
        source.append(contentsOf: [UInt8](repeating: 0x5A, count: 35))
        let out = EngineArchive.lz4Block(source, to: 35)
        XCTAssertEqual(out?.count, 35)
        XCTAssertEqual(out?.allSatisfy { $0 == 0x5A }, true)
    }

    func testADamagedLZ4BlockIsRefusedRatherThanGuessedAt() {
        // A distance further back than the output holds cannot be copied.
        XCTAssertNil(EngineArchive.lz4Block([0x10, 0x61, 0x08, 0x00], to: 8))
        // Fewer bytes than the block claims.
        XCTAssertNil(EngineArchive.lz4Block([0x40, 0xAA], to: 4))
        // A block that expands past what its header says.
        XCTAssertNil(EngineArchive.lz4Block([0x40, 0x61, 0x62, 0x63, 0x64, 0x04, 0x00], to: 6))
    }

    // MARK: - Unreal pak

    func testAnUncompressedPakIsReadAndItsEntryComesBack() throws {
        let payload: [UInt8] = Array("shader bytes".utf8)
        let bytes = pak(entries: [(name: "game/Content/Shader.usf", bytes: payload)])

        let listing = EngineArchive.unpack(bytes, kind: .unrealPak)
        XCTAssertTrue(listing.refusals.isEmpty, listing.refusals.joined(separator: "; "))
        XCTAssertEqual(listing.listed, 1)
        XCTAssertEqual(listing.entries.count, 1)
        let entry = try XCTUnwrap(listing.entries.first)
        XCTAssertEqual(entry.name, "game/Content/Shader.usf")
        XCTAssertEqual(entry.bytes, payload, "the entry's bytes are the bytes at its offset")
    }

    /// A compressed entry's block list is what this cannot read, so it is refused by name
    /// rather than parsed and then refused for the wrong reason.
    func testACompressedPakEntryIsRefusedByName() {
        let bytes = pak(entries: [(name: "game/Content/Compressed.uasset", bytes: [1, 2, 3])],
                        compressionMethod: 1)
        let listing = EngineArchive.unpack(bytes, kind: .unrealPak)
        XCTAssertTrue(listing.entries.isEmpty)
        XCTAssertTrue(
            listing.refusals.contains { $0.contains("Compressed.uasset") && $0.contains("method 1") },
            listing.refusals.joined(separator: "; ")
        )
    }

    func testAPakWithoutItsFooterIsRefusedRatherThanRead() {
        let listing = EngineArchive.unpack([UInt8](repeating: 0, count: 0x100), kind: .unrealPak)
        XCTAssertTrue(listing.entries.isEmpty)
        XCTAssertTrue(listing.refusals[0].contains("footer"), listing.refusals[0])
    }

    // MARK: - Unity bundle

    func testAStoredUnityBundleIsReadAndItsNodeComesBack() throws {
        let payload: [UInt8] = Array("unity shader bytes".utf8)
        let bytes = bundle(nodes: [(name: "CAB-1234", bytes: payload)])

        let listing = EngineArchive.unpack(bytes, kind: .unityBundle)
        XCTAssertTrue(listing.refusals.isEmpty, listing.refusals.joined(separator: "; "))
        XCTAssertEqual(listing.listed, 1)
        XCTAssertEqual(listing.entries.count, 1)
        let entry = try XCTUnwrap(listing.entries.first)
        XCTAssertEqual(entry.name, "CAB-1234")
        XCTAssertEqual(entry.bytes, payload, "a node's bytes are the slice its offset and size name")
    }

    /// The block list may sit at the end of the file rather than after the header, which the
    /// flags' bit 7 says. Reading it from the wrong place silently produces nonsense.
    func testABundleWhoseBlockListIsAtTheEndIsStillRead() throws {
        let payload: [UInt8] = Array("tail block list".utf8)
        let bytes = bundle(nodes: [(name: "CAB-END", bytes: payload)], infoAtEnd: true)

        let listing = EngineArchive.unpack(bytes, kind: .unityBundle)
        XCTAssertTrue(listing.refusals.isEmpty, listing.refusals.joined(separator: "; "))
        XCTAssertEqual(listing.entries.first?.bytes, payload)
    }

    /// A bundle compressed with a type this does not decode is refused by name rather than
    /// handed back as compressed bytes the shader scan would read as noise.
    func testABundleWithAnUnknownCompressionIsRefusedByName() {
        let bytes = bundle(nodes: [(name: "CAB-LZHAM", bytes: [1, 2, 3])], compressionType: 1)
        let listing = EngineArchive.unpack(bytes, kind: .unityBundle)
        XCTAssertTrue(listing.entries.isEmpty)
        XCTAssertTrue(
            listing.refusals.contains { $0.contains("compression type 1") },
            listing.refusals.joined(separator: "; ")
        )
    }

    func testABundleWhoseSizeIsPastTheFileIsRefusedRatherThanRead() {
        var bytes = bundle(nodes: [(name: "CAB-CUT", bytes: [1, 2, 3])])
        // Claim a size far past the file, which is what a cut-off bundle looks like.
        bytes = Array(bytes.prefix(bytes.count - 4))
        let listing = EngineArchive.unpack(bytes, kind: .unityBundle)
        XCTAssertTrue(listing.entries.isEmpty)
        XCTAssertFalse(listing.refusals.isEmpty, "a cut-off bundle says so")
    }

    // MARK: - Into the splitter

    /// The point of the whole file: a shader inside a bundle is found, where reading the
    /// bundle's bytes directly finds nothing because they are a container, not a shader.
    func testAShaderInsideABundleIsFoundByTheSplitter() throws {
        let control = controlSection(codeLength: 0x40)
        let code = graphicsCode(bits: 1)
        let inner = control + code

        // Directly, the three readers find nothing in a bundle: it is not a shader.
        let bytes = bundle(nodes: [(name: "CAB-SHADER", bytes: inner)])
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "RomFS/sharedassets.bundle", bytes: bytes), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1, "the shader inside the bundle is found")
        let found = try XCTUnwrap(scan.shaders.first)
        XCTAssertEqual(found.stage, .vertex)
        XCTAssertEqual(found.code, code)
        XCTAssertTrue(
            found.source.contains("CAB-SHADER"),
            "the source names the entry it came from: \(found.source)"
        )
    }

    /// The same for a pak: the entry is scanned as if it were its own file.
    func testAShaderInsideAPakIsFoundByTheSplitter() throws {
        let control = controlSection(codeLength: 0x40)
        let code = graphicsCode(bits: 5)
        let bytes = pak(entries: [(name: "game/Content/Shader.usf", bytes: control + code)])

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "RomFS/pakchunk0.pak", bytes: bytes), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1)
        XCTAssertEqual(scan.shaders.first?.stage, .pixel)
        XCTAssertTrue(scan.shaders.first?.source.contains("Shader.usf") == true)
    }

    /// A container that cannot be read leaves its refusal in the scan, so the stage's message
    /// names it instead of saying the game has no shaders.
    func testAnUnreadableContainerLeavesItsRefusalInTheScan() {
        let bytes = Array("CPK ".utf8) + [UInt8](repeating: 0, count: 0x100)
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "RomFS/sound.cpk", bytes: bytes), into: &scan)

        XCTAssertTrue(scan.shaders.isEmpty)
        XCTAssertTrue(
            scan.refusals.contains { $0.contains("CRI CPK") },
            scan.refusals.joined(separator: "; ")
        )
    }

    /// A bundle inside a bundle is ordinary; a chain of them is not, and the descent stops.
    func testAnArchiveNestedTooDeeplyIsRefusedRatherThanFollowed() {
        var bytes = Array("CPK ".utf8) + [UInt8](repeating: 0, count: 0x40)
        for index in 0..<(ShaderSplitter.maxArchiveDepth + 1) {
            bytes = bundle(nodes: [(name: "CAB-\(index)", bytes: bytes)])
        }
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "RomFS/nested.bundle", bytes: bytes), into: &scan)

        XCTAssertTrue(
            scan.refusals.contains { $0.contains("nested more than") },
            scan.refusals.joined(separator: "; ")
        )
    }

    // MARK: - Fixtures

    /// A control section with the fields the splitter reads at their own offsets.
    private func controlSection(codeLength: UInt32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x880)
        write(&bytes, 0x00, ShaderSplitter.controlMagic)
        write(&bytes, 0x20, UInt32(0x880))
        write(&bytes, 0x704, codeLength)
        return bytes
    }

    /// A graphics code area: magic at `+0`, the SPH word at `+0x30` whose bits 10–13 are the
    /// stage.
    private func graphicsCode(bits: UInt32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xAA, count: 0x40)
        write(&bytes, 0x00, ShaderSplitter.graphicsCodeMagic)
        write(&bytes, 0x30, bits << 10)
        return bytes
    }

    /// A Unreal pak laid out the way the format states it: the data, then the index (a mount
    /// point, a count, then each file's name and its record), then a footer whose magic is
    /// the last thing.
    ///
    /// **A file's name comes before its record**, as an `FString`. A fixture that wrote the
    /// fields first and the name after shifted every field of every record by four bytes,
    /// which the reader refused — correctly — as a pak whose entries are tens of gigabytes.
    ///
    /// A record on version 8 is the offset, the size, the uncompressed size, the compression
    /// method index, a 20-byte hash, the compression-block count, the flags and the block
    /// size — which is why the fixture writes each of those rather than a block of zeros.
    private func pak(
        entries: [(name: String, bytes: [UInt8])],
        compressionMethod: UInt32 = 0,
        version: UInt32 = 8
    ) -> [UInt8] {
        var data: [UInt8] = []
        var records: [(offset: UInt64, size: UInt64, name: String)] = []
        for entry in entries {
            records.append((UInt64(data.count), UInt64(entry.bytes.count), entry.name))
            data.append(contentsOf: entry.bytes)
        }

        var index: [UInt8] = []
        // The mount point: a signed length, then the bytes and their NUL.
        let mount = Array("../../../".utf8)
        append(&index, UInt32(mount.count + 1))
        index.append(contentsOf: mount)
        index.append(0)
        append(&index, UInt32(entries.count))
        for record in records {
            let name = Array(record.name.utf8)
            append(&index, UInt32(name.count + 1))
            index.append(contentsOf: name)
            index.append(0)
            append(&index, record.offset)
            append(&index, record.size)
            append(&index, record.size)                      // uncompressed size
            append(&index, compressionMethod)
            index.append(contentsOf: [UInt8](repeating: 0, count: 20))   // the hash
            append(&index, UInt32(0))                        // compression block count
            index.append(0)                                  // flags
            append(&index, UInt32(0))                        // compression block size
        }

        var bytes = data
        let indexOffset = UInt64(bytes.count)
        bytes.append(contentsOf: index)
        bytes.append(contentsOf: EngineArchive.unrealMagic)
        append(&bytes, version)
        append(&bytes, indexOffset)
        append(&bytes, UInt64(index.count))
        return bytes
    }

    /// A Unity bundle: the header, the block list, one data block, then the node list — with
    /// the block list either after the header or at the end of the file.
    private func bundle(
        nodes: [(name: String, bytes: [UInt8])],
        infoAtEnd: Bool = false,
        compressionType: Int = 0
    ) -> [UInt8] {
        var data: [UInt8] = []
        var records: [(offset: UInt64, size: UInt64, name: String)] = []
        for node in nodes {
            records.append((UInt64(data.count), UInt64(node.bytes.count), node.name))
            data.append(contentsOf: node.bytes)
        }

        var info: [UInt8] = [UInt8](repeating: 0, count: 16)   // the block list's hash
        append(&info, UInt32(1))                               // one block
        append(&info, UInt32(data.count))                      // its uncompressed size
        append(&info, UInt32(data.count))                      // its compressed size
        info.append(contentsOf: [0, 0])                        // its flags, 16 bits
        append(&info, UInt32(nodes.count))
        for record in records {
            append(&info, record.offset)
            append(&info, record.size)
            append(&info, UInt32(0))                           // flags
            info.append(contentsOf: Array(record.name.utf8))
            info.append(0)
        }

        // The header's flags: the compression type in the low six bits, and bit 7 when the
        // block list sits at the end.
        let flags = UInt32(compressionType & 0x3F) | (infoAtEnd ? 0x80 : 0)

        var bytes: [UInt8] = []
        bytes.append(contentsOf: Array("UnityFS\u{0}".utf8))
        append(&bytes, UInt32(6))                              // the format
        bytes.append(contentsOf: Array("5.x.x".utf8)); bytes.append(0)
        bytes.append(contentsOf: Array("0".utf8)); bytes.append(0)
        let sizeField = bytes.count                            // where the whole size goes
        append(&bytes, UInt64(0))
        append(&bytes, UInt32(info.count))                     // compressed block list
        append(&bytes, UInt32(info.count))                     // uncompressed block list
        append(&bytes, flags)
        if !infoAtEnd { bytes.append(contentsOf: info) }
        bytes.append(contentsOf: data)
        if infoAtEnd { bytes.append(contentsOf: info) }
        // The size is the file's own length, written once it is known rather than computed
        // from a header size that would have to be kept in step with the fields above.
        write(&bytes, sizeField, UInt64(bytes.count))
        return bytes
    }

    // MARK: - Bytes

    private func append(_ bytes: inout [UInt8], _ value: UInt32) {
        for index in 0..<4 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt32(index))))
        }
    }

    private func append(_ bytes: inout [UInt8], _ value: UInt64) {
        for index in 0..<8 {
            bytes.append(UInt8(truncatingIfNeeded: value >> (8 * UInt64(index))))
        }
    }

    private func write(_ bytes: inout [UInt8], _ at: Int, _ value: UInt32) {
        guard at >= 0, at + 4 <= bytes.count else { return }
        for index in 0..<4 {
            bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt32(index)))
        }
    }

    private func write(_ bytes: inout [UInt8], _ at: Int, _ value: UInt64) {
        guard at >= 0, at + 8 <= bytes.count else { return }
        for index in 0..<8 {
            bytes[at + index] = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
        }
    }

    private func write(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
    }
}
