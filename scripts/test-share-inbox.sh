#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/iscribr-share-tests.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
xcrun swiftc -parse-as-library -module-cache-path "$test_dir/cache" Shared/ShareInbox.swift tests/ShareInboxTests.swift -o "$test_dir/test-share-inbox"
"$test_dir/test-share-inbox"
