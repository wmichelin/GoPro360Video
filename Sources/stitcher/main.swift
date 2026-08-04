import Foundation
import ReframeCore

@main
struct StitcherCLI {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count >= 2 else {
            fputs("""
            Usage: stitcher <input.360> <output.mov> [--no-level] [--hevc] [--max-frames N]

            Converts a GoPro MAX .360 dual-track file into an equirectangular
            ProRes 422 (or HEVC) movie sized 4h×2h from the input track height.

            """, stderr)
            exit(2)
        }

        let input = URL(fileURLWithPath: args[0])
        let output = URL(fileURLWithPath: args[1])
        let noLevel = args.contains("--no-level")
        let hevc = args.contains("--hevc")
        var maxFrames = 0
        if let idx = args.firstIndex(of: "--max-frames"), idx + 1 < args.count {
            maxFrames = Int(args[idx + 1]) ?? 0
        }

        guard FileManager.default.fileExists(atPath: input.path) else {
            fputs("Input not found: \(input.path)\n", stderr)
            exit(1)
        }

        print("Stitching \(input.lastPathComponent) → \(output.lastPathComponent)…")
        do {
            try await VideoStitcher.stitch(
                inputURL: input,
                outputURL: output,
                options: StitchOptions(
                    applyLeveling: !noLevel,
                    useHEVC: hevc,
                    maxFrames: maxFrames,
                    progress: { p in
                        let pct = Int(p * 100)
                        fputs("\rProgress: \(pct)%", stdout)
                        fflush(stdout)
                    }
                )
            )
            print("\nDone: \(output.path)")
        } catch {
            fputs("\nError: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
