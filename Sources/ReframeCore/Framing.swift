import Foundation

public enum AspectPreset: String, Sendable, CaseIterable, Identifiable {
    case sixteenNine = "16:9"
    case nineSixteen = "9:16"
    case oneOne = "1:1"
    case fourFive = "4:5"

    public var id: String { rawValue }
}

public enum FramingError: Error, LocalizedError {
    case invalidSize(String)

    public var errorDescription: String? {
        if case .invalidSize(let m) = self { return m }
        return nil
    }
}

public struct OutputFraming: Sendable, Equatable {
    public var width: Int
    public var height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }

    public static func preset(_ p: AspectPreset, longEdge: Int = 1920) -> OutputFraming {
        let e = max(16, longEdge - (longEdge % 2))
        switch p {
        case .sixteenNine:
            return .init(width: e, height: even((e * 9) / 16))
        case .nineSixteen:
            return .init(width: even((e * 9) / 16), height: e)
        case .oneOne:
            return .init(width: e, height: e)
        case .fourFive:
            return .init(width: even((e * 4) / 5), height: e)
        }
    }

    public static func custom(width: Int, height: Int) throws -> OutputFraming {
        guard width >= 16, height >= 16 else {
            throw FramingError.invalidSize("min 16×16")
        }
        guard width % 2 == 0, height % 2 == 0 else {
            throw FramingError.invalidSize("width and height must be even")
        }
        guard max(width, height) <= 7680 else {
            throw FramingError.invalidSize("long edge must be ≤ 7680")
        }
        return .init(width: width, height: height)
    }

    private static func even(_ v: Int) -> Int { max(16, v - (v % 2)) }
}
