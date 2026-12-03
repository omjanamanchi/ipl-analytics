#!/usr/bin/env bash
# Copy the fully loaded LOCAL database to Cloud SQL:
#   pg_dump (local) -> Cloud Storage -> gcloud sql import -> grants for the app user.
# Requires: a loaded local DB (make load) and deploy/gcp_setup.sh already run.
set -euo pipefail
cd "$(dirname "$0")/.."
source deploy/gcp.env
BUCKET="${PROJECT_ID}-db-import"
LOCAL_DB="${DATABASE_URL:-postgresql://localhost/ipl}"
DUMP="data/raw/ipl_dump.sql"

echo "== Dumping local database"
# --no-owner/--no-acl: Cloud SQL import runs as the 'postgres' user; ownership from the
# laptop would not exist there. Grants are applied separately below.
#
# If pg_dump is not installed locally, fall back to running it inside the Docker container.
PG_DUMP_CMD="pg_dump"
if ! command -v pg_dump >/dev/null 2>&1; then
  echo "  pg_dump not found on PATH; falling back to docker compose exec"
  PG_DUMP_CMD="docker compose exec -T db pg_dump"
fi
$PG_DUMP_CMD "$LOCAL_DB" --format=plain --no-owner --no-acl --clean --if-exists --file="$DUMP"
# Remove statement types Cloud SQL's importer rejects:
#  * COMMENT ON EXTENSION (needs true superuser)
#  * SET transaction_timeout (written by pg_dump 17+, unknown to PostgreSQL 16)
sed -i.bak -e '/^COMMENT ON EXTENSION/d' -e '/^SET transaction_timeout/d' "$DUMP" && rm -f "$DUMP.bak"

# Scrub demo data from the dump so the TA starts with a clean slate:
#  * Remove all draft_pick rows (TA will add their own picks).
#  * Keep only the demo app_user (username = 'om'); delete all others.
#  * Reset failed_logins and locked_until on the remaining user.
# We use a temp psql script on the dump file (pure sed/grep is fragile on multi-line SQL).
echo "== Scrubbing demo data from dump"
SCRUB_SQL="data/raw/scrub_demo.sql"
cat > "$SCRUB_SQL" <<'EOSQL'
DELETE FROM draft_pick;
DELETE FROM board_member WHERE user_id NOT IN (SELECT user_id FROM app_user WHERE username = 'om');
DELETE FROM app_user WHERE username <> 'om';
UPDATE app_user SET failed_logins = 0, locked_until = NULL;
EOSQL
# Append the scrub SQL at the end of the dump so it runs after the data is loaded.
cat "$SCRUB_SQL" >> "$DUMP"
rm -f "$SCRUB_SQL"

echo "== Uploading to gs://${BUCKET}"
gcloud storage cp "$DUMP" "gs://${BUCKET}/ipl_dump.sql"
gcloud storage cp db/grants.sql "gs://${BUCKET}/grants.sql"

echo "== Importing into Cloud SQL (a few minutes)"
gcloud sql import sql "$INSTANCE" "gs://${BUCKET}/ipl_dump.sql" --database="$DB_NAME" --user=postgres --quiet
gcloud sql import sql "$INSTANCE" "gs://${BUCKET}/grants.sql"   --database="$DB_NAME" --user=postgres --quiet

echo "== Cleaning up the dump (it is the whole database)"
gcloud storage rm "gs://${BUCKET}/ipl_dump.sql" "gs://${BUCKET}/grants.sql"
echo "Done."
