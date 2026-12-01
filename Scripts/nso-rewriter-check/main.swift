import Foundation
import XCTest

// CI only: pass the actual Swift output to the unmodified vendored parser.
final class LoaderSidecarTests: XCTestCase {
    func testWriteSyntheticSidecars() throws {
        let directory = try XCTUnwrap(ProcessInfo.processInfo.environment["SWITCHFORGE_SYNTHETIC_REWRITE_DIR"])
        let output = URL(fileURLWithPath: directory, isDirectory: true)
        let fixtures: [(String, UInt32)] = [("main", 0x2001), ("sdk", 0x1200_0000)]
        for (name, bss) in fixtures {
            let module = try NSORewriterTests.gateFixture(bss: bss)
            try Data(module.fixups.utf8).write(to: output.appendingPathComponent("\(name).fixups.tsv"))
            try Data(module.gates.utf8).write(to: output.appendingPathComponent("\(name).gates.tsv"))
        }
    }
}
