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
#     DEMO_USER_PASSWORD   — the demo account password (same as local .env)
#     APP_DB_PASS          — Cloud SQL password for ipl_app (from Secret Manager)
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

gcloud config set project "$PROJECT_ID"

# ── 1. Workload Identity Pool ─────────────────────────────────────────────────
echo "== Creating Workload Identity Pool"
gcloud iam workload-identity-pools create "$POOL_ID" \
  --location="global" \
  --display-name="GitHub Actions Pool" \
  --description="Allows GitHub Actions to authenticate without JSON keys" \
  2>/dev/null || echo "  (already exists)"

POOL_NAME="projects/${PROJECT_ID}/locations/global/workloadIdentityPools/${POOL_ID}"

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

# ── 4. IAM roles (least privilege) ───────────────────────────────────────────
echo "== Granting IAM roles"
# App Engine deploy
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/appengine.deployer" --condition=None --quiet
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/appengine.serviceAdmin" --condition=None --quiet
# Cloud Build (App Engine deploy triggers a build)
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudbuild.builds.builder" --condition=None --quiet
# Cloud SQL — migrations via Auth Proxy
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/cloudsql.client" --condition=None --quiet
# Storage — App Engine staging bucket
gcloud projects add-iam-policy-binding "$PROJECT_ID" \
  --member="serviceAccount:${SA_EMAIL}" \
  --role="roles/storage.admin" --condition=None --quiet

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
echo "  VARIABLE WIF_PROVIDER    = ${PROVIDER_RESOURCE}"
echo "  VARIABLE DEPLOY_SA       = ${SA_EMAIL}"
echo "  VARIABLE PROJECT_ID      = ${PROJECT_ID}"
echo "  VARIABLE REGION          = ${REGION}"
echo "  VARIABLE INSTANCE        = ${INSTANCE}"
echo "  VARIABLE DB_NAME         = ${DB_NAME:-ipl}"
echo "  VARIABLE APP_DB_USER     = ${APP_DB_USER:-ipl_app}"
echo "  VARIABLE INSTANCE_CONNECTION_NAME = ${PROJECT_ID}:${REGION}:${INSTANCE}"
echo ""
echo "  SECRET DEMO_USER_PASSWORD = (your DEMO_USER_PASSWORD from .env)"
APP_DB_PASS="$(gcloud secrets versions access latest --secret=ipl-db-pass 2>/dev/null || echo '<retrieve from Secret Manager: ipl-db-pass>')"
echo "  SECRET APP_DB_PASS        = ${APP_DB_PASS}"
