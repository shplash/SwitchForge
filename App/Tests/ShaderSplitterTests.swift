import XCTest
import Foundation

/// Tests for `ShaderSplitter`: the extraction half of stage 7.
///
/// **Why these fixtures are built the way they are.** Every rule the splitter applies is an
/// offset into Nintendo's own structures, and a fixture built to match the reader would
/// prove only that the two agree — the mistake that let the CTR counter bug ship. So each
/// fixture here is built from the field offsets `shader_split.py` states, written out one
/// field at a time, and each test names the field it is exercising. A mask or offset that
/// drifts fails here.
///
/// What they cannot prove is that a real game's shaders are found: that needs a dump, and no
/// game content may be in this repository. What they do prove is that the format's rules are
/// applied as written, and that a package written by `output` reads back through
/// `ShaderPackage` with the same keys the map names.
final class ShaderSplitterTests: XCTestCase {

    // MARK: - The control section's key length

    /// `+0x20` holds the section's own length, but only when it lands in `0x760..<0x880`.
    /// *Super Mario 3D World + Bowser's Fury* has 2,888 control sections of `0x850` bytes
    /// with other data right after them, so a rule that always read `0x880` would hash a
    /// neighbour's bytes into the key and every one of them would miss.
    func testTheControlKeyLengthTrustsTheLengthFieldOnlyInItsRange() {
        XCTAssertEqual(ShaderSplitter.controlKeyLength(control(declared: 0x850)), 0x850)
        XCTAssertEqual(ShaderSplitter.controlKeyLength(control(declared: 0x760)), 0x760)
        // Outside the range, the field is not a length and the whole 0x880 is hashed.
        XCTAssertEqual(ShaderSplitter.controlKeyLength(control(declared: 0x880)), 0x880)
        XCTAssertEqual(ShaderSplitter.controlKeyLength(control(declared: 0x100)), 0x880)
        XCTAssertEqual(ShaderSplitter.controlKeyLength(control(declared: 0)), 0x880)
    }

    /// An NVN2 control section hashes 0x48 bytes with `+0x30` zeroed, which is the host's
    /// `keys_hash`. A key taken over 0x880 bytes would never match what the host computes.
    func testAnNVN2ControlSectionHashesFortyEightBytesWithItsStageWordZeroed() {
        let nvn2 = nvn2Control(codeLength: 0x40)
        XCTAssertTrue(ShaderSplitter.isNVN2(nvn2))
        XCTAssertEqual(ShaderSplitter.controlKeyLength(nvn2), 0x48)

        let hashed = ShaderSplitter.keyControl(nvn2)
        XCTAssertEqual(hashed.count, 0x48)
        XCTAssertEqual(Array(hashed[0x30..<0x34]), [0, 0, 0, 0], "the stage word is zeroed before hashing")

        // The same section with a different stage word hashes the same, because that word is
        // zeroed: it names the stage, not the shader.
        var other = nvn2
        write(&other, 0x30, UInt32(0x0000_1234))
        XCTAssertEqual(ShaderSplitter.keyControl(other), hashed)
    }

    // MARK: - The key

    func testTheKeyIsSixteenLowerCaseHexDigits() {
        let key = ShaderSplitter.key(control: control(codeLength: 0x40), code: graphicsCode(bits: 1))
        XCTAssertEqual(key.count, 16)
        XCTAssertEqual(key, key.lowercased())
        XCTAssertTrue(key.allSatisfy { $0.isHexDigit })
    }

    /// Many shaders share one control section and differ only in code, so a key taken from
    /// the control section alone would select the wrong library.
    func testTheKeyCoversBothHalvesSoOneControlSectionCanCarryTwoShaders() {
        let shared = control(codeLength: 0x40)
        let first = ShaderSplitter.key(control: shared, code: graphicsCode(bits: 1))
        let second = ShaderSplitter.key(control: shared, code: graphicsCode(bits: 5))
        XCTAssertNotEqual(first, second, "the same control section with different code is two shaders")

        XCTAssertEqual(
            ShaderSplitter.key(control: shared, code: graphicsCode(bits: 1)), first,
            "the same bytes give the same key, so a re-run writes the same package"
        )
    }

    // MARK: - The stage

    func testTheStageComesFromBitsTenToThirteenOfTheSPHWord() {
        let cases: [(bits: UInt32, stage: ShaderSplitter.Stage?)] = [
            (1, .vertex), (2, .hull), (3, .domain), (4, .geometry), (5, .pixel),
            // 0 and 6 upwards name no stage this writes a package for.
            (6, nil), (7, nil), (0xf, nil)
        ]
        for entry in cases {
            let code = graphicsCode(bits: entry.bits)
            XCTAssertEqual(
                ShaderSplitter.graphicsStage(code), entry.stage,
                "bits \(entry.bits) must be \(entry.stage.map { "\($0)" } ?? "no stage")"
            )
        }
    }

    /// *Catherine: Full Body*'s GLSLC writes 0 in every vertex shader where other games write
    /// 1, and Ryujinx reads a graphics header's 0 as a vertex shader too.
    func testAZeroStageWithTypeOneIsStillAVertexShader() {
        var code = graphicsCode(bits: 0)
        write(&code, 0x30, UInt32(1))
        XCTAssertEqual(ShaderSplitter.graphicsStage(code), .vertex)
    }

    func testAComputeCodeAreaIsRecognisedByItsMagic() {
        let pair = (control: control(codeLength: 0x40), code: computeCode())
        XCTAssertEqual(ShaderSplitter.stage(control: pair.control, code: pair.code), .compute)
    }

    /// SDK 6 and SDK 10 both write compute code areas with **no** `0x12345679` header: the
    /// instructions start at `+0`, and only a compute control section fills the thread group
    /// at `+0x748`. A stage that relied on the header alone would find no compute shader in
    /// either SDK.
    func testAComputeAreaWithNoHeaderIsRecognisedByItsThreadGroup() {
        let pair = (
            control: control(codeLength: 0x40, threadGroup: [8, 4, 1]),
            code: headerlessComputeCode()
        )
        XCTAssertEqual(ShaderSplitter.stage(control: pair.control, code: pair.code), .compute)

        // The same headerless code under a control section with no thread group is nothing.
        let empty = (control: control(codeLength: 0x40), code: headerlessComputeCode())
        XCTAssertNil(ShaderSplitter.stage(control: empty.control, code: empty.code))
    }

    /// Task and mesh shaders have no package name in `STAGE_NAME`'s package list, so writing
    /// one would produce a file no map row could name.
    func testATaskOrMeshShaderFromAnNVN2SectionIsNotGivenAStage() {
        for type in [UInt8(6), UInt8(7)] {
            var section = nvn2Control(codeLength: 0x40)
            section[0x56] = type
            XCTAssertNil(ShaderSplitter.stage(control: section, code: graphicsCode(bits: 1)))
        }
        var compute = nvn2Control(codeLength: 0x40)
        compute[0x56] = 5
        XCTAssertEqual(ShaderSplitter.stage(control: compute, code: graphicsCode(bits: 1)), .compute)
    }

    // MARK: - Whether the two halves belong together

    /// The agreement between `+0x704` and the code area's real length is what stops a control
    /// section being paired with a neighbour's code, which would produce a valid-looking
    /// record that translates to nonsense.
    func testAControlSectionThatDisagreesWithItsCodeLengthIsRefused() {
        let code = graphicsCode(bits: 1)
        let section = control(codeLength: 0x40)
        XCTAssertNil(ShaderSplitter.disagreement(stage: .vertex, control: section, code: code))

        let wrong = control(codeLength: 0x80)
        let why = ShaderSplitter.disagreement(stage: .vertex, control: wrong, code: code)
        XCTAssertNotNil(why)
        XCTAssertTrue(why?.contains("0x704") == true, why ?? "no reason")
    }

    func testAGraphicsShaderWhoseCodeLacksTheGraphicsMagicIsRefused() {
        let why = ShaderSplitter.disagreement(
            stage: .pixel, control: control(codeLength: 0x40), code: headerlessComputeCode()
        )
        XCTAssertNotNil(why)
    }

    func testAComputeShadersCodeAreaMayCarryNoMagicButNotTheGraphicsOne() {
        // No magic at all is ordinary for compute, so it is accepted.
        XCTAssertNil(ShaderSplitter.disagreement(
            stage: .compute, control: control(codeLength: 0x40, threadGroup: [1, 1, 1]),
            code: headerlessComputeCode()
        ))
        // The graphics magic on a compute shader is a pairing that cannot be right.
        XCTAssertNotNil(ShaderSplitter.disagreement(
            stage: .compute, control: control(codeLength: 0x40, threadGroup: [1, 1, 1]),
            code: graphicsCode(bits: 1)
        ))
    }

    // MARK: - The bare reader

    func testABareControlSectionIsPairedWithTheCodeAreaAfterIt() throws {
        let section = control(codeLength: 0x40)
        let code = graphicsCode(bits: 5)
        let bytes = section + code

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: bytes), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1)
        let found = try XCTUnwrap(scan.shaders.first)
        XCTAssertEqual(found.stage, .pixel)
        XCTAssertEqual(found.code, code)
        XCTAssertEqual(found.control, section)
        XCTAssertEqual(found.source, "main#RAW@0x0")
        XCTAssertTrue(scan.conflicts.isEmpty)
    }

    /// A code area that holds a control magic is another shader's, so it is never paired.
    func testACodeAreaHoldingAControlMagicIsNotTakenAsTheNeighbour() {
        var code = graphicsCode(bits: 1, size: 0x80)
        write(&code, 0x40, ShaderSplitter.controlMagic)
        let bytes = control(codeLength: 0x80) + code

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: bytes), into: &scan)

        XCTAssertTrue(scan.shaders.isEmpty, "a code area holding a control magic is refused, not paired")
        XCTAssertFalse(scan.refusals.isEmpty, "and the refusal is recorded")
    }

    func testAControlSectionWithNoCodeAreaEitherSideIsRefusedAndRecorded() {
        let section = control(codeLength: 0x40)
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: section), into: &scan)

        XCTAssertTrue(scan.shaders.isEmpty)
        XCTAssertEqual(scan.refusals.count, 1)
        XCTAssertTrue(
            scan.refusals[0].contains("0x0"),
            "the refusal names where the control section was: \(scan.refusals[0])"
        )
    }

    // MARK: - The GLSLC container

    func testAGLSLCOutputHoldingOneStageIsRead() throws {
        let section = control(codeLength: 0x40)
        let code = graphicsCode(bits: 1)
        let bytes = glslcOutput(control: section, code: code)

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: bytes), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1)
        let found = try XCTUnwrap(scan.shaders.first)
        XCTAssertEqual(found.stage, .vertex)
        XCTAssertEqual(found.control, section)
        XCTAssertEqual(found.code, code)
        XCTAssertTrue(found.source.contains("GLSLC"), found.source)
    }

    /// The magic is four bytes, so false hits are certain. An output whose length field does
    /// not describe the bytes after it must be passed over rather than read.
    func testAGLSLCMagicWithNoUsableHeaderIsPassedOver() {
        var bytes = [UInt8](repeating: 0, count: 0x100)
        write(&bytes, 0, ShaderSplitter.glslcMagic)
        // `+0x44` is the whole output's length; zero means nothing follows the header.
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: bytes), into: &scan)
        XCTAssertTrue(scan.shaders.isEmpty)
    }

    // MARK: - The BNSH container

    func testABNSHArchiveIsReadThroughItsOwnPointerTable() throws {
        let section = control(codeLength: 0x40)
        let code = graphicsCode(bits: 1)
        let bytes = bnshArchive(control: section, code: code)

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "effects", bytes: bytes), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1)
        let found = try XCTUnwrap(scan.shaders.first)
        XCTAssertEqual(found.stage, .vertex, "slot 0 of a BNSH program is the vertex stage")
        XCTAssertEqual(found.control, section)
        XCTAssertEqual(found.code, code)
        XCTAssertTrue(found.source.contains("BNSH"), found.source)
    }

    /// A BNSH without its `grsc` block is not the archive this reads, and saying so is
    /// different from finding nothing in it.
    func testABNSHWithoutAGrscBlockIsRefusedByName() {
        var bytes = [UInt8](repeating: 0, count: 0x200)
        write(&bytes, 0, ShaderSplitter.bnshMagic)

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "effects", bytes: bytes), into: &scan)

        XCTAssertTrue(scan.shaders.isEmpty)
        XCTAssertEqual(scan.refusals.count, 1)
        XCTAssertTrue(scan.refusals[0].contains("grsc"), scan.refusals[0])
    }

    // MARK: - The package's name

    /// A package is `<stage>_<group>.bin`, so the group must be a name a file can carry.
    func testTheGroupNameDropsTheMarkerThePathAndTheExtension() {
        XCTAssertEqual(ShaderSplitter.groupName(for: "main"), "main")
        XCTAssertEqual(ShaderSplitter.groupName(for: "main#GLSLC@0x1234"), "main")
        XCTAssertEqual(ShaderSplitter.groupName(for: "RomFS/engine/node.lua"), "node")
        XCTAssertEqual(ShaderSplitter.groupName(for: "RomFS/engine/animatedsprite.lua#RAW@0x10"),
                       "animatedsprite")
        // Anything a package name cannot carry becomes an underscore, never a separator.
        XCTAssertEqual(ShaderSplitter.groupName(for: "RomFS/a b-c.d"), "a_b_c")
        XCTAssertEqual(ShaderSplitter.groupName(for: "RomFS/.hidden"), "hidden")
        // A name with nothing usable left is still made of something.
        XCTAssertEqual(ShaderSplitter.groupName(for: "###"), "___")
        XCTAssertEqual(ShaderSplitter.groupName(for: ""), "x")
    }

    // MARK: - Writing the package

    func testThePackageReadsBackWithTheSameKeysTheMapNames() throws {
        let section = control(codeLength: 0x40)
        let code = graphicsCode(bits: 1)
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: section + code), into: &scan)

        let produced = try ShaderSplitter.output(from: scan) { _ in "main" }
        XCTAssertEqual(produced.count, 1)
        XCTAssertEqual(produced.packages.map { $0.name }, ["vs_main.bin"])

        let package = try XCTUnwrap(produced.packages.first)
        let records = try ShaderPackage.records(in: package.bytes)
        XCTAssertEqual(records.count, 1)

        let record = try XCTUnwrap(records.first)
        XCTAssertEqual(record.key, scan.shaders[0].key, "a record is found by its key, so the key is what it must carry")
        XCTAssertEqual(record.code, code, "the code area comes first in a record")
        XCTAssertEqual(record.control, section, "then the control section")

        // The map must read back through the same reader stage 8 will use.
        let rows = try ShaderPackage.map(from: produced.map)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].package, "vs_main.bin")
        XCTAssertEqual(rows[0].key, record.key)
        XCTAssertEqual(rows[0].stage, "vs", "column 3 holds STAGE_NAME's long word, which maps back to the code")
        XCTAssertEqual(rows[0].index, 0)
    }

    /// One package per stage and group, and a record's index is its place in that package.
    ///
    /// Two control sections, because the bare reader pairs one control section with one code
    /// area: a second shader needs its own control section, which is what a game's files hold.
    func testEachStageGetsItsOwnPackageAndItsIndicesStartAtZero() throws {
        let vertex = graphicsCode(bits: 1)
        let pixel = graphicsCode(bits: 5)
        let bytes = control(codeLength: UInt32(vertex.count)) + vertex
            + control(codeLength: UInt32(pixel.count)) + pixel

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: bytes), into: &scan)
        XCTAssertEqual(scan.shaders.count, 2, "both stages are found")

        let produced = try ShaderSplitter.output(from: scan) { _ in "main" }
        XCTAssertEqual(produced.packages.map { $0.name }.sorted(), ["ps_main.bin", "vs_main.bin"])

        let rows = try ShaderPackage.map(from: produced.map)
        XCTAssertEqual(rows.count, 2)
        for row in rows { XCTAssertEqual(row.index, 0, "each package holds one record, so its index is 0") }
        XCTAssertEqual(Set(rows.map { $0.stage }), ["vs", "ps"])
    }

    /// The answer table is the one fact the machine code does not carry: a compute shader's
    /// thread group and its shared memory, which the translator asks for by key.
    func testTheFactsTableHoldsAComputeShadersThreadGroup() throws {
        let section = control(codeLength: 0x40, threadGroup: [8, 4, 1], shared: 0x1234)
        let code = computeCode()
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: section + code), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1)
        let produced = try ShaderSplitter.output(from: scan) { _ in "main" }

        let key = scan.shaders[0].key
        XCTAssertTrue(produced.facts.contains(key), produced.facts)
        XCTAssertTrue(produced.facts.contains("[8,4,1]"), produced.facts)
        // Shared memory is rounded up to 16 bytes, which is what the host hands Metal.
        XCTAssertTrue(produced.facts.contains("\"shared\":4672"), produced.facts)
    }

    /// A compute shader whose control section names no thread group cannot be answered, so it
    /// is refused rather than packaged with a guess.
    func testAComputeShaderWithNoThreadGroupIsRefusedRatherThanGuessed() throws {
        let section = control(codeLength: 0x40)   // no thread group written
        let code = computeCode()
        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(ShaderSplitter.Input(label: "main", bytes: section + code), into: &scan)

        XCTAssertEqual(scan.shaders.count, 1, "the shader is still found")
        XCTAssertEqual(scan.facts.count, 0, "but no answer is invented for it")
        XCTAssertEqual(scan.refusals.count, 1)
        XCTAssertTrue(scan.refusals[0].contains("thread group"), scan.refusals[0])
    }

    /// A record is split at its header's offsets, so a marker inside either half would make
    /// the package unreadable. `shader_split.py` refuses the same two shapes.
    func testAShaderHoldingTheRecordMarkerIsRefusedRatherThanWritten() throws {
        var section = control(codeLength: 0x40)
        write(&section, 0x100, ShaderPackage.recordMagic)

        var scan = ShaderSplitter.Scan()
        ShaderSplitter.scan(
            ShaderSplitter.Input(label: "main", bytes: section + graphicsCode(bits: 1)), into: &scan
        )
        XCTAssertEqual(scan.shaders.count, 1)

        XCTAssertThrowsError(try ShaderSplitter.output(from: scan) { _ in "main" }) { error in
            guard case .markerInsideRecord? = error as? ShaderSplitter.Failure else {
                return XCTFail("expected markerInsideRecord, got \(error)")
            }
        }
    }

    func testAKeyThatIsNotSixteenHexDigitsCannotBeWrittenIntoARecord() throws {
        var scan = ShaderSplitter.Scan()
        scan.shaders = [ShaderSplitter.Found(
            key: "not-a-key",
            stage: .vertex,
            control: control(codeLength: 0x40),
            code: graphicsCode(bits: 1),
            source: "main#RAW@0x0"
        )]
        XCTAssertThrowsError(try ShaderSplitter.output(from: scan) { _ in "main" }) { error in
            guard case .badKey? = error as? ShaderSplitter.Failure else {
                return XCTFail("expected badKey, got \(error)")
            }
        }
    }

    /// Two records under one key would make a package that `ShaderPackage.records` refuses to
    /// read at all, so a conflict is a refusal rather than a choice.
    func testAConflictIsRefusedRatherThanWritten() throws {
        var scan = ShaderSplitter.Scan()
        scan.conflicts = ["the key 0011223344556677 is at a and at b, and the two hold different code under it"]
        scan.shaders = [ShaderSplitter.Found(
            key: "0011223344556677",
            stage: .vertex,
            control: control(codeLength: 0x40),
            code: graphicsCode(bits: 1),
            source: "a"
        )]
        XCTAssertThrowsError(try ShaderSplitter.output(from: scan) { _ in "main" }) { error in
            guard case .conflictingCopies? = error as? ShaderSplitter.Failure else {
                return XCTFail("expected conflictingCopies, got \(error)")
            }
        }
    }

    func testAFolderWithNoShadersIsRefusedWithTheReasonAndTheCapabilityGap() {
        var scan = ShaderSplitter.Scan()
        scan.refusals = ["main control section @0x0: no code area of 64 bytes either side of it passes the check"]
        scan.skipped = ["RomFS/big.pak: 900 MB, past the 512 MB this scans"]

        XCTAssertThrowsError(try ShaderSplitter.output(from: scan) { _ in "main" }) { error in
            guard case .noShaders? = error as? ShaderSplitter.Failure else {
                return XCTFail("expected noShaders, got \(error)")
            }
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("no code area"), "the refusal is carried into the message")
            XCTAssertTrue(text.contains("900 MB"), "a file too large to scan is named, not hidden")
            XCTAssertTrue(text.contains("Unity"), "the message names what it cannot read")
        }
    }

    // MARK: - Bytes

    func testHexBytesTakesExactlyTheKeysLengthAndNothingElse() {
        XCTAssertEqual(ShaderSplitter.hexBytes("00ff10ab", count: 4), [0x00, 0xff, 0x10, 0xab])
        XCTAssertNil(ShaderSplitter.hexBytes("00ff10", count: 4), "short")
        XCTAssertNil(ShaderSplitter.hexBytes("00ff10abc", count: 4), "long")
        XCTAssertNil(ShaderSplitter.hexBytes("00ff10zz", count: 4), "not hex")
    }

    // MARK: - Fixtures

    /// A control section with the fields the splitter reads written at their own offsets.
    private func control(
        length: Int = 0x880,
        declared: Int? = nil,
        codeLength: UInt32 = 0x40,
        threadGroup: [UInt32]? = nil,
        shared: UInt32 = 0
    ) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: length)
        write(&bytes, 0x00, ShaderSplitter.controlMagic)
        write(&bytes, 0x20, UInt32(declared ?? length))
        write(&bytes, 0x704, codeLength)
        if let group = threadGroup, length >= 0x758 {
            for (index, value) in group.prefix(3).enumerated() { write(&bytes, 0x748 + index * 4, value) }
            write(&bytes, 0x754, shared)
        }
        return bytes
    }

    /// An NVN2 control section: version `0xc9` at `+4`, code length at `+0x44`, stage at
    /// `+0x56`, thread group at `+0x58`, shared memory at `+0x64`.
    private func nvn2Control(codeLength: UInt32) -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: 0x880)
        write(&bytes, 0x00, ShaderSplitter.controlMagic)
        bytes[4] = 0xc9
        write(&bytes, 0x44, codeLength)
        write(&bytes, 0x30, UInt32(0x0000_0000))
        return bytes
    }

    /// A graphics code area: magic at `+0`, the SPH word at `+0x30` whose bits 10–13 are the
    /// stage.
    private func graphicsCode(bits: UInt32, typeBits: UInt32 = 0, size: Int = 0x40) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xAA, count: size)
        write(&bytes, 0x00, ShaderSplitter.graphicsCodeMagic)
        write(&bytes, 0x30, (bits << 10) | typeBits)
        return bytes
    }

    private func computeCode(size: Int = 0x40) -> [UInt8] {
        var bytes = [UInt8](repeating: 0xBB, count: size)
        write(&bytes, 0x00, ShaderSplitter.computeCodeMagic)
        return bytes
    }

    /// A compute code area with no magic at all: SDK 6 and SDK 10 both write these, with the
    /// instructions starting at `+0`.
    private func headerlessComputeCode(size: Int = 0x40) -> [UInt8] {
        [UInt8](repeating: 0xCC, count: size)
    }

    /// A GLSLC compiler output holding one stage: the whole length at `+0x44`, the section
    /// count at `+0x4c`, then the control section and the code area at `controlAt`.
    private func glslcOutput(control section: [UInt8], code: [UInt8], controlAt: Int = 0x90) -> [UInt8] {
        let size = controlAt + section.count + code.count
        var bytes = [UInt8](repeating: 0, count: size)
        write(&bytes, 0x00, ShaderSplitter.glslcMagic)
        write(&bytes, 0x44, UInt32(size))
        write(&bytes, 0x4C, UInt32(1))
        write(&bytes, controlAt, section)
        write(&bytes, controlAt + section.count, code)
        return bytes
    }

    /// A NintendoWare shader archive with one variation and one vertex stage, laid out through
    /// its own pointer table: `grsc` at `+0x60`, the variation count at `+0x7c`, the variation
    /// table at `+0x80`, and every offset relative to the archive's start.
    private func bnshArchive(control section: [UInt8], code: [UInt8]) -> [UInt8] {
        let variationsAt = 0x88
        let program = 0xC0
        let descriptor = 0x100
        let controlAt = 0x140
        let codeAt = controlAt + section.count
        var bytes = [UInt8](repeating: 0, count: codeAt + code.count)

        write(&bytes, 0x00, ShaderSplitter.bnshMagic)
        write(&bytes, 0x60, Array("grsc".utf8))
        write(&bytes, 0x7c, UInt32(1))                    // one variation
        write(&bytes, 0x80, UInt64(variationsAt))
        // The variation record is 0x40 bytes and its program pointer is 0x10 into it.
        write(&bytes, variationsAt + 0x10, UInt64(program))
        // The program's stage pointers start 8 bytes in, one per stage, vertex first.
        write(&bytes, program + 8, UInt64(descriptor))
        // A stage descriptor: control offset at +8, code offset at +0x10, code length at
        // +0x18, control length at +0x1c — all relative to the archive.
        write(&bytes, descriptor + 0x08, UInt64(controlAt))
        write(&bytes, descriptor + 0x10, UInt64(codeAt))
        write(&bytes, descriptor + 0x18, UInt32(code.count))
        write(&bytes, descriptor + 0x1c, UInt32(section.count))

        write(&bytes, controlAt, section)
        write(&bytes, codeAt, code)
        return bytes
    }

    private func write(_ bytes: inout [UInt8], _ at: Int, _ value: [UInt8]) {
        guard at >= 0, at + value.count <= bytes.count else { return }
        bytes.replaceSubrange(at..<(at + value.count), with: value)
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
}
