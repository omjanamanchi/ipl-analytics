"""Schema migration runner.

Applies any db/migrations/NNN_description.sql file that has not yet been recorded in
the schema_migrations table, in numerical order, each in its own transaction.

Usage:
    python -m etl.migrate                                           # local
    python -m etl.migrate --database-url postgresql://user:pw@host/db

The schema_migrations table is created on first run if it does not exist.
Never drops or rewrites existing data — migrations must be additive.
"""
from __future__ import annotations

import argparse
import os
from pathlib import Path

import psycopg

ROOT = Path(__file__).resolve().parent.parent
MIGRATIONS_DIR = ROOT / "db" / "migrations"


def ensure_migrations_table(conn: psycopg.Connection) -> None:
    """Create schema_migrations if absent (idempotent)."""
    conn.execute(
        """
        CREATE TABLE IF NOT EXISTS schema_migrations (
            filename   TEXT        PRIMARY KEY,
            applied_at TIMESTAMPTZ NOT NULL DEFAULT now()
        )
        """
    )
    conn.commit()


def applied_migrations(conn: psycopg.Connection) -> set[str]:
    rows = conn.execute("SELECT filename FROM schema_migrations").fetchall()
    return {r["filename"] for r in rows}


def pending_migrations(applied: set[str]) -> list[Path]:
    """Return migration files not yet applied, sorted by filename."""
    all_files = sorted(MIGRATIONS_DIR.glob("*.sql"))
    return [f for f in all_files if f.name not in applied]


def apply(conn: psycopg.Connection, path: Path) -> None:
    """Apply one migration file in its own transaction and record it."""
    sql = path.read_text()
    # Each migration runs in its own transaction so a failure rolls back only that file.
    with conn.transaction():
        conn.execute(sql)
        conn.execute(
            "INSERT INTO schema_migrations (filename) VALUES (%s)",
            (path.name,),
        )
    print(f"  applied: {path.name}")


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__,
                                 formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--database-url",
                    default=os.environ.get("DATABASE_URL", "postgresql://localhost/ipl"))
    args = ap.parse_args()

    with psycopg.connect(args.database_url, row_factory=psycopg.rows.dict_row) as conn:
        ensure_migrations_table(conn)
        applied = applied_migrations(conn)
        pending = pending_migrations(applied)

        if not pending:
            print("No pending migrations.")
            return

        print(f"{len(pending)} pending migration(s):")
        for path in pending:
            apply(conn, path)

    print("Done.")


if __name__ == "__main__":
    main()
