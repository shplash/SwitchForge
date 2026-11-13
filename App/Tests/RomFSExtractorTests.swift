import XCTest
import CryptoKit
import Foundation

/// Tests for `RomFSExtractor`: the whole path from an NSP file to a published,
/// manifest-checked folder.
///
/// These are the guarantees the app's honesty rests on, so each one is tested
/// against the real code path rather than a stand-in:
///
/// - nothing is published until every file has been written and read back;
/// - a run that stops part-way publishes nothing and keeps what it wrote;
/// - a later run of the same source reuses those files and finishes;
/// - a failed run leaves the previous successful extraction untouched;
/// - a manifest that no longer describes its files is refused.
///
/// The package is synthetic (`SyntheticRomFS.buildNSP`), built from the same
/// primitives the reader decrypts with. No game dump and no real key is involved.
final class RomFSExtractorTests: XCTestCase {

    private var directory: URL!

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("SwitchForgeRomFSExtract-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    // MARK: - Helpers

    private struct Prepared {
        var url: URL
        var scan: PackageScan
        var member: PackageScan.Member
        var header: NCAHeader
        var keys: KeySet
        var built: SyntheticRomFS.NCABuilt
    }

    /// Writes the synthetic NSP and reads it back through the real scanner, so the
    /// extractor is handed exactly what the pipeline hands it.
    private func prepare(name: String = "game.nsp") throws -> Prepared {
        let built = try SyntheticRomFS.buildNSP()
        let url = directory.appendingPathComponent(name)
        try Data(built.nsp).write(to: url)

        let keys = try KeySet.parse(built.keyText)
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA, "the fixture's NCA should be found as a Program NCA")
        let header = try XCTUnwrap(member.header, "the fixture's NCA header should decrypt")

        return Prepared(url: url, scan: scan, member: member, header: header, keys: keys, built: built)
    }

    private func output() -> URL {
        directory.appendingPathComponent("Builds/extract/RomFS", isDirectory: true)
    }

    private func run(_ prepared: Prepared, isCancelled: @escaping () -> Bool = { false }) throws
        -> RomFSExtractor.Result
    {
        try RomFSExtractor.extract(
            package: prepared.url,
            scan: prepared.scan,
            member: prepared.member,
            header: prepared.header,
            keys: prepared.keys,
            output: output(),
            isCancelled: isCancelled
        )
    }

    /// What the fixture's two files are, so a test can compare bytes rather than
    /// only hashes.
    private var expectedFiles: [(path: String, bytes: [UInt8])] {
        SyntheticRomFS.walk(files: SyntheticRomFS.defaultFiles).files
    }

    // MARK: - A complete extraction

    func testExtractionWritesEveryFileAndAManifest() throws {
        let prepared = try prepare()
        let result = try run(prepared)

        XCTAssertFalse(result.alreadyComplete)
        XCTAssertEqual(result.extractedFiles, 2)
        XCTAssertEqual(result.reusedFiles, 0)
        XCTAssertEqual(result.sectionIndex, 0)
        XCTAssertEqual(result.cipher, "AES-XTS")
        XCTAssertEqual(result.files.count, 2)
        XCTAssertEqual(result.totalBytes, 8)

        let root = output().appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
        for file in expectedFiles {
            let url = root.appendingPathComponent(file.path)
            XCTAssertEqual(try Data(contentsOf: url).map { $0 }, file.bytes, file.path)
        }

        // The manifest exists, describes both files, and covers itself.
        let manifest = try RomFSExtractor.loadManifest(at: output())
        XCTAssertEqual(manifest.files.count, 2)
        XCTAssertEqual(manifest.totalBytes, 8)
        XCTAssertEqual(manifest.format, RomFSExtractor.manifestFormat)
        XCTAssertEqual(manifest.sectionIndex, 0)
        XCTAssertEqual(result.manifestPath, RomFSExtractor.manifestURL(for: output()).path)

        // A published extraction re-checks clean against its own manifest.
        XCTAssertNoThrow(try RomFSExtractor.verifyPublished(manifest: manifest, at: output()))

        // The staging folder is gone: it became the published one.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: RomFSExtractor.stagingFolder(for: output()).path),
            "the staging folder should have been moved into place"
        )
    }

    /// The manifest must not contain key material, only a label naming the
    /// derivation that worked.
    /// Two metadata entries that resolve to the same path would silently overwrite
    /// each other, and the manifest would then describe a file the user does not
    /// have. The image is damaged, so it is refused before anything is published.
    func testTwoEntriesWithTheSamePathPublishNothing() throws {
        let built = try SyntheticRomFS.buildNSP(files: [
            ("a.txt", Array("FIRST".utf8)),
            ("a.txt", Array("SECOND".utf8))
        ])
        let url = directory.appendingPathComponent("duplicate.nsp")
        try Data(built.nsp).write(to: url)
        let keys = try KeySet.parse(built.keyText)
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)

        XCTAssertThrowsError(try RomFSExtractor.extract(
            package: url, scan: scan, member: member, header: header,
            keys: keys, output: output()
        )) { error in
            guard case RomFSExtractor.Error.duplicatePath(let path) = error else {
                return XCTFail("expected duplicatePath, got \(error)")
            }
            XCTAssertEqual(path, "a.txt")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: output().path),
            "an image that lists a path twice must publish nothing"
        )
    }

    /// iOS keeps this folder on a case-insensitive volume, so two names that differ
    /// only in case are one file there. Refusing says why; writing both would fail
    /// read-back later with a hash mismatch that names neither cause.
    func testTwoPathsDifferingOnlyInCasePublishNothing() throws {
        let built = try SyntheticRomFS.buildNSP(files: [
            ("A.txt", Array("UPPER".utf8)),
            ("a.txt", Array("lower".utf8))
        ])
        let url = directory.appendingPathComponent("case.nsp")
        try Data(built.nsp).write(to: url)
        let keys = try KeySet.parse(built.keyText)
        let scan = try PackageScanner.scan(url: url, keys: keys)
        let member = try XCTUnwrap(scan.programNCA)
        let header = try XCTUnwrap(member.header)

        XCTAssertThrowsError(try RomFSExtractor.extract(
            package: url, scan: scan, member: member, header: header,
            keys: keys, output: output()
        )) { error in
            guard case RomFSExtractor.Error.caseCollision(let first, let second) = error else {
                return XCTFail("expected caseCollision, got \(error)")
            }
            XCTAssertEqual([first, second].sorted(), ["A.txt", "a.txt"])
        }
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: output().path),
            "an image with two names differing only in case must publish nothing"
        )
    }

    func testTheManifestCarriesAKeyLabelAndNoKeyValue() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        let text = try String(contentsOf: RomFSExtractor.manifestURL(for: output()), encoding: .utf8)
        // Neither the key area key nor the section key may appear in any form.
        XCTAssertFalse(text.contains(SyntheticPackage.hex(SyntheticRomFS.areaKey)))
        XCTAssertFalse(text.contains(SyntheticPackage.hex(SyntheticRomFS.sectionKey)))
        XCTAssertFalse(text.contains(SyntheticPackage.hex(SyntheticRomFS.headerKey)))
        // What it does carry is a name.
        XCTAssertTrue(text.contains("key_area_key_application_00"))
    }

    // MARK: - Re-running

    func testASecondRunReportsTheExtractionIsAlreadyComplete() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        let second = try run(prepared)
        XCTAssertTrue(second.alreadyComplete)
        XCTAssertEqual(second.extractedFiles, 0)
        XCTAssertEqual(second.reusedFiles, 2)
        XCTAssertEqual(second.files.count, 2)
        XCTAssertTrue(second.steps.contains { $0.title == "Already extracted" })
    }

    /// A published extraction whose files were changed on disk must not be
    /// reported as complete: the manifest no longer describes them.
    func testAChangedFileMakesTheExtractionGetRewritten() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        let victim = output()
            .appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
            .appendingPathComponent("a.txt")
        try Data([0x00]).write(to: victim)

        let second = try run(prepared)
        XCTAssertFalse(second.alreadyComplete, "a modified file must not count as a finished extraction")
        XCTAssertEqual(second.extractedFiles, 2)
        let expected = try XCTUnwrap(expectedFiles.first { $0.path == "a.txt" }).bytes
        XCTAssertEqual(
            try Data(contentsOf: victim).map { $0 },
            expected,
            "the file should have been rewritten from the game"
        )
    }

    // MARK: - Stopping and resuming

    func testCancellationPublishesNothing() throws {
        let prepared = try prepare()
        var asked = 0
        XCTAssertThrowsError(try run(prepared, isCancelled: { asked += 1; return true })) { error in
            guard case RomFSExtractor.Error.cancelled = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
        }
        XCTAssertGreaterThan(asked, 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: output().path),
            "a cancelled run must not publish an output folder"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: RomFSExtractor.manifestURL(for: output()).path),
            "a cancelled run must not leave a manifest that could be read as success"
        )
    }

    /// **A stop during IVFC verification, kept separate from the resume test.**
    ///
    /// The full walk hashes the whole section a block at a time, which on a real game is
    /// minutes, so it is the phase where a stop most needs to be seen. This asserts the
    /// three things that phase must do, and nothing about files:
    ///
    /// - it throws `cancelled` rather than reporting a wrong key or damaged content;
    /// - it reports `(0, 0)`, meaning "stopped before any file was written", because that
    ///   is the truth at this point;
    /// - it publishes nothing and leaves no manifest.
    ///
    /// The stop is raised once the section has been identified but before the file list
    /// exists, which is only reachable inside verification: nothing has been staged, so a
    /// test that watched the staging folder could never fire here. That is why this test
    /// counts verification's own questions instead, and why it does not share its
    /// fixture or its assertions with the resume test below.
    func testAStopDuringIVFCVerificationPublishesNothingAndSaysSo() throws {
        let prepared = try prepare()

        // The fixture's RomFS section verifies in a few blocks; every question asked
        // after the first belongs to the block loop, because the pre-read check and the
        // per-file checks are the only other places that ask, and no file is written
        // before the walk completes.
        var asked = 0
        XCTAssertThrowsError(try run(prepared, isCancelled: {
            asked += 1
            return asked > 1
        })) { error in
            guard case RomFSExtractor.Error.cancelled(let done, let total) = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
            XCTAssertEqual(done, 0, "no file can have been written during verification")
            XCTAssertEqual(total, 0, "the file list is not known yet, so it reports (0, 0)")
        }

        XCTAssertGreaterThan(asked, 1, "verification must have asked at least once")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: output().path),
            "a stop during verification must not publish an output folder"
        )
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: RomFSExtractor.manifestURL(for: output()).path),
            "a stop during verification must not leave a manifest"
        )
        // Nothing was written, so there is no staging folder to resume from either. The
        // extractor creates it only after the chain has passed.
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: RomFSExtractor.stagingFolder(for: output()).path),
            "a stop during verification must not leave a staging folder, because none was made"
        )
    }

    /// A run that stops after one file keeps that file, and the next run of the
    /// same source finishes the job without re-reading the game for it.
    ///
    /// The stop is keyed on what is actually staged, not on a call count. Cancellation
    /// is now asked between IVFC blocks as well as between files — the full walk hashes
    /// the whole section, which on a real game is minutes — so a counter would cancel
    /// during verification, before any file existed, and this test would then be about
    /// a different thing than its name says.
    func testAResumedRunReusesWhatWasAlreadyWritten() throws {
        let prepared = try prepare()

        let staging = RomFSExtractor.stagingFolder(for: output())
        let stagedFiles = staging.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)

        XCTAssertThrowsError(try run(prepared, isCancelled: {
            let staged = (try? FileManager.default.contentsOfDirectory(atPath: stagedFiles.path)) ?? []
            return !staged.isEmpty
        })) { error in
            guard case RomFSExtractor.Error.cancelled = error else {
                return XCTFail("expected cancelled, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))

        // The staging folder survived with a checkpoint.
        let checkpoint = RomFSExtractor.stagingFolder(for: output())
            .appendingPathComponent(RomFSExtractor.checkpointName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: checkpoint.path))

        let second = try run(prepared)
        XCTAssertFalse(second.alreadyComplete)
        XCTAssertEqual(second.reusedFiles, 1, "the file the first run wrote should be reused")
        XCTAssertEqual(second.extractedFiles, 1)
        XCTAssertEqual(second.files.count, 2)
        XCTAssertTrue(second.steps.contains { $0.title == "Resuming" })

        let root = output().appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
        for file in expectedFiles {
            XCTAssertEqual(
                try Data(contentsOf: root.appendingPathComponent(file.path)).map { $0 },
                file.bytes,
                file.path
            )
        }
    }

    /// A staging folder left by a different source must be cleared rather than
    /// mixed into this one: the files would come from neither extraction.
    func testAStagingFolderFromAnotherSourceIsDiscarded() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        // Simulate an older run: move the published folder aside and write a
        // checkpoint naming a different identity.
        let staging = RomFSExtractor.stagingFolder(for: output())
        try FileManager.default.createDirectory(
            at: staging.appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true),
            withIntermediateDirectories: true
        )
        let stray = staging
            .appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
            .appendingPathComponent("stray.txt")
        try Data([0xEE]).write(to: stray)
        let other = RomFSExtractor.Checkpoint(format: RomFSExtractor.manifestFormat, identity: "other", files: [])
        let encoded = try JSONEncoder().encode(other)
        try encoded.write(to: staging.appendingPathComponent(RomFSExtractor.checkpointName))

        // Remove the published manifest so this run has to extract again.
        try FileManager.default.removeItem(at: RomFSExtractor.manifestURL(for: output()))

        let second = try run(prepared)
        XCTAssertTrue(
            second.steps.contains { $0.title == "Staging discarded" },
            "a checkpoint for another identity must be discarded, not resumed from"
        )
        XCTAssertEqual(second.extractedFiles, 2)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: stray.path),
            "the stray staged file must not survive into the new extraction"
        )
    }

    // MARK: - Failure

    /// A run that fails must leave the previous successful extraction exactly as
    /// it was. This is what makes "the folder has a manifest" mean something.
    func testAFailedRunLeavesThePreviousExtractionIntact() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        let before = try RomFSExtractor.loadManifest(at: output())
        let victim = output()
            .appendingPathComponent(RomFSExtractor.filesFolderName, isDirectory: true)
            .appendingPathComponent("a.txt")
        let beforeBytes = try Data(contentsOf: victim).map { $0 }

        // Damage a byte inside level 0's data. Level 0 is what the master hash
        // covers, so this is caught by the cheap gate that also rejects a wrong key,
        // and the run ends with every candidate exhausted. Nothing may be published
        // over the good copy. (Damage deeper in the chain is a different path —
        // `IVFC.Error.levelMismatch` out of the full verify — and is covered by
        // `RomFSTests.testDamageInAMiddleLevelNamesThatLevel`.)
        var bytes = [UInt8](try Data(contentsOf: prepared.url))
        let at = Int(prepared.member.absoluteOffset) + 0xC00 + 0x10
        XCTAssertLessThan(at, bytes.count)
        bytes[at] ^= 0xFF
        try Data(bytes).write(to: prepared.url)

        let rescan = try PackageScanner.scan(url: prepared.url, keys: prepared.keys)
        let member = try XCTUnwrap(rescan.programNCA)
        let header = try XCTUnwrap(member.header)

        XCTAssertThrowsError(try RomFSExtractor.extract(
            package: prepared.url,
            scan: rescan,
            member: member,
            header: header,
            keys: prepared.keys,
            output: output()
        )) { error in
            // Which level fails depends on which byte was hit; what matters is that
            // the chain refused the section rather than writing anything.
            guard case RomFSExtractor.Error.noCandidateVerified = error else {
                return XCTFail("expected noCandidateVerified, got \(error)")
            }
        }

        let after = try RomFSExtractor.loadManifest(at: output())
        XCTAssertEqual(after.digest, before.digest, "the published manifest must be untouched")
        XCTAssertEqual(try Data(contentsOf: victim).map { $0 }, beforeBytes)
        XCTAssertNoThrow(try RomFSExtractor.verifyPublished(manifest: after, at: output()))
    }

    /// A key that opens the header but not the section is reported as a failed
    /// decryption, not as a damaged game.
    func testAWrongSectionKeyPublishesNothing() throws {
        let prepared = try prepare()
        let wrong = try KeySet.parse(
            "header_key = \(SyntheticPackage.hex(SyntheticRomFS.headerKey))\n"
                + "key_area_key_application_00 = \(SyntheticPackage.hex([UInt8](repeating: 0x77, count: 16)))\n"
        )

        XCTAssertThrowsError(try RomFSExtractor.extract(
            package: prepared.url,
            scan: prepared.scan,
            member: prepared.member,
            header: prepared.header,
            keys: wrong,
            output: output()
        )) { error in
            guard case RomFSExtractor.Error.noCandidateVerified = error else {
                return XCTFail("expected noCandidateVerified, got \(error)")
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: output().path))
    }

    /// A manifest edited on disk must be refused, because it no longer covers its
    /// own contents.
    func testAnEditedManifestIsRefused() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        var manifest = try RomFSExtractor.loadManifest(at: output())
        XCTAssertFalse(manifest.files.isEmpty)
        manifest.files[0].sha256 = String(repeating: "0", count: 64)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: RomFSExtractor.manifestURL(for: output()))

        XCTAssertThrowsError(try RomFSExtractor.loadManifest(at: output())) { error in
            guard case RomFSExtractor.Error.manifestInvalid = error else {
                return XCTFail("expected manifestInvalid, got \(error)")
            }
        }
    }

    /// A manifest claiming a format this build does not write is refused rather
    /// than read with the wrong rules.
    func testAManifestOfAnotherFormatIsRefused() throws {
        let prepared = try prepare()
        _ = try run(prepared)

        var manifest = try RomFSExtractor.loadManifest(at: output())
        manifest.format = RomFSExtractor.manifestFormat + 1
        manifest.digest = RomFSExtractor.digest(of: manifest)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(manifest).write(to: RomFSExtractor.manifestURL(for: output()))

        XCTAssertThrowsError(try RomFSExtractor.loadManifest(at: output()))
    }

    // MARK: - Hashing without loading a file

    /// Read-back hashing must be correct for a file larger than one chunk, and
    /// must agree with hashing the whole thing at once.
    func testHashFileStreamsAFileLargerThanOneChunk() throws {
        let size = RomFSExtractor.chunkSize * 3 + 1234
        var bytes = [UInt8](repeating: 0, count: size)
        for i in 0..<size { bytes[i] = UInt8(truncatingIfNeeded: i &* 31 &+ 7) }
        let url = directory.appendingPathComponent("large.bin")
        try Data(bytes).write(to: url)

        let streamed = try RomFSExtractor.hashFile(at: url)
        let whole = SHA256.hash(data: Data(bytes)).map { String(format: "%02x", $0) }.joined()

        XCTAssertEqual(streamed.bytes, size)
        XCTAssertEqual(streamed.sha256, whole)
    }

    /// A file whose bytes are wrong must produce a different hash, so the check
    /// above cannot be passing for the wrong reason.
    func testHashFileNoticesAChangedByte() throws {
        let bytes = [UInt8](repeating: 0x41, count: 4096)
        let url = directory.appendingPathComponent("changed.bin")
        try Data(bytes).write(to: url)
        let first = try RomFSExtractor.hashFile(at: url)

        var changed = bytes
        changed[changed.count - 1] ^= 0x01
        try Data(changed).write(to: url)
        let second = try RomFSExtractor.hashFile(at: url)

        XCTAssertEqual(first.bytes, second.bytes)
        XCTAssertNotEqual(first.sha256, second.sha256)
    }

    // MARK: - The source identity

    /// The identity is what makes a checkpoint safe to reuse, so it has to change
    /// with everything that changes the output — and must never contain a key.
    func testTheSourceIdentityNamesTheKeyWithoutCarryingIt() throws {
        let prepared = try prepare()
        let section = try XCTUnwrap(prepared.header.enabledSections.first)

        func identity(_ label: String, romfsOffset: UInt64) -> String {
            RomFSExtractor.sourceIdentity(
                package: prepared.url,
                packageSize: prepared.scan.members.reduce(0) { $0 + $1.size },
                member: prepared.member,
                header: prepared.header,
                section: section,
                keyLabel: label,
                romfsOffset: romfsOffset,
                imageLength: 0x100
            )
        }

        let base = identity("key_area_key_application_00, CTR entry 2", romfsOffset: 0xA0)
        XCTAssertEqual(base.count, 64, "the identity is a SHA-256 in hex")
        XCTAssertNotEqual(base, identity("the ticket's title key", romfsOffset: 0xA0))
        XCTAssertNotEqual(base, identity("key_area_key_application_00, CTR entry 2", romfsOffset: 0xC0))
        // It is a digest: no key value, and no readable copy of the label either.
        XCTAssertFalse(base.contains(SyntheticPackage.hex(SyntheticRomFS.sectionKey)))
        XCTAssertFalse(base.contains("key_area_key"))
    }
}
