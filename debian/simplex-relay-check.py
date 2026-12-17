#!/usr/bin/python3
# Check both SimpleX Relay databases after an offline migration rehearsal.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

import sqlite3
import sys
from contextlib import closing
from pathlib import Path


def history(path):
    try:
        uri = path.absolute().as_uri() + "?mode=ro"
        with closing(sqlite3.connect(uri, uri=True)) as db:
            if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                raise SystemExit(f"Relay integrity check failed for {path}")
            # SimpleX compares the ordered names before applying any new migration.
            return db.execute("SELECT name FROM migrations ORDER BY name").fetchall()
    except sqlite3.Error as exc:
        raise SystemExit(f"Cannot verify Relay database {path}: {exc}") from exc


def main():
    if len(sys.argv) != 3:
        raise SystemExit("Usage: simplex-relay-check SNAPSHOT REHEARSAL")
    for store in ("chat", "agent"):
        before, after = (
            history(Path(directory) / f"relay_{store}.db") for directory in sys.argv[1:]
        )
        if after[: len(before)] != before:
            raise SystemExit(f"Relay {store} migration history diverged")


if __name__ == "__main__":
    main()
