import Foundation
#if canImport(CGPMF)
import CGPMF
#endif

public struct LevelingSample: Sendable, Equatable {
    public let timeSeconds: Double
    public let rollDeg: Float
    public let pitchDeg: Float

    public init(timeSeconds: Double, rollDeg: Float, pitchDeg: Float) {
        self.timeSeconds = timeSeconds
        self.rollDeg = rollDeg
        self.pitchDeg = pitchDeg
    }
}

public enum LevelingError: Error, LocalizedError {
    case emptyFile
    case parseFailed(String)

    public var errorDescription: String? {
        switch self {
        case .emptyFile: return "GPMF file is empty"
        case .parseFailed(let msg): return "GPMF parse failed: \(msg)"
        }
    }
}

/// Horizon leveling from GoPro GPMF `GRAV` samples.
///
/// Sign convention (documented): roll = atan2(gx, gy), pitch = -atan2(gz, hypot(gx, gy)).
/// Negating pitch keeps the horizon visually level for the reference MAX clip; flip the
/// pitch sign in one place here if a future firmware inverts gravity frame axes.
public enum GPMFLeveling {
    private static let gravFourCC: UInt32 = fourCC("GRAV")
    private static let devcFourCC: UInt32 = fourCC("DEVC")

    public static func loadLeveling(gpmdURL: URL) throws -> [LevelingSample] {
        let data = try Data(contentsOf: gpmdURL)
        guard !data.isEmpty else { throw LevelingError.emptyFile }
        return try parseGRAV(data: data)
    }

    public static func loadLeveling(fromMP4 url: URL) throws -> [LevelingSample] {
        // Prefer an adjacent extracted dump if present; otherwise read via ffmpeg-free
        // AVAsset path implemented in VideoStitcher when available.
        let sidecar = url.deletingPathExtension().appendingPathExtension("gpmd")
        if FileManager.default.fileExists(atPath: sidecar.path) {
            return try loadLeveling(gpmdURL: sidecar)
        }
        return try extractAndParseGPMF(from: url)
    }

    /// Linear interpolate roll/pitch for an arbitrary timestamp.
    public static func sample(at timeSeconds: Double, in samples: [LevelingSample]) -> LevelingSample {
        guard let first = samples.first else {
            return LevelingSample(timeSeconds: timeSeconds, rollDeg: 0, pitchDeg: 0)
        }
        if timeSeconds <= first.timeSeconds { return first }
        guard let last = samples.last else { return first }
        if timeSeconds >= last.timeSeconds { return last }

        var lo = 0
        var hi = samples.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if samples[mid].timeSeconds <= timeSeconds {
                lo = mid
            } else {
                hi = mid
            }
        }
        let a = samples[lo]
        let b = samples[hi]
        let span = max(b.timeSeconds - a.timeSeconds, 1e-9)
        let t = Float((timeSeconds - a.timeSeconds) / span)
        return LevelingSample(
            timeSeconds: timeSeconds,
            rollDeg: a.rollDeg + (b.rollDeg - a.rollDeg) * t,
            pitchDeg: a.pitchDeg + (b.pitchDeg - a.pitchDeg) * t
        )
    }

    /// Kill GRAV noise that shows up as horizon roll wobble in the stitched equirect.
    ///
    /// - Pitch is EMA-smoothed (`pitchTauSeconds`).
    /// - Roll is locked to the median of the (lightly smoothed) series so the horizon
    ///   does not rock with IMU noise. Real intentional rolls are rare on a MAX selfie stick.
    public static func stabilize(
        _ samples: [LevelingSample],
        pitchTauSeconds: Double = 1.25,
        rollPrefilterTauSeconds: Double = 0.35
    ) -> [LevelingSample] {
        guard samples.count >= 2 else { return samples }

        let pre = ema(samples, rollTau: rollPrefilterTauSeconds, pitchTau: pitchTauSeconds)
        let rolls = pre.map(\.rollDeg).sorted()
        let lockedRoll = rolls[rolls.count / 2]
        return pre.map {
            LevelingSample(timeSeconds: $0.timeSeconds, rollDeg: lockedRoll, pitchDeg: $0.pitchDeg)
        }
    }

    /// Causal exponential moving average on roll/pitch (time-aware).
    public static func ema(
        _ samples: [LevelingSample],
        rollTau: Double,
        pitchTau: Double
    ) -> [LevelingSample] {
        guard let first = samples.first else { return [] }
        var out: [LevelingSample] = []
        var roll = first.rollDeg
        var pitch = first.pitchDeg
        var prevT = first.timeSeconds
        out.append(first)
        for s in samples.dropFirst() {
            let dt = max(s.timeSeconds - prevT, 1e-4)
            prevT = s.timeSeconds
            let aRoll = Float(1 - exp(-dt / max(rollTau, 1e-3)))
            let aPitch = Float(1 - exp(-dt / max(pitchTau, 1e-3)))
            roll += aRoll * (s.rollDeg - roll)
            pitch += aPitch * (s.pitchDeg - pitch)
            out.append(LevelingSample(timeSeconds: s.timeSeconds, rollDeg: roll, pitchDeg: pitch))
        }
        return out
    }

    /// Resample to one leveling value per frame timestamp.
    public static func resample(samples: [LevelingSample], frameCount: Int, fps: Double) -> [LevelingSample] {
        guard frameCount > 0, fps > 0 else { return [] }
        return (0..<frameCount).map { i in
            let t = Double(i) / fps
            return sample(at: t, in: samples)
        }
    }

    // MARK: - Parsing

    private static func parseGRAV(data: Data) throws -> [LevelingSample] {
        var samples: [LevelingSample] = []
        // Walk concatenated payloads by scanning for DEVC atoms.
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let total = data.count
            var offset = 0
            var payloadIndex = 0
            while offset + 8 < total {
                // Search for DEVC
                var found = -1
                var i = offset
                while i + 4 <= total {
                    let k = readFourCC(base + i)
                    if k == devcFourCC {
                        found = i
                        break
                    }
                    i += 1
                }
                if found < 0 { break }

                let remaining = total - found
                let aligned = remaining - (remaining % 4)
                if aligned < 8 { break }

                var stream = GPMF_stream()
                let ok = base.advanced(by: found).withMemoryRebound(to: UInt32.self, capacity: aligned / 4) { ptr -> Bool in
                    GPMF_Init(&stream, UnsafeMutablePointer(mutating: ptr), UInt32(aligned)) == GPMF_OK.rawValue
                }
                guard ok else {
                    offset = found + 4
                    continue
                }

                // Estimate time from payload index; refined if STMP present.
                let payloadTime = Double(payloadIndex) / 30.0
                var localGrav: [(Float, Float, Float)] = []

                var ret = GPMF_OK.rawValue
                repeat {
                    let key = GPMF_Key(&stream)
                    if key == gravFourCC {
                        let samplesInStruct = GPMF_PayloadSampleCount(&stream)
                        let elements = GPMF_ElementsInStruct(&stream)
                        if elements >= 3, samplesInStruct > 0 {
                            let floatsNeeded = Int(samplesInStruct) * Int(elements)
                            var buffer = [Float](repeating: 0, count: floatsNeeded)
                            let scaled = buffer.withUnsafeMutableBufferPointer { buf in
                                GPMF_ScaledData(
                                    &stream,
                                    buf.baseAddress,
                                    UInt32(buf.count * MemoryLayout<Float>.size),
                                    0,
                                    samplesInStruct,
                                    GPMF_SampleType(rawValue: UInt32(Character("f").asciiValue!))
                                )
                            }
                            if scaled == GPMF_OK.rawValue {
                                for s in 0..<Int(samplesInStruct) {
                                    let o = s * Int(elements)
                                    localGrav.append((buffer[o], buffer[o + 1], buffer[o + 2]))
                                }
                            }
                        }
                    }
                    ret = GPMF_Next(&stream, GPMF_RECURSE_LEVELS)
                } while ret == GPMF_OK.rawValue

                if !localGrav.isEmpty {
                    let dt = 1.0 / Double(max(localGrav.count, 1)) / 30.0
                    for (idx, g) in localGrav.enumerated() {
                        let (roll, pitch) = gravityToRollPitch(gx: g.0, gy: g.1, gz: g.2)
                        samples.append(
                            LevelingSample(
                                timeSeconds: payloadTime + Double(idx) * dt,
                                rollDeg: roll,
                                pitchDeg: pitch
                            )
                        )
                    }
                }

                payloadIndex += 1
                offset = found + 4
            }
        }

        // Re-time monotonically across payloads at ~payload rate if needed.
        if samples.count > 1 {
            let durationGuess = max(samples.last!.timeSeconds, Double(samples.count) / 200.0)
            // GRAV is typically near video frame rate; spread evenly if timestamps collapsed.
            let span = samples.last!.timeSeconds - samples.first!.timeSeconds
            if span < 0.5, samples.count > 10 {
                samples = samples.enumerated().map { i, s in
                    LevelingSample(
                        timeSeconds: durationGuess * Double(i) / Double(samples.count - 1),
                        rollDeg: s.rollDeg,
                        pitchDeg: s.pitchDeg
                    )
                }
            }
        }

        samples.sort { $0.timeSeconds < $1.timeSeconds }
        return samples
    }

    /// Sign convention documented above.
    public static func gravityToRollPitch(gx: Float, gy: Float, gz: Float) -> (Float, Float) {
        let roll = atan2(gx, gy) * 180 / .pi
        let pitch = -atan2(gz, hypot(gx, gy)) * 180 / .pi
        return (roll, pitch)
    }

    /// Matches GoPro `MAKEID` / `STR2FOURCC` (first character in the low byte).
    private static func fourCC(_ s: String) -> UInt32 {
        precondition(s.utf8.count == 4)
        var v: UInt32 = 0
        for (i, b) in s.utf8.enumerated() {
            v |= UInt32(b) << (8 * i)
        }
        return v
    }

    private static func readFourCC(_ ptr: UnsafePointer<UInt8>) -> UInt32 {
        UInt32(ptr[0]) | (UInt32(ptr[1]) << 8) | (UInt32(ptr[2]) << 16) | (UInt32(ptr[3]) << 24)
    }

    private static func extractAndParseGPMF(from url: URL) throws -> [LevelingSample] {
        // Lightweight: shell out is forbidden in library; use Data track via AVFoundation in VideoStitcher.
        // Here we attempt reading the whole file for embedded gpmd — not reliable.
        // Prefer VideoStitcher.extractGPMFData.
        throw LevelingError.parseFailed("Pass a .gpmd dump or use VideoStitcher.extractGPMFData(from:)")
    }
}
