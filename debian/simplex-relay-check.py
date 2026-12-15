#!/usr/bin/python3
# Check both SimpleX Relay databases after an offline migration rehearsal.
# See the LICENSE file at the top of the project tree for copyright
# and license details.

import sqlite3
import sys
from contextlib import closing


def main():
    for store in ("chat", "agent"):
        counts = []
        for directory in sys.argv[1:]:
            uri = f"file:{directory}/relay_{store}.db?mode=ro"
            with closing(sqlite3.connect(uri, uri=True)) as db:
                if db.execute("PRAGMA quick_check").fetchall() != [("ok",)]:
                    raise SystemExit(f"Relay {store} integrity check failed")
                counts.append(
                    db.execute("SELECT COUNT(*) FROM migrations").fetchone()[0]
                )
        if counts[1] < counts[0]:
            raise SystemExit(f"Relay {store} migration history regressed")


if __name__ == "__main__":
    main()
