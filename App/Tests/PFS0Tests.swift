import XCTest
@testable import SwitchForge

/// Tests for the PFS0 container reader, on its own.
///
/// The extractor tests reach PFS0 through a valid container, so these cover the
/// side of it that only a damaged or hostile container reaches: lengths that
/// cannot be real, tables that run past the end of the file, and names that point
/// outside the name table.
final class PFS0Tests: XCTestCase {

    private func reader(_ bytes: [UInt8]) -> (UInt64, Int) throws -> [UInt8] {
        { offset, length in
            guard offset <= UInt64(bytes.count) else { return [] }
            let start = Int(offset)
            let end = min(bytes.count, start + length)
            guard end >= start else { return [] }
            return Array(bytes[start..<end])
        }
    }

    // MARK: - The good case

    func testParsesNamesSizesAndOffsets() throws {
        let files: [(name: String, bytes: [UInt8])] = [
            ("main", [0xAA, 0xBB, 0xCC]),
            ("main.npdm", (0..<0x20).map { UInt8($0) })
        ]
        let container = try PFS0.read(reader: reader(SyntheticPackage.makePFS0(files: files)))

        XCTAssertEqual(container.entries.map { $0.name }, ["main", "main.npdm"])
        XCTAssertEqual(container.entries.map { Int($0.size) }, [3, 0x20])
        XCTAssertEqual(container.entries.map { Int($0.offset) }, [0, 3])
        // Both entries sit after the header, the entry table and the name table.
        XCTAssertGreaterThanOrEqual(container.dataOffset, UInt64(0x10))
        XCTAssertEqual(container.entries[0].absoluteOffset, container.dataOffset)
        XCTAssertEqual(container.entries[1].absoluteOffset, container.dataOffset + 3)
    }

    func testSummaryCountsEachKindOfMember() throws {
        let container = try PFS0.read(reader: reader(SyntheticPackage.makePFS0(files: [
            ("a.nca", [0]),
            ("b.nca", [0]),
            ("c.tik", [0]),
            ("d.cert", [0]),
            ("e.xml", [0])
        ])))
        XCTAssertEqual(container.summary, "5 files, 2 NCA, 1 ticket, 1 certificate, 1 other")
    }

    func testEmptyContainerIsAcceptedAsEmpty() throws {
        let container = try PFS0.read(reader: reader(SyntheticPackage.makePFS0(files: [])))
        XCTAssertTrue(container.entries.isEmpty)
    }

    // MARK: - Refusals

    func testNotAContainerIsRejected() {
        let bytes = Array("NOPE".utf8) + [UInt8](repeating: 0, count: 0x40)
        XCTAssertThrowsError(try PFS0.read(reader: reader(bytes))) { error in
            guard case PFS0.Error.notPFS0 = error else {
                return XCTFail("expected notPFS0, got \(error)")
            }
        }
    }

    func testHeaderShorterThanTheStructureIsRejected() {
        XCTAssertThrowsError(try PFS0.read(reader: reader([0x50, 0x46, 0x53]))) { error in
            guard case PFS0.Error.truncated = error else {
                return XCTFail("expected truncated, got \(error)")
            }
        }
    }

    func testEntryCountNoRealContainerCouldHoldIsRejected() {
        var bytes = Array("PFS0".utf8)
        bytes += SyntheticPackage.u32(0xFFFF_FFFF)   // entry count
        bytes += SyntheticPackage.u32(0)            // name table size
        bytes += SyntheticPackage.u32(0)
        XCTAssertThrowsError(try PFS0.read(reader: reader(bytes))) { error in
            guard case PFS0.Error.tooManyEntries = error else {
                return XCTFail("expected tooManyEntries, got \(error)")
            }
        }
    }

    /// A name-table length is used to size an allocation, so a corrupt one must be
    /// refused rather than asked for. 4 GB of it would end the app.
    func testNameTableLargerThanAnyRealContainerIsRejected() {
        var bytes = Array("PFS0".utf8)
        bytes += SyntheticPackage.u32(1)            // entry count
        bytes += SyntheticPackage.u32(0xFFFF_FFFF)  // name table size
        bytes += SyntheticPackage.u32(0)
        XCTAssertThrowsError(try PFS0.read(reader: reader(bytes))) { error in
            guard case PFS0.Error.truncated(let why) = error else {
                return XCTFail("expected truncated, got \(error)")
            }
            XCTAssertTrue(why.contains("name table"), "unexpected message: \(why)")
        }
    }

    func testEntryTableRunningPastTheEndOfTheFileIsRejected() {
        // Claims four entries and a name table, then supplies neither.
        var bytes = Array("PFS0".utf8)
        bytes += SyntheticPackage.u32(4)
        bytes += SyntheticPackage.u32(0x40)
        bytes += SyntheticPackage.u32(0)
        XCTAssertThrowsError(try PFS0.read(reader: reader(bytes))) { error in
            guard case PFS0.Error.truncated = error else {
                return XCTFail("expected truncated, got \(error)")
            }
        }
    }

    func testEntryNamePointingOutsideTheNameTableIsRejected() {
        // One entry, an empty name table, and a name offset that cannot be in it.
        var bytes = Array("PFS0".utf8)
        bytes += SyntheticPackage.u32(1)   // entry count
        bytes += SyntheticPackage.u32(0)   // name table size
        bytes += SyntheticPackage.u32(0)
        bytes += SyntheticPackage.u64(0)   // entry offset
        bytes += SyntheticPackage.u64(0)   // entry size
        bytes += SyntheticPackage.u32(0x100)  // name offset, outside the table
        bytes += SyntheticPackage.u32(0)
        XCTAssertThrowsError(try PFS0.read(reader: reader(bytes))) { error in
            guard case PFS0.Error.truncated(let why) = error else {
                return XCTFail("expected truncated, got \(error)")
            }
            XCTAssertTrue(why.contains("name"), "unexpected message: \(why)")
        }
    }
}
