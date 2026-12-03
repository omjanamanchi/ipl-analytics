"""Concurrency demo — Stage 3 "Transactions and isolation levels" talking point.

Run with:
    python tests/concurrency_demo.py

Two demos:

1. WRITE SKEW (Buy transaction)
   Two scouts both try to buy Indian players for ₹70 cr each on a ₹125 cr board.
   Together they would spend ₹140 cr, exceeding the purse.

   - WITHOUT FOR UPDATE: both transactions read the same "₹125 cr remaining" before
     either one commits.  Both pass the purse check and both succeed.  Purse goes to
     ₹125 − 140 = −₹15 cr.  🚨

   - WITH FOR UPDATE on the board row: the second buyer WAITS at the lock until the
     first commits.  It then reads ₹55 cr remaining (125 − 70), which is not enough
     for ₹70 cr.  Second buy is refused.  ✅

2. LOST UPDATE (version check)
   Two scouts load the same pick's edit form at the same time (version = 1) and both
   try to save a new bid.

   - WITHOUT version check: the second save silently overwrites the first.  ❌

   - WITH version check: the second save hits  WHERE version = 1  but the row is
     now version = 2.  rowcount == 0 → "Someone else changed this pick" error.  ✅
"""
from __future__ import annotations

import os
import sys
import threading
import time
from decimal import Decimal
from pathlib import Path

import psycopg
from dotenv import load_dotenv

# Allow running from the repo root or from tests/
sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

load_dotenv()
DB_URL = os.environ.get("DATABASE_URL", "postgresql://ipl:ipl_local_dev@localhost:5433/ipl")


# ── helpers ──────────────────────────────────────────────────────────────────

def connect() -> psycopg.Connection:
    return psycopg.connect(DB_URL, row_factory=psycopg.rows.dict_row)


def setup_board(conn: psycopg.Connection) -> int:
    """Return the first board_id; if there is none, fail loudly."""
    row = conn.execute("SELECT board_id FROM draft_board ORDER BY board_id LIMIT 1").fetchone()
    if row is None:
        sys.exit("No draft board found — run: python -m etl.load_cricsheet --reset")
    return row["board_id"]


def reset_board_purse(conn: psycopg.Connection, board_id: int) -> None:
    """Wipe draft_pick for the board so the purse is fully available."""
    conn.execute("DELETE FROM draft_pick WHERE board_id = %s", (board_id,))
    conn.commit()


def add_pick(conn: psycopg.Connection, board_id: int, player_id: int, bid: Decimal) -> int:
    """Insert a Target pick and return pick_id."""
    row = conn.execute(
        """INSERT INTO draft_pick (board_id, player_id, role_slot, priority, max_bid_cr)
           VALUES (%s, %s, 'BAT', 3, %s)
           RETURNING pick_id""",
        (board_id, player_id, bid),
    ).fetchone()
    conn.commit()
    return row["pick_id"]


def get_version(conn: psycopg.Connection, pick_id: int) -> int:
    return conn.execute(
        "SELECT version FROM draft_pick WHERE pick_id = %s", (pick_id,)
    ).fetchone()["version"]


def get_purse(conn: psycopg.Connection, board_id: int) -> Decimal:
    row = conn.execute(
        "SELECT remaining_cr FROM v_draft_board_summary WHERE board_id = %s",
        (board_id,),
    ).fetchone()
    return row["remaining_cr"] if row else Decimal(0)


# ── Demo 1: Write Skew ────────────────────────────────────────────────────────

def _buy_without_lock(board_id: int, pick_id: int, price_cr: Decimal,
                      results: list, idx: int) -> None:
    """Buy without FOR UPDATE — demonstrates write skew."""
    with connect() as conn:
        # Read the remaining purse WITHOUT locking the board row
        s = conn.execute(
            "SELECT remaining_cr FROM v_draft_board_summary WHERE board_id = %s",
            (board_id,),
        ).fetchone()
        remaining = s["remaining_cr"]

        # Simulate a small delay so both threads read the same purse value
        time.sleep(0.05)

        if price_cr > remaining:
            results[idx] = f"Scout {idx+1}: REFUSED (not enough purse: ₹{remaining} cr left)"
            conn.rollback()
            return

        cur = conn.execute(
            """UPDATE draft_pick
                  SET status = 'Bought', price_paid_cr = %s, updated_at = now(), version = version + 1
                WHERE pick_id = %s AND status = 'Target'""",
            (price_cr, pick_id),
        )
        if cur.rowcount == 0:
            results[idx] = f"Scout {idx+1}: REFUSED (pick already bought)"
            conn.rollback()
        else:
            conn.commit()
            results[idx] = f"Scout {idx+1}: BOUGHT ₹{price_cr} cr  ✓"


def _buy_with_lock(board_id: int, pick_id: int, price_cr: Decimal,
                   results: list, idx: int) -> None:
    """Buy WITH FOR UPDATE on the board row — prevents write skew."""
    with connect() as conn:
        # 1. Lock the board row: the second thread waits here until we commit
        conn.execute(
            "SELECT board_id FROM draft_board WHERE board_id = %s FOR UPDATE",
            (board_id,),
        )

        # 2. Read purse AFTER acquiring the lock (sees committed spend from thread 1)
        s = conn.execute(
            "SELECT remaining_cr FROM v_draft_board_summary WHERE board_id = %s",
            (board_id,),
        ).fetchone()
        remaining = s["remaining_cr"]

        # Simulate the work happening inside the lock
        time.sleep(0.05)

        if price_cr > remaining:
            results[idx] = (
                f"Scout {idx+1}: REFUSED — only ₹{remaining} cr left, "
                f"needed ₹{price_cr} cr  ✓ (lock worked)"
            )
            conn.rollback()
            return

        cur = conn.execute(
            """UPDATE draft_pick
                  SET status = 'Bought', price_paid_cr = %s, updated_at = now(), version = version + 1
                WHERE pick_id = %s AND status = 'Target'""",
            (price_cr, pick_id),
        )
        if cur.rowcount == 0:
            results[idx] = f"Scout {idx+1}: REFUSED (pick already bought)"
            conn.rollback()
        else:
            conn.commit()
            results[idx] = f"Scout {idx+1}: BOUGHT ₹{price_cr} cr  ✓"


def demo_write_skew(board_id: int) -> None:
    # Need 2 distinct Indian players
    with connect() as conn:
        rows = conn.execute(
            "SELECT player_id FROM player WHERE is_overseas = FALSE LIMIT 2"
        ).fetchall()
        if len(rows) < 2:
            print("  SKIP: not enough Indian players in DB")
            return
        pid1, pid2 = rows[0]["player_id"], rows[1]["player_id"]

    print("\n" + "=" * 60)
    print("DEMO 1: WRITE SKEW (Buy transaction)")
    print("=" * 60)
    print("Board purse: ₹125 cr.  Both scouts bid ₹70 cr (total ₹140 cr).")

    # ── Without FOR UPDATE ────────────────────────────────────────────────
    print("\n--- WITHOUT FOR UPDATE ---")
    with connect() as conn:
        reset_board_purse(conn, board_id)
        pick1 = add_pick(conn, board_id, pid1, Decimal("70"))
        pick2 = add_pick(conn, board_id, pid2, Decimal("70"))

    results = ["", ""]
    t1 = threading.Thread(target=_buy_without_lock, args=(board_id, pick1, Decimal("70"), results, 0))
    t2 = threading.Thread(target=_buy_without_lock, args=(board_id, pick2, Decimal("70"), results, 1))
    t1.start(); t2.start()
    t1.join();  t2.join()

    print(f"  {results[0]}")
    print(f"  {results[1]}")
    with connect() as conn:
        purse_left = get_purse(conn, board_id)
    print(f"  Purse remaining: ₹{purse_left} cr  (expected: negative if both bought!)")

    # ── With FOR UPDATE ───────────────────────────────────────────────────
    print("\n--- WITH FOR UPDATE ---")
    with connect() as conn:
        reset_board_purse(conn, board_id)
        pick1 = add_pick(conn, board_id, pid1, Decimal("70"))
        pick2 = add_pick(conn, board_id, pid2, Decimal("70"))

    results = ["", ""]
    t1 = threading.Thread(target=_buy_with_lock, args=(board_id, pick1, Decimal("70"), results, 0))
    t2 = threading.Thread(target=_buy_with_lock, args=(board_id, pick2, Decimal("70"), results, 1))
    t1.start(); t2.start()
    t1.join();  t2.join()

    print(f"  {results[0]}")
    print(f"  {results[1]}")
    with connect() as conn:
        purse_left = get_purse(conn, board_id)
    print(f"  Purse remaining: ₹{purse_left} cr  (expected: ₹55 cr)")


# ── Demo 2: Lost Update ───────────────────────────────────────────────────────

def _edit_without_version(pick_id: int, new_bid: Decimal, results: list, idx: int) -> None:
    """Edit without version check — demonstrates lost update."""
    with connect() as conn:
        time.sleep(0.03 * idx)  # scout 2 saves slightly later
        conn.execute(
            """UPDATE draft_pick SET max_bid_cr = %s, updated_at = now()
               WHERE pick_id = %s""",
            (new_bid, pick_id),
        )
        conn.commit()
        results[idx] = f"Scout {idx+1}: saved bid ₹{new_bid} cr (no version check)"


def _edit_with_version(pick_id: int, old_version: int, new_bid: Decimal,
                       results: list, idx: int) -> None:
    """Edit WITH version check — prevents lost update."""
    with connect() as conn:
        time.sleep(0.03 * idx)  # scout 2 saves slightly later
        cur = conn.execute(
            """UPDATE draft_pick
                  SET max_bid_cr = %s, updated_at = now(), version = version + 1
               WHERE pick_id = %s AND version = %s""",
            (new_bid, pick_id, old_version),
        )
        if cur.rowcount == 0:
            conn.rollback()
            results[idx] = (
                f"Scout {idx+1}: REFUSED — 'Someone else changed this pick'  ✓"
            )
        else:
            conn.commit()
            results[idx] = f"Scout {idx+1}: saved bid ₹{new_bid} cr  ✓"


def demo_lost_update(board_id: int) -> None:
    with connect() as conn:
        pid = conn.execute(
            "SELECT player_id FROM player WHERE is_overseas = FALSE LIMIT 1"
        ).fetchone()["player_id"]

    print("\n" + "=" * 60)
    print("DEMO 2: LOST UPDATE (version column)")
    print("=" * 60)
    print("Both scouts open the same pick (version=1) and try to save different bids.")

    # ── Without version check ─────────────────────────────────────────────
    print("\n--- WITHOUT version check ---")
    with connect() as conn:
        reset_board_purse(conn, board_id)
        pick_id = add_pick(conn, board_id, pid, Decimal("15"))

    results = ["", ""]
    t1 = threading.Thread(target=_edit_without_version, args=(pick_id, Decimal("18"), results, 0))
    t2 = threading.Thread(target=_edit_without_version, args=(pick_id, Decimal("22"), results, 1))
    t1.start(); t2.start()
    t1.join();  t2.join()

    with connect() as conn:
        final_bid = conn.execute(
            "SELECT max_bid_cr FROM draft_pick WHERE pick_id = %s", (pick_id,)
        ).fetchone()["max_bid_cr"]
    print(f"  {results[0]}")
    print(f"  {results[1]}")
    print(f"  Final bid in DB: ₹{final_bid} cr  (scout 1's ₹18 was overwritten by scout 2!)")

    # ── With version check ────────────────────────────────────────────────
    print("\n--- WITH version check ---")
    with connect() as conn:
        reset_board_purse(conn, board_id)
        pick_id = add_pick(conn, board_id, pid, Decimal("15"))
        v = get_version(conn, pick_id)

    results = ["", ""]
    # Both scouts read version=v at the same time
    t1 = threading.Thread(target=_edit_with_version, args=(pick_id, v, Decimal("18"), results, 0))
    t2 = threading.Thread(target=_edit_with_version, args=(pick_id, v, Decimal("22"), results, 1))
    t1.start(); t2.start()
    t1.join();  t2.join()

    with connect() as conn:
        final_bid = conn.execute(
            "SELECT max_bid_cr FROM draft_pick WHERE pick_id = %s", (pick_id,)
        ).fetchone()["max_bid_cr"]
    print(f"  {results[0]}")
    print(f"  {results[1]}")
    print(f"  Final bid in DB: ₹{final_bid} cr  (only scout 1's save succeeded)")


# ── Main ──────────────────────────────────────────────────────────────────────

def main() -> None:
    with connect() as conn:
        board_id = setup_board(conn)
        print(f"Using board_id = {board_id}")

    demo_write_skew(board_id)
    demo_lost_update(board_id)

    # Cleanup
    with connect() as conn:
        reset_board_purse(conn, board_id)
    print("\nDone. All demo picks removed.")


if __name__ == "__main__":
    main()
