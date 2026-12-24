#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
version=v0.8.61
revision=1c8cfaab997d4bec962faa0079798219f3af62b8
cache=build/crispasr
archive="$cache/crispasr-$version-xcframework.zip"
header="$cache/crispasr_session.h"
mkdir -p "$cache"
fetch() {
    local path="$1" digest="$2" url="$3"
    if ! printf '%s  %s\n' "$digest" "$path" | shasum -a 256 -c - >/dev/null 2>&1; then
        curl --fail --location --retry 3 "$url" -o "$path"
    fi
    printf '%s  %s\n' "$digest" "$path" | shasum -a 256 -c -
}
fetch "$archive" 42e3a304dc02e7b37dc7721dd659b08366efe5e8c893df23f5755c3334b327c5 \
    "https://github.com/CrispStrobe/CrispASR/releases/download/$version/crispasr-$version-xcframework.zip"
fetch "$header" 649ba6572c87fdeded498477ffbc96cb745a1d0a795aaa5646b23ae91bd76b4d \
    "https://raw.githubusercontent.com/CrispStrobe/CrispASR/$revision/include/crispasr_session.h"
stage=$(mktemp -d "$cache/extract.XXXXXX")
trap 'rm -rf "$stage"' EXIT
unzip -q "$archive" 'crispasr.xcframework/Info.plist' 'crispasr.xcframework/ios-*' 'crispasr.xcframework/macos-*' -d "$stage"
python3 - "$stage/crispasr.xcframework/Info.plist" <<'PY'
import plistlib
import sys

with open(sys.argv[1], "rb") as file:
    info = plistlib.load(file)
info["AvailableLibraries"] = [entry for entry in info["AvailableLibraries"] if entry["SupportedPlatform"] in {"ios", "macos"}]
with open(sys.argv[1], "wb") as file:
    plistlib.dump(info, file)
PY
for framework in "$stage"/crispasr.xcframework/*/crispasr.framework; do
    cp "$header" "$framework/Headers/"
    # Only expose the session API to Swift. Other frameworks have their own ggml headers.
    cat > "$framework/Modules/module.modulemap" <<'MODULE'
framework module crispasr {
    header "crispasr_session.h"
    export *
}
MODULE
done
rm -rf Frameworks/crispasr.xcframework
mv "$stage/crispasr.xcframework" Frameworks/
