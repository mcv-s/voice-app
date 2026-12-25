#!/usr/bin/env python3
"""Export one isolated iScribr SQLite snapshot to a NEW directory for downgrade QA."""
import argparse
import json
import pathlib
import sqlite3
from contextlib import closing


def export(database, destination):
    name = database.stem
    if name not in ("queue.json", "mac-queue.json", "transcripts.json"):
        raise ValueError("Expected a queue or transcripts JSON.sqlite3 archive")
    with closing(sqlite3.connect(database.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("BEGIN")
        if db.execute("PRAGMA user_version").fetchone() != (1,):
            raise ValueError("Unknown schema")
        if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
            raise ValueError("Failed database integrity check")
        layout = json.loads(db.execute("SELECT data FROM layout WHERE id=1").fetchone()[0])
        pending = dict(db.execute("SELECT id,data FROM items"))
        def read(key):
            row = json.loads(pending.pop(key))
            item = row["job"] if name == "mac-queue.json" else row
            if item["id"] != key:
                raise ValueError("Mismatched row ID")
            return row
        groups = [[read(key) for key in group] for group in layout]
        if pending or not groups:
            raise ValueError("Inconsistent layout")
    if name == "transcripts.json":
        active, trash = groups
        outputs = {name: active, "recently-deleted.json": trash}
    elif name == "mac-queue.json":
        outputs = {name: {"uploads": groups[0], "deleted": groups[1:]}}
    else:
        outputs = {name: {"jobs": groups[0], "deletedBatches": groups[1:]}}
    destination.mkdir(mode=0o700)
    for filename, data in outputs.items():
        with (destination / filename).open("x", encoding="utf8") as output:
            json.dump(data, output, ensure_ascii=False, allow_nan=False)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("database", type=pathlib.Path)
    parser.add_argument("destination", type=pathlib.Path)
    args = parser.parse_args()
    export(args.database, args.destination)
