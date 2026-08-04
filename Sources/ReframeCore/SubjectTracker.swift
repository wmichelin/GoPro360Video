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
        let aspect = Float(perspectiveSize.x) / Float(perspectiveSize.y)
        return results.map { obs in
            let box = obs.boundingBox
            let center = CGPoint(x: box.midX, y: box.midY)
            let uv = perspectivePointToEquirectUV(center, pose: pose, aspect: aspect)
            return DetectedSubject(
                equirectUV: uv,
                normalizedBox: box,
                confidence: obs.confidence
            )
        }
    }

    /// Track a seed box through video frames in the **same camera pose** the user was viewing
    /// (do not snap-to-center mid-track — that desyncs the Vision box from the image).
    /// Stops when Vision loses the subject or the box leaves the frame.
    public static func trackSubject(
        assetURL: URL,
        seedTime: Double,
        seedEquirectUV: SIMD2<Float>,
        seedBox: CGRect,
        reframeEngine: ReframeEngine,
        viewPose: CameraPose,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> [SubjectSample] {
        let asset = AVURLAsset(url: assetURL)
        let duration = try await asset.load(.duration)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceAfter = .zero
        generator.requestedTimeToleranceBefore = .zero
        // Downscale decode for tracker speed; UV math uses the reframe, not full res.
        generator.maximumSize = CGSize(width: 2560, height: 1280)

        let pose = viewPose
        let aspect: Float = 1280.0 / 720.0
        let trackW = 1280
        let trackH = 720

        var samples: [SubjectSample] = [
            SubjectSample(
                timeSeconds: seedTime,
                equirectUV: seedEquirectUV,
                boxSize: .init(Float(seedBox.width), Float(seedBox.height))
            )
        ]

        let seq = VNSequenceRequestHandler()
        var inputObs = VNDetectedObjectObservation(boundingBox: clamp01(seedBox))
        let total = max(CMTimeGetSeconds(duration), 1e-3)
        let step = 1.0 / 30.0
        var t = seedTime + step
        var missStreak = 0

        while t < total {
            let cm = CMTime(seconds: t, preferredTimescale: 600)
            let cgImage = try generator.copyCGImage(at: cm, actualTime: nil)
            let equirectTex = try TextureIO.makeTexture(from: cgImage, device: reframeEngine.device)
            let perspective = try reframeEngine.reframe(
                equirect: equirectTex,
                outputWidth: trackW,
                outputHeight: trackH,
                pose: pose
            )
            let perspImage = try makeCGImage(from: perspective)

            let trackReq = VNTrackObjectRequest(detectedObjectObservation: inputObs)
            trackReq.trackingLevel = .accurate
            do {
                try seq.perform([trackReq], on: perspImage)
            } catch {
                break
            }

            guard let result = trackReq.results?.first as? VNDetectedObjectObservation else {
                break
            }

            let box = result.boundingBox
            let conf = result.confidence
            let center = CGPoint(x: box.midX, y: box.midY)
            let area = box.width * box.height
            let inFrame = box.minX > 0.02 && box.maxX < 0.98 && box.minY > 0.02 && box.maxY < 0.98
            let lost = conf < 0.25 || area < 0.002 || area > 0.85 || !inFrame
                || center.x < 0.05 || center.x > 0.95 || center.y < 0.05 || center.y > 0.95

            if lost {
                missStreak += 1
                if missStreak >= 2 { break }
                t += step
                onProgress?(min(t / total, 1))
                continue
            }
            missStreak = 0

            let uv = perspectivePointToEquirectUV(center, pose: pose, aspect: aspect)
            samples.append(
                SubjectSample(
                    timeSeconds: t,
                    equirectUV: uv,
                    boxSize: .init(Float(box.width), Float(box.height))
                )
            )
            inputObs = result
            onProgress?(min(t / total, 1))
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
            (1 - Float(point.y)) * 2 - 1
        )
        var ndcAspect = ndc
        ndcAspect.x *= aspect
        let fov = pose.fovDeg * .pi / 180
        var dir = unproject(ndcAspect, fov: fov, projection: pose.projection)
        dir = rotateYPR(dir, pan: pose.panDeg * .pi / 180, tilt: pose.tiltDeg * .pi / 180, roll: pose.rollDeg * .pi / 180)
        let lon = atan2(dir.x, dir.z)
        let lat = asin(max(-1, min(1, dir.y)))
        var u = lon / (2 * .pi) + 0.5
        if u < 0 { u += 1 }
        if u >= 1 { u -= 1 }
        let v = 0.5 - lat / .pi
        return .init(u, v)
    }

    /// Project equirect UV into the current preview (Vision bottom-left). Nil if off-screen / behind camera.
    public static func equirectUVToPerspectivePoint(
        _ uv: SIMD2<Float>,
        pose: CameraPose,
        aspect: Float
    ) -> CGPoint? {
        let lon = (uv.x - 0.5) * 2 * Float.pi
        let lat = (0.5 - uv.y) * Float.pi
        let cl = cos(lat)
        var dir = SIMD3<Float>(cl * sin(lon), sin(lat), cl * cos(lon))
        // Inverse rotateYPR: undo pan, then tilt, then roll.
        dir = rotateYPR(dir, pan: -pose.panDeg * .pi / 180, tilt: 0, roll: 0)
        dir = rotateYPR(dir, pan: 0, tilt: -pose.tiltDeg * .pi / 180, roll: 0)
        dir = rotateYPR(dir, pan: 0, tilt: 0, roll: -pose.rollDeg * .pi / 180)

        let fov = pose.fovDeg * .pi / 180
        guard let ndcAspect = project(dir, fov: fov, projection: pose.projection) else { return nil }
        let ndcX = ndcAspect.x / max(aspect, 1e-4)
        let ndcY = ndcAspect.y
        let x = CGFloat(ndcX * 0.5 + 0.5)
        let y = CGFloat(1 - (ndcY * 0.5 + 0.5))
        guard x >= 0, x <= 1, y >= 0, y <= 1 else { return nil }
        return CGPoint(x: x, y: y)
    }

    // MARK: - Projection (matches Reframe.metal)

    private static func unproject(_ ndc: SIMD2<Float>, fov: Float, projection: ReframeProjection) -> SIMD3<Float> {
        let t = tan(fov * 0.5)
        switch projection {
        case .rectilinear:
            return simd_normalize(SIMD3<Float>(ndc.x * t, -ndc.y * t, 1))
        case .stereographic, .tinyPlanet:
            let p = ndc * t
            let rho2 = simd_dot(p, p)
            return simd_normalize(SIMD3<Float>(2 * p.x, -2 * p.y, 1 - rho2))
        case .panini:
            let x = ndc.x * t
            let y = ndc.y * t
            let d: Float = 1
            let k = x * x / ((d + 1) * (d + 1))
            let lonFactor = (d + 1) / (d + sqrt(max(1 - k, 0)))
            return simd_normalize(SIMD3<Float>(x * lonFactor, -y, 1))
        }
    }

    private static func project(_ dir: SIMD3<Float>, fov: Float, projection: ReframeProjection) -> SIMD2<Float>? {
        let d = simd_normalize(dir)
        let t = tan(fov * 0.5)
        switch projection {
        case .rectilinear:
            guard d.z > 1e-4 else { return nil }
            return SIMD2<Float>((d.x / d.z) / t, -(d.y / d.z) / t)
        case .stereographic, .tinyPlanet:
            // Inverse of normalize(2p, -2p.y, 1-ρ²) with p = ndc*t:
            // d = (2p.x, -2p.y, 1-ρ²)/(1+ρ²) ⇒ ρ²=(1-d.z)/(1+d.z), p.x=d.x*(1+ρ²)/2
            guard d.z > -0.999 else { return nil }
            let rho2 = (1 - d.z) / (1 + d.z)
            guard rho2 >= 0 else { return nil }
            let scale = (1 + rho2) * 0.5
            let px = d.x * scale
            let py = -d.y * scale
            return SIMD2<Float>(px / t, py / t)
        case .panini:
            guard d.z > 1e-4 else { return nil }
            // Approximate inverse with rectilinear for overlay (panini rarely used in Tracker).
            return SIMD2<Float>((d.x / d.z) / t, -(d.y / d.z) / t)
        }
    }

    private static func rotateYPR(_ v: SIMD3<Float>, pan: Float, tilt: Float, roll: Float) -> SIMD3<Float> {
        let cr = cos(roll), sr = sin(roll)
        let vr = SIMD3<Float>(cr * v.x - sr * v.y, sr * v.x + cr * v.y, v.z)
        let ct = cos(tilt), st = sin(tilt)
        let vt = SIMD3<Float>(vr.x, ct * vr.y - st * vr.z, st * vr.y + ct * vr.z)
        let cp = cos(pan), sp = sin(pan)
        return SIMD3<Float>(cp * vt.x + sp * vt.z, vt.y, -sp * vt.x + cp * vt.z)
    }

    private static func clamp01(_ r: CGRect) -> CGRect {
        var b = r
        b.origin.x = min(max(b.origin.x, 0), 0.99)
        b.origin.y = min(max(b.origin.y, 0), 0.99)
        b.size.width = min(max(b.size.width, 0.02), 1 - b.origin.x)
        b.size.height = min(max(b.size.height, 0.02), 1 - b.origin.y)
        return b
    }

    private static func makeCGImage(from texture: MTLTexture) throws -> CGImage {
        var pixels = TextureIO.readPixels(texture)
        // Tracker textures are BGRA; Vision wants RGB-ish. Convert BGRA→RGBA for CGImage.
        for i in stride(from: 0, to: pixels.count, by: 4) {
            let b = pixels[i], r = pixels[i + 2]
            pixels[i] = r
            pixels[i + 2] = b
        }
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
