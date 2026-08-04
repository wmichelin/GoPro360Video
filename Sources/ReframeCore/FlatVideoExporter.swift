import Foundation
import AVFoundation
@preconcurrency import CoreVideo
import CoreMedia
@preconcurrency import Metal

public struct FlatExportOptions: Sendable {
    public var framing: OutputFraming
    public var useHEVC: Bool
    public var progress: (@Sendable (Double) -> Void)?

    public init(
        framing: OutputFraming,
        useHEVC: Bool = false,
        progress: (@Sendable (Double) -> Void)? = nil
    ) {
        self.framing = framing
        self.useHEVC = useHEVC
        self.progress = progress
    }
}

public enum FlatExportError: Error, LocalizedError {
    case noVideo
    case readerFailed(String)
    case writerFailed(String)
    case noMetal

    public var errorDescription: String? {
        switch self {
        case .noVideo: return "No video track in source"
        case .readerFailed(let m): return m
        case .writerFailed(let m): return m
        case .noMetal: return "Metal unavailable"
        }
    }
}

/// Equirectangular clip → flat rectilinear movie at keyframed camera poses.
public enum FlatVideoExporter {
    public static func export(
        equirectURL: URL,
        outputURL: URL,
        keyframes: [CameraKeyframe],
        options: FlatExportOptions
    ) async throws {
        let asset = AVURLAsset(url: equirectURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let videoTrack = videoTracks.first else { throw FlatExportError.noVideo }
        let duration = try await asset.load(.duration)

        let reader = try AVAssetReader(asset: asset)
        let videoOut = AVAssetReaderTrackOutput(
            track: videoTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        videoOut.alwaysCopiesSampleData = true
        guard reader.canAdd(videoOut) else {
            throw FlatExportError.readerFailed("Cannot add video output")
        }
        reader.add(videoOut)

        var audioOut: AVAssetReaderTrackOutput?
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            ao.alwaysCopiesSampleData = false
            if reader.canAdd(ao) {
                reader.add(ao)
                audioOut = ao
            }
        }

        guard reader.startReading() else {
            throw FlatExportError.readerFailed(reader.error?.localizedDescription ?? "startReading")
        }

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let codec: AVVideoCodecType = options.useHEVC ? .hevc : .proRes422
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: options.framing.width,
            AVVideoHeightKey: options.framing.height
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: options.framing.width,
                kCVPixelBufferHeightKey as String: options.framing.height,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
        )
        guard writer.canAdd(videoInput) else {
            throw FlatExportError.writerFailed("Cannot add video input")
        }
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        if audioOut != nil {
            let ai = AVAssetWriterInput(mediaType: .audio, outputSettings: nil)
            ai.expectsMediaDataInRealTime = false
            if writer.canAdd(ai) {
                writer.add(ai)
                audioInput = ai
            }
        }

        guard writer.startWriting() else {
            throw FlatExportError.writerFailed(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        let engine = try ReframeEngine()
        var textureCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, engine.device, nil, &textureCache)
        guard let textureCache else { throw FlatExportError.noMetal }

        let totalSeconds = max(CMTimeGetSeconds(duration), 0.001)
        let keys = keyframes
        let framing = options.framing
        let progress = options.progress
        let writeQueue = DispatchQueue(label: "com.gopro360kit.flat.write")

        let videoPump = FlatVideoPump(
            videoInput: videoInput,
            adaptor: adaptor,
            writer: writer,
            videoOut: videoOut,
            engine: engine,
            textureCache: textureCache,
            keyframes: keys,
            framing: framing,
            totalSeconds: totalSeconds,
            progress: progress
        )

        if let audioOut, let audioInput {
            let audioPump = FlatAudioPump(audioInput: audioInput, audioOut: audioOut)
            async let videoDone: Void = videoPump.run(on: writeQueue)
            async let audioDone: Void = audioPump.run(on: writeQueue)
            try await videoDone
            await audioDone
        } else {
            audioInput?.markAsFinished()
            try await videoPump.run(on: writeQueue)
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw FlatExportError.writerFailed(writer.error?.localizedDescription ?? "finishWriting")
        }
        progress?(1)
    }
}

private final class FlatVideoPump: @unchecked Sendable {
    let videoInput: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let writer: AVAssetWriter
    let videoOut: AVAssetReaderTrackOutput
    let engine: ReframeEngine
    let textureCache: CVMetalTextureCache
    let keyframes: [CameraKeyframe]
    let framing: OutputFraming
    let totalSeconds: Double
    let progress: (@Sendable (Double) -> Void)?

    var finished = false
    var continuation: CheckedContinuation<Void, Error>?
    var metalQueue: DispatchQueue?
    var writeQueue: DispatchQueue?
    var pollTimer: DispatchSourceTimer?
    var inFlight = 0
    let maxInFlight = 2
    var pendingAppends: [(CVPixelBuffer, CMTime, Double)] = []

    init(
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        writer: AVAssetWriter,
        videoOut: AVAssetReaderTrackOutput,
        engine: ReframeEngine,
        textureCache: CVMetalTextureCache,
        keyframes: [CameraKeyframe],
        framing: OutputFraming,
        totalSeconds: Double,
        progress: (@Sendable (Double) -> Void)?
    ) {
        self.videoInput = videoInput
        self.adaptor = adaptor
        self.writer = writer
        self.videoOut = videoOut
        self.engine = engine
        self.textureCache = textureCache
        self.keyframes = keyframes
        self.framing = framing
        self.totalSeconds = totalSeconds
        self.progress = progress
    }

    func run(on queue: DispatchQueue) async throws {
        let metal = DispatchQueue(label: "com.gopro360kit.flat.metal")
        self.writeQueue = queue
        self.metalQueue = metal
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            self.continuation = cont
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(50))
            timer.setEventHandler { [weak self] in self?.pump() }
            timer.resume()
            self.pollTimer = timer
            videoInput.requestMediaDataWhenReady(on: queue) { [self] in
                pump()
            }
        }
    }

    private func finishOK() {
        guard !finished else { return }
        finished = true
        pollTimer?.cancel()
        pollTimer = nil
        videoInput.markAsFinished()
        continuation?.resume()
        continuation = nil
    }

    private func finishErr(_ error: Error) {
        guard !finished else { return }
        finished = true
        pollTimer?.cancel()
        pollTimer = nil
        videoInput.markAsFinished()
        continuation?.resume(throwing: error)
        continuation = nil
    }

    private func pump() {
        if finished { return }

        while videoInput.isReadyForMoreMediaData && !pendingAppends.isEmpty {
            let (pix, time, tSec) = pendingAppends.removeFirst()
            if !adaptor.append(pix, withPresentationTime: time) {
                finishErr(FlatExportError.writerFailed(
                    writer.error?.localizedDescription ?? "append failed"
                ))
                return
            }
            progress?(min(1, tSec / totalSeconds))
        }

        guard let metalQueue else { return }
        while inFlight < maxInFlight && pendingAppends.count < maxInFlight && !finished {
            guard let sample = videoOut.copyNextSampleBuffer() else {
                if inFlight == 0 && pendingAppends.isEmpty {
                    finishOK()
                }
                return
            }
            guard let pix = CMSampleBufferGetImageBuffer(sample) else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            let tSec = CMTimeGetSeconds(pts)
            let pose = keyframes.isEmpty
                ? CameraPose.default
                : KeyframeSynthesis.pose(at: tSec, in: keyframes)
            nonisolated(unsafe) let retained = pix
            inFlight += 1

            metalQueue.async { [self] in
                do {
                    let equirect = try makeTexture(from: retained)
                    let outTex = try engine.reframe(
                        equirect: equirect,
                        outputWidth: framing.width,
                        outputHeight: framing.height,
                        pose: pose
                    )
                    nonisolated(unsafe) let outTexSend = outTex
                    guard let writeQueue else { return }
                    writeQueue.async { [self] in
                        inFlight -= 1
                        if finished { return }
                        do {
                            guard let pool = adaptor.pixelBufferPool else {
                                throw FlatExportError.writerFailed("No pixel buffer pool")
                            }
                            var outPix: CVPixelBuffer?
                            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &outPix)
                            guard let outPix else {
                                throw FlatExportError.writerFailed("pixel buffer alloc")
                            }
                            try copyRGBATexture(outTexSend, toBGRA: outPix)
                            pendingAppends.append((outPix, pts, tSec))
                            pump()
                        } catch {
                            finishErr(error)
                        }
                    }
                } catch {
                    writeQueue?.async { [self] in
                        inFlight -= 1
                        finishErr(error)
                    }
                }
            }
        }
    }

    private func makeTexture(from pixelBuffer: CVPixelBuffer) throws -> MTLTexture {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, textureCache, pixelBuffer, nil, .bgra8Unorm, w, h, 0, &cvTex
        )
        guard status == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else {
            throw FlatExportError.noMetal
        }
        return tex
    }

    private func copyRGBATexture(_ texture: MTLTexture, toBGRA pixelBuffer: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw FlatExportError.writerFailed("pixel buffer base")
        }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let w = texture.width
        let h = texture.height
        var rgba = [UInt8](repeating: 0, count: w * h * 4)
        rgba.withUnsafeMutableBytes { raw in
            texture.getBytes(
                raw.baseAddress!,
                bytesPerRow: w * 4,
                from: MTLRegionMake2D(0, 0, w, h),
                mipmapLevel: 0
            )
        }
        let dst = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<h {
            let srcRow = y * w * 4
            let dstRow = y * bytesPerRow
            for x in 0..<w {
                let si = srcRow + x * 4
                let di = dstRow + x * 4
                dst[di + 0] = rgba[si + 2] // B
                dst[di + 1] = rgba[si + 1] // G
                dst[di + 2] = rgba[si + 0] // R
                dst[di + 3] = rgba[si + 3] // A
            }
        }
    }
}

private final class FlatAudioPump: @unchecked Sendable {
    let audioInput: AVAssetWriterInput
    let audioOut: AVAssetReaderTrackOutput
    var done = false

    init(audioInput: AVAssetWriterInput, audioOut: AVAssetReaderTrackOutput) {
        self.audioInput = audioInput
        self.audioOut = audioOut
    }

    func run(on queue: DispatchQueue) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            audioInput.requestMediaDataWhenReady(on: queue) { [self] in
                if done { return }
                while audioInput.isReadyForMoreMediaData {
                    if let sample = audioOut.copyNextSampleBuffer() {
                        if !audioInput.append(sample) {
                            done = true
                            audioInput.markAsFinished()
                            cont.resume()
                            return
                        }
                    } else {
                        done = true
                        audioInput.markAsFinished()
                        cont.resume()
                        return
                    }
                }
            }
        }
    }
}
