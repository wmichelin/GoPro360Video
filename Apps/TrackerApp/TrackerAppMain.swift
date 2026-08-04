import SwiftUI
import AppKit
import AVFoundation
import Metal
import MetalKit
import ReframeCore
import UniformTypeIdentifiers

@main
struct TrackerAppMain: App {
    @NSApplicationDelegateAdaptor(TrackerAppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("MAX Tracker") {
            TrackerRootView()
                .frame(minWidth: 1100, minHeight: 720)
        }
    }
}

final class TrackerAppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // SwiftPM executables default to accessory activation and stay behind other apps.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        for window in NSApp.windows {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
final class TrackerModel: ObservableObject {
    @Published var status = "Open a stitched equirectangular .mov"
    @Published var pose = CameraPose(
        panDeg: 0,
        tiltDeg: 0,
        rollDeg: 0,
        fovDeg: 55,
        projection: .stereographic
    )
    @Published var keyframes: [CameraKeyframe] = []
    @Published var segments: [TrackSegment] = []
    @Published var detections: [DetectedSubject] = []
    @Published var mediaURL: URL?
    @Published var duration: Double = 0
    @Published var currentTime: Double = 0
    @Published var previewImage: NSImage?
    @Published var autoZoom = false
    @Published var easeSeconds: Double = 0.5
    @Published var aspectPreset: AspectPreset = .sixteenNine
    @Published var useCustomFraming = false
    @Published var customWidth: String = "1920"
    @Published var customHeight: String = "1080"
    @Published var longEdge: Int = 1920
    @Published var useHEVC = true
    @Published var isBusy = false
    @Published var isPlaying = false
    @Published var isBuffering = false
    /// Optional: inspect the raw 2:1 equirect source. Default is framed camera view.
    @Published var showSourceUnwrap = false

    private var reframeEngine: ReframeEngine?
    private var equirectTexture: MTLTexture?
    private var device: MTLDevice?
    private var asset: AVURLAsset?
    private var imageGenerator: AVAssetImageGenerator?
    private var playbackTask: Task<Void, Never>?
    /// Bumps on pause so in-flight background frames are discarded.
    private var playbackGeneration = 0
    private let playbackFPS: Double = 30
    /// Decode + Metal reframe off the main thread (play used to beachball the UI).
    private let previewQueue = DispatchQueue(
        label: "com.gopro360kit.tracker.preview",
        qos: .userInitiated
    )
    private let playbackPreviewLongEdge = 1280
    /// Pre-rendered playhead frames (index = frame number at `playbackFPS`).
    private var playbackCache: [NSImage] = []
    private var playbackCacheFingerprint: String = ""

    var framing: OutputFraming {
        if useCustomFraming,
           let w = Int(customWidth), let h = Int(customHeight),
           let f = try? OutputFraming.custom(width: w, height: h) {
            return f
        }
        return OutputFraming.preset(aspectPreset, longEdge: longEdge)
    }

    var previewAspect: CGFloat {
        if showSourceUnwrap { return 2.0 }
        return CGFloat(framing.width) / CGFloat(max(framing.height, 1))
    }

    func open() {
        pause()
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await load(url: url) }
    }

    func load(url: URL) async {
        pause()
        invalidatePlaybackCache()
        mediaURL = url
        status = "Loading…"
        segments = []
        keyframes = []
        detections = []
        do {
            let engine = try ReframeEngine()
            reframeEngine = engine
            device = engine.device
            let asset = AVURLAsset(url: url)
            self.asset = asset
            duration = try await CMTimeGetSeconds(asset.load(.duration))
            currentTime = 0
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceAfter = .zero
            gen.requestedTimeToleranceBefore = .zero
            imageGenerator = gen
            try await refreshFrame(at: 0)
            status = url.lastPathComponent
        } catch {
            status = error.localizedDescription
        }
    }

    func togglePlayback() {
        if isPlaying || isBuffering { pause() } else { play() }
    }

    func play() {
        guard mediaURL != nil, !isBusy, duration > 0 else { return }
        if currentTime >= duration - 0.02 {
            currentTime = 0
        }
        playbackTask?.cancel()
        playbackGeneration += 1
        let generation = playbackGeneration
        let startTime = currentTime
        playbackTask = Task { [weak self] in
            guard let self else { return }
            let ready = await self.ensurePlaybackCache(generation: generation)
            guard ready, generation == self.playbackGeneration else { return }
            await self.playbackLoopFromCache(generation: generation, startTime: startTime)
        }
    }

    func pause() {
        let wasPlaying = isPlaying || isBuffering
        playbackGeneration += 1
        isPlaying = false
        isBuffering = false
        playbackTask?.cancel()
        playbackTask = nil
        setGeneratorTolerance(playing: false)
        imageGenerator?.maximumSize = .zero
        // Restore full-res scrub texture after low-res playback frames.
        if wasPlaying {
            let t = currentTime
            if !keyframes.isEmpty {
                pose = KeyframeSynthesis.pose(at: t, in: keyframes)
            }
            Task { try? await self.refreshFrame(at: t) }
        }
    }

    func scrub(to time: Double) {
        pause()
        currentTime = min(max(0, time), max(duration, 0))
        Task {
            do {
                try await refreshFrame(at: currentTime)
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func invalidatePlaybackCache() {
        playbackCache = []
        playbackCacheFingerprint = ""
    }

    /// Call when lens / aspect / unwrap changes so the next Play rebuilds its buffer.
    func invalidatePlaybackCacheForSettings() {
        invalidatePlaybackCache()
    }

    private func playbackFingerprint() -> String {
        let f = framing
        var parts: [String] = [
            String(duration),
            showSourceUnwrap ? "1" : "0",
            "\(f.width)x\(f.height)",
            "\(pose.projection.rawValue)",
            String(playbackPreviewLongEdge),
        ]
        if keyframes.isEmpty {
            parts.append(String(format: "p%.2f_t%.2f_r%.2f_f%.1f", pose.panDeg, pose.tiltDeg, pose.rollDeg, pose.fovDeg))
        } else {
            parts.append("k\(keyframes.count)")
            for kf in keyframes {
                parts.append(String(
                    format: "%.3f:%.2f:%.2f:%.2f:%.1f:%d",
                    kf.timeSeconds, kf.pose.panDeg, kf.pose.tiltDeg, kf.pose.rollDeg, kf.pose.fovDeg,
                    kf.pose.projection.rawValue
                ))
            }
        }
        return parts.joined(separator: "|")
    }

    /// Build (or reuse) a full-clip preview cache, then play is just blitting frames.
    @discardableResult
    private func ensurePlaybackCache(generation: Int) async -> Bool {
        let fingerprint = playbackFingerprint()
        if fingerprint == playbackCacheFingerprint, !playbackCache.isEmpty {
            return true
        }

        guard let gen = imageGenerator, let engine = reframeEngine else { return false }
        isBuffering = true
        status = "Buffering preview…"
        setGeneratorTolerance(playing: true)
        imageGenerator?.maximumSize = CGSize(
            width: CGFloat(playbackPreviewLongEdge * 2),
            height: CGFloat(playbackPreviewLongEdge)
        )

        let frameCount = max(1, Int(ceil(duration * playbackFPS)))
        let keys = keyframes
        let basePose = pose
        let unwrap = showSourceUnwrap
        let full = framing
        let scale = min(1.0, Double(playbackPreviewLongEdge) / Double(max(full.width, full.height)))
        let outW = max(16, (Int((Double(full.width) * scale).rounded()) / 2) * 2)
        let outH = max(16, (Int((Double(full.height) * scale).rounded()) / 2) * 2)
        let step = 1.0 / playbackFPS

        nonisolated(unsafe) let generator = gen
        let reframe = engine

        var frames: [NSImage] = []
        frames.reserveCapacity(frameCount)

        for i in 0..<frameCount {
            if Task.isCancelled || generation != playbackGeneration {
                isBuffering = false
                imageGenerator?.maximumSize = .zero
                setGeneratorTolerance(playing: false)
                return false
            }
            let t = min(Double(i) * step, max(duration - 1e-3, 0))
            let playPose = keys.isEmpty ? basePose : KeyframeSynthesis.pose(at: t, in: keys)

            let image: NSImage? = await withCheckedContinuation { continuation in
                previewQueue.async {
                    do {
                        let cm = CMTime(seconds: t, preferredTimescale: 600)
                        let cg = try generator.copyCGImage(at: cm, actualTime: nil)
                        let equirect = try TextureIO.makeTexture(from: cg, device: reframe.device)
                        if unwrap {
                            continuation.resume(returning: SubjectTrackerBridge.nsImage(from: equirect, assumeBGRA: true))
                        } else {
                            let out = try reframe.reframe(
                                equirect: equirect,
                                outputWidth: outW,
                                outputHeight: outH,
                                pose: playPose
                            )
                            continuation.resume(returning: SubjectTrackerBridge.nsImage(from: out, assumeBGRA: false))
                        }
                    } catch {
                        continuation.resume(returning: nil)
                    }
                }
            }

            guard let image else {
                status = "Buffering failed"
                isBuffering = false
                imageGenerator?.maximumSize = .zero
                setGeneratorTolerance(playing: false)
                return false
            }
            frames.append(image)
            if i % 3 == 0 || i + 1 == frameCount {
                status = String(format: "Buffering preview… %.0f%%", Double(i + 1) / Double(frameCount) * 100)
            }
        }

        guard generation == playbackGeneration else {
            isBuffering = false
            return false
        }
        playbackCache = frames
        playbackCacheFingerprint = fingerprint
        isBuffering = false
        status = mediaURL?.lastPathComponent ?? "Ready"
        imageGenerator?.maximumSize = .zero
        setGeneratorTolerance(playing: false)
        return true
    }

    private func setGeneratorTolerance(playing: Bool) {
        guard let gen = imageGenerator else { return }
        if playing {
            let tol = CMTime(seconds: 1.0 / playbackFPS, preferredTimescale: 600)
            gen.requestedTimeToleranceBefore = tol
            gen.requestedTimeToleranceAfter = tol
        } else {
            gen.requestedTimeToleranceBefore = .zero
            gen.requestedTimeToleranceAfter = .zero
        }
    }

    /// Real-time playback from the preloaded cache (no decode on the hot path).
    private func playbackLoopFromCache(generation: Int, startTime: Double) async {
        guard !playbackCache.isEmpty else { return }
        isPlaying = true
        let step = 1.0 / playbackFPS
        var index = max(0, Int((startTime / step).rounded(.down)))
        if index >= playbackCache.count { index = 0 }
        let wallStart = Date()
        var framesShown = 0

        while !Task.isCancelled {
            guard isPlaying, generation == playbackGeneration else { break }
            if index >= playbackCache.count {
                currentTime = duration
                isPlaying = false
                playbackTask = nil
                if !keyframes.isEmpty {
                    pose = KeyframeSynthesis.pose(at: duration, in: keyframes)
                }
                try? await refreshFrame(at: duration)
                break
            }

            let mediaTime = min(Double(index) * step, duration)
            currentTime = mediaTime
            previewImage = playbackCache[index]
            index += 1
            framesShown += 1

            let idealWall = wallStart.addingTimeInterval(Double(framesShown) * step)
            let delay = idealWall.timeIntervalSinceNow
            if delay > 0.0005 {
                try? await Task.sleep(for: .seconds(delay))
            } else {
                await Task.yield()
            }
        }
    }

    func refreshFrame(at time: Double) async throws {
        guard let gen = imageGenerator, let engine = reframeEngine else { return }
        // Still sync decode, but scrub/pause only — not a 30fps main-thread loop.
        nonisolated(unsafe) let generator = gen
        let cg: CGImage = try await withCheckedThrowingContinuation { continuation in
            previewQueue.async {
                do {
                    let cm = CMTime(seconds: time, preferredTimescale: 600)
                    let image = try generator.copyCGImage(at: cm, actualTime: nil)
                    continuation.resume(returning: image)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        equirectTexture = try TextureIO.makeTexture(from: cg, device: engine.device)
        if !keyframes.isEmpty {
            pose = KeyframeSynthesis.pose(at: time, in: keyframes)
        }
        try refreshPreview()
    }

    func refreshPreview() throws {
        // While playing, preview images are produced on `previewQueue` with the
        // correct frame+pose baked in. Refreshing here would reframe the last
        // scrubbed equirect (often t=0) with a newer pose and flicker.
        guard !isPlaying else { return }
        guard let engine = reframeEngine, let equirect = equirectTexture else { return }
        if showSourceUnwrap {
            previewImage = nsImage(from: equirect, flipVertical: false, assumeBGRA: true)
            return
        }
        let out = try engine.reframe(
            equirect: equirect,
            outputWidth: framing.width,
            outputHeight: framing.height,
            pose: pose
        )
        previewImage = nsImage(from: out, flipVertical: false, assumeBGRA: false)
    }

    func detect() {
        pause()
        guard let engine = reframeEngine, let equirect = equirectTexture else { return }
        do {
            detections = try SubjectTracker.detectSubjects(
                equirect: equirect,
                reframeEngine: engine,
                pose: pose,
                perspectiveSize: .init(framing.width, framing.height)
            )
            status = "Found \(detections.count) subject(s) — click one in the view"
            try refreshPreview()
        } catch {
            status = error.localizedDescription
        }
    }

    func clickPreview(normalizedSwiftUI: CGPoint) {
        // Framed camera view: UI top-left → Vision bottom-left → equirect UV.
        let vision = CGPoint(x: normalizedSwiftUI.x, y: 1 - normalizedSwiftUI.y)
        let aspect = Float(framing.width) / Float(max(framing.height, 1))
        let uv = SubjectTracker.perspectivePointToEquirectUV(vision, pose: pose, aspect: aspect)
        let box = CGRect(
            x: max(0, vision.x - 0.08),
            y: max(0, vision.y - 0.12),
            width: 0.16,
            height: 0.24
        )
        track(subject: DetectedSubject(equirectUV: uv, normalizedBox: box, confidence: 1), append: true)
    }

    func selectSubject(_ subject: DetectedSubject) {
        track(subject: subject, append: true)
    }

    func clearSegments() {
        pause()
        invalidatePlaybackCache()
        segments = []
        keyframes = []
        status = "Cleared segments"
    }

    func recomputeMerged() {
        keyframes = SegmentTimeline.mergedKeyframes(
            segments: segments,
            easeSeconds: easeSeconds
        )
        invalidatePlaybackCache()
        if !keyframes.isEmpty {
            pose = KeyframeSynthesis.pose(at: currentTime, in: keyframes)
            try? refreshPreview()
        }
    }

    private func track(subject: DetectedSubject, append: Bool) {
        guard let url = mediaURL else { return }
        pause()
        isBusy = true
        status = "Tracking…"
        let seedTime = currentTime
        let zoom = autoZoom
        let fov = pose.fovDeg
        Task {
            do {
                let engine = try ReframeEngine()
                let track = try await SubjectTracker.trackSubject(
                    assetURL: url,
                    seedTime: seedTime,
                    seedEquirectUV: subject.equirectUV,
                    seedBox: subject.normalizedBox,
                    reframeEngine: engine,
                    fovDeg: fov
                ) { [weak self] p in
                    Task { @MainActor in
                        self?.status = String(format: "Tracking… %.0f%%", p * 100)
                    }
                }
                var keys = KeyframeSynthesis.synthesize(
                    track: track,
                    fovDeg: fov,
                    autoZoom: zoom
                )
                // Keep the working lens (fishbowl vs rectilinear) on exported keyframes.
                for i in keys.indices {
                    keys[i].pose.projection = self.pose.projection
                }
                let endTime = track.last?.timeSeconds ?? seedTime
                let segment = TrackSegment(
                    startTime: seedTime,
                    endTime: endTime,
                    keyframes: keys
                )
                await MainActor.run {
                    if append {
                        self.segments.append(segment)
                    } else {
                        self.segments = [segment]
                    }
                    self.recomputeMerged()
                    self.isBusy = false
                    self.status = "Segment \(self.segments.count): \(track.count) samples → \(keys.count) keys"
                    // Warm the play cache so Play is smooth after tracking.
                    let gen = self.playbackGeneration
                    Task { _ = await self.ensurePlaybackCache(generation: gen) }
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.status = error.localizedDescription
                }
            }
        }
    }

    func exportFlat() {
        guard let url = mediaURL else { return }
        pause()
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "_flat.mov"
        guard panel.runModal() == .OK, let out = panel.url else { return }
        isBusy = true
        status = "Export…"
        let framing = self.framing
        let keys = keyframes
        let hevc = useHEVC
        Task {
            do {
                try await FlatVideoExporter.export(
                    equirectURL: url,
                    outputURL: out,
                    keyframes: keys,
                    options: FlatExportOptions(framing: framing, useHEVC: hevc) { p in
                        Task { @MainActor in
                            self.status = String(format: "Export… %.0f%%", p * 100)
                        }
                    }
                )
                await MainActor.run {
                    self.isBusy = false
                    self.status = "Wrote \(out.lastPathComponent)"
                    NSWorkspace.shared.activateFileViewerSelecting([out])
                }
            } catch {
                await MainActor.run {
                    self.isBusy = false
                    self.status = error.localizedDescription
                }
            }
        }
    }

    func exportFCPXML() {
        guard let url = mediaURL else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "fcpxml") ?? .xml]
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + ".fcpxml"
        guard panel.runModal() == .OK, let out = panel.url else { return }
        do {
            try FCPXMLExporter.write(
                mediaURL: url,
                keyframes: keyframes,
                durationSeconds: duration,
                to: out
            )
            status = "Wrote \(out.lastPathComponent)"
            NSWorkspace.shared.activateFileViewerSelecting([out])
        } catch {
            status = error.localizedDescription
        }
    }

    func panBy(dx: CGFloat, dy: CGFloat) {
        guard !isPlaying else { return }
        // X: camera yaw follows drag. Y: grab-the-sphere (drag down looks down).
        pose.panDeg += Float(dx) * pose.fovDeg / 400
        pose.tiltDeg += Float(dy) * pose.fovDeg / 400
        pose.tiltDeg = min(89, max(-89, pose.tiltDeg))
        try? refreshPreview()
    }

    private func nsImage(
        from texture: MTLTexture,
        flipVertical: Bool = false,
        assumeBGRA: Bool = false
    ) -> NSImage? {
        guard let cg = try? SubjectTrackerBridge.cgImage(
            texture,
            flipVertical: flipVertical,
            assumeBGRA: assumeBGRA
        ) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

enum SubjectTrackerBridge {
    static func nsImage(from texture: MTLTexture, assumeBGRA: Bool) -> NSImage? {
        guard let cg = try? cgImage(texture, flipVertical: false, assumeBGRA: assumeBGRA) else {
            return nil
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    static func cgImage(
        _ texture: MTLTexture,
        flipVertical: Bool = false,
        assumeBGRA: Bool = false
    ) throws -> CGImage {
        var pixels = TextureIO.readPixels(texture)
        if flipVertical {
            let stride = texture.width * 4
            var flipped = [UInt8](repeating: 0, count: pixels.count)
            for y in 0..<texture.height {
                let src = y * stride
                let dst = (texture.height - 1 - y) * stride
                flipped.replaceSubrange(dst..<(dst + stride), with: pixels[src..<(src + stride)])
            }
            pixels = flipped
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo: UInt32 = assumeBGRA
            ? CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            : CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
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

struct TrackerRootView: View {
    @StateObject private var model = TrackerModel()
    @State private var lastDragTranslation: CGSize = .zero

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HStack(alignment: .top, spacing: 0) {
                previewPane
                Divider()
                sidePanel
                    .frame(width: 340)
            }
            Divider()
            timelineBar
        }
    }

    private var toolbar: some View {
        HStack {
            Button("Open…") { model.open() }
            Button("Detect") { model.detect() }
                .disabled(model.mediaURL == nil || model.isBusy)
            Button("Clear Segments") { model.clearSegments() }
                .disabled(model.segments.isEmpty || model.isBusy)
            Button("Export Flat…") { model.exportFlat() }
                .disabled(model.mediaURL == nil || model.isBusy)
            Menu("More") {
                Button("Export FCPXML…") { model.exportFCPXML() }
                    .disabled(model.keyframes.isEmpty)
            }
            Spacer()
            Text(model.status)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(8)
    }

    private var previewPane: some View {
        GeometryReader { geo in
            ZStack {
                Color.black
                if let img = model.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(model.previewAspect, contentMode: .fit)
                        .frame(maxWidth: geo.size.width, maxHeight: geo.size.height)
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    guard !model.showSourceUnwrap else { return }
                                    let dx = value.translation.width - lastDragTranslation.width
                                    let dy = value.translation.height - lastDragTranslation.height
                                    lastDragTranslation = value.translation
                                    if hypot(value.translation.width, value.translation.height) >= 4 {
                                        model.panBy(dx: dx, dy: dy)
                                    }
                                }
                                .onEnded { value in
                                    let size = geo.size
                                    let aspect = model.previewAspect
                                    let imgW = min(size.width, size.height * aspect)
                                    let imgH = imgW / aspect
                                    let origin = CGPoint(
                                        x: (size.width - imgW) / 2,
                                        y: (size.height - imgH) / 2
                                    )
                                    let lx = (value.location.x - origin.x) / imgW
                                    let ly = (value.location.y - origin.y) / imgH
                                    let wasClick = hypot(
                                        value.translation.width,
                                        value.translation.height
                                    ) < 4
                                    lastDragTranslation = .zero
                                    guard wasClick, lx >= 0, lx <= 1, ly >= 0, ly <= 1 else { return }
                                    model.clickPreview(normalizedSwiftUI: CGPoint(x: lx, y: ly))
                                }
                        )
                } else {
                    Text("No clip loaded").foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sidePanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Text("Camera").font(.headline)
                Picker("Lens", selection: $model.pose.projection) {
                    Text("Fishbowl").tag(ReframeProjection.stereographic)
                    Text("Straight lines").tag(ReframeProjection.rectilinear)
                    Text("Panini").tag(ReframeProjection.panini)
                }
                .onChange(of: model.pose.projection) { _, _ in
                    model.invalidatePlaybackCacheForSettings()
                    try? model.refreshPreview()
                }
                labeledSlider("Pan", value: $model.pose.panDeg, range: -180...180)
                labeledSlider("Tilt", value: $model.pose.tiltDeg, range: -90...90)
                labeledSlider("FOV", value: $model.pose.fovDeg, range: 40...170)
                Toggle("Auto-zoom", isOn: $model.autoZoom)
                Toggle("Show source unwrap", isOn: $model.showSourceUnwrap)
                    .onChange(of: model.showSourceUnwrap) { _, _ in
                        model.invalidatePlaybackCacheForSettings()
                        try? model.refreshPreview()
                    }
                Text("Drag to look · click to track · Fishbowl = spherical warp")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button("Apply Pose") { try? model.refreshPreview() }

                Divider()
                Text("Framing").font(.headline)
                Picker("Aspect", selection: $model.aspectPreset) {
                    ForEach(AspectPreset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .disabled(model.useCustomFraming)
                .onChange(of: model.aspectPreset) { _, _ in
                    model.invalidatePlaybackCacheForSettings()
                    try? model.refreshPreview()
                }
                Toggle("Custom size", isOn: $model.useCustomFraming)
                    .onChange(of: model.useCustomFraming) { _, _ in
                        model.invalidatePlaybackCacheForSettings()
                        try? model.refreshPreview()
                    }
                if model.useCustomFraming {
                    HStack {
                        TextField("W", text: $model.customWidth)
                        TextField("H", text: $model.customHeight)
                        Button("Apply") {
                            model.invalidatePlaybackCacheForSettings()
                            try? model.refreshPreview()
                        }
                    }
                } else {
                    Stepper("Long edge: \(model.longEdge)", value: $model.longEdge, in: 640...3840, step: 160)
                        .onChange(of: model.longEdge) { _, _ in
                            model.invalidatePlaybackCacheForSettings()
                            try? model.refreshPreview()
                        }
                }
                Toggle("Export HEVC", isOn: $model.useHEVC)

                Divider()
                Text("Handoff ease").font(.headline)
                Slider(value: $model.easeSeconds, in: 0...2, step: 0.05) {
                    Text(String(format: "%.2fs", model.easeSeconds))
                }
                .onChange(of: model.easeSeconds) { _, _ in
                    model.recomputeMerged()
                }

                Divider()
                Text("Segments (\(model.segments.count))").font(.headline)
                ForEach(Array(model.segments.enumerated()), id: \.element.id) { idx, seg in
                    Text(String(
                        format: "#%d  %.2f–%.2fs  (%d keys)",
                        idx + 1, seg.startTime, seg.endTime, seg.keyframes.count
                    ))
                    .font(.caption.monospaced())
                }

                Divider()
                Text("Detections").font(.headline)
                ForEach(model.detections) { d in
                    Button(String(
                        format: "Subject %.2f @ (%.2f, %.2f)",
                        d.confidence, d.equirectUV.x, d.equirectUV.y
                    )) {
                        model.selectSubject(d)
                    }
                    .disabled(model.isBusy)
                }

                Divider()
                Text("Keyframes (\(model.keyframes.count))").font(.headline)
                ForEach(model.keyframes.prefix(40)) { kf in
                    Text(String(
                        format: "t=%.2fs  pan=%.1f tilt=%.1f fov=%.0f",
                        kf.timeSeconds, kf.pose.panDeg, kf.pose.tiltDeg, kf.pose.fovDeg
                    ))
                    .font(.caption.monospaced())
                }
                if model.keyframes.count > 40 {
                    Text("… \(model.keyframes.count - 40) more")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
        }
    }

    private var timelineBar: some View {
        HStack(spacing: 12) {
            Button {
                model.togglePlayback()
            } label: {
                Image(systemName: model.isPlaying
                      ? "pause.fill"
                      : (model.isBuffering ? "hourglass" : "play.fill"))
                    .frame(width: 18)
            }
            .keyboardShortcut(.space, modifiers: [])
            .disabled(model.mediaURL == nil || model.isBusy)
            .help(
                model.isPlaying ? "Pause (Space)"
                    : model.isBuffering ? "Buffering… (Space to cancel)"
                    : "Play (Space) — buffers once, then plays smoothly"
            )

            VStack(alignment: .leading, spacing: 4) {
                Slider(
                    value: Binding(
                        get: { model.currentTime },
                        set: { model.scrub(to: $0) }
                    ),
                    in: 0...max(model.duration, 0.001)
                )
                .disabled(model.mediaURL == nil || model.isBusy)
                Text(String(format: "%.2f / %.2fs", model.currentTime, model.duration))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
    }

    private func labeledSlider(
        _ title: String,
        value: Binding<Float>,
        range: ClosedRange<Float>
    ) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(value.wrappedValue, specifier: "%.1f")")
            Slider(value: value, in: range)
            .onChange(of: value.wrappedValue) { _, _ in
                guard !model.isPlaying else { return }
                try? model.refreshPreview()
            }
        }
    }
}
