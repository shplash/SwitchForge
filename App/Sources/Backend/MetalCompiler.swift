import Foundation
import Metal

/// Compiles Metal Shading Language on the device.
///
/// This is the one part of the conversion pipeline that can be proven to work
/// inside a normal iOS app, and it is the part upstream nxnative does not do:
/// nxnative compiles every shader ahead of time with Apple's offline Metal
/// compiler. See `docs/technical-research.md` for why that choice was made and
/// what it means here.
struct MetalCompileSettings {
    var fastMath = true
    var preserveInvariance = true
}

struct MetalCompileReport: Codable {
    var deviceName: String
    var languageVersion: String
    var sourceBytes: Int
    var compiled: Bool
    var durationMilliseconds: Double
    var functionNames: [String]
    var computePipelineBuilt: Bool
    var pipelineNote: String
}

enum MetalCompilerError: LocalizedError {
    case noDevice
    case compilation(String)

    var errorDescription: String? {
        switch self {
        case .noDevice:
            return "This device reports no Metal device. Runtime shader compilation is impossible here."
        case .compilation(let message):
            return "Metal refused the source: \(message)"
        }
    }
}

enum MetalCompiler {

    /// A small, self-contained program. It proves the compiler runs on this
    /// device and that a library's functions can be listed and turned into a
    /// pipeline. It is deliberately not a game shader: claiming it proved
    /// anything about a game's shaders would be false.
    static let selfTestSource = """
    #include <metal_stdlib>
    using namespace metal;

    kernel void switchforge_fill(device float *out [[buffer(0)]],
                                 uint id [[thread_position_in_grid]]) {
        out[id] = float(id) * 0.5f;
    }

    vertex float4 switchforge_vertex(uint vid [[vertex_id]]) {
        float2 positions[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
        return float4(positions[vid], 0.0f, 1.0f);
    }

    fragment float4 switchforge_fragment() {
        return float4(0.25f, 0.75f, 0.5f, 1.0f);
    }
    """

    static func compile(source: String, settings: MetalCompileSettings = MetalCompileSettings()) throws -> MetalCompileReport {
        guard let device = MTLCreateSystemDefaultDevice() else { throw MetalCompilerError.noDevice }

        let options = MTLCompileOptions()
        options.languageVersion = preferredLanguageVersion()
        options.preserveInvariance = settings.preserveInvariance
        if #available(iOS 18.0, *) {
            options.mathMode = settings.fastMath ? .fast : .safe
        } else {
            options.fastMathEnabled = settings.fastMath
        }

        let started = Date()
        let library: MTLLibrary
        do {
            library = try device.makeLibrary(source: source, options: options)
        } catch {
            let elapsed = Date().timeIntervalSince(started) * 1000
            throw MetalCompilerError.compilation(
                "\(error.localizedDescription) (after \(String(format: "%.1f", elapsed)) ms)"
            )
        }
        let elapsed = Date().timeIntervalSince(started) * 1000

        let names = library.functionNames.sorted()

        // A library that compiles but yields no function has produced nothing
        // useful, so build a compute pipeline from a kernel when one exists.
        var pipelineBuilt = false
        var pipelineNote = "No kernel function in the source, so no compute pipeline was built."
        if let kernelName = names.first(where: { name in
            guard let function = library.makeFunction(name: name) else { return false }
            return function.functionType == .kernel
        }), let function = library.makeFunction(name: kernelName) {
            do {
                _ = try device.makeComputePipelineState(function: function)
                pipelineBuilt = true
                pipelineNote = "Built a compute pipeline state from \(kernelName)."
            } catch {
                pipelineNote = "The kernel \(kernelName) did not form a pipeline: \(error.localizedDescription)"
            }
        }

        return MetalCompileReport(
            deviceName: device.name,
            languageVersion: languageName(options.languageVersion),
            sourceBytes: source.utf8.count,
            compiled: true,
            durationMilliseconds: elapsed,
            functionNames: names,
            computePipelineBuilt: pipelineBuilt,
            pipelineNote: pipelineNote
        )
    }

    private static func preferredLanguageVersion() -> MTLLanguageVersion {
        if #available(iOS 18.0, *) { return .version3_1 }
        return .version3_0
    }

    private static func languageName(_ version: MTLLanguageVersion) -> String {
        switch version {
        case .version1_0: return "1.0"
        case .version1_1: return "1.1"
        case .version1_2: return "1.2"
        case .version2_0: return "2.0"
        case .version2_1: return "2.1"
        case .version2_2: return "2.2"
        case .version2_3: return "2.3"
        case .version2_4: return "2.4"
        case .version3_0: return "3.0"
        case .version3_1: return "3.1"
        default: return "a newer version"
        }
    }
}
