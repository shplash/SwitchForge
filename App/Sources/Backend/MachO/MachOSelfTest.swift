import Foundation
import Darwin

/// Checks, on the device, whether the executable this app is running was rewritten —
/// and whether `getsectiondata` returns the bytes that were written into it.
///
/// This is the device half of the experiment `docs/executable-generation.md`
/// describes. It answers two questions that no amount of parsing on a Mac can:
///
/// 1. does iOS accept a bundle whose `__TEXT` bytes were changed after linking, and
///    launch it?
/// 2. does `getsectiondata` find those bytes through the `(segment, section)` pair?
///
/// CI produces a second IPA, `SwitchForge-machotest.ipa`, by running `MachOWriter`
/// over this app's own executable and writing the marker `SWFORGE` into
/// `__TEXT,__dmcode` — a section `ExecutableReservation.c` reserves at link time.
///
/// **The section is in every build, including the ordinary one**, which is the point:
/// it is empty space the linker reserved, and writing into it adds no load command.
/// So the section's presence proves nothing on its own. What marks a rewritten build
/// is the marker's bytes, and that is what `isRewritten` reports.
///
/// Nothing here executes the section's bytes. The marker is text, not machine code.
enum MachOSelfTest {

    /// The bytes CI writes into the section, and where it writes them.
    static let marker = Array("SWFORGE".utf8)
    static let segmentName = "__TEXT"
    static let sectionName = "__dmcode"

    struct Report {
        var sectionInFile: Bool
        var sectionInMemory: Bool
        var markerMatches: Bool
        var fileOffset: UInt64?
        var memoryAddress: UInt64?
        var declaredSize: UInt64?
        var fileBytes: [UInt8]?
        var memoryBytes: [UInt8]?
        /// The `filetype` the bundle's own executable really has. An install that runs the app
        /// as a library leaves `MH_DYLIB` here, which is why the header is read as a program
        /// below rather than refused.
        var fileType: UInt32?
        var note: String

        /// Whether this build's executable carries the marker, which only the
        /// machotest build does. The section itself is reserved in every build.
        var isRewritten: Bool { fileBytes == MachOSelfTest.marker }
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
            fileType: nil,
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

            // The type is recorded before the parse, so a file the parse refuses still reports
            // what it is — which is the case that matters: an install that runs the app as a
            // library leaves `MH_DYLIB`, and that is the whole answer.
            report.fileType = MachO.headerFileType([UInt8](header))
            let image = try MachO.parse(
                MachO.asExecutable([UInt8](header)), fileLength: fileLength
            )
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

        // **The header is reported, not assumed.** The ordinary IPA's executable is
        // `MH_EXECUTE` and this says so; a copy installed by a tool that runs the app as a
        // library has `MH_DYLIB` here instead. That is not a fault in the build, but it is
        // the first thing to know when a stage says it has no template.
        if let type = report.fileType, type != MachO.fileTypeExecute {
            report.note += " The bundle's own executable is \(MachO.fileTypeName(type)), not "
                + "\(MachO.fileTypeName(MachO.fileTypeExecute))"
                + (type == MachO.fileTypeDylib
                    ? ": this copy of the app was installed by a tool that runs it as a library. "
                        + "A build run here has no executable template, which is why the link stage "
                        + "says so instead of placing the game's code."
                    : ".")
        }

        if !report.isRewritten {
            report.note += " This build's executable has the reserved \(segmentName),\(sectionName) "
                + "section but no marker in it. That is the ordinary IPA: the section is empty space "
                + "the linker reserved, and only the separate machotest build has bytes written into it."
        } else if report.markerMatches {
            report.note += " The rewritten executable launched and getsectiondata returned the "
                + "exact bytes the patcher wrote."
        } else if report.sectionInMemory {
            report.note += " The section is mapped but its bytes are not the marker, which means "
                + "the file and the loaded image disagree."
        } else {
            report.note += " The marker is in the file but the section is not in the loaded image."
        }
        return report
    }
}
