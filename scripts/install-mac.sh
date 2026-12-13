#!/bin/bash
# Build and install the native AppKit/macOS SwiftUI app.
set -euo pipefail
cd "$(dirname "$0")/.."
if [ "$(uname -m)" != arm64 ]; then
    echo 'This build currently targets Apple silicon Macs.' >&2
    exit 1
fi
installation=${1:-/Applications/iScribr.app}
bash scripts/setup-mac-runtimes.sh
python3 scripts/prepare-framework-privacy.py
xcodebuild -project iScribrMac.xcodeproj -scheme iScribrMac -configuration Debug \
    -destination 'platform=macOS,arch=arm64' -derivedDataPath build/native-mac -allowProvisioningUpdates build
source_app="$PWD/build/native-mac/Build/Products/Debug/iScribr.app"
codesign --verify --deep --strict "$source_app"
stage=$(mktemp -d "$PWD/build/native-mac-install.XXXXXX")
ditto "$source_app" "$stage/iScribr.app"
pkill -TERM -f '^/private/var/folders/.*/d/Wrapper/iScribr.app/iScribr$' || true
pkill -TERM -f '^/Applications/iScribr.app/Contents/MacOS/iScribr$' || true
if [ -e "$installation" ]; then
    mv "$installation" "$stage/Previous.app"
fi
if ! ditto "$stage/iScribr.app" "$installation"; then
    # Keep the prior installation available if copying the update fails.
    if [ -e "$stage/Previous.app" ]; then
        ditto "$stage/Previous.app" "$installation"
    fi
    exit 1
fi
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$installation"
open "$installation"
echo "Installed native iScribr: $installation"
echo "Previous installation retained in: $stage/Previous.app"
