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
    /// User-facing timeline (static + tracking).
    @Published var userKeyframes: [UserKeyframe] = []
    /// Compiled camera path for preview cache + flat export.
    @Published var keyframes: [CameraKeyframe] = []
    @Published var detections: [DetectedSubject] = []
    /// Editable seed box in SwiftUI-normalized preview coords (origin top-left).
    @Published var seedBoxUI: CGRect?
    @Published var selectedKeyframeID: UUID?
    /// When set, the green-box tooltip is editing this keyframe (Hold/Center/Static replace it; trash deletes it).
    /// Nil means the box is a new draft — trash only cancels the box.
    @Published var editingKeyframeID: UUID?
    @Published var mediaURL: URL?
    @Published var duration: Double = 0
    @Published var currentTime: Double = 0
    @Published var previewImage: NSImage?
    @Published var isBusy = false
    @Published var isPlaying = false
    @Published var isBuffering = false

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
    private let useHEVC = true

    var framing: OutputFraming {
        OutputFraming.preset(.sixteenNine, longEdge: 1920)
    }

    var previewAspect: CGFloat {
        CGFloat(framing.width) / CGFloat(max(framing.height, 1))
    }

    var sortedUserKeyframes: [UserKeyframe] {
        userKeyframes.sorted { $0.timeSeconds < $1.timeSeconds }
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
        userKeyframes = []
        keyframes = []
        detections = []
        seedBoxUI = nil
        selectedKeyframeID = nil
        editingKeyframeID = nil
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

    private func playbackFingerprint() -> String {
        let f = framing
        var parts: [String] = [
            String(duration),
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
                        let out = try reframe.reframe(
                            equirect: equirect,
                            outputWidth: outW,
                            outputHeight: outH,
                            pose: playPose
                        )
                        continuation.resume(returning: SubjectTrackerBridge.nsImage(from: out, assumeBGRA: false))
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

    func refreshFrame(at time: Double, applyKeyframePose: Bool = true) async throws {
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
        if applyKeyframePose, !keyframes.isEmpty {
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
            if let first = detections.first {
                setSeed(from: first)
                status = "Found \(detections.count) — adjust box, then Hold / Center / Static"
            } else {
                seedBoxUI = nil
                status = "No subjects found"
            }
            try refreshPreview()
        } catch {
            status = error.localizedDescription
        }
    }

    /// Click places / recenters an editable seed box (does not start tracking).
    func clickPreview(normalizedSwiftUI: CGPoint) {
        let box = CGRect(
            x: min(max(normalizedSwiftUI.x - 0.08, 0), 0.84),
            y: min(max(normalizedSwiftUI.y - 0.12, 0), 0.76),
            width: 0.16,
            height: 0.24
        )
        // New draft — trash cancels the box only (does not delete existing keyframes).
        editingKeyframeID = nil
        seedBoxUI = box
        status = "Hold / Center / Static under the box"
    }

    /// Clicking an existing green box re-arms edit mode for the selected keyframe.
    func reselectSeedBox() {
        if let id = selectedKeyframeID, userKeyframes.contains(where: { $0.id == id }) {
            editingKeyframeID = id
            if let kf = userKeyframes.first(where: { $0.id == id }) {
                status = "Editing \(modeLabel(kf.mode)) — Hold / Center / Static to change"
            }
        } else if seedBoxUI != nil {
            status = "Hold / Center / Static under the box"
        }
    }

    func selectSubject(_ subject: DetectedSubject) {
        setSeed(from: subject)
        status = "Adjust green box, then Hold / Center / Static"
    }

    func setSeed(from subject: DetectedSubject) {
        editingKeyframeID = nil
        seedBoxUI = visionBoxToUI(subject.normalizedBox)
    }

    /// Hold or Center from the seed box tooltip — runs Vision tracking.
    func startTrackingFromSeed(mode: UserKeyframeMode) {
        guard mode == .hold || mode == .center else { return }
        guard let ui = seedBoxUI else {
            status = "Click the preview or Detect a subject first"
            return
        }
        let vision = uiBoxToVision(ui)
        let center = CGPoint(x: vision.midX, y: vision.midY)
        let aspect = Float(framing.width) / Float(max(framing.height, 1))
        let uv = SubjectTracker.perspectivePointToEquirectUV(center, pose: pose, aspect: aspect)
        track(
            subject: DetectedSubject(equirectUV: uv, normalizedBox: vision, confidence: 1),
            mode: mode,
            append: true
        )
    }

    /// Static from the box tooltip — no Vision track; keep the green box visible.
    func addStaticFromBox() {
        pause()
        guard mediaURL != nil else { return }
        let thumb = makeThumbnail(at: currentTime)
        let seedVision = seedBoxUI.map { uiBoxToVision($0) }
        let keepID: UUID
        if let editID = editingKeyframeID,
           let idx = userKeyframes.firstIndex(where: { $0.id == editID }) {
            userKeyframes[idx].mode = .static
            userKeyframes[idx].pose = pose
            userKeyframes[idx].trackSamples = []
            userKeyframes[idx].holdPanDeltaDeg = 0
            userKeyframes[idx].holdTiltDeltaDeg = 0
            userKeyframes[idx].seedBoxVision = seedVision
            userKeyframes[idx].thumbnail = thumb
            userKeyframes[idx].timeSeconds = currentTime
            keepID = editID
        } else {
            let isFirst = userKeyframes.isEmpty
            let kf = UserKeyframe(
                timeSeconds: currentTime,
                mode: .static,
                pose: pose,
                transitionInSeconds: isFirst ? 0 : 0.5,
                seedBoxVision: seedVision,
                thumbnail: thumb
            )
            userKeyframes.append(kf)
            keepID = kf.id
        }
        selectedKeyframeID = keepID
        editingKeyframeID = keepID
        detections = []
        recompile()
        status = String(format: "Static keyframe @ %.2fs", currentTime)
    }

    /// Trash under the box: cancel a new draft, or delete the keyframe being edited.
    func deleteBoxOrKeyframe() {
        pause()
        if let id = editingKeyframeID {
            deleteKeyframe(id: id)
            editingKeyframeID = nil
            seedBoxUI = nil
            detections = []
            return
        }
        seedBoxUI = nil
        detections = []
        status = "Cancelled"
    }

    /// Box to draw while scrubbing/playing after a track (Vision→UI), if subject is in frame.
    func overlayTrackBoxUI(at time: Double) -> CGRect? {
        let samples = activeTrackSamples(at: time)
        guard !samples.isEmpty else { return nil }
        // Past the last sample ⇒ subject was lost — hide the box.
        if let last = samples.map(\.timeSeconds).max(), time > last + 1.0 / 30.0 {
            return nil
        }
        let sorted = samples.sorted { $0.timeSeconds < $1.timeSeconds }
        guard let first = sorted.first, let last = sorted.last else { return nil }
        let sample: SubjectSample
        if time <= first.timeSeconds {
            sample = first
        } else if time >= last.timeSeconds {
            sample = last
        } else {
            var lo = 0, hi = sorted.count - 1
            while lo + 1 < hi {
                let mid = (lo + hi) / 2
                if sorted[mid].timeSeconds <= time { lo = mid } else { hi = mid }
            }
            sample = sorted[lo]
        }
        let aspect = Float(framing.width) / Float(max(framing.height, 1))
        // Match preview: live pose while scrubbing/dragging; compiled pose while playing
        // (published pose is not updated mid-play).
        let drawPose: CameraPose
        if isPlaying, !keyframes.isEmpty {
            drawPose = KeyframeSynthesis.pose(at: time, in: keyframes)
        } else {
            drawPose = pose
        }
        guard let visionPt = SubjectTracker.equirectUVToPerspectivePoint(
            sample.equirectUV, pose: drawPose, aspect: aspect
        ) else { return nil }
        let w = CGFloat(max(sample.boxSize.x, 0.04))
        let h = CGFloat(max(sample.boxSize.y, 0.04))
        let vision = CGRect(x: visionPt.x - w * 0.5, y: visionPt.y - h * 0.5, width: w, height: h)
        return visionBoxToUI(vision)
    }

    /// Samples for the Hold/Center keyframe that owns `time`.
    private func activeTrackSamples(at time: Double) -> [SubjectSample] {
        let sorted = sortedUserKeyframes
        for (i, kf) in sorted.enumerated()
        where (kf.mode == .hold || kf.mode == .center) && !kf.trackSamples.isEmpty {
            let end: Double
            if i + 1 < sorted.count {
                end = sorted[i + 1].timeSeconds
            } else {
                end = max(duration, kf.trackSamples.map(\.timeSeconds).max() ?? kf.timeSeconds)
            }
            if time + 1e-6 >= kf.timeSeconds && time <= end + 1e-6 {
                return kf.trackSamples
            }
        }
        return []
    }

    private func visionBoxToUI(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    private func uiBoxToVision(_ r: CGRect) -> CGRect {
        CGRect(x: r.minX, y: 1 - r.maxY, width: r.width, height: r.height)
    }

    func deleteKeyframe(id: UUID) {
        pause()
        userKeyframes.removeAll { $0.id == id }
        if selectedKeyframeID == id { selectedKeyframeID = nil }
        if editingKeyframeID == id { editingKeyframeID = nil }
        // First keyframe has no incoming transition.
        if let firstID = sortedUserKeyframes.first?.id,
           let idx = userKeyframes.firstIndex(where: { $0.id == firstID }) {
            userKeyframes[idx].transitionInSeconds = 0
        }
        recompile()
        status = "Deleted keyframe"
    }

    func selectKeyframe(_ kf: UserKeyframe) {
        pause()
        selectedKeyframeID = kf.id
        editingKeyframeID = kf.id
        // Restore seed framing + box so Hold / Center / Static can re-run on this keyframe.
        if let vision = kf.seedBoxVision {
            seedBoxUI = visionBoxToUI(vision)
        } else {
            seedBoxUI = CGRect(x: 0.42, y: 0.38, width: 0.16, height: 0.24)
        }
        currentTime = kf.timeSeconds
        // Seed view pose so the green box lines up with the subject again.
        pose = kf.pose
        Task {
            do {
                try await refreshFrame(at: kf.timeSeconds, applyKeyframePose: false)
            } catch {
                status = error.localizedDescription
            }
        }
        status = "Editing \(modeLabel(kf.mode)) — Hold / Center / Static to change"
    }

    private func modeLabel(_ mode: UserKeyframeMode) -> String {
        switch mode {
        case .hold: return "Hold"
        case .center: return "Center"
        case .static: return "Static"
        }
    }

    func setTransitionIn(id: UUID, seconds: Double) {
        guard let idx = userKeyframes.firstIndex(where: { $0.id == id }) else { return }
        let sorted = sortedUserKeyframes
        if sorted.first?.id == id {
            userKeyframes[idx].transitionInSeconds = 0
            return
        }
        userKeyframes[idx].transitionInSeconds = min(2, max(0, seconds))
        recompile()
    }

    func recompile(updatePoseFromTimeline: Bool = true) {
        keyframes = UserTimeline.compile(
            keyframes: userKeyframes,
            duration: duration,
            sampleRate: playbackFPS
        )
        invalidatePlaybackCache()
        if updatePoseFromTimeline, !keyframes.isEmpty {
            pose = KeyframeSynthesis.pose(at: currentTime, in: keyframes)
            try? refreshPreview()
        }
    }

    private func makeThumbnail(at time: Double) -> NSImage? {
        guard let gen = imageGenerator else { return nil }
        let cm = CMTime(seconds: time, preferredTimescale: 600)
        guard let cg = try? gen.copyCGImage(at: cm, actualTime: nil) else { return nil }
        let full = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        let target = NSSize(width: 96, height: 54)
        let thumb = NSImage(size: target)
        thumb.lockFocus()
        NSGraphicsContext.current?.imageInterpolation = .medium
        full.draw(
            in: NSRect(origin: .zero, size: target),
            from: NSRect(origin: .zero, size: full.size),
            operation: .copy,
            fraction: 1
        )
        thumb.unlockFocus()
        return thumb
    }

    private func shortestAngleDelta(from: Float, to: Float) -> Float {
        var d = to - from
        while d > 180 { d -= 360 }
        while d < -180 { d += 360 }
        return d
    }

    private func track(subject: DetectedSubject, mode: UserKeyframeMode, append: Bool) {
        guard let url = mediaURL else { return }
        guard mode == .hold || mode == .center else { return }
        pause()
        isBusy = true
        status = "Tracking…"
        let seedTime = currentTime
        let viewPose = pose
        let seedBox = subject.normalizedBox
        Task {
            do {
                let engine = try ReframeEngine()
                let track = try await SubjectTracker.trackSubject(
                    assetURL: url,
                    seedTime: seedTime,
                    seedEquirectUV: subject.equirectUV,
                    seedBox: subject.normalizedBox,
                    reframeEngine: engine,
                    viewPose: viewPose
                ) { [weak self] p in
                    Task { @MainActor in
                        self?.status = String(format: "Tracking… %.0f%%", p * 100)
                    }
                }
                let thumb = await MainActor.run { self.makeThumbnail(at: seedTime) }
                let editID = await MainActor.run { self.editingKeyframeID }
                await MainActor.run {
                    var holdPan: Float = 0
                    var holdTilt: Float = 0
                    if mode == .hold, let first = track.first {
                        let lookCenter = KeyframeSynthesis.pose(
                            fromEquirectUV: first.equirectUV,
                            fovDeg: viewPose.fovDeg
                        )
                        // Preserve seed view framing: offset from centered look-at.
                        holdPan = self.shortestAngleDelta(from: lookCenter.panDeg, to: viewPose.panDeg)
                        holdTilt = viewPose.tiltDeg - lookCenter.tiltDeg
                    }

                    var lookPose = viewPose
                    if let firstSample = track.first {
                        lookPose = KeyframeSynthesis.pose(
                            fromEquirectUV: firstSample.equirectUV,
                            fovDeg: viewPose.fovDeg
                        )
                        lookPose.projection = viewPose.projection
                        if mode == .hold {
                            lookPose.panDeg += holdPan
                            lookPose.tiltDeg = min(89, max(-89, lookPose.tiltDeg + holdTilt))
                        }
                    }

                    let transition: Double
                    let keepID: UUID
                    if let editID,
                       let idx = self.userKeyframes.firstIndex(where: { $0.id == editID }) {
                        transition = self.userKeyframes[idx].transitionInSeconds
                        keepID = editID
                        self.userKeyframes[idx].mode = mode
                        self.userKeyframes[idx].timeSeconds = seedTime
                        self.userKeyframes[idx].pose = viewPose
                        self.userKeyframes[idx].seedBoxVision = seedBox
                        self.userKeyframes[idx].trackSamples = track
                        self.userKeyframes[idx].holdPanDeltaDeg = holdPan
                        self.userKeyframes[idx].holdTiltDeltaDeg = holdTilt
                        self.userKeyframes[idx].thumbnail = thumb
                    } else {
                        let isFirst = self.userKeyframes.isEmpty
                        transition = isFirst ? 0 : 0.5
                        let kf = UserKeyframe(
                            timeSeconds: seedTime,
                            mode: mode,
                            pose: viewPose,
                            transitionInSeconds: transition,
                            seedBoxVision: seedBox,
                            trackSamples: track,
                            holdPanDeltaDeg: holdPan,
                            holdTiltDeltaDeg: holdTilt,
                            thumbnail: thumb
                        )
                        keepID = kf.id
                        if append {
                            self.userKeyframes.append(kf)
                        } else {
                            self.userKeyframes = [kf]
                        }
                    }

                    self.selectedKeyframeID = keepID
                    self.editingKeyframeID = keepID
                    // Keep the green box on the subject so mode can be changed (e.g. Center → Static).
                    let aspect = Float(self.framing.width) / Float(max(self.framing.height, 1))
                    if let first = track.first,
                       let pt = SubjectTracker.equirectUVToPerspectivePoint(
                        first.equirectUV, pose: lookPose, aspect: aspect
                       ) {
                        let w = CGFloat(max(first.boxSize.x, 0.08))
                        let h = CGFloat(max(first.boxSize.y, 0.08))
                        let vision = CGRect(
                            x: pt.x - w * 0.5,
                            y: pt.y - h * 0.5,
                            width: w,
                            height: h
                        )
                        self.seedBoxUI = self.visionBoxToUI(vision)
                    }
                    // Don't snap pose from mid-ease timeline; keep explicit look-at.
                    self.recompile(updatePoseFromTimeline: false)

                    // Show the mode pose at the seed frame (same time as first sample).
                    self.currentTime = seedTime
                    self.pose = lookPose
                    self.isBusy = false
                    let endTime = track.last?.timeSeconds ?? seedTime
                    let lostEarly = endTime < (self.duration - 0.15)
                    let label = mode == .hold ? "Hold" : "Center"
                    self.status = lostEarly
                        ? String(format: "%@ keyframe @ %.1fs (lost at %.1fs) — change mode under the box", label, seedTime, endTime)
                        : String(format: "%@ keyframe @ %.1fs — change mode under the box", label, seedTime)

                    // Refresh after tracking finishes; do not auto-buffer (that raced the
                    // shared image generator and snapped the viewport mid-rebuild).
                    Task {
                        try? await self.refreshFrame(at: seedTime, applyKeyframePose: false)
                    }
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
        pose.panDeg -= Float(dx) * pose.fovDeg / 400
        pose.tiltDeg -= Float(dy) * pose.fovDeg / 400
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
            let layout = PreviewImageLayout(container: geo.size, aspect: model.previewAspect)
            ZStack {
                Color.black
                if let img = model.previewImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(model.previewAspect, contentMode: .fit)
                        .frame(maxWidth: geo.size.width, maxHeight: geo.size.height)
                        .gesture(cameraDragGesture(layout: layout))

                    // Detection outlines (read-only).
                    ForEach(model.detections) { d in
                        let ui = CGRect(
                            x: d.normalizedBox.minX,
                            y: 1 - d.normalizedBox.maxY,
                            width: d.normalizedBox.width,
                            height: d.normalizedBox.height
                        )
                        NeonBoxShape(normalized: ui, imageFrame: layout.imageFrame)
                            .stroke(Color.green.opacity(0.45), lineWidth: 1.5)
                            .allowsHitTesting(false)
                    }

                    // Editable seed / active track box.
                    if let seed = model.seedBoxUI {
                        EditableNeonTrackBox(
                            box: Binding(
                                get: { model.seedBoxUI ?? .zero },
                                set: { model.seedBoxUI = $0 }
                            ),
                            imageFrame: layout.imageFrame
                        )
                        SeedBoxActionBar(
                            box: seed,
                            imageFrame: layout.imageFrame,
                            isBusy: model.isBusy,
                            onHold: { model.startTrackingFromSeed(mode: .hold) },
                            onCenter: { model.startTrackingFromSeed(mode: .center) },
                            onStatic: { model.addStaticFromBox() },
                            onDelete: { model.deleteBoxOrKeyframe() }
                        )
                    } else if let tracked = model.overlayTrackBoxUI(at: model.currentTime) {
                        NeonBoxShape(normalized: tracked, imageFrame: layout.imageFrame)
                            .stroke(Color(red: 0.2, green: 1.0, blue: 0.3), lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                } else {
                    Text("No clip loaded").foregroundStyle(.white.opacity(0.7))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func cameraDragGesture(layout: PreviewImageLayout) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard !model.isPlaying, !model.isBusy else { return }
                // Don't pan the camera when the pointer is inside the editable box.
                if let box = model.seedBoxUI {
                    let p = layout.normalizedPoint(value.startLocation)
                    if box.insetBy(dx: -0.02, dy: -0.02).contains(p) { return }
                }
                let dx = value.translation.width - lastDragTranslation.width
                let dy = value.translation.height - lastDragTranslation.height
                lastDragTranslation = value.translation
                if hypot(value.translation.width, value.translation.height) >= 4 {
                    model.panBy(dx: dx, dy: dy)
                }
            }
            .onEnded { value in
                let wasClick = hypot(value.translation.width, value.translation.height) < 4
                lastDragTranslation = .zero
                guard wasClick, !model.isBusy else { return }
                let p = layout.normalizedPoint(value.location)
                guard layout.imageFrame.contains(value.location) else { return }
                // Clicking the existing green box re-selects it for mode changes
                // (Static → Center, etc.) instead of starting a new draft.
                if let box = model.seedBoxUI, box.insetBy(dx: -0.02, dy: -0.02).contains(p) {
                    model.reselectSeedBox()
                    return
                }
                model.clickPreview(normalizedSwiftUI: p)
            }
    }

    private var sidePanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Keyframes")
                .font(.headline)
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 8)

            VStack(alignment: .leading, spacing: 6) {
                Text(String(format: "FOV: %.0f°", model.pose.fovDeg))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: $model.pose.fovDeg, in: 40...170)
                    .onChange(of: model.pose.fovDeg) { _, _ in
                        guard !model.isPlaying else { return }
                        try? model.refreshPreview()
                    }
                Text("Click to place box · Hold / Center / Static under it")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.bottom, 10)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    let sorted = model.sortedUserKeyframes
                    ForEach(Array(sorted.enumerated()), id: \.element.id) { index, kf in
                        if index > 0 {
                            transitionRow(for: kf)
                        }
                        keyframeRow(kf)
                    }
                    if sorted.isEmpty {
                        Text("No keyframes yet")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(12)
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private func transitionRow(for kf: UserKeyframe) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.down")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Text("Transition")
                .font(.caption)
                .foregroundStyle(.secondary)
            Slider(
                value: Binding(
                    get: {
                        model.userKeyframes.first(where: { $0.id == kf.id })?.transitionInSeconds
                            ?? kf.transitionInSeconds
                    },
                    set: { model.setTransitionIn(id: kf.id, seconds: $0) }
                ),
                in: 0...2,
                step: 0.05
            )
            Text(String(
                format: "%.2fs",
                model.userKeyframes.first(where: { $0.id == kf.id })?.transitionInSeconds
                    ?? kf.transitionInSeconds
            ))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.03))
    }

    private func keyframeRow(_ kf: UserKeyframe) -> some View {
        let selected = model.selectedKeyframeID == kf.id
        return HStack(alignment: .center, spacing: 10) {
            Group {
                if let thumb = kf.thumbnail {
                    Image(nsImage: thumb)
                        .resizable()
                        .aspectRatio(16 / 9, contentMode: .fill)
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 72, height: 40)
            .clipped()
            .cornerRadius(4)

            VStack(alignment: .leading, spacing: 2) {
                Text(String(format: "%.2fs", kf.timeSeconds))
                    .font(.caption.monospaced())
                Text(modeBadgeTitle(kf.mode))
                    .font(.caption2.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(modeBadgeColor(kf.mode).opacity(0.2))
                    .cornerRadius(4)
            }

            Spacer(minLength: 0)

            Button {
                model.deleteKeyframe(id: kf.id)
            } label: {
                Image(systemName: "trash")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .disabled(model.isBusy)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { model.selectKeyframe(kf) }
    }

    private func modeBadgeTitle(_ mode: UserKeyframeMode) -> String {
        switch mode {
        case .hold: return "Hold"
        case .center: return "Center"
        case .static: return "Static"
        }
    }

    private func modeBadgeColor(_ mode: UserKeyframeMode) -> Color {
        switch mode {
        case .hold: return .orange
        case .center: return .green
        case .static: return .blue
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
}

// MARK: - Track box overlay

private struct PreviewImageLayout {
    let container: CGSize
    let aspect: CGFloat

    var imageFrame: CGRect {
        let imgW = min(container.width, container.height * aspect)
        let imgH = imgW / aspect
        return CGRect(
            x: (container.width - imgW) / 2,
            y: (container.height - imgH) / 2,
            width: imgW,
            height: imgH
        )
    }

    func normalizedPoint(_ p: CGPoint) -> CGPoint {
        let f = imageFrame
        guard f.width > 0, f.height > 0 else { return .zero }
        return CGPoint(x: (p.x - f.minX) / f.width, y: (p.y - f.minY) / f.height)
    }
}

private struct NeonBoxShape: Shape {
    var normalized: CGRect
    var imageFrame: CGRect

    func path(in _: CGRect) -> Path {
        let r = CGRect(
            x: imageFrame.minX + normalized.minX * imageFrame.width,
            y: imageFrame.minY + normalized.minY * imageFrame.height,
            width: normalized.width * imageFrame.width,
            height: normalized.height * imageFrame.height
        )
        return Path(r.integral)
    }
}

/// Compact Hold / Center / Static / trash bar anchored under the seed box.
private struct SeedBoxActionBar: View {
    let box: CGRect
    let imageFrame: CGRect
    let isBusy: Bool
    let onHold: () -> Void
    let onCenter: () -> Void
    let onStatic: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let pixel = CGRect(
            x: imageFrame.minX + box.minX * imageFrame.width,
            y: imageFrame.minY + box.minY * imageFrame.height,
            width: max(box.width * imageFrame.width, 8),
            height: max(box.height * imageFrame.height, 8)
        )
        HStack(spacing: 6) {
            actionButton("Hold", action: onHold)
            actionButton("Center", action: onCenter)
            actionButton("Static", action: onStatic)
            Button(action: onDelete) {
                Image(systemName: "trash")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.red.opacity(0.85))
                    .cornerRadius(5)
            }
            .buttonStyle(.plain)
            .disabled(isBusy)
        }
        .padding(4)
        .background(.ultraThinMaterial)
        .cornerRadius(8)
        .shadow(color: .black.opacity(0.35), radius: 4, y: 2)
        .position(
            x: pixel.midX,
            y: min(pixel.maxY + 22, imageFrame.maxY - 16)
        )
        .allowsHitTesting(!isBusy)
    }

    private func actionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.black.opacity(0.72))
                .cornerRadius(5)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }
}

/// Neon green box with move (interior) + resize (corner handles).
private struct EditableNeonTrackBox: View {
    @Binding var box: CGRect
    let imageFrame: CGRect

    private let neon = Color(red: 0.15, green: 1.0, blue: 0.35)
    private let handle: CGFloat = 10

    private enum Handle: CaseIterable, Hashable {
        case move, topLeft, topRight, bottomLeft, bottomRight
    }

    @State private var active: Handle?
    @State private var startBox: CGRect = .zero

    var body: some View {
        let pixel = CGRect(
            x: imageFrame.minX + box.minX * imageFrame.width,
            y: imageFrame.minY + box.minY * imageFrame.height,
            width: max(box.width * imageFrame.width, 8),
            height: max(box.height * imageFrame.height, 8)
        )

        ZStack(alignment: .topLeading) {
            NeonBoxShape(normalized: box, imageFrame: imageFrame)
                .stroke(neon, lineWidth: 2.5)
                .shadow(color: neon.opacity(0.8), radius: 4)
                .contentShape(NeonBoxShape(normalized: box, imageFrame: imageFrame))
                .gesture(drag(.move))

            ForEach(Array(Handle.allCases.dropFirst()), id: \.self) { h in
                Circle()
                    .fill(neon)
                    .frame(width: handle, height: handle)
                    .shadow(color: neon.opacity(0.9), radius: 3)
                    .position(handlePoint(h, in: pixel))
                    .gesture(drag(h))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handlePoint(_ h: Handle, in r: CGRect) -> CGPoint {
        switch h {
        case .move: return CGPoint(x: r.midX, y: r.midY)
        case .topLeft: return CGPoint(x: r.minX, y: r.minY)
        case .topRight: return CGPoint(x: r.maxX, y: r.minY)
        case .bottomLeft: return CGPoint(x: r.minX, y: r.maxY)
        case .bottomRight: return CGPoint(x: r.maxX, y: r.maxY)
        }
    }

    private func drag(_ handle: Handle) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                if active == nil {
                    active = handle
                    startBox = box
                }
                guard active == handle, imageFrame.width > 1, imageFrame.height > 1 else { return }
                let dx = value.translation.width / imageFrame.width
                let dy = value.translation.height / imageFrame.height
                var b = startBox
                switch handle {
                case .move:
                    b.origin.x += dx
                    b.origin.y += dy
                case .topLeft:
                    b.origin.x += dx
                    b.origin.y += dy
                    b.size.width -= dx
                    b.size.height -= dy
                case .topRight:
                    b.origin.y += dy
                    b.size.width += dx
                    b.size.height -= dy
                case .bottomLeft:
                    b.origin.x += dx
                    b.size.width -= dx
                    b.size.height += dy
                case .bottomRight:
                    b.size.width += dx
                    b.size.height += dy
                }
                box = clampBox(b)
            }
            .onEnded { _ in
                active = nil
            }
    }

    private func clampBox(_ r: CGRect) -> CGRect {
        var b = r
        if b.width < 0.04 {
            b.size.width = 0.04
        }
        if b.height < 0.04 {
            b.size.height = 0.04
        }
        if b.maxX > 1 { b.origin.x = 1 - b.width }
        if b.maxY > 1 { b.origin.y = 1 - b.height }
        b.origin.x = min(max(b.origin.x, 0), 1 - b.width)
        b.origin.y = min(max(b.origin.y, 0), 1 - b.height)
        return b
    }
}
