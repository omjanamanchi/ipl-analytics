-- Migration 001: add ix_board_member_user index
-- Applied by: etl/migrate.py
-- Never drops user data; safe to re-run (IF NOT EXISTS).

CREATE INDEX IF NOT EXISTS ix_board_member_user ON board_member (user_id);
