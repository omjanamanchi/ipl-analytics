#!/usr/bin/env bash
# Copy the fully loaded LOCAL database to Cloud SQL:
#   pg_dump (local or Docker) -> Cloud Storage -> gcloud sql import -> grants for the app user.
# Requires: a loaded local DB (make load) and deploy/gcp_setup.sh already run.
set -euo pipefail
cd "$(dirname "$0")/.."
source deploy/gcp.env
BUCKET="${PROJECT_ID}-db-import"
DUMP="data/raw/ipl_dump.sql"

echo "== Dumping local database"
# --no-owner/--no-acl: Cloud SQL import runs as the 'postgres' user; ownership from the
# laptop would not exist there.  Grants are applied separately below.
#
# Two modes:
#   Docker  — pg_dump is NOT installed on the host (Windows); run it inside the container.
#             Output is piped to stdout and redirected to $DUMP on the host (no --file flag
#             so nothing is written inside the container).
#   Local   — pg_dump is on PATH; read the connection URL from .env or DATABASE_URL.
if ! command -v pg_dump >/dev/null 2>&1; then
  echo "  pg_dump not found on PATH; running inside Docker container"
  docker compose exec -T db pg_dump \
    -U ipl -d ipl \
    --format=plain --no-owner --no-acl --clean --if-exists \
    > "$DUMP"
else
  # Read DATABASE_URL from .env if it is not already in the environment
  if [[ -z "${DATABASE_URL:-}" && -f .env ]]; then
    DATABASE_URL="$(grep '^DATABASE_URL=' .env | head -1 | cut -d= -f2-)"
    export DATABASE_URL
  fi
  LOCAL_DB="${DATABASE_URL:-postgresql://ipl:ipl_local_dev@localhost:5433/ipl}"
  pg_dump "$LOCAL_DB" \
    --format=plain --no-owner --no-acl --clean --if-exists \
    > "$DUMP"
fi

# Remove statement types Cloud SQL's importer rejects:
#  * COMMENT ON EXTENSION (needs true superuser)
#  * SET transaction_timeout (written by pg_dump 17+, unknown to PostgreSQL 16)
sed -i.bak -e '/^COMMENT ON EXTENSION/d' -e '/^SET transaction_timeout/d' "$DUMP" && rm -f "$DUMP.bak"

# Scrub demo data from the dump so the TA starts with a clean slate:
#  * Remove all draft_pick rows (TA will add their own picks).
#  * Keep only the demo app_user (username = 'om'); delete all others.
#  * Reset failed_logins and locked_until on the remaining user.
# We append a SQL block to the dump so it runs after the data is loaded.
echo "== Scrubbing demo data from dump"
cat >> "$DUMP" <<'EOSQL'

-- Scrub demo data ---------------------------------------------------------
SET search_path = public;
DELETE FROM draft_pick;
DELETE FROM draft_board WHERE owner_id NOT IN (SELECT user_id FROM app_user WHERE username = 'om');
DELETE FROM board_member WHERE user_id NOT IN (SELECT user_id FROM app_user WHERE username = 'om');
DELETE FROM app_user WHERE username <> 'om';
UPDATE app_user SET failed_logins = 0, locked_until = NULL;
-- -------------------------------------------------------------------------
EOSQL

# Quick sanity check: the scrub statements must appear at the end of the dump.
if ! grep -q 'DELETE FROM draft_pick' "$DUMP"; then
  echo "ERROR: scrub statements not found in dump — aborting" >&2
  exit 1
fi
echo "  scrub statements confirmed in dump"

echo "== Uploading to gs://${BUCKET}"
gcloud storage cp "$DUMP" "gs://${BUCKET}/ipl_dump.sql"
gcloud storage cp db/grants.sql "gs://${BUCKET}/grants.sql"

echo "== Importing into Cloud SQL (a few minutes)"
gcloud sql import sql "$INSTANCE" "gs://${BUCKET}/ipl_dump.sql" --database="$DB_NAME" --user=postgres --quiet
gcloud sql import sql "$INSTANCE" "gs://${BUCKET}/grants.sql"   --database="$DB_NAME" --user=postgres --quiet

echo "== Cleaning up the dump (it contains the whole database)"
gcloud storage rm "gs://${BUCKET}/ipl_dump.sql" "gs://${BUCKET}/grants.sql"
echo "Done."
