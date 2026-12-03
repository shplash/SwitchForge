import XCTest
import Foundation

/// Tests for the Mach-O parser and validator: the half of the
/// executable-generation design that can be proven without a device.
///
/// What these prove: that a Mach-O header and its load commands are read
/// correctly, that the structural rules are enforced, and that each specific way of
/// breaking a layout is caught by the check that claims to catch it.
///
/// What they do **not** prove: that iOS will load an executable whose load
/// commands were written after linking, or that `getsectiondata` returns bytes
/// appended to a signed binary. Both need a device. See
/// `docs/executable-generation.md`.
final class MachOTests: XCTestCase {

    private func parse(_ built: SyntheticMachO.Built) throws -> MachO.Image {
        try MachO.parse(built.bytes, fileLength: built.fileLength)
    }

    // MARK: - Parsing

    func testAWellFormedExecutableParses() throws {
        let built = SyntheticMachO.build()
        let image = try parse(built)

        XCTAssertEqual(image.cpuType, MachO.cpuTypeARM64)
        XCTAssertEqual(image.fileType, MachO.fileTypeExecute)
        XCTAssertEqual(Int(image.ncmds), image.commands.count)
        XCTAssertEqual(image.commandEnd, built.commandEnd)

        XCTAssertEqual(image.segments.map { $0.name }, ["__PAGEZERO", "__TEXT", "__DATA", "__LINKEDIT"])
        XCTAssertEqual(image.sections.map { $0.name }, ["__text", "__data"])

        let text = try XCTUnwrap(image.segments.first { $0.name == "__TEXT" })
        XCTAssertTrue(text.isExecutable)
        XCTAssertFalse(text.isWritable)
        let pageZero = try XCTUnwrap(image.segments.first { $0.name == "__PAGEZERO" })
        XCTAssertEqual(pageZero.fileSize, 0, "__PAGEZERO has no file content")
        XCTAssertFalse(pageZero.isExecutable)

        XCTAssertEqual(image.codeSignature?.dataOffset, built.signatureOffset)
        XCTAssertNoThrow(try MachO.validate(image, fileLength: built.fileLength))
    }

    /// A section is found by the exact pair `getsectiondata` matches, and by
    /// nothing else. This is the lookup the whole design depends on.
    func testASectionIsFoundByItsExactSegmentAndSectionNames() throws {
        let image = try parse(SyntheticMachO.build())

        let text = try XCTUnwrap(image.section("__TEXT", "__text"))
        XCTAssertEqual(text.address, SyntheticMachO.textAddress + 0x400)
        XCTAssertEqual(text.offset, 0x400)
        XCTAssertEqual(text.size, 0x10)
        XCTAssertTrue(text.holdsInstructions)

        XCTAssertNil(
            image.section("__TEXT", "__data"),
            "a section in another segment must not be found under __TEXT"
        )
        XCTAssertNil(image.section("__DATA", "__text"))
        XCTAssertNil(image.section("__text", "__TEXT"), "the arguments are segment then section")
    }

    /// The spare room after the load commands is what decides whether another
    /// segment can be added, so it has to be measured, not assumed.
    func testSpareCommandSpaceIsMeasuredFromTheFirstContentByte() throws {
        let image = try parse(SyntheticMachO.build())
        let first = try XCTUnwrap(image.firstContentOffset)
        XCTAssertEqual(first, 0x400)
        XCTAssertEqual(image.spareCommandBytes, first - image.commandEnd)
        XCTAssertGreaterThan(image.spareCommandBytes, 0)
    }

    /// Every load command in the fixture is preserved, in order, with its own size.
    /// A generator that rewrote a header must not lose or reorder these.
    func testEveryLoadCommandIsPreservedInOrder() throws {
        let image = try parse(SyntheticMachO.buildWithGameSections())
        XCTAssertEqual(
            image.commands.map { $0.command },
            [
                MachO.segmentCommand,   // __PAGEZERO
                MachO.segmentCommand,   // __TEXT
                MachO.segmentCommand,   // __DATA
                MachO.segmentCommand,   // __DMTESTW
                MachO.segmentCommand,   // __LINKEDIT
                MachO.codeSignatureCommand
            ]
        )
        // Every command's size is a multiple of 8 and the offsets are contiguous.
        for (previous, next) in zip(image.commands, image.commands.dropFirst()) {
            XCTAssertEqual(previous.offset + Int(previous.size), next.offset)
            XCTAssertEqual(Int(previous.size) % 8, 0)
        }
        XCTAssertEqual(
            image.commands.reduce(0) { $0 + Int($1.size) },
            Int(image.sizeofcmds)
        )
    }

    // MARK: - Rejection

    func testAFileThatIsNotMachOIsRefused() {
        let bytes = [UInt8](repeating: 0, count: 0x100)
        XCTAssertThrowsError(try MachO.parse(bytes, fileLength: 0x100)) { error in
            guard case MachO.Error.badMagic = error else {
                return XCTFail("expected badMagic, got \(error)")
            }
        }
    }

    func testATruncatedFileIsRefused() {
        let bytes = [UInt8](repeating: 0, count: 8)
        XCTAssertThrowsError(try MachO.parse(bytes, fileLength: 8)) { error in
            guard case MachO.Error.tooShort = error else {
                return XCTFail("expected tooShort, got \(error)")
            }
        }
    }

    /// `sizeofcmds` describes bytes the file must actually have. A file cut short
    /// after its header would otherwise be read past its end.
    func testCommandsThatRunPastTheFileAreRefused() {
        let built = SyntheticMachO.build()
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.commandEnd - 1)) { error in
            guard case MachO.Error.commandsOverrunFile = error else {
                return XCTFail("expected commandsOverrunFile, got \(error)")
            }
        }
    }

    /// The declared command count must match what is actually there: a header
    /// claiming more commands than it holds is damaged, not empty.
    func testACommandCountThatDoesNotMatchIsRefused() {
        var built = SyntheticMachO.build()
        SyntheticMachO.put(&built.bytes, 0x10, SyntheticMachO.u32(9))
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.fileLength)) { error in
            guard case MachO.Error.commandCountMismatch(let declared, let found) = error else {
                return XCTFail("expected commandCountMismatch, got \(error)")
            }
            XCTAssertEqual(declared, 9)
            XCTAssertEqual(found, 5)
        }
    }

    func testAnExecutableForAnotherCPUIsRefused() {
        var built = SyntheticMachO.build()
        SyntheticMachO.put(&built.bytes, 0x04, SyntheticMachO.u32(0x0100_0007))   // x86_64
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.fileLength)) { error in
            guard case MachO.Error.unsupportedCPUType = error else {
                return XCTFail("expected unsupportedCPUType, got \(error)")
            }
        }
    }

    func testSomethingThatIsNotAnExecutableIsRefused() {
        var built = SyntheticMachO.build()
        SyntheticMachO.put(&built.bytes, 0x0C, SyntheticMachO.u32(SyntheticMachO.dylibFileType))
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.fileLength)) { error in
            guard case MachO.Error.notAnExecutable = error else {
                return XCTFail("expected notAnExecutable, got \(error)")
            }
        }
    }

    func testACommandWhoseSizeIsNotAMultipleOfEightIsRefused() {
        var built = SyntheticMachO.build()
        // The first command is __PAGEZERO's LC_SEGMENT_64 at 0x20.
        SyntheticMachO.put(&built.bytes, 0x24, SyntheticMachO.u32(0x49))
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.fileLength)) { error in
            guard case MachO.Error.commandNotAligned = error else {
                return XCTFail("expected commandNotAligned, got \(error)")
            }
        }
    }

    func testACommandThatRunsPastTheCommandsIsRefused() {
        var built = SyntheticMachO.build()
        // Make the first command claim more bytes than sizeofcmds holds.
        SyntheticMachO.put(&built.bytes, 0x24, SyntheticMachO.u32(0x400))
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.fileLength)) { error in
            guard case MachO.Error.commandOverrunsCommands = error else {
                return XCTFail("expected commandOverrunsCommands, got \(error)")
            }
        }
    }

    // MARK: - Structural rules

    /// The rule the design got wrong once: a Mach-O section's `segname` is the
    /// name of the segment that holds it. Putting a `__DM…W` section inside
    /// `__TEXT` is exactly the mistake this catches.
    func testASectionWhoseSegmentNameDisagreesIsRefused() throws {
        var built = SyntheticMachO.buildWithGameSections()
        let record = try XCTUnwrap(
            SyntheticMachO.sectionRecordOffset(built.bytes, named: "__img"),
            "the fixture should hold an __img section"
        )
        // Claim it belongs to __TEXT while it sits in __DMTESTW.
        SyntheticMachO.putName(&built.bytes, record + 0x10, "__TEXT")

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.sectionSegmentMismatch(let section, let says, let holds) = error else {
                return XCTFail("expected sectionSegmentMismatch, got \(error)")
            }
            XCTAssertEqual(section, "__img")
            XCTAssertEqual(says, "__TEXT")
            XCTAssertEqual(holds, "__DMTESTW")
        }
    }

    func testASectionOutsideItsSegmentsMemoryRangeIsRefused() throws {
        var built = SyntheticMachO.build()
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__text"))
        // Move it past the end of __TEXT's memory range, still 16-byte aligned.
        SyntheticMachO.put(&built.bytes, record + 0x20, SyntheticMachO.u64(0x1_0000_9000))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.sectionOutsideSegment = error else {
                return XCTFail("expected sectionOutsideSegment, got \(error)")
            }
        }
    }

    func testASectionOutsideItsSegmentsFileRangeIsRefused() throws {
        var built = SyntheticMachO.build()
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__data"))
        // __DATA is file [0x4000, 0x8000); push the section's bytes past the end.
        SyntheticMachO.put(&built.bytes, record + 0x30, SyntheticMachO.u32(0x7FF0))
        SyntheticMachO.put(&built.bytes, record + 0x28, SyntheticMachO.u64(0x20))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.sectionOutsideSegmentFile = error else {
                return XCTFail("expected sectionOutsideSegmentFile, got \(error)")
            }
        }
    }

    func testASectionThatIgnoresItsOwnAlignmentIsRefused() throws {
        var built = SyntheticMachO.build()
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__text"))
        // The address 0x100000400 is aligned for 16 bytes but not for 4 KB.
        SyntheticMachO.put(&built.bytes, record + 0x34, SyntheticMachO.u32(12))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.sectionMisaligned = error else {
                return XCTFail("expected sectionMisaligned, got \(error)")
            }
        }
    }

    func testTwoSegmentsThatOverlapInTheFileAreRefused() throws {
        var built = SyntheticMachO.build()
        let command = try XCTUnwrap(SyntheticMachO.segmentCommandOffset(built.bytes, named: "__LINKEDIT"))
        // __DATA is file [0x4000, 0x8000); move __LINKEDIT inside it, page aligned
        // so the alignment check does not fire first.
        SyntheticMachO.put(&built.bytes, command + 0x28, SyntheticMachO.u64(0x5000))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.segmentsOverlapInFile = error else {
                return XCTFail("expected segmentsOverlapInFile, got \(error)")
            }
        }
    }

    func testTwoSegmentsThatOverlapInMemoryAreRefused() throws {
        var built = SyntheticMachO.build()
        let command = try XCTUnwrap(SyntheticMachO.segmentCommandOffset(built.bytes, named: "__DATA"))
        // __TEXT is vm [0x100000000, 0x100004000); move __DATA back into it.
        SyntheticMachO.put(&built.bytes, command + 0x18, SyntheticMachO.u64(0x1_0000_2000))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.segmentsOverlapInMemory = error else {
                return XCTFail("expected segmentsOverlapInMemory, got \(error)")
            }
        }
    }

    func testASegmentPastTheEndOfTheFileIsRefused() throws {
        var built = SyntheticMachO.build()
        let command = try XCTUnwrap(SyntheticMachO.segmentCommandOffset(built.bytes, named: "__LINKEDIT"))
        SyntheticMachO.put(&built.bytes, command + 0x30, SyntheticMachO.u64(0x8000))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.segmentOutsideFile = error else {
                return XCTFail("expected segmentOutsideFile, got \(error)")
            }
        }
    }

    func testAMisalignedSegmentIsRefused() throws {
        var built = SyntheticMachO.build()
        let command = try XCTUnwrap(SyntheticMachO.segmentCommandOffset(built.bytes, named: "__DATA"))
        SyntheticMachO.put(&built.bytes, command + 0x28, SyntheticMachO.u64(0x4008))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.segmentMisaligned = error else {
                return XCTFail("expected segmentMisaligned, got \(error)")
            }
        }
    }

    /// A name that fills the 16-byte field has no terminator. That is legal, and it
    /// is what the Swift linker emits into every app (`__swift5_typeref` is exactly
    /// 16 characters), so it has to be read whole and accepted. Refusing it is what
    /// made the writer reject the real app executable in CI.
    func testANameThatFillsTheFieldIsReadWholeAndAccepted() throws {
        var built = SyntheticMachO.build()
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__text"))
        SyntheticMachO.putFullWidthName(&built.bytes, record)

        let image = try parse(built)
        XCTAssertEqual(image.section("__TEXT", "ABCDEFGHIJKLMNOP")?.name, "ABCDEFGHIJKLMNOP")
        XCTAssertNoThrow(try MachO.validate(image, fileLength: built.fileLength))
    }

    /// A code signature that overlaps section content cannot survive content being
    /// written over it, which is what appending into a reserved region would do.
    func testACodeSignatureOverlappingContentIsRefused() throws {
        var built = SyntheticMachO.build()
        let at = SyntheticMachO.codeSignatureCommandOffset(built.bytes)
        XCTAssertEqual(MachO.readU32(built.bytes, at), MachO.codeSignatureCommand)
        // Point it at __data's own bytes.
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__data"))
        let sectionOffset = MachO.readU32(built.bytes, record + 0x30)
        SyntheticMachO.put(&built.bytes, at + 8, SyntheticMachO.u32(sectionOffset))

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.validate(image, fileLength: built.fileLength)) { error in
            guard case MachO.Error.codeSignatureOverlapsContent = error else {
                return XCTFail("expected codeSignatureOverlapsContent, got \(error)")
            }
        }
    }

    func testACodeSignaturePastTheEndOfTheFileIsRefused() throws {
        let built = SyntheticMachO.build()
        let image = try parse(built)
        XCTAssertThrowsError(
            try MachO.checkCodeSignatureInsideFile(image, fileLength: built.signatureOffset + 1)
        ) { error in
            guard case MachO.Error.codeSignatureOutsideFile = error else {
                return XCTFail("expected codeSignatureOutsideFile, got \(error)")
            }
        }
        XCTAssertNoThrow(
            try MachO.checkCodeSignatureInsideFile(image, fileLength: built.fileLength)
        )
    }

    // MARK: - What loader.c requires

    /// The layout upstream's `loader.c` looks for: text sections under `__TEXT`
    /// and one `__img` under a read/write segment of its own, each 16 KB aligned.
    /// A generator that produced this would satisfy the loader's own checks.
    func testTheGameSectionLayoutLoaderCRequiresIsAccepted() throws {
        let built = SyntheticMachO.buildWithGameSections()
        let image = try parse(built)
        XCTAssertNoThrow(try MachO.validate(image, fileLength: built.fileLength))
        XCTAssertNoThrow(try MachO.checkGameSectionLayout(
            image,
            textSections: ["__dmtestx0", "__dmtestx1"],
            writableSegment: "__DMTESTW"
        ))

        let x0 = try XCTUnwrap(image.section("__TEXT", "__dmtestx0"))
        XCTAssertEqual(x0.address % MachO.gameSectionAlignment, 0)
        XCTAssertEqual(x0.offset, built.gameOffsets[0])
        let img = try XCTUnwrap(image.section("__DMTESTW", "__img"))
        XCTAssertEqual(img.segmentName, "__DMTESTW")
        XCTAssertEqual(img.address % MachO.gameSectionAlignment, 0)

        // __img must not be in an executable segment: the game's code and its
        // writable image cannot share one.
        let writable = try XCTUnwrap(image.segments.first { $0.name == "__DMTESTW" })
        XCTAssertFalse(writable.isExecutable)
        XCTAssertTrue(writable.isWritable)
    }

    /// `__img` must not live in an executable segment, and the code must. This is
    /// the consequence of `gen_embed.py` passing `-segprot …W,rw,rw`.
    func testACodeSectionInTheWritableSegmentIsRefused() throws {
        var built = SyntheticMachO.buildWithGameSections()
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__dmtestx0"))
        // Move the text section into the writable segment, name and all.
        SyntheticMachO.putName(&built.bytes, record + 0x10, "__DMTESTW")

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.checkGameSectionLayout(
            image,
            textSections: ["__dmtestx0", "__dmtestx1"],
            writableSegment: "__DMTESTW"
        )) { error in
            // Either it is not found under __TEXT any more, or it is found in a
            // segment that is not executable. Both are the failure being tested.
            switch error {
            case MachO.Error.missingGameSection, MachO.Error.gameSectionInWrongSegment:
                break
            default:
                XCTFail("expected a layout failure, got \(error)")
            }
        }
    }

    func testAMissingGameSectionIsReportedByName() throws {
        let image = try parse(SyntheticMachO.build())
        XCTAssertThrowsError(try MachO.checkGameSectionLayout(
            image, textSections: ["__dmtestx0"], writableSegment: "__DMTESTW"
        )) { error in
            guard case MachO.Error.missingGameSection(let name) = error else {
                return XCTFail("expected missingGameSection, got \(error)")
            }
            XCTAssertEqual(name, "__TEXT,__dmtestx0")
        }
    }

    /// A game section that is not 16 KB aligned cannot be `vm_remap`ped whole, and
    /// `loader.c` refuses it. This pins the alignment the generator has to meet.
    func testAMisalignedGameSectionIsRefused() throws {
        var built = SyntheticMachO.buildWithGameSections()
        let record = try XCTUnwrap(SyntheticMachO.sectionRecordOffset(built.bytes, named: "__dmtestx0"))
        SyntheticMachO.put(
            &built.bytes, record + 0x20,
            SyntheticMachO.u64(SyntheticMachO.textAddress + 0x4000 + 8)
        )

        let image = try parse(built)
        XCTAssertThrowsError(try MachO.checkGameSectionLayout(
            image, textSections: ["__dmtestx0", "__dmtestx1"], writableSegment: "__DMTESTW"
        )) { error in
            guard case MachO.Error.gameSectionMisaligned = error else {
                return XCTFail("expected gameSectionMisaligned, got \(error)")
            }
        }
    }

    /// The name field is 16 bytes, so a name may be 16 bytes and no more. A name
    /// that fills the field is left unterminated, exactly as the linker leaves it.
    func testTheNameLimitIsTheWholeSixteenByteField() {
        XCTAssertEqual(MachO.maxNameBytes, 16)
        // "__DM" + 10 + "W" is 15 characters, with room for its terminator.
        let fifteen = "__DM" + "ABCDEFGHIJ" + "W"
        XCTAssertEqual(fifteen.utf8.count, 15)
        XCTAssertLessThanOrEqual(fifteen.utf8.count, MachO.maxNameBytes)
        // 16 fills the field and is still a name `getsectiondata` can match.
        let sixteen = "__DM" + "ABCDEFGHIJK" + "W"
        XCTAssertEqual(sixteen.utf8.count, 16)
        XCTAssertLessThanOrEqual(sixteen.utf8.count, MachO.maxNameBytes)
        // 17 cannot be written at all.
        let seventeen = "__DM" + "ABCDEFGHIJKL" + "W"
        XCTAssertEqual(seventeen.utf8.count, 17)
        XCTAssertGreaterThan(seventeen.utf8.count, MachO.maxNameBytes)
    }

    // MARK: - The order dyld requires

    /// An image whose segments are given in the order the load commands would list
    /// them. Nothing here is read as a file: `validate` works on the parsed image, so a
    /// rule about order can be stated without building one.
    private func imageListing(_ segments: [MachO.Segment]) -> MachO.Image {
        MachO.Image(
            cpuType: MachO.cpuTypeARM64,
            cpuSubtype: 0,
            fileType: MachO.fileTypeExecute,
            ncmds: 0,
            sizeofcmds: 0,
            flags: 0,
            commands: [],
            segments: segments,
            codeSignature: nil
        )
    }

    private func segment(
        _ name: String, vm: UInt64, vmSize: UInt64, file: UInt64, fileSize: UInt64
    ) -> MachO.Segment {
        MachO.Segment(
            name: name, vmAddress: vm, vmSize: vmSize, fileOffset: file, fileSize: fileSize,
            maxProtection: 5, initialProtection: 5, flags: 0, sections: []
        )
    }

    /// **A rule `codesign` does not check.** dyld's `validSemanticsSegments` refuses a
    /// segment whose `fileoff` is below the one listed before it, and names the
    /// **earlier** segment — which is why the refusal read
    /// `segment '__LINKEDIT' file offset out of order` when the segment actually in the
    /// wrong place was the one after it.
    ///
    /// The ranges here do not overlap, so the overlap check passes this image: only the
    /// order check can catch it.
    func testASegmentListedAfterAnotherMayNotSitBelowItInTheFile() {
        let bad = imageListing([
            segment("__TEXT", vm: 0x1_0000_0000, vmSize: 0x4000, file: 0x0000, fileSize: 0x4000),
            // Listed second, but its bytes come after the next segment's.
            segment("__LINKEDIT", vm: 0x1_0000_4000, vmSize: 0x4000, file: 0x8000, fileSize: 0x4000),
            segment("__DMPOCT", vm: 0x1_0000_8000, vmSize: 0x4000, file: 0x4000, fileSize: 0x4000)
        ])

        XCTAssertThrowsError(try MachO.validate(bad, fileLength: 0x1_0000)) { error in
            guard case MachO.Error.segmentFileOrderOutOfOrder(let a, let aOffset, let b, let bOffset) = error else {
                return XCTFail("expected segmentFileOrderOutOfOrder, got \(error)")
            }
            // Named the way dyld names it: the earlier segment.
            XCTAssertEqual(a, "__LINKEDIT")
            XCTAssertEqual(aOffset, 0x8000)
            XCTAssertEqual(b, "__DMPOCT")
            XCTAssertEqual(bOffset, 0x4000)
        }
    }

    /// The same loop checks addresses, and dyld names the **later** segment there. A
    /// writer that moves a segment in the file without moving its address trades one
    /// refusal for the other, so both are checked.
    func testASegmentListedAfterAnotherMayNotSitBelowItInMemory() {
        let bad = imageListing([
            segment("__TEXT", vm: 0x1_0000_0000, vmSize: 0x4000, file: 0x0000, fileSize: 0x4000),
            segment("__DMPOCT", vm: 0x1_0000_8000, vmSize: 0x4000, file: 0x4000, fileSize: 0x4000),
            segment("__LINKEDIT", vm: 0x1_0000_4000, vmSize: 0x4000, file: 0x8000, fileSize: 0x4000)
        ])

        XCTAssertThrowsError(try MachO.validate(bad, fileLength: 0x1_0000)) { error in
            guard case MachO.Error.segmentAddressOrderOutOfOrder(let a, let aAddress, let b, let bAddress) = error
            else { return XCTFail("expected segmentAddressOrderOutOfOrder, got \(error)") }
            XCTAssertEqual(a, "__DMPOCT")
            XCTAssertEqual(aAddress, 0x1_0000_8000)
            XCTAssertEqual(b, "__LINKEDIT")
            XCTAssertEqual(bAddress, 0x1_0000_4000)
        }
    }

    /// An empty file range is exempt as the later segment, which is how `__PAGEZERO`
    /// survives at offset 0 alongside `__TEXT` at offset 0.
    func testASegmentWithNoFileContentMayShareAnOffset() throws {
        let image = imageListing([
            segment("__PAGEZERO", vm: 0, vmSize: 0x1_0000_0000, file: 0, fileSize: 0),
            segment("__TEXT", vm: 0x1_0000_0000, vmSize: 0x4000, file: 0, fileSize: 0x4000),
            segment("__LINKEDIT", vm: 0x1_0000_4000, vmSize: 0x4000, file: 0x4000, fileSize: 0x4000)
        ])
        XCTAssertNoThrow(try MachO.validate(image, fileLength: 0x8000))
    }

    /// The order the fixture itself uses is the one dyld accepts, so the rule is not
    /// being satisfied by an accident of the check.
    func testAWellOrderedImagePassesTheOrderCheck() throws {
        let built = SyntheticMachO.build()
        let image = try parse(built)
        XCTAssertNoThrow(try MachO.validate(image, fileLength: built.fileLength))
        let offsets = image.segments.map { $0.fileOffset }
        XCTAssertEqual(offsets, offsets.sorted(), "the fixture must list its segments in file order")
    }

    // MARK: - Telling a relabelled program from a library

    func testAContainerPatchIsNotMistakenForARecoverableDylib() {
        let plainDylib = SyntheticMachO.asDylib(SyntheticMachO.build()).bytes
        XCTAssertFalse(MachO.hasSideloadPatchBeyondFileType(plainDylib))

        var patched = plainDylib
        SyntheticMachO.put(&patched, 0x20, SyntheticMachO.u32(MachO.idDylibCommand))
        XCTAssertTrue(MachO.hasSideloadPatchBeyondFileType(patched))
    }

    /// A refusal that says "file type 6" names nothing a person can act on, and the number
    /// matters here: an install that runs the app as a library hands out `MH_DYLIB`.
    func testTheRefusalNamesTheFileTypeRatherThanItsNumber() {
        var built = SyntheticMachO.build()
        SyntheticMachO.put(&built.bytes, 0x0C, SyntheticMachO.u32(SyntheticMachO.dylibFileType))
        XCTAssertThrowsError(try MachO.parse(built.bytes, fileLength: built.fileLength)) { error in
            guard case MachO.Error.notAnExecutable = error else {
                return XCTFail("expected notAnExecutable, got \(error)")
            }
            let text = error.localizedDescription
            XCTAssertTrue(text.contains("MH_DYLIB"), "the refusal names the type: \(text)")
            XCTAssertFalse(text.contains("file type 6"), "the refusal does not only print a number: \(text)")
        }
    }

    /// `LC_MAIN` is what a program has and a library does not, so it is the evidence the
    /// recovery rests on rather than the header's own word.
    func testTheEntryPointIsWhatSeparatesAProgramFromALibrary() {
        let program = SyntheticMachO.withMainEntry(SyntheticMachO.build())
        XCTAssertTrue(MachO.hasMainEntry(program.bytes))

        let library = SyntheticMachO.asDylib(SyntheticMachO.build())
        XCTAssertFalse(MachO.hasMainEntry(library.bytes), "the plain fixture has no LC_MAIN")
        XCTAssertEqual(
            MachO.headerFileType(library.bytes), MachO.fileTypeDylib,
            "the fixture's header is what a library-converting install leaves"
        )
    }

    /// The recovery changes one header field and nothing else: every other byte of the file
    /// is the byte it was. A test that only compared lengths would pass a rewrite that moved a
    /// section.
    func testRecoveringTheHeaderChangesNoOtherByte() {
        let library = SyntheticMachO.asDylib(SyntheticMachO.build())
        let recovered = MachO.asExecutable(library.bytes)

        XCTAssertEqual(MachO.headerFileType(recovered), MachO.fileTypeExecute)
        XCTAssertEqual(recovered.count, library.bytes.count)
        XCTAssertEqual(
            Array(recovered[0x10...]), Array(library.bytes[0x10...]),
            "only the four bytes of the filetype field may differ"
        )
        XCTAssertNoThrow(try MachO.parse(recovered, fileLength: UInt64(recovered.count)))
    }

    /// A real library cannot be recovered by relabelling: its load commands hold no entry
    /// point, so `hasMainEntry` says so and no caller reads it as a program.
    func testALibraryWithNoEntryPointIsNotRecovered() {
        let library = SyntheticMachO.asDylib(SyntheticMachO.build())
        XCTAssertFalse(MachO.hasMainEntry(library.bytes))
        // Relabelling it still produces a parseable file — the format does not require LC_MAIN —
        // which is why the check is on the entry point and not on whether the parse succeeds.
        let relabelled = MachO.asExecutable(library.bytes)
        XCTAssertNoThrow(try MachO.parse(relabelled, fileLength: UInt64(relabelled.count)))
        XCTAssertFalse(MachO.hasMainEntry(relabelled))
    }
}
