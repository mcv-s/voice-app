#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/sherpa Frameworks build/legacy-bundled-zipformer
fetch() {
    local url="$1" destination="$2" checksum="$3"
    if [ -f "$destination" ] && printf '%s  %s\n' "$checksum" "$destination" | shasum -a 256 -c - >/dev/null 2>&1; then return; fi
    curl --fail --location --retry 3 "$url" -o "$destination"
    printf '%s  %s\n' "$checksum" "$destination" | shasum -a 256 -c -
}
fetch 'https://github.com/k2-fsa/sherpa-onnx/releases/download/xcframework/sherpa-onnx-v2.0.4-ios-static.xcframework.zip' build/sherpa/sherpa-2.0.4.zip 4a4e58ea56acfb240003cb2fcf15c88117b3afbc75e779ab7fa12c7a005c8979
fetch 'https://github.com/csukuangfj/onnxruntime-libs/releases/download/v1.28.2/onnxruntime-ios-static-xcframework-1.28.2.xcframework.zip' build/sherpa/ort.zip 2c2299acbb461d26d4bac4bc85985d40e7c7177ed6072703ae0846d88b0b4599
fetch 'https://github.com/k2-fsa/sherpa-onnx/releases/download/asr-models/sherpa-onnx-streaming-zipformer-en-2023-06-26-mobile.tar.bz2' build/sherpa/model.tar.bz2 4dad6f4849cad551042eb875505b3fdc0fac9f1c88d709165c48b921681e61dc
# Keep unchanged headers intact so Xcode can reuse its compiled Clang modules.
staging=$(mktemp -d build/sherpa/.frameworks.XXXXXX)
trap 'rm -rf "$staging"' EXIT
unzip -q build/sherpa/sherpa-2.0.4.zip -d "$staging"
unzip -q build/sherpa/ort.zip -d "$staging"
for framework in sherpa-onnx.xcframework onnxruntime.xcframework; do
    rsync -a --no-times --omit-dir-times --checksum --delete "$staging/$framework/" "Frameworks/$framework/"
done
mkdir -p build/sherpa/extracted
tar -xjf build/sherpa/model.tar.bz2 -C build/sherpa/extracted
model_dir=build/sherpa/extracted/sherpa-onnx-streaming-zipformer-en-2023-06-26-mobile
cp "$model_dir/encoder-epoch-99-avg-1-chunk-16-left-128.int8.onnx" build/legacy-bundled-zipformer/encoder.int8.onnx
cp "$model_dir/decoder-epoch-99-avg-1-chunk-16-left-128.onnx" build/legacy-bundled-zipformer/decoder.onnx
cp "$model_dir/joiner-epoch-99-avg-1-chunk-16-left-128.int8.onnx" build/legacy-bundled-zipformer/joiner.int8.onnx
cp "$model_dir/tokens.txt" build/legacy-bundled-zipformer/tokens.txt
echo 'Native frameworks ready. Choose and download a model in app setup.'

python3 scripts/probe-ort.py ios
