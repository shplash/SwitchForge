import Foundation
import XCTest

final class LoaderSidecarTests: XCTestCase {
    // Initialized data stops inside a VM page. Large BSS changes only the guest
    // addresses; the front-patch file remains four pages. MOD0 also describes a
    // null symbol and one real RELA so the vendored loader can read/relocate it.
    private func fixture(bss: UInt32) -> NSO.Module {
        let sizes: [UInt32] = [0x18, 0x4000, 0x123]
        let segments = NSO.segmentNames.enumerated().map { index, name in
            NSO.Segment(name: name, fileOffset: 0, memoryOffset: UInt32(index * 0x4000),
                        size: sizes[index], storedSize: sizes[index], compressed: false, hashed: false)
        }
        var image = [UInt8](repeating: 0, count: 0x8123)
        func word(_ at: Int, _ value: UInt32) { NSORewriter.writeU32(&image, at, value) }
        word(0, 0x1400_0002) // b +8; followed by the MOD0 pointer
        word(4, 0x4000)
        word(8, 0xD400_0801) // svc #64
        word(12, 0xD53B_E034) // mrs x20, cntpct_el0
        word(16, 0xD53B_E052) // mrs x18, cntvct_el0
        word(20, 0xD65F_03C0) // ret (never executed)
        word(0x4000, 0x3044_4F4D)
        word(0x4004, 0x100)
        word(0x4008, 0x4123)
        word(0x400C, 0x4123 + bss)
        word(0x4010, 0x1000)
        word(0x4014, 0x1014)
        image.replaceSubrange(0x5000..<0x5004, with: [1, 0x1B, 3, 0x3B])
        word(0x5004, 0x1FC)
        word(0x5008, 1)
        word(0x500C, UInt32(bitPattern: 8 - 0x5000))
        word(0x5010, 0x240)
        word(0x5200, 16)
        image.replaceSubrange(0x5208..<0x5211, with: [1, 0x7A, 0x52, 0, 4, 0x78, 0x1E, 1, 0x1B])
        word(0x5240, 16)
        word(0x5244, 0x44)
        word(0x5248, UInt32(bitPattern: 8 - 0x5248))
        word(0x524C, 16)
        let dynamic: [(UInt32, UInt32)] = [(6, 0x4200), (5, 0x4218), (7, 0x4220), (8, 24), (9, 24)]
        for (index, pair) in dynamic.enumerated() {
            word(0x4100 + index * 16, pair.0)
            word(0x4108 + index * 16, pair.1)
        }
        word(0x4220, 0x8000) // r_offset
        word(0x4228, 1027)   // R_AARCH64_RELATIVE (symbol 0)
        word(0x4230, 0x8100) // r_addend
        image[0x8100] = 0xA5
        image[0x8122] = 0x5A
        return NSO.Module(header: NSO.Header(flags: 0, segments: segments, bssSize: bss,
                                            moduleID: Array(repeating: 0x11, count: 0x20)),
                          image: image, decompressed: [], hashesVerified: [])
    }

    private func makeInput(in directory: URL) throws {
        let exefs = directory.appendingPathComponent("extract/ExeFS", isDirectory: true)
        try FileManager.default.createDirectory(at: exefs, withIntermediateDirectories: true)
        for name in ["main", "sdk", "main.npdm"] {
            try Data().write(to: exefs.appendingPathComponent(name))
        }
    }

    func testStageSyntheticModulesForSignedFixture() throws {
        let directory = try XCTUnwrap(ProcessInfo.processInfo.environment["SWITCHFORGE_SYNTHETIC_REWRITE_DIR"])
        let build = URL(fileURLWithPath: directory, isDirectory: true)
        try makeInput(in: build)
        let modules = try NSORewriteArtifacts.stage(in: build, isCancelled: { false }) { url in
            fixture(bss: url.lastPathComponent == "main" ? 0x7000 : 0x1200_0000)
        }
        XCTAssertEqual(modules.map(\.name), ["main", "sdk"])
        XCTAssertEqual(modules.map(\.frontPatch), [false, true])
        XCTAssertEqual(modules.map(\.storedBytes), [0x24000, 0x10000])
        XCTAssertEqual(modules.map(\.gateCount), [3, 3])
        XCTAssertEqual(modules.map(\.outstandingSites), [0, 0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: build.appendingPathComponent("rewrite").path))
    }

    func testCancellationDuringStageDoesNotPublishPartialSet() throws {
        let fm = FileManager.default
        let build = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: build) }
        try makeInput(in: build)
        var cancelled = false
        XCTAssertThrowsError(try NSORewriteArtifacts.stage(in: build, isCancelled: { cancelled }) { url in
            cancelled = url.lastPathComponent == "sdk"
            return fixture(bss: 0x7000)
        }) { error in
            XCTAssertTrue(error is CancellationError)
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: build.path), ["extract"])
    }
}
