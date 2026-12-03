import Foundation
import XCTest

final class BuildFailureTests: XCTestCase {
    private func job(_ stages: [BuildStage], status: BuildStatus = .finished) -> BuildJob {
        var result = BuildJob(gameID: UUID(), gameName: "Fixture", titleID: "", stages: stages)
        result.status = status
        return result
    }

    private func stage(_ id: String, _ state: StageState, _ note: String? = nil) -> BuildStage {
        BuildStage(id: id, title: id, detail: "", state: state, note: note)
    }

    func testGeometryFailureHasVisibleReason() {
        let result = job([stage("link", .failed, "Unsupported module geometry"), stage("package", .skipped)])
        XCTAssertEqual(result.conversionFailure, "link: Unsupported module geometry")
    }

    func testHistoricalBaseAppFallbackIsNotFinishedGameEvidence() {
        let result = job([stage("link", .skipped, "No module was embedded"), stage("package", .done)])
        XCTAssertTrue(result.conversionFailure?.contains("No module was embedded") == true)
        XCTAssertTrue(result.conversionFailure?.contains("not a successful game conversion") == true)
    }

    func testMissingPackageIsConversionFailure() {
        XCTAssertNotNil(job([stage("link", .done), stage("package", .skipped)]).conversionFailure)
    }

    func testAnyFailedStageRetainsItsReason() {
        XCTAssertEqual(job([stage("extract", .failed, "Dump mismatch"), stage("link", .skipped)]).conversionFailure,
                       "extract: Dump mismatch")
    }

    func testOptionalShaderSkipDoesNotImplyBaseFallback() {
        XCTAssertNil(job([stage("split", .skipped), stage("link", .done), stage("package", .done)]).conversionFailure)
    }

    func testUnstartedAndRunningStagesAreNotFailures() {
        XCTAssertNil(job([stage("link", .pending), stage("package", .pending)], status: .running).conversionFailure)
        XCTAssertNil(job([stage("link", .running)], status: .running).conversionFailure)
    }

    func testBlockedPrerequisiteRetainsBlockedMeaning() {
        XCTAssertNil(job([stage("keys", .blocked), stage("link", .skipped), stage("package", .skipped)],
                         status: .blocked).conversionFailure)
    }

    func testCancellationDoesNotBecomeFallbackFailure() {
        XCTAssertNil(job([stage("link", .skipped)], status: .cancelled).conversionFailure)
    }
}
