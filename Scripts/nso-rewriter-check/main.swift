import Foundation
import XCTest

if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--fixtures" {
    let output = URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true)
    for (name, bss): (String, UInt32) in [("main", 0x2001), ("sdk", 0x1200_0000)] {
        let module = try NSORewriterTests.gateFixture(bss: bss)
        try Data(module.fixups.utf8).write(to: output.appendingPathComponent("\(name).fixups.tsv"))
        try Data(module.gates.utf8).write(to: output.appendingPathComponent("\(name).gates.tsv"))
    }
} else {
    XCTMain([testCase([
        ("testDiagnosticOrderingAndDataIsolation", NSORewriterTests.testDiagnosticOrderingAndDataIsolation),
        ("testDiagnosticReportsFullCountAndSamplesWithoutPatching", NSORewriterTests.testDiagnosticReportsFullCountAndSamplesWithoutPatching),
        ("testLegacyKeyPageAlignmentAndEmptyPatch", NSORewriterTests.testLegacyKeyPageAlignmentAndEmptyPatch),
        ("testGatesUseNxNativeReturnPointAndTwoNonLinkingBranches", NSORewriterTests.testGatesUseNxNativeReturnPointAndTwoNonLinkingBranches),
        ("testLargeBSSEmitsCompactFrontPatchAndSignedGateOffsets", NSORewriterTests.testLargeBSSEmitsCompactFrontPatchAndSignedGateOffsets),
        ("testTLSUsesKeySlotsAndNeverUsesPhysicalX18ForGuestValues", NSORewriterTests.testTLSUsesKeySlotsAndNeverUsesPhysicalX18ForGuestValues),
        ("testRejectsUnsupportedGateRegistersAndMalformedLayouts", NSORewriterTests.testRejectsUnsupportedGateRegistersAndMalformedLayouts),
        ("testBranchRangeAndOverflow", NSORewriterTests.testBranchRangeAndOverflow),
        ("testRejectedPatchDoesNotEmitAnOrphanGate", NSORewriterTests.testRejectedPatchDoesNotEmitAnOrphanGate)
    ])])
}
