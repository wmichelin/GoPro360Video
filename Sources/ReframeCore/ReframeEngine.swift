import Foundation
import Metal

public enum ReframeProjection: UInt32, Sendable, CaseIterable {
    case rectilinear = 0
    case stereographic = 1
    case panini = 2
    case tinyPlanet = 3

    public var displayName: String {
        switch self {
        case .rectilinear: return "Rectilinear"
        case .stereographic: return "Stereographic"
        case .panini: return "Panini"
        case .tinyPlanet: return "Tiny Planet"
        }
    }
}

public struct CameraPose: Sendable, Equatable {
    public var panDeg: Float
    public var tiltDeg: Float
    public var rollDeg: Float
    public var fovDeg: Float
    public var projection: ReframeProjection

    public init(
        panDeg: Float = 0,
        tiltDeg: Float = 0,
        rollDeg: Float = 0,
        fovDeg: Float = 90,
        projection: ReframeProjection = .rectilinear
    ) {
        self.panDeg = panDeg
        self.tiltDeg = tiltDeg
        self.rollDeg = rollDeg
        self.fovDeg = fovDeg
        self.projection = projection
    }

    public static let `default` = CameraPose()
}

private struct ReframeParamsCPU {
    var outputWidth: UInt32
    var outputHeight: UInt32
    var panRad: Float
    var tiltRad: Float
    var rollRad: Float
    var fovRad: Float
    var projection: UInt32
}

/// Equirectangular → perspective (and friends) reframe engine.
public final class ReframeEngine: @unchecked Sendable {
    public let device: MTLDevice
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let sampler: MTLSamplerState

    public init(device: MTLDevice? = nil) throws {
        guard let device = device ?? MTLCreateSystemDefaultDevice() else {
            throw MetalLibraryError.noDevice
        }
        self.device = device
        guard let queue = device.makeCommandQueue() else {
            throw MetalLibraryError.noDevice
        }
        self.queue = queue
        let library = try MetalShaderCompiler.makeLibrary(device: device)
        guard let fn = library.makeFunction(name: "reframe_equirect") else {
            throw MetalLibraryError.missingFunction("reframe_equirect")
        }
        self.pipeline = try device.makeComputePipelineState(function: fn)
        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.sAddressMode = .repeat
        desc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: desc) else {
            throw MetalLibraryError.noDevice
        }
        self.sampler = sampler
    }

    public func reframe(
        equirect: MTLTexture,
        outputWidth: Int,
        outputHeight: Int,
        pose: CameraPose
    ) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba8Unorm,
            width: outputWidth,
            height: outputHeight,
            mipmapped: false
        )
        desc.usage = [.shaderWrite, .shaderRead]
        desc.storageMode = .shared
        guard let output = device.makeTexture(descriptor: desc) else {
            throw MetalLibraryError.noDevice
        }

        var effective = pose
        if pose.projection == .tinyPlanet {
            effective.tiltDeg = -90
            if effective.fovDeg < 120 { effective.fovDeg = 160 }
            effective.projection = .stereographic
        }

        var params = ReframeParamsCPU(
            outputWidth: UInt32(outputWidth),
            outputHeight: UInt32(outputHeight),
            panRad: effective.panDeg * .pi / 180,
            tiltRad: effective.tiltDeg * .pi / 180,
            rollRad: effective.rollDeg * .pi / 180,
            fovRad: effective.fovDeg * .pi / 180,
            projection: effective.projection.rawValue
        )

        guard let buffer = device.makeBuffer(
            bytes: &params,
            length: MemoryLayout<ReframeParamsCPU>.stride,
            options: .storageModeShared
        ),
        let cmd = queue.makeCommandBuffer(),
        let encoder = cmd.makeComputeCommandEncoder() else {
            throw MetalLibraryError.noDevice
        }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(equirect, index: 0)
        encoder.setTexture(output, index: 1)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setSamplerState(sampler, index: 0)

        let tw = pipeline.threadExecutionWidth
        let th = max(1, pipeline.maxTotalThreadsPerThreadgroup / tw)
        encoder.dispatchThreads(
            MTLSize(width: outputWidth, height: outputHeight, depth: 1),
            threadsPerThreadgroup: MTLSize(width: tw, height: th, depth: 1)
        )
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return output
    }
}
