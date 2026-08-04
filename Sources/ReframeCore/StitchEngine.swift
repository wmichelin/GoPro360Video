import Foundation
import Metal
import CoreGraphics
import CoreVideo

public struct StitchParamsCPU: Sendable {
    public var inputWidth: UInt32
    public var inputHeight: UInt32
    public var outputWidth: UInt32
    public var outputHeight: UInt32
    public var overlapPx: UInt32
    public var rollRad: Float
    public var pitchRad: Float

    public init(dimensions: GoProMaxDimensions, rollDeg: Float = 0, pitchDeg: Float = 0) {
        self.inputWidth = UInt32(dimensions.inputWidth)
        self.inputHeight = UInt32(dimensions.inputHeight)
        self.outputWidth = UInt32(dimensions.outputWidth)
        self.outputHeight = UInt32(dimensions.outputHeight)
        self.overlapPx = UInt32(dimensions.overlapPx)
        self.rollRad = rollDeg * .pi / 180
        self.pitchRad = pitchDeg * .pi / 180
    }
}

/// Metal-backed GoPro MAX dual-EAC → equirectangular stitcher.
public final class StitchEngine: @unchecked Sendable {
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
        guard let fn = library.makeFunction(name: "gopromax_stitch") else {
            throw MetalLibraryError.missingFunction("gopromax_stitch")
        }
        self.pipeline = try device.makeComputePipelineState(function: fn)

        let desc = MTLSamplerDescriptor()
        desc.minFilter = .linear
        desc.magFilter = .linear
        desc.sAddressMode = .clampToEdge
        desc.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(descriptor: desc) else {
            throw MetalLibraryError.noDevice
        }
        self.sampler = sampler
    }

    public func makeTexture(width: Int, height: Int, usage: MTLTextureUsage = [.shaderRead, .shaderWrite]) -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm,
            width: width,
            height: height,
            mipmapped: false
        )
        desc.usage = usage
        desc.storageMode = .shared
        guard let tex = device.makeTexture(descriptor: desc) else {
            fatalError("Failed to allocate Metal texture \(width)x\(height)")
        }
        return tex
    }

    public func stitch(
        front: MTLTexture,
        rear: MTLTexture,
        rollDeg: Float = 0,
        pitchDeg: Float = 0
    ) throws -> MTLTexture {
        let dims = GoProMaxDimensions(inputWidth: front.width, inputHeight: front.height)
        precondition(rear.width == front.width && rear.height == front.height)

        let output = makeTexture(
            width: dims.outputWidth,
            height: dims.outputHeight,
            usage: [.shaderWrite, .shaderRead]
        )

        var params = StitchParamsCPU(dimensions: dims, rollDeg: rollDeg, pitchDeg: pitchDeg)
        guard let buffer = device.makeBuffer(
            bytes: &params,
            length: MemoryLayout<StitchParamsCPU>.stride,
            options: .storageModeShared
        ) else {
            throw MetalLibraryError.noDevice
        }

        guard let cmd = queue.makeCommandBuffer(),
              let encoder = cmd.makeComputeCommandEncoder() else {
            throw MetalLibraryError.noDevice
        }

        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(front, index: 0)
        encoder.setTexture(rear, index: 1)
        encoder.setTexture(output, index: 2)
        encoder.setBuffer(buffer, offset: 0, index: 0)
        encoder.setSamplerState(sampler, index: 0)

        let w = pipeline.threadExecutionWidth
        let h = max(1, pipeline.maxTotalThreadsPerThreadgroup / w)
        let threadsPerGroup = MTLSize(width: w, height: h, depth: 1)
        let threads = MTLSize(width: dims.outputWidth, height: dims.outputHeight, depth: 1)
        encoder.dispatchThreads(threads, threadsPerThreadgroup: threadsPerGroup)
        encoder.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()
        return output
    }
}
