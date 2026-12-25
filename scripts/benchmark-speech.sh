#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
qa=$(mktemp -d "$PWD/build/benchmark.XXXXXX")
export ISCRIBR_QA_DIRECTORY="$qa"
export QA_MODELS="${QA_MODELS:-zipformerKroko whisperTiny xasr parakeetV3CoreML nemotronUnified graniteTurbo nemotron35}"
read -ra models <<< "$QA_MODELS"
python3 scripts/cache-models.py "${models[@]}"
export QA_MODELS="${QA_MODELS/parakeetV3CoreML/parakeetV3}"
ln -s "$PWD/build/model-cache" "$qa/Models"
curl -fsSL --retry 3 https://raw.githubusercontent.com/ggml-org/whisper.cpp/306c88f4d1286aec1bf96e544632897886af5501/samples/jfk.wav -o "$qa/clip-1.wav"
echo "59dfb9a4acb36fe2a2affc14bacbee2920ff435cb13cc314a08c13f66ba7860e  $qa/clip-1.wav" | shasum -a 256 -c -
python3 - "$qa" <<'PY'
import pathlib,sys,wave
root=pathlib.Path(sys.argv[1])
with wave.open(str(root/'clip-1.wav')) as src, wave.open(str(root/'clip-5.wav'),'wb') as dest:
    dest.setparams(src.getparams())
    speech=src.readframes(src.getnframes())
    gap=bytes(12*src.getframerate()*src.getsampwidth()*src.getnchannels())
    dest.writeframes((speech+gap)*5)
PY
xcodebuild -quiet -project iScribrMac.xcodeproj -scheme iScribrMac -configuration Debug \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/speech-qa \
  ISCRIBR_MAC_BUNDLE_ID=com.iscribr.macqa CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS='' \
  ENABLE_APP_SANDBOX=NO SWIFT_OPTIMIZATION_LEVEL=-O build
trap 'if [ -f "$qa/metrics.json" ]; then cat "$qa/metrics.json"; fi' EXIT
build/speech-qa/Build/Products/Debug/iScribr.app/Contents/MacOS/iScribr --benchmark-speech --trace-transcription
