#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build/llama-source build/research
archive=build/research/llama-b12387.tar.gz
checksum=6986a5acc4c851acddcfd06b95d470976dc1aad83f91f191ec2f479f8156fa05
if ! [ -f "$archive" ] || ! printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c - >/dev/null 2>&1; then
    curl --fail --location --retry 3 'https://github.com/ggml-org/llama.cpp/archive/refs/tags/b12387.tar.gz' -o "$archive"
fi
printf '%s  %s\n' "$checksum" "$archive" | shasum -a 256 -c -
tar -xzf "$archive" -C build/llama-source --strip-components=1
if ! [ -x build/tools/bin/cmake ]; then
    python3 -m venv build/tools
    build/tools/bin/pip install --no-cache-dir cmake==4.4.5 ninja==1.13.2
fi
slices=(simulator-arm64 simulator-x86_64 device-arm64)
if [[ "${1:-}" == macosx ]]; then slices=(macosx-arm64); fi
for slice in "${slices[@]}"; do
    arch="${slice##*-}"
    sdk=iphonesimulator
    system=iOS
    minimum=16.4
    target="$arch-apple-ios16.4-simulator"
    if [[ "$slice" == device-* ]]; then
        sdk=iphoneos
        target="$arch-apple-ios16.4"
    fi
    if [[ "$slice" == macosx-* ]]; then
        sdk=macosx
        system=Darwin
        minimum=14.0
        target=arm64-apple-macos14.0
    fi
    # macOS Bash 3.2 treats empty arrays as unset under nounset.
    metal=OFF
    if [[ "$sdk" != iphonesimulator ]]; then metal=ON; fi
    cpu_options=(-DGGML_NATIVE=OFF)
    if [ "$arch" = arm64 ]; then cpu_options+=(-DGGML_CPU_ARM_ARCH=armv8.2-a); fi
    build/tools/bin/cmake -S build/llama-source -B "build/llama-$slice" -G Ninja \
        -DCMAKE_MAKE_PROGRAM="$PWD/build/tools/bin/ninja" -DCMAKE_SYSTEM_NAME="$system" -DCMAKE_SYSTEM_PROCESSOR="$arch" \
        -DCMAKE_OSX_SYSROOT="$sdk" -DCMAKE_OSX_ARCHITECTURES="$arch" -DCMAKE_OSX_DEPLOYMENT_TARGET="$minimum" \
        -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY -DCMAKE_BUILD_TYPE=Release -DBUILD_SHARED_LIBS=OFF \
        -DLLAMA_BUILD_COMMON=OFF -DLLAMA_BUILD_TOOLS=OFF -DLLAMA_BUILD_EXAMPLES=OFF -DLLAMA_BUILD_TESTS=OFF \
        -DLLAMA_BUILD_MTMD=ON -DGGML_METAL="$metal" -DGGML_METAL_EMBED_LIBRARY="$metal" -DGGML_BLAS=OFF -DGGML_OPENMP=OFF \
        "${cpu_options[@]}"
    build/tools/bin/cmake --build "build/llama-$slice" --target mtmd -j 6
    xcrun --sdk "$sdk" clang++ -std=c++17 -O3 -target "$target" -isysroot "$(xcrun --sdk "$sdk" --show-sdk-path)" \
        -Ibuild/llama-source/include -Ibuild/llama-source/ggml/include -Ibuild/llama-source/tools/mtmd \
        -c scripts/TrelisRuntime.cpp -o "build/llama-$slice/trelis.o"
done
if [[ "${1:-}" == macosx ]]; then
    dir=build/llama-macosx-arm64
    xcrun libtool -static -o Frameworks/MacRuntime/lib/libiscribrtrelis.a \
        "$dir/trelis.o" "$dir/tools/mtmd/libmtmd.a" "$dir/vendor/hash/libvendor-hash.a" "$dir/src/libllama.a" \
        "$dir/ggml/src/"libggml*.a "$dir/ggml/src/ggml-metal/libggml-metal.a"
    exit 0
fi
./scripts/package-llama-simulator.sh

./scripts/package-llama-device.sh
