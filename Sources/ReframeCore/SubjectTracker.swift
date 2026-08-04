import Foundation
import AVFoundation
import Vision
import CoreImage
import Metal

public struct DetectedSubject: Sendable, Identifiable {
    public var id: UUID
    public var equirectUV: SIMD2<Float>
    public var normalizedBox: CGRect
    public var confidence: Float

    public init(id: UUID = UUID(), equirectUV: SIMD2<Float>, normalizedBox: CGRect, confidence: Float) {
        self.id = id
        self.equirectUV = equirectUV
        self.normalizedBox = normalizedBox
        self.confidence = confidence
    }
}

public enum SubjectTracker {
    /// Detect human subjects in a perspective reframe of the equirect at the given pose.
    public static func detectSubjects(
        equirect: MTLTexture,
        reframeEngine: ReframeEngine,
        pose: CameraPose,
        perspectiveSize: SIMD2<Int> = .init(1280, 720)
    ) throws -> [DetectedSubject] {
        let perspective = try reframeEngine.reframe(
            equirect: equirect,
            outputWidth: perspectiveSize.x,
            outputHeight: perspectiveSize.y,
            pose: pose
        )
        let cgImage = try makeCGImage(from: perspective)
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        let request = VNDetectHumanRectanglesRequest()
        try handler.perform([request])
        let results = request.results ?? []
        return results.map { obs in
            let box = obs.boundingBox
            let center = CGPoint(x: box.midX, y: box.midY)
            let uv = perspectivePointToEquirectUV(center, pose: pose, aspect: Float(perspectiveSize.x) / Float(perspectiveSize.y))
            return DetectedSubject(
                equirectUV: uv,
                normalizedBox: box,
                confidence: obs.confidence
            )
        }
    }

    /// Track a seed box through video frames using Vision object tracking in perspective space.
    public static func trackSubject(
        assetURL: URL,
        seedTime: Double,
        seedEquirectUV: SIMD2<Float>,
        seedBox: CGRect,
        reframeEngine: ReframeEngine,
        fovDeg: Float = 90,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [SubjectSample] {
        let asset = AVURLAsset(url: assetURL)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero

        var pose = KeyframeSynthesis.pose(fromEquirectUV: seedEquirectUV, fovDeg: fovDeg)
        var samples: [SubjectSample] = [
            SubjectSample(timeSeconds: seedTime, equirectUV: seedEquirectUV, boxSize: .init(Float(seedBox.width), Float(seedBox.height)))
        ]

        let seq = VNSequenceRequestHandler()
        var inputObs = VNDetectedObjectObservation(boundingBox: seedBox)
        let total = CMTimeGetSeconds(duration)
        let step = 1.0 / 30.0
        var t = seedTime + step

        while t < total {
            let cm = CMTime(seconds: t, preferredTimescale: 600)
            let cgImage = try generator.copyCGImage(at: cm, actualTime: nil)
            // Build equirect texture from frame — for stitched ProRes this is the frame itself.
            let equirectTex = try TextureIO.makeTexture(from: cgImage, device: reframeEngine.device)
            let perspective = try reframeEngine.reframe(
                equirect: equirectTex,
                outputWidth: 1280,
                outputHeight: 720,
                pose: pose
            )
            let perspImage = try makeCGImage(from: perspective)

            let trackReq = VNTrackObjectRequest(detectedObjectObservation: inputObs)
            trackReq.trackingLevel = .accurate
            try seq.perform([trackReq], on: perspImage)
            guard let result = trackReq.results?.first as? VNDetectedObjectObservation else { break }

            let center = CGPoint(x: result.boundingBox.midX, y: result.boundingBox.midY)
            // Re-seed if near edge
            if center.x < 0.15 || center.x > 0.85 || center.y < 0.15 || center.y > 0.85 {
                let uv = perspectivePointToEquirectUV(center, pose: pose, aspect: 1280.0 / 720.0)
                pose = KeyframeSynthesis.pose(fromEquirectUV: uv, fovDeg: fovDeg)
                inputObs = VNDetectedObjectObservation(boundingBox: CGRect(x: 0.4, y: 0.35, width: 0.2, height: 0.3))
            } else {
                inputObs = result
            }

            let uv = perspectivePointToEquirectUV(center, pose: pose, aspect: 1280.0 / 720.0)
            samples.append(
                SubjectSample(
                    timeSeconds: t,
                    equirectUV: uv,
                    boxSize: .init(Float(result.boundingBox.width), Float(result.boundingBox.height))
                )
            )
            onProgress?(t / total)
            t += step
        }
        return samples
    }

    /// Map a point in the perspective view (normalized 0-1, origin bottom-left Vision space) to equirect UV.
    public static func perspectivePointToEquirectUV(
        _ point: CGPoint,
        pose: CameraPose,
        aspect: Float
    ) -> SIMD2<Float> {
        let ndc = SIMD2<Float>(
            Float(point.x) * 2 - 1,
            (1 - Float(point.y)) * 2 - 1 // Vision y-up → NDC y-down for our unproject
        )
        var ndcAspect = ndc
        ndcAspect.x *= aspect
        let fov = pose.fovDeg * .pi / 180
        let t = tan(fov * 0.5)
        var dir = simd_normalize(SIMD3<Float>(ndcAspect.x * t, -ndcAspect.y * t, 1))
        dir = rotateYPR(dir, pan: pose.panDeg * .pi / 180, tilt: pose.tiltDeg * .pi / 180, roll: pose.rollDeg * .pi / 180)
        let lon = atan2(dir.x, dir.z)
        let lat = asin(max(-1, min(1, dir.y)))
        var u = lon / (2 * .pi) + 0.5
        if u < 0 { u += 1 }
        if u >= 1 { u -= 1 }
        let v = 0.5 - lat / .pi
        return .init(u, v)
    }

    /// Inverse of `perspectivePointToEquirectUV` (rectilinear unproject). Returns nil if behind camera.
    public static func equirectUVToPerspectivePoint(
        _ uv: SIMD2<Float>,
        pose: CameraPose,
        aspect: Float
    ) -> CGPoint? {
        let lon = (uv.x - 0.5) * 2 * Float.pi
        let lat = (0.5 - uv.y) * Float.pi
        let cl = cos(lat)
        var dir = SIMD3<Float>(cl * sin(lon), sin(lat), cl * cos(lon))
        // Inverse of rotateYPR(pan, tilt, roll): apply -roll, -tilt, -pan in reverse order.
        dir = rotateYPR(dir, pan: -pose.panDeg * .pi / 180, tilt: 0, roll: 0)
        dir = rotateYPR(dir, pan: 0, tilt: -pose.tiltDeg * .pi / 180, roll: 0)
        dir = rotateYPR(dir, pan: 0, tilt: 0, roll: -pose.rollDeg * .pi / 180)
        guard dir.z > 1e-4 else { return nil }
        let fov = pose.fovDeg * .pi / 180
        let t = tan(fov * 0.5)
        let ndcAspectX = (dir.x / dir.z) / t
        let ndcY = -(dir.y / dir.z) / t
        let ndcX = ndcAspectX / max(aspect, 1e-4)
        let x = CGFloat(ndcX * 0.5 + 0.5)
        let y = CGFloat(1 - (ndcY * 0.5 + 0.5)) // back to Vision bottom-left
        guard x > -0.2, x < 1.2, y > -0.2, y < 1.2 else { return nil }
        return CGPoint(x: x, y: y)
    }

    private static func rotateYPR(_ v: SIMD3<Float>, pan: Float, tilt: Float, roll: Float) -> SIMD3<Float> {
        let cr = cos(roll), sr = sin(roll)
        let vr = SIMD3<Float>(cr * v.x - sr * v.y, sr * v.x + cr * v.y, v.z)
        let ct = cos(tilt), st = sin(tilt)
        let vt = SIMD3<Float>(vr.x, ct * vr.y - st * vr.z, st * vr.y + ct * vr.z)
        let cp = cos(pan), sp = sin(pan)
        return SIMD3<Float>(cp * vt.x + sp * vt.z, vt.y, -sp * vt.x + cp * vt.z)
    }

    private static func makeCGImage(from texture: MTLTexture) throws -> CGImage {
        let pixels = TextureIO.readPixels(texture)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let image = CGImage(
                width: texture.width,
                height: texture.height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: texture.width * 4,
                space: colorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: false,
                intent: .defaultIntent
              ) else {
            throw TextureIOError.exportFailed
        }
        return image
    }
}
