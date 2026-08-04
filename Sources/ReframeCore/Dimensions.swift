import Foundation
import CoreGraphics

/// Multi-resolution rules for GoPro MAX `.360` EAC halves.
///
/// Nothing here hardcodes a particular recording mode. Callers pass the
/// decoded track dimensions and derive everything else.
public struct GoProMaxDimensions: Sendable, Equatable {
    /// Width of one EAC half track (front or rear).
    public let inputWidth: Int
    /// Height of one EAC half track (front or rear).
    public let inputHeight: Int

    /// Reference width GoPro documented for the 64 px overlap band.
    private static let referenceOverlapWidth = 4096
    private static let referenceOverlapPx = 64

    public init(inputWidth: Int, inputHeight: Int) {
        precondition(inputWidth > 0 && inputHeight > 0)
        self.inputWidth = inputWidth
        self.inputHeight = inputHeight
    }

    /// Documented extra width across both side faces (64 px @ 4096). Half of this
    /// is the per-face center blend band used when dual-fisheye halves meet.
    public var overlapPx: Int {
        max(2, (Self.referenceOverlapPx * inputWidth) / Self.referenceOverlapWidth)
    }

    /// Width of LEFT/RIGHT (or DOWN/TOP) face region in each track.
    public var sideWidth: Int { (inputWidth - inputHeight) / 2 }

    /// Width of FRONT/BACK face region (= face edge length).
    public var centerWidth: Int { inputHeight }

    /// Blend band on each side of a side-face center line.
    public var blendWidth: Int { max(1, overlapPx / 2) }

    /// Logical EAC half width after stripping both overlap columns.
    public var eacHalfWidth: Int {
        inputWidth - overlapPx
    }

    /// Equirectangular output width = `4 * inputHeight`.
    public var outputWidth: Int { 4 * inputHeight }

    /// Equirectangular output height = `2 * inputHeight`.
    public var outputHeight: Int { 2 * inputHeight }

    public var outputSize: CGSize {
        CGSize(width: outputWidth, height: outputHeight)
    }
}
