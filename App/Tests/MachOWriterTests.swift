import XCTest
import Foundation

/// Tests for `MachOWriter`: the half of the executable-generation design that
/// changes a file rather than only reading it.
///
/// These prove the *structure* of an appended Mach-O — that the new sections land
/// where they are claimed to be, that nothing existing moves except `__LINKEDIT`
/// (which shifts so it stays last in the file), that the stale signature is gone, and
/// that the result passes every rule `MachO.validate` makes.
///
/// They use synthetic executables, so they cannot prove that iOS loads such a file
/// or that `getsectiondata` returns bytes a patcher wrote. `Scripts/macho-poc` runs
/// the same writer on a real executable in CI, and only a sideloaded build can cover
/// launch and lookup.
final class MachOWriterTests: XCTestCase {

    /// The names the proof-of-concept uses. They fit the 16-byte field and are
    /// deliberately not upstream's own names.
    private static let textSegment = "__DMPOCT"
    private static let writableSegment = "__DMPOCW"
    private static let marker = Array("SWFORGE".utf8)

    /// The layout the product needs: the module's code in an executable segment of
    /// its own, its writable image in a read/write one.
    private func plans() -> [MachOWriter.SegmentPlan] {
        [
            .executable(Self.textSegment, sections: [
                MachOWriter.SectionPlan(name: "__dmpocx0", bytes: Self.marker, flags: 0x8000_0400),
                MachOWriter.SectionPlan(name: "__dmpocx1", bytes: [0xAA, 0xBB, 0xCC])
            ]),
            .writable(Self.writableSegment, sections: [
                MachOWriter.SectionPlan(name: "__img", bytes: [0x01, 0x02, 0x03, 0x04])
            ])
        ]
    }

    private func appendTo(_ built: SyntheticMachO.Built) throws -> MachOWriter.Result {
        try MachOWriter.append(plans(), to: built.bytes, fileLength: built.fileLength)
    }

    // MARK: - Placement

    func testAppendingPlacesEverySectionWhereItSaysItDid() throws {
        let result = try appendTo(SyntheticMachO.build())

        XCTAssertEqual(result.placed.map { "\($0.segment),\($0.section)" }, [
            "__DMPOCT,__dmpocx0",
            "__DMPOCT,__dmpocx1",
            "__DMPOCW,__img"
        ])
        for placed in result.placed {
            // The lookup `getsectiondata` makes: an exact (segment, section) pair.
            let section = try XCTUnwrap(
                result.image.section(placed.segment, placed.section),
                "\(placed.segment),\(placed.section) must be findable after writing"
            )
            XCTAssertEqual(section.offset, placed.fileOffset)
            XCTAssertEqual(section.address, placed.address)
            XCTAssertEqual(section.size, placed.size)
            XCTAssertEqual(
                section.segmentName, placed.segment,
                "a section's segname must be the segment that holds it"
            )
        }

        // The code sections must not be found under __TEXT, because they are not in
        // it. This is the mistake the design made once.
        XCTAssertNil(result.image.section("__TEXT", "__dmpocx0"))
    }

    func testTheAppendedBytesAreTheBytesAskedFor() throws {
        let result = try appendTo(SyntheticMachO.build())

        let x0 = try XCTUnwrap(result.image.section(Self.textSegment, "__dmpocx0"))
        let start = Int(x0.offset)
        XCTAssertEqual(Array(result.bytes[start..<(start + Self.marker.count)]), Self.marker)

        let x1 = try XCTUnwrap(result.image.section(Self.textSegment, "__dmpocx1"))
        let x1Start = Int(x1.offset)
        XCTAssertEqual(Array(result.bytes[x1Start..<(x1Start + 3)]), [0xAA, 0xBB, 0xCC])

        let image = try XCTUnwrap(result.image.section(Self.writableSegment, "__img"))
        let imageStart = Int(image.offset)
        XCTAssertEqual(Array(result.bytes[imageStart..<(imageStart + 4)]), [0x01, 0x02, 0x03, 0x04])
    }

    /// `loader.c` `vm_remap`s whole pages out of these sections, so each one's size
    /// and address must be a multiple of 16 KB, in the file and in memory.
    func testEveryAppendedSectionIsSixteenKByteAligned() throws {
        let result = try appendTo(SyntheticMachO.build())
        for segment in result.image.segments
        where segment.name == Self.textSegment || segment.name == Self.writableSegment {
            XCTAssertEqual(segment.vmAddress % MachO.gameSectionAlignment, 0, "\(segment.name) address")
            XCTAssertEqual(segment.fileOffset % MachO.gameSectionAlignment, 0, "\(segment.name) offset")
            for section in segment.sections {
                XCTAssertEqual(section.address % MachO.gameSectionAlignment, 0, "\(section.name) address")
                XCTAssertEqual(section.offset % MachO.gameSectionAlignment, 0, "\(section.name) offset")
                XCTAssertEqual(section.size % MachO.gameSectionAlignment, 0, "\(section.name) size")
            }
        }
    }

    func testTheTextSegmentIsExecutableAndTheWritableOneIsNot() throws {
        let result = try appendTo(SyntheticMachO.build())
        let text = try XCTUnwrap(result.image.segments.first { $0.name == Self.textSegment })
        let writable = try XCTUnwrap(result.image.segments.first { $0.name == Self.writableSegment })
        XCTAssertTrue(text.isExecutable)
        XCTAssertFalse(text.isWritable)
        XCTAssertTrue(writable.isWritable)
        XCTAssertFalse(writable.isExecutable, "only one segment may be executable")
    }

    // MARK: - Nothing existing moves

    /// The whole reason for appending rather than inserting: every offset that was in
    /// the file before is still valid, so the symbol table and every `__LINKEDIT`
    /// reference need no fixing up.
    func testNothingThatWasInTheFileBeforeMoves() throws {
        let built = SyntheticMachO.buildWithGameSections()
        let before = try MachO.parse(built.bytes, fileLength: built.fileLength)
        // One segment with one section: this fixture has less header padding than the
        // plain one, and this test is about preservation, not capacity.
        let result = try MachOWriter.append(
            [.writable(Self.writableSegment, sections: [MachOWriter.SectionPlan(name: "__img", bytes: [1, 2])])],
            to: built.bytes,
            fileLength: built.fileLength
        )

        for original in before.sections {
            let after = try XCTUnwrap(
                result.image.section(original.segmentName, original.name),
                "\(original.segmentName),\(original.name) must survive the append"
            )
            XCTAssertEqual(after.offset, original.offset, "\(original.name) file offset")
            XCTAssertEqual(after.address, original.address, "\(original.name) address")
            XCTAssertEqual(after.size, original.size, "\(original.name) size")
            XCTAssertEqual(
                Array(result.bytes[Int(original.offset)..<Int(original.offset + original.size)]),
                Array(built.bytes[Int(original.offset)..<Int(original.offset + original.size)]),
                "\(original.name) bytes must be untouched"
            )
        }

        // The segments that were there keep their ranges, apart from __LINKEDIT's
        // file size, which shrinks when the signature comes off it.
        for original in before.segments where original.name != "__LINKEDIT" {
            let after = try XCTUnwrap(result.image.segments.first { $0.name == original.name })
            XCTAssertEqual(after.fileOffset, original.fileOffset, "\(original.name) file offset")
            XCTAssertEqual(after.vmAddress, original.vmAddress, "\(original.name) address")
        }
    }

    func testEveryExistingLoadCommandIsKeptInOrder() throws {
        let built = SyntheticMachO.build()
        let before = try MachO.parse(built.bytes, fileLength: built.fileLength)
        let result = try appendTo(built)

        let kept = before.commands.filter { $0.command != MachO.codeSignatureCommand }
        let after = result.image.commands.map { $0.command }
        XCTAssertEqual(
            after.count, kept.count + 2,
            "the signature's command goes and one command per new segment arrives"
        )
        // Every kept command except __LINKEDIT's keeps its place. __LINKEDIT's is the
        // last of the kept ones in this fixture, and it is held back and written after
        // the new segments' commands — its bytes now sit after theirs, and the load
        // commands have to list the segments in the order of their bytes.
        XCTAssertEqual(
            Array(after.prefix(kept.count - 1)), Array(kept.dropLast()).map { $0.command },
            "the existing commands keep their order"
        )
        XCTAssertEqual(
            Array(after.suffix(3)),
            [MachO.segmentCommand, MachO.segmentCommand, MachO.segmentCommand],
            "the two new segments' commands, then __LINKEDIT's, which is last"
        )
        XCTAssertEqual(
            result.image.segments.last?.name, "__LINKEDIT",
            "__LINKEDIT's command is last because its bytes are last in the file"
        )
        XCTAssertEqual(Int(result.image.ncmds), after.count)
        XCTAssertEqual(
            result.image.commands.reduce(0) { $0 + Int($1.size) },
            Int(result.image.sizeofcmds)
        )
    }

    // MARK: - The signature

    /// A signature describes the pages it was made for. Those pages are about to
    /// change, so the blob and its command both go and the sideloader signs what is
    /// left. Keeping a stale blob would hand it a contradiction.
    func testTheStaleCodeSignatureIsRemoved() throws {
        let built = SyntheticMachO.build()
        let result = try appendTo(built)
        let placedBytes = result.placed.reduce(UInt64(0)) { $0 + $1.size }

        XCTAssertTrue(result.removedCodeSignature)
        XCTAssertNil(result.image.codeSignature, "no LC_CODE_SIGNATURE may be left behind")
        XCTAssertFalse(
            result.image.commands.contains { $0.command == MachO.codeSignatureCommand },
            "the command itself must be gone, not just its offset"
        )

        // __LINKEDIT no longer claims the signature's bytes in the file, but its
        // virtual range stays reserved so nothing new can be placed inside it. Its
        // file offset moves past the appended segments, because the signer extends it
        // to the end of the file and nothing may sit after it.
        let linkedit = try XCTUnwrap(result.image.segments.first { $0.name == "__LINKEDIT" })
        XCTAssertEqual(linkedit.fileOffset, built.signatureOffset + placedBytes)
        XCTAssertEqual(linkedit.fileSize, 0, "the fixture's __LINKEDIT holds only the signature")
        XCTAssertEqual(linkedit.vmSize, SyntheticMachO.page, "the address range stays reserved")

        // The new content starts where the blob did, and the file is the kept prefix
        // plus the placed sections: nothing of the blob survives.
        XCTAssertEqual(result.contentOffset, built.signatureOffset)
        XCTAssertEqual(
            UInt64(result.bytes.count), result.contentOffset + placedBytes,
            "the file must be the kept prefix plus the aligned sections, with nothing left of the blob"
        )
        XCTAssertEqual(
            Array(result.bytes[Int(built.signatureOffset)..<(Int(built.signatureOffset) + 8)]),
            Array("SWFORGE".utf8) + [0],
            "the bytes where the signature blob was must now be the first section's content"
        )
    }

    /// The property the signer depends on. It appends its signature at the end of the
    /// file and extends `__LINKEDIT` to cover it, so anything with file content after
    /// `__LINKEDIT` would end up inside that segment's range — which is what strict
    /// verification rejected on the real executable in CI.
    func testLinkeditStaysLastInTheFile() throws {
        let result = try appendTo(SyntheticMachO.build())
        let linkedit = try XCTUnwrap(result.image.segments.first { $0.name == "__LINKEDIT" })

        for segment in result.image.segments where segment.fileSize > 0 {
            XCTAssertLessThanOrEqual(
                segment.fileOffset, linkedit.fileOffset,
                "\(segment.name) must not start after __LINKEDIT"
            )
        }
        // And the appended segments really are before it, not merely equal.
        for placed in result.placed {
            XCTAssertLessThan(placed.fileOffset, linkedit.fileOffset, "\(placed.segment) sits before __LINKEDIT")
        }
    }

    /// **The regression for a failure a signer cannot see.**
    ///
    /// dyld's `validSemanticsSegments` walks the segment commands in order and refuses
    /// a segment whose `fileoff` is below the one listed before it, and the same for
    /// `vmaddr`. The writer used to put the new content in a gap *before* `__LINKEDIT`
    /// and then append the new segment commands at the *end* of the list — so
    /// `__LINKEDIT` at the higher offset came first, and every appended segment after
    /// it was lower. `codesign` accepted that file; dyld refuses it.
    ///
    /// Ranges do not overlap in that layout, so this rule is the only thing that
    /// catches it: an overlap check alone passes it.
    func testTheLoadCommandsListSegmentsInTheOrderOfTheirBytesAndTheirAddresses() throws {
        let result = try appendTo(SyntheticMachO.build())
        let segments = result.image.segments

        for (a, b) in zip(segments, segments.dropFirst()) {
            if b.fileSize != 0 {
                XCTAssertGreaterThanOrEqual(
                    b.fileOffset, a.fileOffset,
                    "dyld refuses \"\(a.name)\" file offset out of order: \(b.name) is at "
                        + "\(b.fileOffset) after \(a.name) at \(a.fileOffset)"
                )
            }
            XCTAssertGreaterThanOrEqual(
                b.vmAddress, a.vmAddress,
                "dyld refuses \"\(b.name)\" vm address out of order: it is at 0x"
                    + "\(String(b.vmAddress, radix: 16)) after \(a.name) at 0x\(String(a.vmAddress, radix: 16))"
            )
        }

        // The new segments are listed before __LINKEDIT, not after it, which is where
        // their bytes are.
        let names = segments.map { $0.name }
        let linkeditIndex = try XCTUnwrap(names.firstIndex(of: "__LINKEDIT"))
        for placed in result.placed {
            let index = try XCTUnwrap(names.firstIndex(of: placed.segment))
            XCTAssertLessThan(index, linkeditIndex, "\(placed.segment) must be listed before __LINKEDIT")
        }
    }

    /// The same rewrite applied twice, which is what a later stage does when it adds a
    /// second thing to an executable it has already changed. Each pass has to keep the
    /// order the previous one established.
    ///
    /// Both passes add one segment and one section: the fixture reserves 0x400 bytes of
    /// header padding, so a pair of larger plans would run out of room for the second
    /// pass's commands and fail for a reason this test is not about.
    func testRewritingAnAlreadyRewrittenExecutableKeepsTheOrder() throws {
        let start = SyntheticMachO.build()
        let first = try MachOWriter.append(
            [.executable("__DMPA", sections: [MachOWriter.SectionPlan(name: "__dmpax", bytes: Self.marker)])],
            to: start.bytes,
            fileLength: start.fileLength
        )
        let second = try MachOWriter.append(
            [.writable("__DMPB", sections: [MachOWriter.SectionPlan(name: "__dmpbx", bytes: [0x09])])],
            to: first.bytes,
            fileLength: UInt64(first.bytes.count)
        )

        let segments = second.image.segments
        for (a, b) in zip(segments, segments.dropFirst()) {
            if b.fileSize != 0 { XCTAssertGreaterThanOrEqual(b.fileOffset, a.fileOffset, "\(a.name) then \(b.name)") }
            XCTAssertGreaterThanOrEqual(b.vmAddress, a.vmAddress, "\(a.name) then \(b.name)")
        }
        XCTAssertNotNil(second.image.section("__DMPA", "__dmpax"), "the first pass's section survives")
        XCTAssertNotNil(second.image.section("__DMPB", "__dmpbx"))
        XCTAssertNoThrow(try MachO.validate(second.image, fileLength: UInt64(second.bytes.count)))
    }

    /// `__LINKEDIT`'s bytes are carried across the move unchanged, and the load
    /// commands that point into them move with them. A missed offset here would give a
    /// binary that signs cleanly and then fails at run time.
    func testLinkeditContentsAndTheOffsetsIntoThemMoveTogether() throws {
        let built = SyntheticMachO.buildWithSymtab()
        let before = try MachO.parse(built.bytes, fileLength: built.fileLength)
        let oldLinkedit = try XCTUnwrap(before.segments.first { $0.name == "__LINKEDIT" })
        let oldTable = Array(built.bytes[Int(oldLinkedit.fileOffset)..<Int(built.signatureOffset)])

        let result = try appendTo(built)
        let linkedit = try XCTUnwrap(result.image.segments.first { $0.name == "__LINKEDIT" })
        let delta = linkedit.fileOffset - oldLinkedit.fileOffset
        XCTAssertGreaterThan(delta, 0, "the segment has to have moved")

        // The table's bytes are at the segment's new place, unchanged.
        XCTAssertEqual(
            Array(result.bytes[Int(linkedit.fileOffset)..<(Int(linkedit.fileOffset) + oldTable.count)]),
            oldTable
        )

        // And the command that pointed at them points at them still.
        let symtab = try XCTUnwrap(result.image.commands.first { $0.command == MachO.symtabCommand })
        let symoff = UInt64(MachO.readU32(result.bytes, symtab.offset + 0x08))
        let stroff = UInt64(MachO.readU32(result.bytes, symtab.offset + 0x10))
        XCTAssertEqual(symoff, oldLinkedit.fileOffset + delta)
        XCTAssertEqual(stroff, oldLinkedit.fileOffset + 0x20 + delta)
        XCTAssertEqual(
            Array(result.bytes[Int(symoff)..<(Int(symoff) + oldTable.count)]), oldTable,
            "the symbol table's own offset must still find the table"
        )
    }

    func testAnExecutableWithNoSignatureIsHandled() throws {
        var built = SyntheticMachO.build()
        // Remove LC_CODE_SIGNATURE by dropping it from the command count, which is
        // what an unsigned executable looks like.
        let signatureCommand = SyntheticMachO.codeSignatureCommandOffset(built.bytes)
        SyntheticMachO.put(&built.bytes, 0x10, SyntheticMachO.u32(4))
        SyntheticMachO.put(
            &built.bytes, 0x14,
            SyntheticMachO.u32(UInt32(signatureCommand - MachO.headerSize))
        )

        let result = try appendTo(built)
        XCTAssertFalse(result.removedCodeSignature)
        XCTAssertNil(result.image.codeSignature)
        XCTAssertEqual(result.placed.count, 3)
        let linkedit = try XCTUnwrap(result.image.segments.first { $0.name == "__LINKEDIT" })
        XCTAssertEqual(linkedit.fileSize, SyntheticMachO.page, "nothing was cut, so nothing shrinks")
    }

    // MARK: - Load-command capacity

    /// The capacity check is what tells a template whether it reserved enough, so its
    /// numbers are pinned here: the plain fixture leaves 0x210 spare bytes, one
    /// `LC_CODE_SIGNATURE` comes back when the stale one is removed, and 16 more are
    /// held for the signer that runs afterwards.
    func testTheFixturesReservedSpaceIsMeasuredHonestly() throws {
        let built = SyntheticMachO.build()
        let image = try MachO.parse(built.bytes, fileLength: built.fileLength)
        XCTAssertEqual(image.spareCommandBytes, 0x210)
        XCTAssertEqual(
            image.commands.first { $0.command == MachO.codeSignatureCommand }?.size, 0x10,
            "linkedit_data_command is 16 bytes; measuring it as more would overlap content"
        )

        // The two segments this design needs come to 0x180 bytes of commands.
        let needed = UInt64((MachO.segmentCommandHeaderSize + 2 * MachO.sectionRecordSize)
            + (MachO.segmentCommandHeaderSize + MachO.sectionRecordSize))
        XCTAssertEqual(needed, 0x180)
        XCTAssertNoThrow(try appendTo(built))
    }

    /// Appends keep working until the reserved bytes run out, and then fail with a
    /// message that says how much was needed rather than writing a header that does
    /// not add up.
    func testAppendsStopWhenTheReservedCommandSpaceRunsOut() throws {
        let start = SyntheticMachO.build()
        var bytes = start.bytes
        var length = start.fileLength
        var accepted = 0
        var lastResult: MachOWriter.Result?
        var failure: MachOWriter.Failure?

        for index in 0..<40 {
            do {
                let result = try MachOWriter.append(
                    [.executable("__DMP\(index)X", sections: [
                        MachOWriter.SectionPlan(name: "__dmp\(index)x", bytes: [UInt8(index)])
                    ])],
                    to: bytes,
                    fileLength: length
                )
                XCTAssertNoThrow(try MachO.validate(result.image, fileLength: UInt64(result.bytes.count)))
                bytes = result.bytes
                length = UInt64(result.bytes.count)
                lastResult = result
                accepted += 1
            } catch let error as MachOWriter.Failure {
                failure = error
                break
            }
        }

        XCTAssertGreaterThanOrEqual(accepted, 2, "the fixture must have room for more than one command")
        XCTAssertLessThan(accepted, 40, "the fixture's reserved space must run out")
        guard case .notEnoughCommandSpace(let needed, let available)? = failure else {
            return XCTFail("expected notEnoughCommandSpace, got \(String(describing: failure))")
        }
        XCTAssertGreaterThan(needed, available)

        let result = try XCTUnwrap(lastResult)
        let oneCommand = UInt64(MachO.segmentCommandHeaderSize + MachO.sectionRecordSize)
        XCTAssertLessThan(result.image.spareCommandBytes, oneCommand)
        // What was kept still leaves the signer its own room.
        XCTAssertGreaterThanOrEqual(result.image.spareCommandBytes, MachOWriter.signatureReserve)
    }

    /// The signer needs somewhere to put its own command. A writer that filled the
    /// padding exactly would produce a file `codesign` refuses, so the writer holds
    /// 16 bytes back and refuses rather than producing that file.
    func testTheSignersRoomIsHeldBack() throws {
        let start = SyntheticMachO.build()
        var bytes = start.bytes
        var length = start.fileLength
        var failure: MachOWriter.Failure?

        for index in 0..<40 {
            do {
                let result = try MachOWriter.append(
                    [.executable("__DMP\(index)X", sections: [
                        MachOWriter.SectionPlan(name: "__dmp\(index)x", bytes: [UInt8(index)])
                    ])],
                    to: bytes, fileLength: length
                )
                bytes = result.bytes
                length = UInt64(result.bytes.count)
            } catch let error as MachOWriter.Failure {
                failure = error
                break
            }
        }

        guard case .notEnoughCommandSpace(_, let available)? = failure else {
            return XCTFail("the appends should have run out, got \(String(describing: failure))")
        }
        XCTAssertGreaterThanOrEqual(
            available, MachOWriter.signatureReserve,
            "room for the signer's own command must be left"
        )
        let final = try MachO.parse(bytes, fileLength: length)
        XCTAssertGreaterThanOrEqual(final.spareCommandBytes, MachOWriter.signatureReserve)
    }

    /// A template linked with no header pad at all cannot take a new command, and the
    /// writer says so instead of overwriting the first section.
    func testATemplateWithNoReservedSpaceIsRefusedWithTheNumbers() {
        var built = SyntheticMachO.build()
        // Pull __text up against the end of the load commands: 0x200 is the first
        // 16-byte-aligned offset past them, so almost no padding is left.
        let record = SyntheticMachO.sectionRecordOffset(built.bytes, named: "__text")!
        let firstFree: UInt64 = 0x200
        SyntheticMachO.put(&built.bytes, record + 0x30, SyntheticMachO.u32(UInt32(firstFree)))
        SyntheticMachO.put(
            &built.bytes, record + 0x20, SyntheticMachO.u64(SyntheticMachO.textAddress + firstFree)
        )

        XCTAssertThrowsError(try appendTo(built)) { error in
            guard case MachOWriter.Failure.notEnoughCommandSpace(let needed, let available) = error else {
                return XCTFail("expected notEnoughCommandSpace, got \(error)")
            }
            XCTAssertGreaterThan(needed, available)
            XCTAssertLessThan(available, UInt64(MachO.segmentCommandHeaderSize + MachO.sectionRecordSize))
        }
    }

    // MARK: - Refusals

    /// A name that fills the 16-byte field is legal, so the refusal has to start at
    /// 17 bytes. The writer is the only place that can produce one.
    func testAnOverlongSectionNameIsRefused() {
        let plan = MachOWriter.SegmentPlan.executable(Self.textSegment, sections: [
            MachOWriter.SectionPlan(name: "__dmpocx012345678", bytes: [1])
        ])
        let built = SyntheticMachO.build()
        XCTAssertThrowsError(try MachOWriter.append([plan], to: built.bytes, fileLength: built.fileLength)) {
            guard case MachOWriter.Failure.nameTooLong(let name) = $0 else {
                return XCTFail("expected nameTooLong, got \($0)")
            }
            XCTAssertEqual(name, "__dmpocx012345678")
        }
    }

    func testAnOverlongSegmentNameIsRefused() {
        let plan = MachOWriter.SegmentPlan.executable("__DMPOCSEGMENTWXY", sections: [
            MachOWriter.SectionPlan(name: "__img", bytes: [1])
        ])
        let built = SyntheticMachO.build()
        XCTAssertThrowsError(try MachOWriter.append([plan], to: built.bytes, fileLength: built.fileLength)) {
            guard case MachOWriter.Failure.nameTooLong(let name) = $0 else {
                return XCTFail("expected nameTooLong, got \($0)")
            }
            XCTAssertEqual(name, "__DMPOCSEGMENTWXY")
        }
    }

    /// A file that is already damaged must be refused before anything is written,
    /// not repaired by accident.
    func testADamagedExecutableIsRefusedBeforeWriting() {
        var built = SyntheticMachO.build()
        SyntheticMachO.put(&built.bytes, 0x04, SyntheticMachO.u32(0x0100_0007))   // x86_64
        XCTAssertThrowsError(try appendTo(built)) { error in
            guard case MachO.Error.unsupportedCPUType = error else {
                return XCTFail("expected unsupportedCPUType, got \(error)")
            }
        }
    }

    // MARK: - Arithmetic

    func testRoundUpRoundsToTheNextMultiple() throws {
        XCTAssertEqual(try MachOWriter.roundUp(0, 0x4000), 0)
        XCTAssertEqual(try MachOWriter.roundUp(1, 0x4000), 0x4000)
        XCTAssertEqual(try MachOWriter.roundUp(0x4000, 0x4000), 0x4000)
        XCTAssertEqual(try MachOWriter.roundUp(0x4001, 0x4000), 0x8000)
        XCTAssertEqual(try MachOWriter.roundUp(7, 1), 7)
    }

    /// Rounding a value that is nearly `UInt64.max` must fail rather than wrap to a
    /// small number, which would put content on top of the header.
    func testRoundUpRefusesToWrap() {
        XCTAssertThrowsError(try MachOWriter.roundUp(UInt64.max, 0x4000)) { error in
            guard case MachOWriter.Failure.arithmeticOverflow = error else {
                return XCTFail("expected arithmeticOverflow, got \(error)")
            }
        }
    }

    // MARK: - The real section layout

    /// The names and layout the product will use, end to end: a module's text and its
    /// back patch area under an executable segment of their own, its image under a
    /// writable one, each found by the exact pair the host's lookup asks for.
    func testTheProductSectionLayoutRoundTrips() throws {
        let plans = [
            MachOWriter.SegmentPlan.executable("__DMMARIOT", sections: [
                MachOWriter.SectionPlan(name: "__dmmariox0", bytes: [UInt8](repeating: 0x11, count: 0x4000)),
                MachOWriter.SectionPlan(name: "__dmmariox1", bytes: [UInt8](repeating: 0x22, count: 0x10)),
                MachOWriter.SectionPlan(name: "__dmmariox2", bytes: [UInt8](repeating: 0x33, count: 0x10))
            ]),
            MachOWriter.SegmentPlan.writable("__DMMARIOW", sections: [
                MachOWriter.SectionPlan(name: "__img", bytes: [UInt8](repeating: 0x44, count: 0x2000))
            ])
        ]
        let built = SyntheticMachO.build()
        let result = try MachOWriter.append(plans, to: built.bytes, fileLength: built.fileLength)

        XCTAssertEqual(result.placed.map { "\($0.segment),\($0.section)" }, [
            "__DMMARIOT,__dmmariox0",
            "__DMMARIOT,__dmmariox1",
            "__DMMARIOT,__dmmariox2",
            "__DMMARIOW,__img"
        ])

        // loader.c's own size rule: x0 plus the writable image is the module's patch
        // offset, and every piece is a whole number of pages.
        let x0 = try XCTUnwrap(result.image.section("__DMMARIOT", "__dmmariox0"))
        let image = try XCTUnwrap(result.image.section("__DMMARIOW", "__img"))
        XCTAssertEqual(x0.size, 0x4000)
        XCTAssertEqual(image.size, 0x4000, "0x2000 rounds up to one page")
        XCTAssertEqual((x0.size + image.size) % MachO.gameSectionAlignment, 0)
        XCTAssertNoThrow(try MachO.validate(result.image, fileLength: UInt64(result.bytes.count)))
    }

    // MARK: - Writing into a section the linker reserved

    /// The route the product uses: bytes go into `__TEXT,__dmcode`, nothing moves, and
    /// **no segment is added**.
    ///
    /// The reason this route exists is in `loader.c`: "Apple allows an executable only
    /// one segment with execute permission (ITMS-90999)". The append route added a
    /// second one, which is why the test below counts them.
    func testWritingIntoAReservedSectionAddsNoSegment() throws {
        let built = SyntheticMachO.buildWithGameSections(textSectionNames: ["__dmcode"])
        let before = try MachO.parse(built.bytes, fileLength: built.fileLength)
        let reserved = try XCTUnwrap(before.section("__TEXT", "__dmcode"))
        let marker = Array("SWFORGE".utf8)

        let written = try MachOWriter.write(
            marker,
            toSectionIn: "__TEXT",
            section: "__dmcode",
            of: built.bytes,
            fileLength: built.fileLength
        )

        XCTAssertEqual(written.written.section, "__dmcode")
        XCTAssertEqual(written.written.fileOffset, reserved.offset)
        XCTAssertEqual(written.written.address, reserved.address)
        XCTAssertEqual(written.written.bytesWritten, marker.count)
        XCTAssertEqual(written.written.capacity, reserved.size)
        XCTAssertTrue(written.written.removedCodeSignature, "the stale signature must go")

        // The marker is where the section says it is, read back out of the result.
        let at = Int(reserved.offset)
        XCTAssertEqual(Array(written.bytes[at..<(at + marker.count)]), marker)

        // Nothing was added and nothing was lost.
        XCTAssertEqual(
            written.image.segments.count,
            before.segments.count,
            "writing in place must not add a segment"
        )
        XCTAssertEqual(
            written.image.segments.map { $0.name }.sorted(),
            before.segments.map { $0.name }.sorted()
        )
        let executable = written.image.segments.filter { $0.initialProtection & 0x4 != 0 }
        XCTAssertEqual(executable.count, 1, "Apple allows one segment with execute permission")
        XCTAssertEqual(executable.first?.name, "__TEXT")
        XCTAssertNil(written.image.codeSignature)
        XCTAssertNoThrow(try MachO.validate(written.image, fileLength: UInt64(written.bytes.count)))
    }

    /// A section that is not in the executable is named rather than silently skipped:
    /// the template has to reserve it at link time, and a build that forgot will fail
    /// here with the reason instead of writing bytes nowhere.
    func testWritingIntoASectionThatIsNotThereNamesIt() {
        let built = SyntheticMachO.build()
        XCTAssertThrowsError(try MachOWriter.write(
            Array("SWFORGE".utf8),
            toSectionIn: "__TEXT",
            section: "__dmcode",
            of: built.bytes,
            fileLength: built.fileLength
        )) { error in
            switch error as? MachOWriter.WriteFailure {
            case .noSuchSection(let segment, let section)?:
                XCTAssertEqual(segment, "__TEXT")
                XCTAssertEqual(section, "__dmcode")
            default:
                XCTFail("expected noSuchSection, got \(error)")
            }
        }
    }

    /// More bytes than the reservation holds is refused, not truncated. Writing past
    /// the section would put the game's code on top of whatever follows it.
    func testWritingMoreThanTheSectionReservesIsRefused() throws {
        let built = SyntheticMachO.buildWithGameSections(textSectionNames: ["__dmcode"])
        let reserved = try XCTUnwrap(try MachO.parse(built.bytes, fileLength: built.fileLength)
            .section("__TEXT", "__dmcode"))
        let tooMany = [UInt8](repeating: 0xAA, count: Int(reserved.size) + 1)

        XCTAssertThrowsError(try MachOWriter.write(
            tooMany,
            toSectionIn: "__TEXT",
            section: "__dmcode",
            of: built.bytes,
            fileLength: built.fileLength
        )) { error in
            switch error as? MachOWriter.WriteFailure {
            case .doesNotFit(let section, let wanted, let capacity)?:
                XCTAssertEqual(section, "__TEXT,__dmcode")
                XCTAssertEqual(wanted, Int(reserved.size) + 1)
                XCTAssertEqual(capacity, reserved.size)
            default:
                XCTFail("expected doesNotFit, got \(error)")
            }
        }
    }

    /// Writing twice must be safe: the second call sees a file with no signature and
    /// must not assume there is one to remove.
    func testWritingASecondTimeIsSafe() throws {
        let built = SyntheticMachO.buildWithGameSections(textSectionNames: ["__dmcode"])
        let first = try MachOWriter.write(
            Array("FIRST".utf8),
            toSectionIn: "__TEXT", section: "__dmcode",
            of: built.bytes, fileLength: built.fileLength
        )
        let second = try MachOWriter.write(
            Array("SECOND!".utf8),
            toSectionIn: "__TEXT", section: "__dmcode",
            of: first.bytes, fileLength: UInt64(first.bytes.count)
        )

        XCTAssertFalse(second.written.removedCodeSignature, "the first pass already removed it")
        let at = Int(second.written.fileOffset)
        XCTAssertEqual(Array(second.bytes[at..<(at + 7)]), Array("SECOND!".utf8))
        XCTAssertEqual(second.image.segments.count, first.image.segments.count)
    }
}
