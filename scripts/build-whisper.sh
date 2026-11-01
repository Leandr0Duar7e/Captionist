#!/bin/bash
# Builds whisper.cpp v1.9.5 for macOS arm64 (Metal + Core ML encoder) into a static
# xcframework that LSSKit consumes as a SwiftPM binary target (D-15, D-18).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/vendor/whisper.cpp"          # git submodule pinned at v1.9.5 (d1be6fd)
OUT="$ROOT/Packages/LSSKit/Frameworks/whisper.xcframework"
BUILD="$ROOT/.build/whisper"            # out of tree: keeps the submodule clean
[ -f "$SRC/CMakeLists.txt" ] || { echo "vendor/whisper.cpp missing: run git submodule update --init"; exit 1; }

cmake -S "$SRC" -B "$BUILD" -G "Unix Makefiles" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DBUILD_SHARED_LIBS=OFF \
  -DWHISPER_BUILD_EXAMPLES=OFF -DWHISPER_BUILD_TESTS=OFF -DWHISPER_BUILD_SERVER=OFF \
  -DGGML_METAL=ON -DGGML_METAL_EMBED_LIBRARY=ON -DGGML_METAL_USE_BF16=ON \
  -DGGML_BLAS_DEFAULT=ON -DGGML_NATIVE=OFF -DGGML_OPENMP=OFF \
  -DWHISPER_COREML=ON -DWHISPER_COREML_ALLOW_FALLBACK=ON
cmake --build "$BUILD" --config Release -j 10

LIBS=$(find "$BUILD" -name '*.a' | sort)
echo "combining:"; echo "$LIBS"
libtool -static -o "$BUILD/libwhisper-all.a" $LIBS

HDR="$BUILD/headers"; rm -rf "$HDR"; mkdir -p "$HDR"
cp "$SRC/include/whisper.h" "$SRC"/ggml/include/*.h "$HDR/"
cat > "$HDR/module.modulemap" <<MM
module whisper {
    header "whisper.h"
    link "c++"
    link framework "Accelerate"
    link framework "Metal"
    link framework "MetalKit"
    link framework "Foundation"
    link framework "CoreML"
    export *
}
MM
rm -rf "$OUT"; mkdir -p "$(dirname "$OUT")"
xcodebuild -create-xcframework -library "$BUILD/libwhisper-all.a" -headers "$HDR" -output "$OUT"
echo "built $OUT"
