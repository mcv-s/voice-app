#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
if [ "$(uname)" = Linux ]; then
    mkdir -p "$dir/SQLite3"
    printf 'module SQLite3 [system] { header "%s" link "sqlite3" export * }\n' \
        "${SQLITE_HEADER:-/usr/include/sqlite3.h}" > "$dir/SQLite3/module.modulemap"
fi
swiftc -I "$dir" -L "${SQLITE_LIBDIR:-$dir}" -D ARCHIVE_TESTS -D DEBUG -parse-as-library \
    iScribr/IndexedArchive.swift iScribr/TranscriptModels.swift iScribr/CaptionError.swift tests/StoreTests.swift -o "$dir/test-store"
"$dir/test-store" --fail-final-save-once
if [[ "${1:-}" = --measure ]]; then
    swiftc -O -I "$dir" -L "${SQLITE_LIBDIR:-$dir}" -D ARCHIVE_TESTS -parse-as-library \
        iScribr/IndexedArchive.swift iScribr/ArchiveCommit.swift iScribr/TranscriptModels.swift iScribr/CaptionError.swift tests/MeasureLibrary.swift -o "$dir/measure"
    "$dir/measure"
fi
