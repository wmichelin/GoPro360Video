#!/usr/bin/env bash
# Build GoPro360Kit without SwiftPM (works around broken CLT PackageDescription).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BUILD="$ROOT/.build/manual"
mkdir -p "$BUILD/obj" "$BUILD/lib" "$BUILD/bin" "$BUILD/shaders"

SDK="$(xcrun --show-sdk-path)"
SWIFTC="${SWIFTC:-$(xcrun --find swiftc)}"
CC="${CC:-$(xcrun --find clang)}"

echo "Using swiftc: $SWIFTC"
echo "SDK: $SDK"

# Compile CGPMF (C)
"$CC" -c "$ROOT/Sources/CGPMF/GPMF_parser.c" \
  -I "$ROOT/Sources/CGPMF/include" \
  -O2 -fPIC -o "$BUILD/obj/GPMF_parser.o"

# Copy shaders for runtime load
cp -R "$ROOT/Sources/ReframeCore/Shaders/"* "$BUILD/shaders/"

# Compile ReframeCore Swift sources into a library
CORE_SOURCES=(
  "$ROOT/Sources/ReframeCore/Dimensions.swift"
  "$ROOT/Sources/ReframeCore/MetalShaderCompiler.swift"
  "$ROOT/Sources/ReframeCore/StitchEngine.swift"
  "$ROOT/Sources/ReframeCore/TextureIO.swift"
  "$ROOT/Sources/ReframeCore/GPMFLeveling.swift"
  "$ROOT/Sources/ReframeCore/ReframeEngine.swift"
  "$ROOT/Sources/ReframeCore/VideoStitcher.swift"
  "$ROOT/Sources/ReframeCore/KeyframeSynthesis.swift"
  "$ROOT/Sources/ReframeCore/SubjectTracker.swift"
  "$ROOT/Sources/ReframeCore/FCPXMLExporter.swift"
)

# Generate a tiny resource bundle helper that points at BUILD/shaders
cat > "$BUILD/BundleStub.swift" <<EOF
import Foundation
public enum ManualBundle {
    public static let shadersDirectory = URL(fileURLWithPath: "$BUILD/shaders")
}
EOF

# Patch MetalShaderCompiler to fall back to ManualBundle when Bundle.module unavailable
# — for manual builds we compile a shim:
cat > "$BUILD/ResourceShim.swift" <<'EOF'
import Foundation
extension Bundle {
    static var module: Bundle { Bundle.main }
}
EOF

# Actually MetalShaderCompiler uses Bundle.module — provide shader load via env path.
# Compile with -D MANUAL_BUILD and a small ifdef... simpler: replace load path at compile by injecting:
cat > "$BUILD/MetalShaderCompilerManual.swift" <<EOF
import Foundation
import Metal

enum MetalLibraryError: Error, LocalizedError {
    case noDevice
    case missingShaderResource(String)
    case compileFailed(String)
    case missingFunction(String)
    var errorDescription: String? {
        switch self {
        case .noDevice: return "No Metal device available"
        case .missingShaderResource(let name): return "Missing shader resource: \(name)"
        case .compileFailed(let msg): return "Metal compile failed: \(msg)"
        case .missingFunction(let name): return "Missing Metal function: \(name)"
        }
    }
}

enum MetalShaderCompiler {
    static func makeLibrary(device: MTLDevice) throws -> MTLLibrary {
        let dir = URL(fileURLWithPath: "$BUILD/shaders")
        let stitch = try String(contentsOf: dir.appendingPathComponent("Stitch.metal"), encoding: .utf8)
        let reframe = try String(contentsOf: dir.appendingPathComponent("Reframe.metal"), encoding: .utf8)
        let options = MTLCompileOptions()
        options.languageVersion = .version3_0
        do {
            return try device.makeLibrary(source: stitch + "\\n" + reframe, options: options)
        } catch {
            throw MetalLibraryError.compileFailed(String(describing: error))
        }
    }
}
EOF

# Use manual compiler instead of package one
CORE_FOR_BUILD=(
  "$ROOT/Sources/ReframeCore/Dimensions.swift"
  "$BUILD/MetalShaderCompilerManual.swift"
  "$ROOT/Sources/ReframeCore/StitchEngine.swift"
  "$ROOT/Sources/ReframeCore/TextureIO.swift"
  "$ROOT/Sources/ReframeCore/GPMFLeveling.swift"
  "$ROOT/Sources/ReframeCore/ReframeEngine.swift"
  "$ROOT/Sources/ReframeCore/VideoStitcher.swift"
  "$ROOT/Sources/ReframeCore/KeyframeSynthesis.swift"
  "$ROOT/Sources/ReframeCore/SubjectTracker.swift"
  "$ROOT/Sources/ReframeCore/FCPXMLExporter.swift"
)

"$SWIFTC" -parse-as-library -emit-module -emit-module-path "$BUILD/lib/ReframeCore.swiftmodule" \
  -emit-object -module-name ReframeCore \
  -import-objc-header "$ROOT/Sources/CGPMF/include/GPMF_parser.h" \
  -I "$ROOT/Sources/CGPMF/include" \
  -sdk "$SDK" -target arm64-apple-macos14.0 \
  -O \
  "${CORE_FOR_BUILD[@]}" \
  -o "$BUILD/obj/ReframeCore.o" 2>&1 || true

# swiftc with multiple files and -emit-object may need different invocation.
# Use emit-library instead:
"$SWIFTC" -emit-library -parse-as-library -module-name ReframeCore \
  -emit-module -emit-module-path "$BUILD/lib/ReframeCore.swiftmodule" \
  -import-objc-header "$ROOT/Sources/CGPMF/include/GPMF_parser.h" \
  -Xcc -I"$ROOT/Sources/CGPMF/include" \
  -sdk "$SDK" -target arm64-apple-macos14.0 \
  -O \
  "${CORE_FOR_BUILD[@]}" \
  "$BUILD/obj/GPMF_parser.o" \
  -framework Metal -framework MetalKit -framework AVFoundation \
  -framework CoreMedia -framework CoreVideo -framework AppKit -framework Vision \
  -o "$BUILD/lib/libReframeCore.dylib"

echo "Built $BUILD/lib/libReframeCore.dylib"

# Build stitcher CLI
"$SWIFTC" "$ROOT/Sources/stitcher/main.swift" \
  -I "$BUILD/lib" -L "$BUILD/lib" -lReframeCore \
  -Xlinker -rpath -Xlinker "$BUILD/lib" \
  -sdk "$SDK" -target arm64-apple-macos14.0 \
  -framework Metal -framework AVFoundation -framework AppKit -framework Vision \
  -o "$BUILD/bin/stitcher"

echo "Built $BUILD/bin/stitcher"
ls -la "$BUILD/bin" "$BUILD/lib"
