import SwiftUI
import AppKit
import AVFoundation
import Metal
import MetalKit
import ReframeCore
import UniformTypeIdentifiers

@main
struct TrackerAppMain: App {
    var body: some Scene {
        WindowGroup("MAX Tracker") {
            TrackerRootView()
                .frame(minWidth: 960, minHeight: 640)
        }
    }
}

@MainActor
final class TrackerModel: ObservableObject {
    @Published var status = "Open a stitched equirectangular .mov"
    @Published var pose = CameraPose.default
    @Published var keyframes: [CameraKeyframe] = []
    @Published var detections: [DetectedSubject] = []
    @Published var mediaURL: URL?
    @Published var duration: Double = 0
    @Published var currentTime: Double = 0
    @Published var previewImage: NSImage?

    private var reframeEngine: ReframeEngine?
    private var equirectTexture: MTLTexture?
    private var device: MTLDevice?

    func open() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task { await load(url: url) }
    }

    func load(url: URL) async {
        mediaURL = url
        status = "Loading…"
        do {
            let engine = try ReframeEngine()
            reframeEngine = engine
            device = engine.device
            let asset = AVURLAsset(url: url)
            duration = try await CMTimeGetSeconds(asset.load(.duration))
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            let cg = try gen.copyCGImage(at: .zero, actualTime: nil)
            equirectTexture = try TextureIO.makeTexture(from: cg, device: engine.device)
            try refreshPreview()
            status = url.lastPathComponent
        } catch {
            status = error.localizedDescription
        }
    }

    func refreshPreview() throws {
        guard let engine = reframeEngine, let equirect = equirectTexture else { return }
        let out = try engine.reframe(equirect: equirect, outputWidth: 1280, outputHeight: 720, pose: pose)
        previewImage = nsImage(from: out)
    }

    func detect() {
        guard let engine = reframeEngine, let equirect = equirectTexture else { return }
        do {
            detections = try SubjectTracker.detectSubjects(equirect: equirect, reframeEngine: engine, pose: pose)
            status = "Found \(detections.count) subject(s) — click one to track"
            try refreshPreview()
        } catch {
            status = error.localizedDescription
        }
    }

    func selectSubject(_ subject: DetectedSubject) {
        guard let url = mediaURL else { return }
        status = "Tracking…"
        Task {
            do {
                let engine = try ReframeEngine()
                let track = try await SubjectTracker.trackSubject(
                    assetURL: url,
                    seedTime: currentTime,
                    seedEquirectUV: subject.equirectUV,
                    seedBox: subject.normalizedBox,
                    reframeEngine: engine,
                    fovDeg: pose.fovDeg
                ) { [weak self] p in
                    Task { @MainActor in
                        self?.status = String(format: "Tracking… %.0f%%", p * 100)
                    }
                }
                let keys = KeyframeSynthesis.synthesize(track: track, fovDeg: pose.fovDeg)
                await MainActor.run {
                    self.keyframes = keys
                    self.status = "Tracked \(track.count) samples → \(keys.count) keyframes"
                    if let first = keys.first {
                        self.pose = first.pose
                        try? self.refreshPreview()
                    }
                }
            } catch {
                await MainActor.run { self.status = error.localizedDescription }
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
        pose.panDeg += Float(dx) * pose.fovDeg / 800
        pose.tiltDeg -= Float(dy) * pose.fovDeg / 800
        pose.tiltDeg = min(90, max(-90, pose.tiltDeg))
        try? refreshPreview()
    }

    private func nsImage(from texture: MTLTexture) -> NSImage? {
        guard let cg = try? SubjectTrackerBridge.cgImage(texture) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}

enum SubjectTrackerBridge {
    static func cgImage(_ texture: MTLTexture) throws -> CGImage {
        let pixels = TextureIO.readPixels(texture)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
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

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Button("Open…") { model.open() }
                Button("Detect Subjects") { model.detect() }
                    .disabled(model.mediaURL == nil)
                Button("Export FCPXML") { model.exportFCPXML() }
                    .disabled(model.keyframes.isEmpty)
                Spacer()
                Text(model.status).foregroundStyle(.secondary)
            }
            .padding(8)

            HStack(alignment: .top) {
                ZStack {
                    if let img = model.previewImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .gesture(DragGesture().onChanged { value in
                                model.panBy(dx: value.translation.width / 20, dy: value.translation.height / 20)
                            })
                    } else {
                        Color.black.opacity(0.85)
                        Text("No clip loaded").foregroundStyle(.white)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                VStack(alignment: .leading, spacing: 8) {
                    Text("Camera").font(.headline)
                    labeledSlider("Pan", value: $model.pose.panDeg, range: -180...180)
                    labeledSlider("Tilt", value: $model.pose.tiltDeg, range: -90...90)
                    labeledSlider("FOV", value: $model.pose.fovDeg, range: 20...160)
                    Button("Apply Pose") { try? model.refreshPreview() }

                    Divider()
                    Text("Detections").font(.headline)
                    ForEach(model.detections) { d in
                        Button("Subject \(d.confidence, specifier: "%.2f") @ (\(d.equirectUV.x, specifier: "%.2f"), \(d.equirectUV.y, specifier: "%.2f"))") {
                            model.selectSubject(d)
                        }
                    }

                    Divider()
                    Text("Keyframes (\(model.keyframes.count))").font(.headline)
                    List(model.keyframes) { kf in
                        Text(String(format: "t=%.2fs  pan=%.1f tilt=%.1f fov=%.0f",
                                       kf.timeSeconds, kf.pose.panDeg, kf.pose.tiltDeg, kf.pose.fovDeg))
                    }
                }
                .frame(width: 320)
                .padding(8)
            }
        }
    }

    private func labeledSlider(_ title: String, value: Binding<Float>, range: ClosedRange<Float>) -> some View {
        VStack(alignment: .leading) {
            Text("\(title): \(value.wrappedValue, specifier: "%.1f")")
            Slider(value: value, in: range)
        }
    }
}
