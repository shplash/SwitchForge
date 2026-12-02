import Foundation

extension BuildPipeline {
    /// The converter can generate NxNative artifacts; the link stage embeds them as the
    /// signed v3 index and gate table, and publishes no TSV in the IPA.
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
                    for detail in module.diagnostics {
                        let text = "\(module.name): \(detail)"
                        Diagnostics.info(.rewrite, text)
                        report(LogLine(level: .info, text: text))
                    }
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
            // The producer reads the NxNative artifacts staged above, builds the v3 index
            // and gate table, and writes both into the template's reserved sections. A
            // module it cannot describe (a front patch, no MOD0 extent, a gate row the
            // loader would refuse) makes the stage skip with its reason rather than embed
            // a record the loader would reject.
            return await linkConverterStage(context: context, report: report)
        default:
            return await run(stage: stage, context: context, report: report)
        }
    }
}
