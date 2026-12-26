#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
swiftc -D DEBUG -parse-as-library -module-cache-path "$dir/cache" \
    iScribr/ArchiveCommit.swift iScribr/CaptionFormatter.swift iScribr/CaptionTimeline.swift \
    iScribr/RecordingCheckpoint.swift iScribr/TranscriptModels.swift iScribr/FileCheckpoint.swift \
    iScribr/GraniteFeatures.swift iScribr/SpeechDecoding.swift iScribr/ListeningProfile.swift iScribr/LiveHealth.swift iScribr/InferencePolicy.swift iScribr/LiveCaptionSession.swift tests/AdaptiveTests.swift -o "$dir/verify"
"$dir/verify" --fail-final-save-once

if [[ "$(uname)" == Linux ]]; then
    swiftc -D MODEL_DOWNLOAD_TESTS -parse-as-library -module-cache-path "$dir/cache" \
        iScribr/CaptionError.swift iScribr/BackgroundModelDownloads.swift tests/ModelDownloadTests.swift -o "$dir/downloads"
    "$dir/downloads"
fi
