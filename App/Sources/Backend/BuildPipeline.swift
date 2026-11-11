import Foundation

/// The conversion backend.
///
/// Every stage here either does real work and proves it, or reports exactly why
/// it cannot. There is no stage that reports success without producing its
/// output. See `docs/technical-research.md` for the evidence behind each
/// blocker, and `docs/architecture.md` for how the stages fit together.
struct BuildPipeline {

    struct Context {
        var layout: StorageLayout
        var game: GameRecord
        var keySummary: KeyFileSummary?
        var kind: PipelineKind
    }

    enum StageOutcome {
        case done(String)
        case skipped(String)
        /// The stage cannot run yet, and this says why in the user's terms.
        case blocked(String)
        case failed(String)
    }

    typealias Reporter = (LogLine) -> Void

    static func run(stage: BuildStage, context: Context, report: Reporter) async -> StageOutcome {
        switch stage.id {
        case "import":
            return await importStage(context: context, report: report)
        case "keys":
            return keysStage(context: context)
        case "extract":
            return extractStage(context: context)
        case "rewrite":
            return rewriteStage(context: context)
        case "split":
            return splitStage(context: context)
        case "metal":
            return await metalStage(context: context, report: report)
        case "link":
            return linkStage(context: context)
        case "package":
            return packageStage(context: context)
        case "data":
            return dataStage(context: context)
        default:
            return .failed("The stage \(stage.id) is not implemented in this build.")
        }
    }

    // MARK: - Stages that work today

    private static func importStage(context: Context, report: Reporter) async -> StageOutcome {
        let folder = context.layout.folder(for: context.game)
        let files = PackageInspector.scan(folder: folder)
        guard !files.isEmpty else {
            return .failed("No files are in this game's folder. Import the game's packages again.")
        }

        let total = files.reduce(Int64(0)) { $0 + $1.size }
        var recognised = 0
        for file in files {
            report(LogLine(level: file.kind == .unknown ? .warn : .info,
                           text: "\(file.relativePath) — \(file.kind.label), \(ByteText.string(file.size)): \(file.summary)"))
            if file.kind != .unknown { recognised += 1 }
        }

        // The available space is checked against a conservative multiple: the
        // extraction, the shader library and the packed output all coexist for a
        // while, and running out mid-build is far worse than refusing to start.
        let available = DeviceStorage.available(at: context.layout.root)
        let needed = total * 2 + 10 * 1_000_000_000
        if available < needed {
            return .blocked(
                "\(recognised) package\(recognised == 1 ? "" : "s") read, \(ByteText.string(total)) in total, "
                    + "but this build needs about \(ByteText.string(needed)) free and the device has "
                    + "\(ByteText.string(available)). Free space and try again."
            )
        }

        return .done("\(files.count) file\(files.count == 1 ? "" : "s"), \(ByteText.string(total)); "
            + "\(recognised) recognised as Switch packages.")
    }

    private static func keysStage(context: Context) -> StageOutcome {
        guard let summary = context.keySummary else {
            return .blocked("No prod.keys has been imported. Import your own key file in Settings.")
        }
        let highest = summary.highestMasterKey.map { String(format: "%02X", $0) } ?? "none"
        return .done("\(summary.keyCount) key names present; highest master key \(highest). "
            + "Values were not stored or logged.")
    }

    /// Real work: compiles Metal source on this device and reports what happened.
    /// The source is a self-test until the shader translation stage can produce
    /// MSL, which it cannot yet, so the note says so rather than implying a
    /// game's shaders were compiled.
    private static func metalStage(context: Context, report: Reporter) async -> StageOutcome {
        let settings = MetalCompileSettings()
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try MetalCompiler.compile(source: MetalCompiler.selfTestSource, settings: settings)
            }.value

            report(LogLine(level: .good, text: "Metal device: \(result.deviceName), MSL \(result.languageVersion)."))
            report(LogLine(level: .info,
                           text: "Compiled \(result.sourceBytes) bytes in \(String(format: "%.1f", result.durationMilliseconds)) ms; "
                               + "functions: \(result.functionNames.joined(separator: ", "))."))
            report(LogLine(level: result.computePipelineBuilt ? .good : .warn, text: result.pipelineNote))

            return .done("Runtime Metal compilation works on this device: "
                + "\(result.functionNames.count) function\(result.functionNames.count == 1 ? "" : "s") in "
                + "\(String(format: "%.1f", result.durationMilliseconds)) ms. "
                + "This was the built-in self-test program, not a game's shader.")
        } catch {
            return .failed(error.localizedDescription)
        }
    }

    // MARK: - Stages that are not built yet
    //
    // Each of these names the specific missing component and the evidence for
    // it. They are deliberately not stubs that pretend to run: a stage that
    // cannot produce its output must not report that it did.

    private static func extractStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. Extraction needs a native NCA/romFS reader. Upstream nxnative uses "
                + "LibHac through a .NET NativeAOT binary; this project has no reader of its own yet, "
                + "and shipping one is a licensing and correctness decision that has not been made. "
                + "Nothing was written."
        )
    }

    private static func rewriteStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. The module rewriter is upstream nxnative's `patch_nso.py`, which is not "
                + "vendored here. It also depends on a game profile (a table of build IDs, cuts and "
                + "hooks) that has to exist before a build can start."
        )
    }

    private static func splitStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. The shader split and the SPIR-V translation are upstream's `shader_split.py`, "
                + "`dmsh_xlate` (a .NET NativeAOT build of Ryujinx's translator) and SPIRV-Cross. None of "
                + "them is vendored here, and the translator is a per-architecture native binary."
        )
    }

    private static func linkStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet, and this is the hardest stage. Upstream links the game's rewritten modules "
                + "into the app executable as Mach-O sections with `clang` and `ld64.lld` from LLVM. "
                + "Doing that on the device needs a linker that runs here, plus a prebuilt host object "
                + "library to link against. Neither exists in this project yet."
        )
    }

    private static func packageStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. An IPA is only worth writing once there is an app bundle to put in it. "
                + "Packaging an empty Payload would produce a file that looks like an IPA and cannot install."
        )
    }

    private static func dataStage(context: Context) -> StageOutcome {
        .blocked(
            "Not built yet. The split data archive is written from the extracted game files, so it "
                + "depends on the extraction stage."
        )
    }
}
