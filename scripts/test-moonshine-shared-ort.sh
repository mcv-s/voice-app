#!/bin/bash
# Local Apple silicon experiment. Only the temporary copy of the QA app is relinked.
set -euo pipefail
[[ $(uname -s) == Darwin && $(uname -m) == arm64 && $# == 2 ]] || {
  echo "Usage on Apple silicon: bash scripts/test-moonshine-shared-ort.sh moonshine-checkout matching-ort-include" >&2
  exit 2
}
src=$(cd "$1" && pwd)
headers=$(cd "$2" && pwd)
cd "$(dirname "$0")/.."
app="$PWD/build/native-mac-qa/Build/Products/Debug/iScribr.app"
lib="$PWD/Frameworks/MacRuntime/lib"
[[ $(/usr/libexec/PlistBuddy -c 'Print CFBundleIdentifier' "$app/Contents/Info.plist") == com.iscribr.macqa ]]
[[ -f "$headers/onnxruntime_cxx_api.h" && -f "$headers/onnxruntime_c_api.h" ]]
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
mkdir "$dir/src"
git -C "$src" archive v0.1.6 | tar -xf - -C "$dir/src"
core="$dir/src/core"
python3 - "$core" "$headers" <<'PY'
from pathlib import Path
import shutil,sys
core=Path(sys.argv[1])
path=core/'CMakeLists.txt'
text=path.read_text()
merge='            "${ONNXRUNTIME_LIB_PATH}"\n'
if text.count(merge)!=1: raise SystemExit('Unexpected Moonshine static merge')
path.write_text(text.replace(merge,''))
include=core/'third-party/onnxruntime/include'
include.rename(include.with_name('original-include'))
shutil.copytree(sys.argv[2],include)
PY
cmake -G Xcode -S "$core" -B "$dir/build" -DMOONSHINE_BUILD_SWIFT=ON \
  -DMOONSHINE_BUILD_SHARED=OFF -DMOONSHINE_TTS_BUILD_ONNX=OFF \
  -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0
cmake --build "$dir/build" --config Release --target moonshine -- CODE_SIGNING_ALLOWED=NO
archive=$(find "$dir/build" -path '*/moonshine.framework/Versions/A/moonshine' -type f -print -quit)
test -f "$archive"
nm -g "$archive" > "$dir/symbols"
grep -Eq ' U _OrtGetApiBase$' "$dir/symbols"
if grep -Eq ' [TDS] _OrtGetApiBase$' "$dir/symbols"; then echo 'Duplicate ORT in archive' >&2; exit 1; fi
ditto "$app" "$dir/shared.app"
relative=Contents/Frameworks/Moonshine.framework/Versions/A/Moonshine
candidate="$dir/shared.app/$relative"
nm -gUj "$app/$relative" | grep '^_moonshine_' > "$dir/exports"
xcrun --sdk macosx clang -dynamiclib -target arm64-apple-macos14.0 \
  -Wl,-force_load,"$archive" -Wl,-dead_strip -Wl,-exported_symbols_list,"$dir/exports" \
  -install_name @rpath/Moonshine.framework/Versions/A/Moonshine \
  -L"$lib" -lonnxruntime -lc++ -framework Foundation -framework Accelerate -o "$candidate"
otool -L "$candidate" | grep libonnxruntime
codesign --force --sign - "$dir/shared.app/Contents/Frameworks/Moonshine.framework"
codesign --force --sign - "$dir/shared.app"
wc -c "$app/$relative" "$candidate"
python3 - "$app" "$dir" "$PWD" <<'PY'
from pathlib import Path
import json,os,shutil,subprocess,sys,time
original,tmp,root=map(Path,sys.argv[1:])
def run(name,app):
    folder=tmp/name
    models=folder/'Models'
    models.mkdir(parents=True)
    for model in ('moonshineTiny','moonshineSmall','moonshineMedium','fastConformer'):
        source=root/'build/model-cache'/model
        if not (source/'installed.txt').exists(): raise SystemExit('Missing fixture '+model)
        (models/model).symlink_to(source)
    shutil.copyfile(root/'build/fixtures/garden.wav',folder/'streaming-fixture.wav')
    env=dict(os.environ,ISCRIBR_QA_DIRECTORY=str(folder),DYLD_PRINT_LIBRARIES='1')
    with (folder/'images.log').open('w') as log:
        app_process=subprocess.Popen([app/'Contents/MacOS/iScribr','--mac-smoke-test','--moonshine-parity','--legacy-inference'],env=env,stderr=log)
        try:
            for _ in range(1200):
                if (folder/'parity.json').exists(): break
                if (folder/'failed.txt').exists(): raise SystemExit((folder/'failed.txt').read_text())
                if app_process.poll() is not None: raise SystemExit('QA process failed')
                time.sleep(.25)
            else: raise SystemExit('Parity run timed out')
        finally:
            if app_process.poll() is None: app_process.terminate()
            app_process.wait(timeout=15)
    if name=='candidate':
        images={line.split()[-1] for line in (folder/'images.log').read_text().splitlines() if 'libonnxruntime' in line and line.startswith('dyld')}
        if len(images)!=1: raise SystemExit('Could not verify one dynamic ORT image')
    return json.loads((folder/'parity.json').read_text())
baseline=run('baseline',original)
shared=run('candidate',tmp/'shared.app')
if len(baseline)!=12 or baseline!=shared: raise SystemExit('Transcript or timing mismatch')
print('PASS all three Moonshine fixtures alternating with sherpa, including cue timing')
PY
