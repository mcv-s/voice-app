#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
test_dir=$(mktemp -d /tmp/iscribr-export-tests.XXXXXX)
trap 'rm -rf "$test_dir"' EXIT
printf 'import Foundation\nenum CaptionError: Error { case message(String) }\n' > "$test_dir/Errors.swift"
xcrun swiftc -parse-as-library -module-cache-path "$test_dir/cache" iScribr/TranscriptModels.swift "$test_dir/Errors.swift" iScribr/ZIPArchive.swift tests/ExportTests.swift -o "$test_dir/test-exports"
"$test_dir/test-exports" "$test_dir"
xcrun swiftc -g -parse-as-library -module-cache-path "$test_dir/cache" iScribr/TranscriptModels.swift "$test_dir/Errors.swift" iScribr/TranscriptDocument.swift tests/TranscriptDocumentTests.swift -o "$test_dir/test-transcript-document"
"$test_dir/test-transcript-document"
xcrun swiftc -g -parse-as-library -module-cache-path "$test_dir/cache" iScribr/TranscriptModels.swift "$test_dir/Errors.swift" iScribr/TranscriptDocument.swift iScribr/SubtitleAlignment.swift tests/SubtitleAlignmentTests.swift -o "$test_dir/test-subtitle-alignment"
"$test_dir/test-subtitle-alignment"
xcrun swiftc -parse-as-library -module-cache-path "$test_dir/cache" iScribr/TranscriptModels.swift iScribr/FileCheckpoint.swift tests/FileCheckpointTests.swift -o "$test_dir/test-file-checkpoints"
"$test_dir/test-file-checkpoints" "$test_dir"
python3 - "$test_dir" <<'PY'
import zipfile,sys,unicodedata
from pathlib import Path
root=Path(sys.argv[1])
with zipfile.ZipFile(root/'exports.zip') as archive:
    assert archive.testzip() is None
    assert [unicodedata.normalize('NFC', name) for name in archive.namelist()] == ['1-Café/notes.txt', '2-Café/notes.txt']
    for name in archive.namelist():
        assert archive.read(name) == (root/name).read_bytes()
print('PASS: Python independently validates ZIP directory, UTF-8 names, CRCs, duplicate basenames, and original bytes')
PY
