import Foundation
import XCTest
import Metal
@testable import ReframeCore

final class DimensionsTests: XCTestCase {
    func testReferenceModeDimensions() {
        let d = GoProMaxDimensions(inputWidth: 4096, inputHeight: 1344)
        XCTAssertEqual(d.overlapPx, 64)
        XCTAssertEqual(d.eacHalfWidth, 3968)
        XCTAssertEqual(d.outputWidth, 5376)
        XCTAssertEqual(d.outputHeight, 2688)
    }

    func testScaledModeDimensions() {
        let d = GoProMaxDimensions(inputWidth: 2880, inputHeight: 960)
        XCTAssertEqual(d.overlapPx, (64 * 2880) / 4096)
        XCTAssertEqual(d.outputWidth, 3840)
        XCTAssertEqual(d.outputHeight, 1920)
    }
}

final class StitchTests: XCTestCase {
    func testSyntheticDimensionStitch() throws {
        let engine = try StitchEngine()
        let w = 2880
        let h = 960
        let front = TextureIO.makeSolidTexture(
            width: w, height: h, color: (200, 40, 40, 255), device: engine.device
        )
        let rear = TextureIO.makeSolidTexture(
            width: w, height: h, color: (40, 40, 200, 255), device: engine.device
        )
        let out = try engine.stitch(front: front, rear: rear)
        XCTAssertEqual(out.width, 3840)
        XCTAssertEqual(out.height, 1920)

        let pixels = TextureIO.readPixels(out)
        // No all-black frame; sample center and a wrap column
        let center = (1920 * 3840 + 1920) * 4
        let sum = Int(pixels[center]) + Int(pixels[center + 1]) + Int(pixels[center + 2])
        XCTAssertGreaterThan(sum, 0)

        let wrap = (960 * 3840 + 0) * 4
        let wrapSum = Int(pixels[wrap]) + Int(pixels[wrap + 1]) + Int(pixels[wrap + 2])
        XCTAssertGreaterThan(wrapSum, 0)
    }

    func testReferenceStitchIfAvailable() throws {
        let root = findRepoRoot()
        let frontURL = root.appendingPathComponent("Reference/front_0000.png")
        let rearURL = root.appendingPathComponent("Reference/rear_0000.png")
        let naiveURL = root.appendingPathComponent("Reference/naive_equirect_0000.png")
        guard FileManager.default.fileExists(atPath: frontURL.path),
              FileManager.default.fileExists(atPath: rearURL.path),
              FileManager.default.fileExists(atPath: naiveURL.path) else {
            throw XCTSkip("Reference/ assets absent — skipping footage-dependent test")
        }

        let engine = try StitchEngine()
        let front = try TextureIO.loadTexture(from: frontURL, device: engine.device)
        let rear = try TextureIO.loadTexture(from: rearURL, device: engine.device)
        XCTAssertEqual(front.width, 4096)
        XCTAssertEqual(front.height, 1344)

        let out = try engine.stitch(front: front, rear: rear, rollDeg: 0, pitchDeg: 0)
        XCTAssertEqual(out.width, 5376)
        XCTAssertEqual(out.height, 2688)

        let naive = try TextureIO.loadTexture(from: naiveURL, device: engine.device)
        let a = TextureIO.readPixels(out)
        // Convert naive bgra load to comparable buffer — both rgba/bgra channel order may differ.
        // Compare luma approximation over center 70%.
        let b = TextureIO.readPixels(naive)
        let mad = TextureIO.meanAbsDiff(a: a, b: b, width: out.width, height: out.height, centerFraction: 0.7)
        // Loose threshold: clean-room EAC vs ffmpeg v360 may differ in face layout;
        // we mainly assert the kernel produces a full non-degenerate frame.
        XCTAssertLessThan(mad, 0.55, "mean abs diff was \(mad)")

        let outURL = root.appendingPathComponent("Reference/metal_equirect_0000.png")
        try? TextureIO.writePNG(out, to: outURL)
    }

    private func findRepoRoot() -> URL {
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

final class GPMFTests: XCTestCase {
    func testLoadLevelingIfAvailable() throws {
        let root = findRepoRoot()
        let gpmd = root.appendingPathComponent("Reference/gpmd.bin")
        guard FileManager.default.fileExists(atPath: gpmd.path) else {
            throw XCTSkip("Reference/gpmd.bin absent — skipping")
        }
        let samples = try GPMFLeveling.loadLeveling(gpmdURL: gpmd)
        XCTAssertGreaterThan(samples.count, 50, "expected many GRAV samples, got \(samples.count)")
        for s in samples {
            XCTAssertLessThanOrEqual(abs(s.rollDeg), 90)
            XCTAssertLessThanOrEqual(abs(s.pitchDeg), 90)
        }
        // Monotonic timestamps
        for i in 1..<samples.count {
            XCTAssertGreaterThanOrEqual(samples[i].timeSeconds, samples[i - 1].timeSeconds)
        }
    }

    func testStabilizeLocksRoll() {
        let noisy: [LevelingSample] = (0..<120).map { i in
            let t = Double(i) / 30.0
            return LevelingSample(
                timeSeconds: t,
                rollDeg: Float(sin(Double(i) * 0.7)) * 8,
                pitchDeg: 5 + Float(sin(Double(i) * 0.05)) * 2
            )
        }
        let stable = GPMFLeveling.stabilize(noisy)
        XCTAssertEqual(Set(stable.map(\.rollDeg)).count, 1, "roll should be constant after stabilize")
        let pitchRange = stable.map(\.pitchDeg).max()! - stable.map(\.pitchDeg).min()!
        let rawPitchRange = noisy.map(\.pitchDeg).max()! - noisy.map(\.pitchDeg).min()!
        XCTAssertLessThan(pitchRange, rawPitchRange)
    }

    private func findRepoRoot() -> URL {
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

final class KeyframeTests: XCTestCase {
    func testSynthesisProducesKeys() {
        let track: [SubjectSample] = (0..<60).map { i in
            let t = Double(i) / 30.0
            let u = 0.5 + 0.2 * Float(sin(Double(i) / 10.0))
            return SubjectSample(timeSeconds: t, equirectUV: .init(u, 0.5))
        }
        let keys = KeyframeSynthesis.synthesize(track: track)
        XCTAssertGreaterThanOrEqual(keys.count, 2)
        XCTAssertEqual(keys.first?.timeSeconds ?? -1, 0, accuracy: 0.01)
    }

    func testSynthesisSingleSampleDoesNotTrap() {
        let track = [SubjectSample(timeSeconds: 1.5, equirectUV: .init(0.4, 0.55))]
        let keys = KeyframeSynthesis.synthesize(track: track)
        XCTAssertEqual(keys.count, 1)
        XCTAssertEqual(keys[0].timeSeconds, 1.5, accuracy: 1e-9)
    }

    func testSynthesisTwoSamplesEmitsEndpoints() {
        let track = [
            SubjectSample(timeSeconds: 0, equirectUV: .init(0.4, 0.5)),
            SubjectSample(timeSeconds: 1, equirectUV: .init(0.6, 0.5)),
        ]
        let keys = KeyframeSynthesis.synthesize(track: track)
        XCTAssertEqual(keys.count, 2)
        XCTAssertEqual(keys.first?.timeSeconds ?? -1, 0, accuracy: 1e-9)
        XCTAssertEqual(keys.last?.timeSeconds ?? -1, 1, accuracy: 1e-9)
    }

    func testSynthesisEmptyTrack() {
        XCTAssertTrue(KeyframeSynthesis.synthesize(track: []).isEmpty)
    }

    func testFCPXMLContainsKeyframes() {
        let keys = [
            CameraKeyframe(timeSeconds: 0, pose: .init(panDeg: 0, tiltDeg: 0, fovDeg: 90)),
            CameraKeyframe(timeSeconds: 2, pose: .init(panDeg: 35.2, tiltDeg: 5, fovDeg: 70)),
        ]
        let xml = FCPXMLExporter.export(
            mediaURL: URL(fileURLWithPath: "/tmp/clip.mov"),
            keyframes: keys,
            durationSeconds: 10.26
        )
        XCTAssertTrue(xml.contains("fcpxml version=\"1.11\""))
        XCTAssertTrue(xml.contains("35.2"))
        XCTAssertTrue(xml.contains("keyframeAnimation"))
    }
}
