#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/iscribr-icloud-tests.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
printf 'import Foundation\nenum CaptionError: Error { case message(String) }\n' > "$test_dir/Errors.swift"
xcrun swiftc -parse-as-library -module-cache-path "$test_dir/cache" iScribr/ArchiveCommit.swift iScribr/TranscriptModels.swift "$test_dir/Errors.swift" iScribr/ICloudSync.swift tests/ICloudSyncTests.swift -o "$test_dir/test-sync"
"$test_dir/test-sync"
xcrun swiftc -parse-as-library -module-cache-path "$test_dir/cache" iScribr/ArchiveCommit.swift iScribr/TranscriptModels.swift "$test_dir/Errors.swift" iScribr/ICloudSync.swift iScribr/UploadTypes.swift tests/UploadIndexTests.swift -o "$test_dir/test-index"
"$test_dir/test-index"
