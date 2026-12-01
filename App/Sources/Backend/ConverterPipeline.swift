import Foundation

extension BuildPipeline {
    /// The converter can generate NxNative artifacts, but it must not feed them
    /// to the legacy positive-offset link path or publish their TSVs in the IPA.
    static func runForConverter(stage: BuildStage, context: Context, report: Reporter) async -> StageOutcome {
        let token = context.cancellation
        guard !token.isCancelled else { return .failed("The build was stopped before this stage started.") }
        switch stage.id {
        case "rewrite":
            let build = context.layout.builds.appendingPathComponent(context.jobID.uuidString, isDirectory: true)
            do {
                let modules = try await Task.detached(priority: .userInitiated) {
                    try NSORewriteArtifacts.stage(in: build, isCancelled: { token.isCancelled })
                }.value
                for module in modules {
                    let line = "\(module.name): \(module.storedBytes) stored bytes, "
                        + "\(module.frontPatch ? "front" : "trailing") patch, \(module.gateCount) gates, "
                        + "\(module.outstandingSites) recognized sites still unhandled."
                    Diagnostics.info(.rewrite, line)
                    report(LogLine(level: module.outstandingSites == 0 ? .info : .warn, text: line))
                }
                return .done("Staged \(modules.count) module(s) and their fixup/gate tables in "
                    + "\(NSORewriteArtifacts.directoryName)/. These are local conversion artifacts, not runnable game code.")
            } catch is CancellationError {
                return .failed("The build was stopped before the NxNative rewrite was published.")
            } catch {
                Diagnostics.error(.rewrite, "NxNative rewrite was not published", error)
                return .failed(error.localizedDescription)
            }
        case "link":
            // Even a module with no reported sites has not passed the general x18,
            // stack, or relocation checks. Never embed only a subset of this set.
            return .skipped("NxNative artifacts were not embedded. Signed index support for their layout and gates is not available; the IPA will not contain this game's code.")
        default:
            return await run(stage: stage, context: context, report: report)
        }
    }
}
