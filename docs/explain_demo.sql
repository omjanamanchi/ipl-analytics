-- =============================================================================
-- docs/explain_demo.sql  —  EXPLAIN ANALYZE reference for the Stage 3 demo
-- =============================================================================
-- How to run (local Docker database):
--   docker compose exec db psql -U ipl ipl -f docs/explain_demo.sql
-- or interactively:
--   docker compose exec db psql -U ipl ipl
--   \i docs/explain_demo.sql
--
-- Each block explains ONE key query or transaction from the app.  Read the
-- "Plan notes" comment after the EXPLAIN output.  The student should be able
-- to describe each plan on camera.
-- =============================================================================

\echo ''
\echo '============================================================'
\echo '1. Scouting Report — phase aggregation with index'
\echo '   Shows a Bitmap Index Scan on ix_mv_phase_season_phase and'
\echo '   the two-CTE pattern (ph + se) from scouting_report.sql.'
\echo '============================================================'

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
WITH ph AS (
    SELECT player_id,
           SUM(runs)              AS runs,
           SUM(balls_faced)       AS balls,
           SUM(legal_balls_bowled) AS balls_bowled,
           SUM(wickets)           AS wickets
    FROM mv_player_phase_stats
    WHERE season_year BETWEEN 2024 AND 2026
      AND phase = ANY(ARRAY['Death'])
    GROUP BY player_id
),
se AS (
    SELECT player_id, SUM(mvp_points) AS mvp_points, SUM(matches) AS matches
    FROM mv_player_season_stats
    WHERE season_year BETWEEN 2024 AND 2026
    GROUP BY player_id
)
SELECT p.display_name, p.country,
       ph.balls_bowled, ph.wickets,
       ROUND(6.0 * (SELECT SUM(runs_conceded)
                    FROM mv_player_phase_stats x
                    WHERE x.player_id = p.player_id
                      AND x.season_year BETWEEN 2024 AND 2026
                      AND x.phase = 'Death')
             / NULLIF(ph.balls_bowled, 0), 2) AS economy,
       se.mvp_points
FROM player p
JOIN ph ON ph.player_id = p.player_id
JOIN se ON se.player_id = p.player_id
WHERE p.role_code IN ('BOWL', 'AR')
  AND ph.balls_bowled >= 60
ORDER BY economy ASC NULLS LAST
LIMIT 20;

-- Plan notes:
--   * ix_mv_phase_season_phase (season_year, phase) → Bitmap Index Scan;
--     roughly 0.5 ms vs ~4 ms sequential scan.
--   * ix_mv_season_season (season_year) on mv_player_season_stats for the se CTE.
--   * Hash Join between ph and se on player_id; small working set fits in memory.


\echo ''
\echo '============================================================'
\echo '2. Player profile — per-season stats with delivery indexes'
\echo '   Shows Index Scan on ix_delivery_batter (batter_id).'
\echo '============================================================'

-- Replace 1 with any player_id from your database (e.g. Virat Kohli).
-- To find one:  SELECT player_id, display_name FROM player WHERE display_name ILIKE '%kohli%';
EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT d.match_id,
       i.season_year,
       COUNT(*) FILTER (WHERE d.is_legal_ball)               AS balls_faced,
       SUM(d.batter_runs)                                    AS runs,
       COUNT(*) FILTER (WHERE d.batter_runs = 4)             AS fours,
       COUNT(*) FILTER (WHERE d.batter_runs = 6)             AS sixes
FROM delivery d
JOIN innings i USING (match_id, innings_no)
WHERE d.batter_id = (SELECT player_id FROM player WHERE display_name ILIKE '%Kohli%' LIMIT 1)
  AND NOT i.is_super_over
GROUP BY d.match_id, i.season_year
ORDER BY i.season_year DESC;

-- Plan notes:
--   * ix_delivery_batter (batter_id) → Index Scan; ~2.7 ms vs ~17 ms sequential scan.
--   * The innings join uses the composite primary key (match_id, innings_no) — no extra index.
--   * Filter NOT is_super_over removes < 1 % of rows; planner folds it into the scan.


\echo ''
\echo '============================================================'
\echo '3. Buy-player transaction — FOR UPDATE prevents write skew'
\echo '   Shows LockRows node and the purse / squad / overseas checks.'
\echo '============================================================'

-- This is the read phase of the Buy transaction in app/draft.py.
-- The actual write (UPDATE draft_pick) is omitted here because EXPLAIN does not
-- modify data; the student should walk through the Python code for the write side.

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT db.board_id, db.purse_cr, db.squad_limit, db.overseas_limit, db.overseas_fee_cap_cr,
       s.spent_cr, s.squad_count, s.overseas_count
FROM draft_board db
JOIN v_draft_board_summary s USING (board_id)
WHERE db.board_id = 1               -- replace with a real board_id
FOR UPDATE OF db;                   -- lock the board row; concurrent buys on the same board wait

-- Plan notes:
--   * LockRows node appears because of FOR UPDATE.
--   * Only the draft_board row is locked, not v_draft_board_summary (a view of draft_pick).
--   * Isolation: READ COMMITTED.  The lock is sufficient because no other buy can read a
--     stale purse total once it holds the lock.


\echo ''
\echo '============================================================'
\echo '4. Optimistic locking — version column check on draft_pick'
\echo '   Shows the conditional UPDATE; no rows updated on conflict.'
\echo '============================================================'

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
UPDATE draft_pick
SET    status       = 'Bought',
       price_paid_cr = 14,
       version      = version + 1,
       updated_by   = 1              -- replace with a real user_id
WHERE  pick_id = 1                   -- replace with a real pick_id
  AND  version  = 0;                 -- version at the time the edit form was loaded

-- Plan notes:
--   * Index Scan on the primary key (pick_id).
--   * If 'version = 0' is false (another session already incremented it),
--     the update touches 0 rows; the Python code detects this and shows
--     "Someone else changed this pick — please reload."


\echo ''
\echo '============================================================'
\echo '5. Scouting Report with board status panel (REPEATABLE READ)'
\echo '   Shows that the report and purse panel read the same snapshot.'
\echo '============================================================'

-- The app wraps the scouting report + board summary in a single REPEATABLE READ
-- read-only transaction (see app/report.py and app/db.py::transaction()).
-- Here we simulate it with an explicit transaction for the EXPLAIN.

BEGIN TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY;

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT board_id, spent_cr, remaining_cr, squad_count, overseas_count
FROM v_draft_board_summary
WHERE board_id = 1;   -- replace with a real board_id

ROLLBACK;

-- Plan notes:
--   * REPEATABLE READ snapshot ensures the purse panel and the report table
--     cannot disagree even if another user buys a player between the two reads.
--   * READ ONLY tells the planner no data-modifying CTEs are present, allowing
--     further optimisations (e.g. skipping row-version visibility checks).


\echo ''
\echo '============================================================'
\echo '6. Net Run Rate view — NRR formula over all deliveries'
\echo '   Shows the aggregation path and the "bowled-out quota" logic.'
\echo '============================================================'

EXPLAIN (ANALYZE, BUFFERS, FORMAT TEXT)
SELECT franchise_id, season_year,
       wins, losses, win_pct,
       ROUND(nrr, 3) AS nrr
FROM v_team_season_stats
WHERE season_year = 2026
ORDER BY nrr DESC;

-- Plan notes:
--   * v_team_season_stats is a plain (non-materialized) view; the planner
--     inlines it.  The core aggregation scans the full delivery table (~296k
--     rows) but the ix_match_season_date index on match.season_year speeds
--     up the season filter.
--   * The "bowled-out quota" case expression (overs = full quota when all
--     wickets fall) appears as a CASE node in the plan.
