#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/mac-runtimes Frameworks/MacRuntime/include/SherpaOnnxC Frameworks/MacRuntime/lib
archive=build/mac-runtimes/sherpa-2.0.4.tar.bz2
checksum=2862e2cbd00c5a94e1a939b48f56b9d15f3a7361535e63deb92937d1928539b5
if ! [ -f "$archive" ] || ! printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl --fail --location --retry 3 'https://github.com/k2-fsa/sherpa-onnx/releases/download/v2.0.4/sherpa-onnx-v2.0.4-osx-arm64-shared-no-tts-lib.tar.bz2' -o "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -
tar -xjf "$archive" -C build/mac-runtimes
cp build/mac-runtimes/sherpa-onnx-v2.0.4-osx-arm64-shared-no-tts-lib/lib/{libsherpa-onnx-c-api,libonnxruntime}.dylib Frameworks/MacRuntime/lib/
# Match the C API header to the Mac library, independent of any installed iOS slice.
header=Frameworks/MacRuntime/include/SherpaOnnxC/sherpa-onnx/c-api/c-api.h
header_hash=584fab7e0a2e5efc2655fcf181f5949bf2fb506fbec0994c042cdf57b3ed277b
if ! [ -f "$header" ] || ! printf '%s  %s\n' "$header_hash" "$header" | shasum -a 256 -c - >/dev/null 2>&1; then
    downloaded=build/mac-runtimes/sherpa-2.0.4-c-api.h
    if ! [ -f "$downloaded" ] || ! printf '%s  %s\n' "$header_hash" "$downloaded" | shasum -a 256 -c - >/dev/null 2>&1; then
        curl --fail --location --retry 3 'https://raw.githubusercontent.com/k2-fsa/sherpa-onnx/v2.0.4/sherpa-onnx/c-api/c-api.h' -o "$downloaded"
    fi
    printf '%s  %s\n' "$header_hash" "$downloaded" | shasum -a 256 -c -
    mkdir -p "$(dirname "$header")"
    cp "$downloaded" "$header"
fi
printf 'module SherpaOnnxC { header "sherpa-onnx/c-api/c-api.h" link "sherpa-onnx-c-api" export * }\n' > Frameworks/MacRuntime/include/SherpaOnnxC/module.modulemap

# Keep Moonshine's private ONNX runtime isolated from Sherpa's newer runtime.
framework=Frameworks/MacRuntime/Moonshine.framework
version="$framework/Versions/A"
mkdir -p "$version/Headers" "$version/Modules" "$version/Resources"
if [ -f "$framework/Moonshine" ] && ! [ -L "$framework/Moonshine" ]; then mv "$framework/Moonshine" "$version/Moonshine"; fi
rm -rf "$framework/Headers" "$framework/Modules"
rm -f "$framework/Info.plist"
cp Frameworks/Moonshine.xcframework/macos-arm64_x86_64/Headers/moonshine-c-api.h "$version/Headers/"
printf 'framework module Moonshine { umbrella header "moonshine-c-api.h" export * }\n' > "$version/Modules/module.modulemap"
python3 - "$version/Resources" <<'PLIST'
import plistlib,sys
from pathlib import Path
Path(sys.argv[1], 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleIdentifier='ai.moonshine.iscribr.mac', CFBundleName='Moonshine', CFBundleExecutable='Moonshine', CFBundlePackageType='FMWK', CFBundleShortVersionString='0.1.6', CFBundleVersion='1')))
PLIST
ln -sfn A "$framework/Versions/Current"
for name in Headers Modules Resources Moonshine; do ln -sfn "Versions/Current/$name" "$framework/$name"; done
if ! [ -f "$version/Moonshine" ]; then
    exports=build/mac-runtimes/moonshine-exports.txt
    cat > "$exports" <<'EXPORTS'
_moonshine_load_transcriber_from_files
_moonshine_free_transcriber
_moonshine_create_stream
_moonshine_free_stream
_moonshine_start_stream
_moonshine_stop_stream
_moonshine_transcribe_add_audio_to_stream
_moonshine_transcribe_stream
_moonshine_error_to_string
EXPORTS
    xcrun --sdk macosx clang -dynamiclib -target arm64-apple-macos14.0 -isysroot "$(xcrun --sdk macosx --show-sdk-path)" \
        -Wl,-force_load,"$PWD/Frameworks/Moonshine.xcframework/macos-arm64_x86_64/libmoonshine.a" \
        -Wl,-dead_strip -Wl,-exported_symbols_list,"$PWD/$exports" \
        -install_name @rpath/Moonshine.framework/Versions/A/Moonshine -lc++ -framework Foundation -framework Accelerate \
        -o "$version/Moonshine"
fi

bash scripts/build-llama-simulator.sh macosx
python3 scripts/probe-ort.py macosx
