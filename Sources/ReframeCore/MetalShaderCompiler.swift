import Foundation
import Metal

enum MetalLibraryError: Error, LocalizedError {
    case noDevice
    case missingShaderResource(String)
    case compileFailed(String)
    case missingFunction(String)

    var errorDescription: String? {
        switch self {
        case .noDevice: return "No Metal device available"
        case .missingShaderResource(let name): return "Missing shader resource: \(name)"
        case .compileFailed(let msg): return "Metal compile failed: \(msg)"
        case .missingFunction(let name): return "Missing Metal function: \(name)"
        }
    }
}

/// Loads `.metal` sources from the package resource bundle and compiles them at runtime.
/// This avoids needing the offline `metal` compiler (full Xcode) during SPM builds.
enum MetalShaderCompiler {
    static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        let stitch = try loadShaderSource(named: "Stitch.metal")
        let reframe = try loadShaderSource(named: "Reframe.metal")
        let source = stitch + "\n" + reframe
        let options = MTLCompileOptions()
        options.languageVersion = .version3_0
        do {
            return try device.makeLibrary(source: source, options: options)
        } catch {
            throw MetalLibraryError.compileFailed(String(describing: error))
        }
    }

    private static func loadShaderSource(named fileName: String) throws -> String {
        // Prefer SPM resource bundle; fall back to env / relative paths for manual builds.
        let candidates: [URL?] = [
            Bundle.module.url(forResource: fileName, withExtension: nil, subdirectory: "Shaders"),
            Bundle.module.url(
                forResource: (fileName as NSString).deletingPathExtension,
                withExtension: (fileName as NSString).pathExtension,
                subdirectory: "Shaders"
            ),
            ProcessInfo.processInfo.environment["GOPRO360_SHADERS"].map {
                URL(fileURLWithPath: $0).appendingPathComponent(fileName)
            },
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Sources/ReframeCore/Shaders/\(fileName)"),
            URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent(".build/manual/shaders/\(fileName)")
        ]
        for case let url? in candidates {
            if FileManager.default.fileExists(atPath: url.path) {
                return try String(contentsOf: url, encoding: .utf8)
            }
        }
        throw MetalLibraryError.missingShaderResource(fileName)
    }
}
