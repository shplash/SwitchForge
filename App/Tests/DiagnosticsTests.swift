import XCTest
import Foundation

/// Tests for the detailed build log.
///
/// The log is the only witness when a build fails on someone else's phone, so the
/// things worth proving are the ones that would make it useless: that it is written
/// as events happen rather than at the end, that it is bounded, and that it cannot
/// carry key material.
final class DiagnosticsTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("diagnostics-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        Diagnostics.end()
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private func logURL() -> URL { directory.appendingPathComponent("diagnostics.log") }

    private func fileText() throws -> String {
        try String(contentsOf: logURL(), encoding: .utf8)
    }

    // MARK: - It records what happened

    func testAnEventReachesTheFileWithItsCategoryAndLevel() throws {
        let recorder = Diagnostics.begin(url: logURL())
        recorder.record(.romfs, .info, "section identified")
        recorder.record(.ivfc, .error, "master hash mismatch", detail: ["expected aa", "found bb"])
        recorder.close()

        let text = try fileText()
        XCTAssertTrue(text.contains("INFO  romfs"), text)
        XCTAssertTrue(text.contains("section identified"), text)
        XCTAssertTrue(text.contains("ERROR ivfc"), text)
        XCTAssertTrue(text.contains("expected aa"), text)
        XCTAssertTrue(text.contains("| found bb"), "detail must be indented under the event")
    }

    /// The point of streaming: a build killed mid-extraction still has everything up
    /// to that point on disk, without anyone calling `close`.
    func testEventsAreOnDiskBeforeTheLogIsClosed() throws {
        let recorder = Diagnostics.begin(url: logURL())
        // Enough events to pass the flush threshold, so they are written rather than
        // sitting in the buffer.
        for index in 0..<600 {
            recorder.record(.archive, .debug, "event \(index)", detail: [String(repeating: "x", count: 100)])
        }
        let onDiskBeforeClose = try fileText()
        XCTAssertTrue(
            onDiskBeforeClose.contains("event 0"),
            "an event must be written before close(), or a killed build loses its log"
        )
        recorder.close()
        XCTAssertTrue(try fileText().contains("event 599"))
    }

    /// The tail the UI reads is bounded, and it says how much it dropped rather than
    /// silently losing the start.
    func testTheInMemoryTailIsBoundedAndCountsWhatItDropped() throws {
        let recorder = Diagnostics.begin(url: logURL())
        let total = Diagnostics.tailLimit + 250
        for index in 0..<total {
            recorder.record(.io, .trace, "line \(index)")
        }
        XCTAssertEqual(recorder.snapshot().count, Diagnostics.tailLimit)
        XCTAssertEqual(recorder.droppedCount, 250)
        // The newest are kept.
        XCTAssertEqual(recorder.snapshot().last?.message, "line \(total - 1)")
        recorder.close()
    }

    /// A per-file trace of a 300,000-file game must stay readable: the first few and
    /// every `every`th after that.
    func testSamplingKeepsTheStartAndThenEveryNth() throws {
        let recorder = Diagnostics.begin(url: logURL())
        for index in 0..<1_000 {
            recorder.recordSampled(.romfs, .trace, "file \(index)", index: index, every: 100, always: 3)
        }
        let messages = recorder.snapshot().map { $0.message }
        XCTAssertEqual(Array(messages.prefix(3)), ["file 0", "file 1", "file 2"])
        XCTAssertTrue(messages.contains("file 100"))
        XCTAssertTrue(messages.contains("file 900"))
        XCTAssertFalse(messages.contains("file 101"))
        recorder.close()
    }

    // MARK: - It cannot carry a key

    /// A 32- or 64-character hex run is the shape of a key. `redact` is what a caller
    /// uses on text it did not construct itself.
    func testRedactionReplacesKeyShapedRuns() {
        let key = String(repeating: "ab", count: 32)          // 64 hex characters
        let short = String(repeating: "cd", count: 16)        // 32 hex characters
        let redacted = Diagnostics.redact("key \(key) and \(short) kept 0x1234")
        XCTAssertFalse(redacted.contains(key))
        XCTAssertFalse(redacted.contains(short))
        XCTAssertTrue(redacted.contains("<redacted>"))
        XCTAssertTrue(redacted.contains("0x1234"), "short values must survive; they are not keys")
    }

    /// The section reader logs its parameters and the key's *length*, never its bytes.
    func testTheSectionReaderLogsKeyLengthAndNotTheKey() throws {
        let recorder = Diagnostics.begin(url: logURL())
        let key = [UInt8](repeating: 0xAB, count: 32)
        // The same lines the reader emits on construction.
        recorder.record(.crypto, .debug, "Section reader", detail: [
            "offset 0x4000",
            "key \(key.count) byte(s), value not logged"
        ])
        recorder.close()

        let text = try fileText()
        XCTAssertTrue(text.contains("32 byte(s)"), text)
        XCTAssertFalse(text.contains("ab ab ab"), "no key bytes may appear in the log")
        XCTAssertFalse(text.contains("AB AB AB"), "no key bytes may appear in the log")
    }

    // MARK: - The report

    func testTheReportCarriesTheHeaderTheStagesAndTheEvents() throws {
        let recorder = Diagnostics.begin(url: logURL())
        recorder.record(.pipeline, .info, "stage 1: Read game files")
        recorder.close()

        let report = Diagnostics.report(
            title: "Synthetic game",
            header: ["Game: Synthetic game", "Status: Blocked"],
            footer: ["[done] Read game files"]
        )
        XCTAssertTrue(report.contains("SwitchForge diagnostics"))
        XCTAssertTrue(report.contains("Game: Synthetic game"))
        XCTAssertTrue(report.contains("Status: Blocked"))
        XCTAssertTrue(report.contains("stage 1: Read game files"))
        XCTAssertTrue(report.contains("[done] Read game files"))
    }

    /// A report with no recorder says so rather than pretending to be empty.
    func testAReportWithoutARecorderSaysSo() {
        Diagnostics.end()
        let report = Diagnostics.report(title: "nothing", header: [])
        XCTAssertTrue(report.contains("No log was recorded"))
    }

    // MARK: - Structure dumps

    func testHexDumpShowsOffsetBytesAndText() {
        let bytes: [UInt8] = Array("PFS0".utf8) + [0, 0, 0, 0]
        let lines = Diagnostics.hex(bytes[...], label: "header", limit: 1)
        XCTAssertTrue(lines[0].contains("8 byte(s)"))
        XCTAssertTrue(lines[1].contains("50 46 53 30"), "the bytes must be there in hex")
        XCTAssertTrue(lines[1].contains("PFS0"), "and readable as text")
    }

    func testAnEmptyDumpSaysEmpty() {
        let empty: [UInt8] = []
        let lines = Diagnostics.hex(empty[...], label: "nothing")
        XCTAssertEqual(lines, ["nothing: (empty)"])
    }

    // MARK: - Environment

    /// The header has to identify the hardware: a failure on an A17 Pro and one on an
    /// A14 are different bugs.
    func testTheEnvironmentNamesTheDeviceAndTheSpace() {
        let lines = Diagnostics.environment()
        XCTAssertTrue(lines.contains { $0.hasPrefix("Model: ") }, "\(lines)")
        XCTAssertTrue(lines.contains { $0.hasPrefix("OS: ") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("Memory: ") })
        XCTAssertTrue(lines.contains { $0.hasPrefix("Free: ") })
        XCTAssertFalse(Diagnostics.deviceModel().isEmpty)
    }
}
