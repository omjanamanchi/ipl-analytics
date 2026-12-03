#!/usr/bin/env bash
# One-time CI/CD setup for GitHub Actions Workload Identity Federation.
#
# Run this ONCE from Git Bash on Windows after deploy/gcp_setup.sh:
#   gcloud auth login
#   source deploy/gcp.env
#   bash deploy/ci_setup.sh
#
# After running, add these GitHub secrets / variables to the repository
# (Settings → Secrets and variables → Actions):
#
#   SECRETS (keep these out of logs):
#     DB_ADMIN_PASS        — Cloud SQL admin password (postgres user) — copy command printed below
#     APP_DB_PASS          — Cloud SQL password for ipl_app — copy command printed below
#
#   VARIABLES (can be visible):
#     PROJECT_ID           — your GCP project id
#     REGION               — e.g. us-central1
#     INSTANCE             — Cloud SQL instance name
#     DB_NAME              — ipl
#     APP_DB_USER          — ipl_app
#     INSTANCE_CONNECTION_NAME  — project:region:instance
#     WIF_PROVIDER         — printed by this script
#     DEPLOY_SA            — printed by this script
#
set -euo pipefail
source "$(dirname "$0")/gcp.env"

GITHUB_REPO="${GITHUB_REPO:-omjanamanchi/ipl-analytics}"   # owner/repo
POOL_ID="github-actions-pool"
PROVIDER_ID="github-provider"
SA_NAME="github-deploy-sa"
SA_EMAIL="${SA_NAME}@${PROJECT_ID}.iam.gserviceaccount.com"
APP_ENGINE_SA="${PROJECT_ID}@appspot.gserviceaccount.com"
PROJECT_NUMBER="$(gcloud projects describe "$PROJECT_ID" --format='value(projectNumber)')"

gcloud config set project "$PROJECT_ID"

# ── 1. Workload Identity Pool ─────────────────────────────────────────────────
echo "== Creating Workload Identity Pool"
gcloud iam workload-identity-pools create "$POOL_ID" \
  --location="global" \
  --display-name="GitHub Actions Pool" \
  --description="Allows GitHub Actions to authenticate without JSON keys" \
  2>/dev/null || echo "  (already exists)"

POOL_NAME="projects/${PROJECT_NUMBER}/locations/global/workloadIdentityPools/${POOL_ID}"

# ── 2. OIDC provider ──────────────────────────────────────────────────────────
echo "== Creating OIDC provider"
gcloud iam workload-identity-pools providers create-oidc "$PROVIDER_ID" \
  --location="global" \
  --workload-identity-pool="$POOL_ID" \
  --issuer-uri="https://token.actions.githubusercontent.com" \
  --attribute-mapping="google.subject=assertion.sub,attribute.repository=assertion.repository" \
  --attribute-condition="assertion.repository=='${GITHUB_REPO}'" \
  2>/dev/null || echo "  (already exists)"

PROVIDER_RESOURCE="${POOL_NAME}/providers/${PROVIDER_ID}"

# ── 3. Service account ────────────────────────────────────────────────────────
echo "== Creating deploy service account"
gcloud iam service-accounts create "$SA_NAME" \
  --display-name="GitHub Actions deploy SA" \
  2>/dev/null || echo "  (already exists)"

# ── 4. IAM roles (least privilege for gcloud app deploy) ─────────────────────
echo "== Granting IAM roles"
# App Engine: create new versions
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/appengine.deployer" --condition=None --quiet
# App Engine: migrate traffic to the new version (--promote, the default)
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/appengine.serviceAdmin" --condition=None --quiet
# Cloud Build: App Engine deploy triggers a build internally
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudbuild.builds.builder" --condition=None --quiet
# Cloud SQL: connect through the Auth Proxy
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudsql.client" --condition=None --quiet
# Cloud Storage: App Engine staging bucket (required by gcloud app deploy)
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/storage.admin" --condition=None --quiet
# IAM: act as the App Engine default SA when deploying
# (required by google-github-actions/deploy-appengine)
gcloud iam service-accounts add-iam-policy-binding "${APP_ENGINE_SA}" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/iam.serviceAccountUser" \
  --condition=None --quiet

# ── 5. Allow GitHub to impersonate the SA ────────────────────────────────────
echo "== Binding Workload Identity to service account"
gcloud iam service-accounts add-iam-policy-binding "$SA_EMAIL" \
  --role="roles/iam.workloadIdentityUser" \
  --member="principalSet://iam.googleapis.com/${POOL_NAME}/attribute.repository/${GITHUB_REPO}" \
  --condition=None --quiet

# ── 6. Print the values to add to GitHub ─────────────────────────────────────
echo ""
echo "== Add these to GitHub Secrets/Variables (Settings → Secrets and variables → Actions):"
echo ""
echo "  VARIABLE WIF_PROVIDER             = ${PROVIDER_RESOURCE}"
echo "  VARIABLE DEPLOY_SA                = ${SA_EMAIL}"
echo "  VARIABLE PROJECT_ID               = ${PROJECT_ID}"
echo "  VARIABLE REGION                   = ${REGION}"
echo "  VARIABLE INSTANCE                 = ${INSTANCE}"
echo "  VARIABLE DB_NAME                  = ${DB_NAME:-ipl}"
echo "  VARIABLE APP_DB_USER              = ${APP_DB_USER:-ipl_app}"
echo "  VARIABLE INSTANCE_CONNECTION_NAME = ${PROJECT_ID}:${REGION}:${INSTANCE}"
echo ""
echo "  Copy the SECRET values to the clipboard with these commands (run each one, then paste):"
echo ""
echo "    SECRET DB_ADMIN_PASS  (admin/postgres password):"
echo "      gcloud secrets versions access latest --secret=ipl-db-admin-password | clip"
echo ""
echo "    SECRET APP_DB_PASS  (ipl_app password):"
echo "      gcloud secrets versions access latest --secret=ipl-db-app-password | clip"
echo ""
echo "  Note: never print secret values in a terminal — the clip command sends them directly"
echo "  to the clipboard without displaying them."
