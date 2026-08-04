import Foundation

public struct FCPXMLExportOptions: Sendable {
    public var projectName: String
    public var effectName: String
    public var effectUID: String
    public var frameDuration: String
    public var interpolation: String

    public init(
        projectName: String = "MAX Reframe",
        effectName: String = "MAX Reframe",
        effectUID: String = "com.gopro360kit.maxreframe",
        frameDuration: String = "1001/30000s",
        interpolation: String = "linear"
    ) {
        self.projectName = projectName
        self.effectName = effectName
        self.effectUID = effectUID
        self.frameDuration = frameDuration
        self.interpolation = interpolation
    }
}

public enum FCPXMLExporter {
    /// Build FCPXML 1.11 with an asset-clip and keyframed MAX Reframe parameters.
    public static func export(
        mediaURL: URL,
        keyframes: [CameraKeyframe],
        durationSeconds: Double,
        options: FCPXMLExportOptions = .init()
    ) -> String {
        let assetID = "r2"
        let formatID = "r1"
        let effectID = "r3"
        let duration = formatFCPTime(durationSeconds)
        let escapedPath = mediaURL.absoluteString
            .replacingOccurrences(of: "&", with: "&amp;")

        var panKeys = ""
        var tiltKeys = ""
        var rollKeys = ""
        var fovKeys = ""
        for kf in keyframes.sorted(by: { $0.timeSeconds < $1.timeSeconds }) {
            let t = formatFCPTime(kf.timeSeconds)
            panKeys += """
                  <keyframe time="\(t)" value="\(kf.pose.panDeg)" interpolation="\(options.interpolation)"/>\n
            """
            tiltKeys += """
                  <keyframe time="\(t)" value="\(kf.pose.tiltDeg)" interpolation="\(options.interpolation)"/>\n
            """
            rollKeys += """
                  <keyframe time="\(t)" value="\(kf.pose.rollDeg)" interpolation="\(options.interpolation)"/>\n
            """
            fovKeys += """
                  <keyframe time="\(t)" value="\(kf.pose.fovDeg)" interpolation="\(options.interpolation)"/>\n
            """
        }

        return """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE fcpxml>
        <fcpxml version="1.11">
            <resources>
                <format id="\(formatID)" name="FFVideoFormat1080p2997" frameDuration="\(options.frameDuration)" width="1920" height="1080"/>
                <asset id="\(assetID)" name="\(mediaURL.deletingPathExtension().lastPathComponent)" start="0s" duration="\(duration)" hasVideo="1" hasAudio="1" format="\(formatID)">
                    <media-rep kind="original-media" src="\(escapedPath)"/>
                </asset>
                <effect id="\(effectID)" name="\(options.effectName)" uid="\(options.effectUID)"/>
            </resources>
            <library>
                <event name="\(options.projectName)">
                    <project name="\(options.projectName)">
                        <sequence format="\(formatID)" duration="\(duration)" tcStart="0s" tcFormat="NDF">
                            <spine>
                                <asset-clip ref="\(assetID)" offset="0s" duration="\(duration)" start="0s" tcFormat="NDF">
                                    <filter-video ref="\(effectID)" name="\(options.effectName)">
                                        <param name="pan" key="pan">
                                            <keyframeAnimation>
        \(panKeys)                    </keyframeAnimation>
                                        </param>
                                        <param name="tilt" key="tilt">
                                            <keyframeAnimation>
        \(tiltKeys)                    </keyframeAnimation>
                                        </param>
                                        <param name="roll" key="roll">
                                            <keyframeAnimation>
        \(rollKeys)                    </keyframeAnimation>
                                        </param>
                                        <param name="fov" key="fov">
                                            <keyframeAnimation>
        \(fovKeys)                    </keyframeAnimation>
                                        </param>
                                    </filter-video>
                                </asset-clip>
                            </spine>
                        </sequence>
                    </project>
                </event>
            </library>
        </fcpxml>
        """
    }

    public static func write(
        mediaURL: URL,
        keyframes: [CameraKeyframe],
        durationSeconds: Double,
        to outputURL: URL,
        options: FCPXMLExportOptions = .init()
    ) throws {
        let xml = export(
            mediaURL: mediaURL,
            keyframes: keyframes,
            durationSeconds: durationSeconds,
            options: options
        )
        try xml.write(to: outputURL, atomically: true, encoding: .utf8)
    }

    private static func formatFCPTime(_ seconds: Double) -> String {
        // Rational 1001/30000 style approximation
        let ticks = Int((seconds * 30000 / 1001).rounded())
        return "\(ticks * 1001)/30000s"
    }
}
