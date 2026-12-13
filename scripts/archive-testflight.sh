#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
python3 scripts/prepare-framework-privacy.py
archive="${1:-build/testflight/iScribr.xcarchive}"
export_dir="${2:-build/testflight/export}"
xcodebuild -project iScribr.xcodeproj -scheme iScribr -configuration Release \
    -destination 'generic/platform=iOS' -derivedDataPath build/testflight-derived \
    -archivePath "$archive" -allowProvisioningUpdates archive
python3 scripts/validate-testflight.py "$archive" | tee "$archive.validation.json"
xcodebuild -exportArchive -archivePath "$archive" \
    -exportPath "$export_dir" \
    -exportOptionsPlist Configuration/ExportOptions-TestFlight.plist \
    -allowProvisioningUpdates
python3 scripts/validate-testflight.py "$export_dir/iScribr.ipa" | tee "$export_dir/validation.json"
