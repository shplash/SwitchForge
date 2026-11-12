import Foundation
import Darwin

/// Checks, on the device, whether the executable this app is running was rewritten
/// with a section appended to it — and whether `getsectiondata` returns that
/// section's bytes.
///
/// This is the device half of the experiment `docs/executable-generation.md`
/// describes. It answers two questions that no amount of parsing on a Mac can:
///
/// 1. does iOS accept a bundle whose executable's load commands were written after
///    linking, and launch it?
/// 2. does `getsectiondata` find a section that a patcher added?
///
/// CI produces a second IPA, `SwitchForge-machotest.ipa`, by running `MachOWriter`
/// over this app's own executable and adding `__DMPOCT,__dmpocx0` with the marker
/// `SWFORGE` in it. The ordinary IPA has no such section, and this reports that
/// plainly rather than treating it as a failure.
///
/// Nothing here executes the section's bytes. The marker is text, not machine code.
enum MachOSelfTest {

    /// The bytes CI writes into the section, and the names it writes it under.
    static let marker = Array("SWFORGE".utf8)
    static let segmentName = "__DMPOCT"
    static let sectionName = "__dmpocx0"

    struct Report {
        var sectionInFile: Bool
        var sectionInMemory: Bool
        /// True only when both copies exist and both hold the marker exactly.
        var markerMatches: Bool
        var fileOffset: UInt64?
        var memoryAddress: UInt64?
        var declaredSize: UInt64?
        var fileBytes: [UInt8]?
        var memoryBytes: [UInt8]?
        var note: String

        var isRewritten: Bool { sectionInFile || sectionInMemory }
    }

    /// Reads the running executable and asks the runtime for the same section.
    ///
    /// Everything is bounded: only the header and load commands are read from the
    /// file, and only the marker's own length is read from the section itself.
    static func run() -> Report {
        var report = Report(
            sectionInFile: false,
            sectionInMemory: false,
            markerMatches: false,
            fileOffset: nil,
            memoryAddress: nil,
            declaredSize: nil,
            fileBytes: nil,
            memoryBytes: nil,
            note: ""
        )

        guard let executable = Bundle.main.executableURL else {
            report.note = "The bundle has no executable URL, so there is nothing to inspect."
            return report
        }

        // 1. The file on disk: the section record and the bytes it points at.
        do {
            let handle = try FileHandle(forReadingFrom: executable)
            defer { try? handle.close() }
            let fileLength = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
            let header = try handle.read(upToCount: 0x2_0000) ?? Data()

            let image = try MachO.parse([UInt8](header), fileLength: fileLength)
            if let section = image.section(segmentName, sectionName) {
                report.sectionInFile = true
                report.fileOffset = section.offset
                report.declaredSize = section.size
                try handle.seek(toOffset: section.offset)
                let bytes = try handle.read(upToCount: marker.count) ?? Data()
                report.fileBytes = [UInt8](bytes)
            }
        } catch {
            report.note = "The executable on disk could not be read: \(error.localizedDescription)"
        }

        // 2. The image the process is running, through the same call upstream's
        //    loader.c makes. A section that only exists in the file would not be
        //    mapped, and a section that is mapped is what the game's code needs.
        if let handle = dlopen(nil, RTLD_NOW) {
            // The handle is the main program's own image, so it is deliberately not
            // closed: it is not a library this process loaded.
            if let symbol = dlsym(handle, "getsectiondata"),
               let headerSymbol = dlsym(handle, "_dyld_get_image_header") {
                let getSectionData = unsafeBitCast(
                    symbol,
                    to: (@convention(c) (
                        UnsafeRawPointer, UnsafePointer<CChar>, UnsafePointer<CChar>,
                        UnsafeMutablePointer<UInt>
                    ) -> UnsafeMutablePointer<UInt8>?).self
                )
                let getImageHeader = unsafeBitCast(
                    headerSymbol, to: (@convention(c) (UInt32) -> UnsafeRawPointer?).self
                )

                if let header = getImageHeader(0) {
                    var size: UInt = 0
                    let pointer = segmentName.withCString { segment in
                        sectionName.withCString { section in
                            getSectionData(header, segment, section, &size)
                        }
                    }
                    if let pointer {
                        report.sectionInMemory = true
                        report.memoryAddress = UInt64(UInt(bitPattern: UnsafeRawPointer(pointer)))
                        report.declaredSize = UInt64(size)
                        let count = min(Int(size), marker.count)
                        if count > 0 {
                            report.memoryBytes = Array(
                                UnsafeRawBufferPointer(start: UnsafeRawPointer(pointer), count: count)
                            )
                        }
                    }
                } else {
                    report.note += " dyld returned no image header for index 0."
                }
            } else {
                report.note += " getsectiondata is not available in this process."
            }
        }

        report.markerMatches = report.fileBytes == marker && report.memoryBytes == marker

        if !report.isRewritten {
            report.note += " This build's executable has no \(segmentName),\(sectionName) section. "
                + "That is expected for the ordinary IPA: the rewrite is only applied to "
                + "the separate machotest build."
        } else if report.markerMatches {
            report.note += " The rewritten executable launched and getsectiondata returned the "
                + "exact bytes the patcher wrote."
        } else if report.sectionInMemory {
            report.note += " The section is mapped but its bytes are not the marker, which means "
                + "the file and the loaded image disagree."
        } else {
            report.note += " The section is in the file but not in the loaded image."
        }
        return report
    }
}
