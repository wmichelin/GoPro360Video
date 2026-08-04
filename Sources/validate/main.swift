import Foundation
import Metal
import ReframeCore

@main
struct Validate {
    static func main() async {
        var failures = 0
        failures += checkDimensions()
        failures += checkFraming()
        failures += await checkSyntheticStitch()
        failures += checkReferenceStitch()
        failures += checkGPMF()
        failures += checkKeyframes()
        failures += await checkFlatExportSmoke()
        if failures == 0 {
            print("ALL CHECKS PASSED")
            exit(0)
        } else {
            print("FAILED \(failures) check(s)")
            exit(1)
        }
    }

    static func check(_ name: String, _ ok: Bool, _ detail: String = "") -> Int {
        if ok {
            print("PASS  \(name)")
            return 0
        } else {
            print("FAIL  \(name) \(detail)")
            return 1
        }
    }

    static func checkFraming() -> Int {
        var f = 0
        let p = OutputFraming.preset(.sixteenNine, longEdge: 1920)
        f += check("framing 16:9", p.width == 1920 && p.height == 1080)
        let threw: Bool
        do {
            _ = try OutputFraming.custom(width: 1921, height: 1080)
            threw = false
        } catch {
            threw = true
        }
        f += check("framing rejects odd", threw)
        return f
    }

    static func checkDimensions() -> Int {
        var f = 0
        let d = GoProMaxDimensions(inputWidth: 4096, inputHeight: 1344)
        f += check("5.6K dims", d.overlapPx == 64 && d.outputWidth == 5376 && d.outputHeight == 2688)
        let s = GoProMaxDimensions(inputWidth: 2880, inputHeight: 960)
        f += check("scaled dims", s.outputWidth == 3840 && s.outputHeight == 1920)
        return f
    }

    static func checkSyntheticStitch() async -> Int {
        do {
            let engine = try StitchEngine()
            let w = 2880, h = 960
            let front = TextureIO.makeSolidTexture(width: w, height: h, color: (200, 40, 40, 255), device: engine.device)
            let rear = TextureIO.makeSolidTexture(width: w, height: h, color: (40, 40, 200, 255), device: engine.device)
            let out = try engine.stitch(front: front, rear: rear)
            let pixels = TextureIO.readPixels(out)
            let cx = out.width / 2
            let cy = out.height / 2
            let center = (cy * out.width + cx) * 4
            guard center + 2 < pixels.count else {
                return check("synthetic stitch", false, "pixel buffer too small \(pixels.count)")
            }
            let sum = Int(pixels[center]) + Int(pixels[center + 1]) + Int(pixels[center + 2])
            return check("synthetic stitch size/content",
                         out.width == 3840 && out.height == 1920 && sum > 0,
                         "size=\(out.width)x\(out.height) centerSum=\(sum)")
        } catch {
            return check("synthetic stitch", false, error.localizedDescription)
        }
    }

    static func checkReferenceStitch() -> Int {
        let root = findRepoRoot()
        let frontURL = root.appendingPathComponent("Reference/front_0000.png")
        let rearURL = root.appendingPathComponent("Reference/rear_0000.png")
        let naiveURL = root.appendingPathComponent("Reference/naive_equirect_0000.png")
        guard FileManager.default.fileExists(atPath: frontURL.path) else {
            print("SKIP  reference stitch (no Reference/)")
            return 0
        }
        do {
            let engine = try StitchEngine()
            let front = try TextureIO.loadTexture(from: frontURL, device: engine.device)
            let rear = try TextureIO.loadTexture(from: rearURL, device: engine.device)
            let out = try engine.stitch(front: front, rear: rear)
            let naive = try TextureIO.loadTexture(from: naiveURL, device: engine.device)
            let mad = TextureIO.meanAbsDiff(
                a: TextureIO.readPixels(out),
                b: TextureIO.readPixels(naive),
                width: out.width,
                height: out.height,
                centerFraction: 0.7
            )
            try? TextureIO.writePNG(out, to: root.appendingPathComponent("Reference/metal_equirect_0000.png"))
            var f = 0
            f += check("reference size", out.width == 5376 && out.height == 2688)
            // Stock ffmpeg v360=eac does not implement GoPro's dual-fisheye side-face
            // blend, so MAD vs naive is only a coarse sanity check (not a gold image).
            f += check("reference vs naive mad<\(0.40)", mad < 0.40, "mad=\(mad)")
            return f
        } catch {
            return check("reference stitch", false, error.localizedDescription)
        }
    }

    static func checkGPMF() -> Int {
        let gpmd = findRepoRoot().appendingPathComponent("Reference/gpmd.bin")
        guard FileManager.default.fileExists(atPath: gpmd.path) else {
            print("SKIP  GPMF (no Reference/gpmd.bin)")
            return 0
        }
        do {
            let samples = try GPMFLeveling.loadLeveling(gpmdURL: gpmd)
            var f = 0
            f += check("GPMF sample count>50", samples.count > 50, "count=\(samples.count)")
            let bounded = samples.allSatisfy { abs($0.rollDeg) <= 90 && abs($0.pitchDeg) <= 90 }
            f += check("GPMF angles bounded", bounded)
            var mono = true
            for i in 1..<samples.count where samples[i].timeSeconds < samples[i - 1].timeSeconds {
                mono = false; break
            }
            f += check("GPMF monotonic time", mono)
            return f
        } catch {
            return check("GPMF load", false, error.localizedDescription)
        }
    }

    static func checkKeyframes() -> Int {
        let track: [SubjectSample] = (0..<60).map { i in
            SubjectSample(
                timeSeconds: Double(i) / 30.0,
                equirectUV: .init(0.5 + 0.2 * Float(sin(Double(i) / 10.0)), 0.5)
            )
        }
        let keys = KeyframeSynthesis.synthesize(track: track)
        let xml = FCPXMLExporter.export(
            mediaURL: URL(fileURLWithPath: "/tmp/clip.mov"),
            keyframes: [
                CameraKeyframe(timeSeconds: 0, pose: .init(panDeg: 0, fovDeg: 90)),
                CameraKeyframe(timeSeconds: 2, pose: .init(panDeg: 35.2, fovDeg: 70)),
            ],
            durationSeconds: 10.26
        )
        var f = 0
        f += check("keyframe synthesize", keys.count >= 2)
        f += check("fcpxml", xml.contains("1.11") && xml.contains("35.2") && xml.contains("keyframeAnimation"))
        return f
    }

    static func checkFlatExportSmoke() async -> Int {
        let root = findRepoRoot()
        let src = root.appendingPathComponent("output/GS010063_fixed.mov")
        guard FileManager.default.fileExists(atPath: src.path) else {
            print("SKIP  flat export smoke (no output/GS010063_fixed.mov)")
            return 0
        }
        let out = root.appendingPathComponent("output/flat_smoke.mov")
        let framing = OutputFraming.preset(.sixteenNine, longEdge: 1280)
        let keys = [
            CameraKeyframe(timeSeconds: 0, pose: .default),
            CameraKeyframe(timeSeconds: 2, pose: CameraPose(panDeg: 30, tiltDeg: 0, fovDeg: 90))
        ]
        do {
            try await FlatVideoExporter.export(
                equirectURL: src,
                outputURL: out,
                keyframes: keys,
                options: FlatExportOptions(framing: framing, useHEVC: true)
            )
            return check("flat export smoke", FileManager.default.fileExists(atPath: out.path))
        } catch {
            return check("flat export smoke", false, error.localizedDescription)
        }
    }

    static func findRepoRoot() -> URL {
        var url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        for _ in 0..<6 {
            if FileManager.default.fileExists(atPath: url.appendingPathComponent("Package.swift").path) {
                return url
            }
            url.deleteLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
    }
}
