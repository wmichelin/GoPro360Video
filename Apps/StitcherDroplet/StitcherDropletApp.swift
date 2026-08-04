import SwiftUI
import AppKit
import ReframeCore
import UniformTypeIdentifiers

@main
struct StitcherDropletApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        WindowGroup("GoPro MAX Stitcher") {
            ContentView()
                .frame(minWidth: 420, minHeight: 280)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        Task { @MainActor in
            for url in urls where url.pathExtension.lowercased() == "360" {
                await stitchFile(url)
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

@MainActor
func stitchFile(_ input: URL) async {
    let output = input.deletingPathExtension().appendingPathExtension("stitched").appendingPathExtension("mov")
    // Prefer sibling name: GS010063_stitched.mov
    let preferred = input.deletingPathExtension()
        .appendingPathExtension("") // noop-ish
    let out = input.deletingLastPathComponent()
        .appendingPathComponent(input.deletingPathExtension().lastPathComponent + "_stitched.mov")

    NotificationCenter.default.post(name: .stitchProgress, object: nil, userInfo: [
        "status": "Stitching \(input.lastPathComponent)…"
    ])
    do {
        try await VideoStitcher.stitch(
            inputURL: input,
            outputURL: out,
            options: StitchOptions(applyLeveling: true, useHEVC: false) { p in
                NotificationCenter.default.post(name: .stitchProgress, object: nil, userInfo: [
                    "status": String(format: "Stitching… %.0f%%", p * 100)
                ])
            }
        )
        NotificationCenter.default.post(name: .stitchProgress, object: nil, userInfo: [
            "status": "Done: \(out.lastPathComponent)"
        ])
        NSWorkspace.shared.activateFileViewerSelecting([out])
    } catch {
        NotificationCenter.default.post(name: .stitchProgress, object: nil, userInfo: [
            "status": "Error: \(error.localizedDescription)"
        ])
    }
    _ = output
    _ = preferred
}

extension Notification.Name {
    static let stitchProgress = Notification.Name("stitchProgress")
}

struct ContentView: View {
    @State private var status = "Drop a GoPro MAX .360 file here"
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "video.badge.waveform")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text(status)
                .multilineTextAlignment(.center)
                .padding()
            Button("Choose .360…") {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [UTType(filenameExtension: "360") ?? .data]
                panel.allowsMultipleSelection = false
                if panel.runModal() == .OK, let url = panel.url {
                    Task { await stitchFile(url) }
                }
            }
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isTargeted ? Color.accentColor.opacity(0.15) : Color(nsColor: .windowBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.pathExtension.lowercased() == "360" else { return }
                    Task { @MainActor in
                        await stitchFile(url)
                    }
                }
            }
            return true
        }
        .onReceive(NotificationCenter.default.publisher(for: .stitchProgress)) { note in
            if let s = note.userInfo?["status"] as? String {
                status = s
            }
        }
    }
}
