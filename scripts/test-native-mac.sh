#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash scripts/setup-mac-runtimes.sh
python3 scripts/prepare-framework-privacy.py
xcodebuild -project iScribrMac.xcodeproj -scheme iScribrMac -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath build/native-mac-qa \
    ISCRIBR_MAC_BUNDLE_ID=com.iscribr.macqa CODE_SIGN_IDENTITY=- CODE_SIGN_ENTITLEMENTS='' ENABLE_APP_SANDBOX=NO build
test_root=$(mktemp -d "$PWD/build/native-mac-test.XXXXXX")
mkdir -p "$test_root/Models"
for model in whisperTiny whisperSmall fastConformer moonshineTiny; do
    if [ ! -f "build/model-cache/$model/installed.txt" ]; then
        echo "Stage the $model test weights in build/model-cache/$model before running this integration test." >&2
        exit 1
    fi
    ln -s "$PWD/build/model-cache/$model" "$test_root/Models/$model"
done
cp build/fixtures/garden.wav "$test_root/streaming-fixture.wav"
python3 tests/make-timing-fixture.py "$test_root"
ISCRIBR_QA_DIRECTORY="$test_root" build/native-mac-qa/Build/Products/Debug/iScribr.app/Contents/MacOS/iScribr --mac-smoke-test --subtitle-quality-test "$@" > "$test_root/runtime.log" 2>&1 &
test_pid=$!
trap 'kill -TERM "$test_pid" 2>/dev/null || true' EXIT
python3 - "$test_root" <<'PY'
import json,sys,time
from pathlib import Path
root=Path(sys.argv[1]); deadline=time.monotonic()+240
while time.monotonic()<deadline:
    if (root/'mac-smoke-result.json').exists() and (root/'subtitle-quality-result.json').exists(): break
    time.sleep(.25)
else: raise SystemExit('Timed out; inspect '+str(root/'runtime.log'))
smoke=json.loads((root/'mac-smoke-result.json').read_text())
quality=json.loads((root/'subtitle-quality-result.json').read_text())
assert 'error' not in smoke, smoke
assert all(value is True for value in smoke.values()), smoke
assert 'error' not in quality, quality
assert quality['all_reference_words_recognized'] and quality['all_captions_have_audio_word_timing'],quality
assert quality['maximum_word_boundary_error_seconds'] <= .1,quality
assert quality['chunk_boundary_word_error_rate'] <= .02,quality
assert quality['media_audio_offset_preserved'] and quality['overlap_captions']==0,quality
assert quality['max_line_characters']<=42,quality
print('PASS: native speech engines, persistent watched-folder exports, collision protection, deletion, audio-aligned words, media offsets and chunk boundaries')
print(json.dumps(quality,indent=2))
print('Artifacts:',root)
PY
