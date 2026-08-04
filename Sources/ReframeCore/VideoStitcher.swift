import Foundation
import AVFoundation
@preconcurrency import CoreVideo
@preconcurrency import Metal
import CoreMedia

public enum StitcherError: Error, LocalizedError {
    case notA360File(String)
    case trackMismatch(String)
    case readerFailed(String)
    case writerFailed(String)
    case noMetal

    public var errorDescription: String? {
        switch self {
        case .notA360File(let m): return m
        case .trackMismatch(let m): return m
        case .readerFailed(let m): return m
        case .writerFailed(let m): return m
        case .noMetal: return "Metal unavailable"
        }
    }
}

public struct StitchOptions: Sendable {
    public var applyLeveling: Bool
    public var useHEVC: Bool
    /// When > 0, stop after this many output frames (smoke tests).
    public var maxFrames: Int
    public var progress: (@Sendable (Double) -> Void)?

    public init(
        applyLeveling: Bool = true,
        useHEVC: Bool = false,
        maxFrames: Int = 0,
        progress: (@Sendable (Double) -> Void)? = nil
    ) {
        self.applyLeveling = applyLeveling
        self.useHEVC = useHEVC
        self.maxFrames = maxFrames
        self.progress = progress
    }
}

/// End-to-end `.360` → equirectangular ProRes/HEVC pipeline.
public enum VideoStitcher {
    public static func stitch(
        inputURL: URL,
        outputURL: URL,
        options: StitchOptions = StitchOptions()
    ) async throws {
        // AVFoundation rejects the `.360` extension even though the container is MP4.
        let openURL = try mp4Alias(for: inputURL)
        defer {
            if openURL != inputURL {
                try? FileManager.default.removeItem(at: openURL)
            }
        }

        let asset = AVURLAsset(url: openURL)
        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard videoTracks.count >= 2 else {
            throw StitcherError.notA360File(
                "Expected 2 video tracks in a GoPro MAX .360 file, found \(videoTracks.count). Not a 360 file."
            )
        }

        let frontTrack = videoTracks[0]
        let rearTrack = videoTracks[1]
        let frontSize = try await frontTrack.load(.naturalSize)
        let rearSize = try await rearTrack.load(.naturalSize)
        let frontFPS = try await frontTrack.load(.nominalFrameRate)
        let rearFPS = try await rearTrack.load(.nominalFrameRate)
        let duration = try await asset.load(.duration)

        guard abs(frontSize.width - rearSize.width) < 1,
              abs(frontSize.height - rearSize.height) < 1 else {
            throw StitcherError.trackMismatch("Front/rear dimensions differ: \(frontSize) vs \(rearSize)")
        }
        guard abs(frontFPS - rearFPS) < 0.1 else {
            throw StitcherError.trackMismatch("Front/rear frame rates differ: \(frontFPS) vs \(rearFPS)")
        }

        let dims = GoProMaxDimensions(
            inputWidth: Int(frontSize.width.rounded()),
            inputHeight: Int(frontSize.height.rounded())
        )
        let fps = Double(frontFPS == 0 ? 30 : frontFPS)

        let engine = try StitchEngine()
        var leveling: [LevelingSample] = []
        if options.applyLeveling {
            if let gpmd = try? await extractGPMFData(from: asset), !gpmd.isEmpty {
                leveling = (try? GPMFLeveling.parseGRAVPublic(data: gpmd)) ?? []
            }
            let ref = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("Reference/gpmd.bin")
            if leveling.isEmpty, FileManager.default.fileExists(atPath: ref.path) {
                leveling = (try? GPMFLeveling.loadLeveling(gpmdURL: ref)) ?? []
            }
            if !leveling.isEmpty {
                leveling = GPMFLeveling.stabilize(leveling)
            }
        }

        // ONE reader for both video tracks (two readers on one asset deadlock / starve).
        let videoReader = try AVAssetReader(asset: asset)
        let frontOut = AVAssetReaderTrackOutput(
            track: frontTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        let rearOut = AVAssetReaderTrackOutput(
            track: rearTrack,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        frontOut.alwaysCopiesSampleData = true
        rearOut.alwaysCopiesSampleData = true
        guard videoReader.canAdd(frontOut), videoReader.canAdd(rearOut) else {
            throw StitcherError.readerFailed("Cannot add video track outputs")
        }
        videoReader.add(frontOut)
        videoReader.add(rearOut)

        var audioOut: AVAssetReaderTrackOutput?
        let audioReader: AVAssetReader?
        if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
            let ar = try AVAssetReader(asset: asset)
            let ao = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            ao.alwaysCopiesSampleData = false
            if ar.canAdd(ao) {
                ar.add(ao)
                audioOut = ao
                audioReader = ar
            } else {
                audioReader = nil
            }
        } else {
            audioReader = nil
        }

        guard videoReader.startReading() else {
            throw StitcherError.readerFailed(videoReader.error?.localizedDescription ?? "video reader")
        }
        _ = audioReader?.startReading()

        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        let codec: AVVideoCodecType = options.useHEVC ? .hevc : .proRes422
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: codec,
            AVVideoWidthKey: dims.outputWidth,
            AVVideoHeightKey: dims.outputHeight
        ])
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: dims.outputWidth,
                kCVPixelBufferHeightKey as String: dims.outputHeight,
                kCVPixelBufferMetalCompatibilityKey as String: true
            ]
        )
        guard writer.canAdd(videoInput) else {
            throw StitcherError.writerFailed("Cannot add video input")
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
            throw StitcherError.writerFailed(writer.error?.localizedDescription ?? "startWriting")
        }
        writer.startSession(atSourceTime: .zero)

        var textureCache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(nil, nil, engine.device, nil, &textureCache)
        guard let textureCache else { throw StitcherError.noMetal }

        let totalSeconds = CMTimeGetSeconds(duration)
        let writeQueue = DispatchQueue(label: "com.gopro360kit.stitch.write")

        let videoPump = VideoWritePump(
            videoInput: videoInput,
            adaptor: adaptor,
            writer: writer,
            frontOut: frontOut,
            rearOut: rearOut,
            engine: engine,
            textureCache: textureCache,
            fps: fps,
            totalSeconds: totalSeconds,
            applyLeveling: options.applyLeveling,
            leveling: leveling,
            maxFrames: options.maxFrames,
            progress: options.progress
        )

        // AVAssetWriter interleaves tracks: if audio is attached but never fed,
        // the muxer stalls after ~1s of video (~30–40 frames). Pump both together.
        if let audioOut, let audioInput, options.maxFrames == 0 {
            let audioPump = AudioWritePump(audioInput: audioInput, audioOut: audioOut)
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
            throw StitcherError.writerFailed(writer.error?.localizedDescription ?? "finishWriting")
        }
        options.progress?(1)
        injectSphericalMetadataIfAvailable(outputURL)
    }

    /// AVFoundation only accepts known extensions; GoPro's `.360` is MP4 underneath.
    private static func mp4Alias(for url: URL) throws -> URL {
        let ext = url.pathExtension.lowercased()
        if ext == "mp4" || ext == "mov" { return url }
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("mp4")
        do {
            try FileManager.default.linkItem(at: url, to: tmp)
        } catch {
            try FileManager.default.copyItem(at: url, to: tmp)
        }
        return tmp
    }

    public static func extractGPMFData(from asset: AVAsset) async throws -> Data {
        let tracks = try await asset.load(.tracks)
        for track in tracks {
            let formatDescs = try await track.load(.formatDescriptions) as [CMFormatDescription]
            for desc in formatDescs {
                let type = CMFormatDescriptionGetMediaSubType(desc)
                if type == 0x67706D64 { // gpmd
                    let reader = try AVAssetReader(asset: asset)
                    let out = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
                    out.alwaysCopiesSampleData = true
                    reader.add(out)
                    guard reader.startReading() else { continue }
                    var data = Data()
                    while let sample = out.copyNextSampleBuffer(),
                          let block = CMSampleBufferGetDataBuffer(sample) {
                        var length = 0
                        var dataPointer: UnsafeMutablePointer<Int8>?
                        CMBlockBufferGetDataPointer(
                            block, atOffset: 0, lengthAtOffsetOut: nil,
                            totalLengthOut: &length, dataPointerOut: &dataPointer
                        )
                        if let dataPointer, length > 0 {
                            data.append(Data(bytes: dataPointer, count: length))
                        }
                    }
                    if !data.isEmpty { return data }
                }
            }
        }
        return Data()
    }

    fileprivate static func makeTexture(
        from pixelBuffer: CVPixelBuffer,
        cache: CVMetalTextureCache,
        plane: Int
    ) throws -> MTLTexture {
        let w = CVPixelBufferGetWidth(pixelBuffer)
        let h = CVPixelBufferGetHeight(pixelBuffer)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            nil, cache, pixelBuffer, nil, .bgra8Unorm, w, h, plane, &cvTex
        )
        guard status == kCVReturnSuccess, let cvTex, let tex = CVMetalTextureGetTexture(cvTex) else {
            throw StitcherError.noMetal
        }
        return tex
    }

    fileprivate static func copyTexture(_ texture: MTLTexture, to pixelBuffer: CVPixelBuffer) throws {
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw StitcherError.writerFailed("pixel buffer base")
        }
        texture.getBytes(
            base,
            bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
            from: MTLRegionMake2D(0, 0, texture.width, texture.height),
            mipmapLevel: 0
        )
    }

    private static func injectSphericalMetadataIfAvailable(_ url: URL) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = ["python3", "-m", "spatialmedia", "-i", url.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }
}

extension GPMFLeveling {
    public static func parseGRAVPublic(data: Data) throws -> [LevelingSample] {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".gpmd")
        try data.write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }
        return try loadLeveling(gpmdURL: tmp)
    }
}

// MARK: - Writer pumps

private final class VideoWritePump: @unchecked Sendable {
    let videoInput: AVAssetWriterInput
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let writer: AVAssetWriter
    let frontOut: AVAssetReaderTrackOutput
    let rearOut: AVAssetReaderTrackOutput
    let engine: StitchEngine
    let textureCache: CVMetalTextureCache
    let fps: Double
    let totalSeconds: Double
    let applyLeveling: Bool
    let leveling: [LevelingSample]
    let maxFrames: Int
    let progress: (@Sendable (Double) -> Void)?

    var frontPending: CMSampleBuffer?
    var rearPending: CMSampleBuffer?
    var finished = false
    var framesWritten = 0
    var inFlight = 0
    let maxInFlight = 2
    var pendingAppends: [(CVPixelBuffer, CMTime, Double)] = []
    var continuation: CheckedContinuation<Void, Error>?
    var metalQueue: DispatchQueue?
    var writeQueue: DispatchQueue?
    var pollTimer: DispatchSourceTimer?

    init(
        videoInput: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        writer: AVAssetWriter,
        frontOut: AVAssetReaderTrackOutput,
        rearOut: AVAssetReaderTrackOutput,
        engine: StitchEngine,
        textureCache: CVMetalTextureCache,
        fps: Double,
        totalSeconds: Double,
        applyLeveling: Bool,
        leveling: [LevelingSample],
        maxFrames: Int,
        progress: (@Sendable (Double) -> Void)?
    ) {
        self.videoInput = videoInput
        self.adaptor = adaptor
        self.writer = writer
        self.frontOut = frontOut
        self.rearOut = rearOut
        self.engine = engine
        self.textureCache = textureCache
        self.fps = fps
        self.totalSeconds = totalSeconds
        self.applyLeveling = applyLeveling
        self.leveling = leveling
        self.maxFrames = maxFrames
        self.progress = progress
    }

    func run(on queue: DispatchQueue) async throws {
        let metal = DispatchQueue(label: "com.gopro360kit.stitch.metal")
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

        // 1) Append any completed Metal frames while the writer is ready.
        while videoInput.isReadyForMoreMediaData && !pendingAppends.isEmpty {
            let (pix, time, tSec) = pendingAppends.removeFirst()
            if !adaptor.append(pix, withPresentationTime: time) {
                finishErr(StitcherError.writerFailed(
                    writer.error?.localizedDescription ?? "append failed status=\(writer.status.rawValue)"
                ))
                return
            }
            framesWritten += 1
            if totalSeconds > 0 {
                progress?(min(1, tSec / totalSeconds))
            }
            if maxFrames > 0, framesWritten >= maxFrames {
                finishOK()
                return
            }
        }

        // 2) Kick off more Metal work if capacity allows (independent of writer ready).
        guard let metalQueue else { return }
        while inFlight < maxInFlight
                && pendingAppends.count < maxInFlight
                && !finished {
            if maxFrames > 0, framesWritten + inFlight + pendingAppends.count >= maxFrames {
                break
            }

            if frontPending == nil { frontPending = frontOut.copyNextSampleBuffer() }
            if rearPending == nil { rearPending = rearOut.copyNextSampleBuffer() }
            guard let fBuf = frontPending, let rBuf = rearPending else {
                if inFlight == 0 && pendingAppends.isEmpty {
                    finishOK()
                }
                return
            }

            let ft = CMSampleBufferGetPresentationTimeStamp(fBuf)
            let rt = CMSampleBufferGetPresentationTimeStamp(rBuf)
            let half = CMTime(seconds: 0.5 / max(fps, 1), preferredTimescale: 60_000)
            if CMTimeAbsoluteValue(CMTimeSubtract(ft, rt)) > half {
                if CMTimeCompare(ft, rt) < 0 { frontPending = nil } else { rearPending = nil }
                continue
            }

            guard let fPix = CMSampleBufferGetImageBuffer(fBuf),
                  let rPix = CMSampleBufferGetImageBuffer(rBuf) else {
                frontPending = nil
                rearPending = nil
                continue
            }

            nonisolated(unsafe) let fRetained = fPix
            nonisolated(unsafe) let rRetained = rPix
            frontPending = nil
            rearPending = nil
            inFlight += 1

            metalQueue.async { [self] in
                do {
                    let frontTex = try VideoStitcher.makeTexture(from: fRetained, cache: textureCache, plane: 0)
                    let rearTex = try VideoStitcher.makeTexture(from: rRetained, cache: textureCache, plane: 0)
                    let tSec = CMTimeGetSeconds(ft)
                    var roll: Float = 0
                    var pitch: Float = 0
                    if applyLeveling, !leveling.isEmpty {
                        let s = GPMFLeveling.sample(at: tSec, in: leveling)
                        roll = s.rollDeg
                        pitch = s.pitchDeg
                    }
                    let outTex = try engine.stitch(
                        front: frontTex, rear: rearTex, rollDeg: roll, pitchDeg: pitch
                    )
                    nonisolated(unsafe) let outTexSend = outTex
                    guard let writeQueue else { return }
                    // Build a CPU pixel buffer on the metal queue (pool access must be on writer side).
                    writeQueue.async { [self] in
                        inFlight -= 1
                        if finished { return }
                        do {
                            guard let pbPool = adaptor.pixelBufferPool else {
                                throw StitcherError.writerFailed("No pixel buffer pool")
                            }
                            var outPix: CVPixelBuffer?
                            CVPixelBufferPoolCreatePixelBuffer(nil, pbPool, &outPix)
                            guard let outPix else {
                                throw StitcherError.writerFailed("pixel buffer alloc")
                            }
                            try VideoStitcher.copyTexture(outTexSend, to: outPix)
                            pendingAppends.append((outPix, ft, tSec))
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
}

private final class AudioWritePump: @unchecked Sendable {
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
