#!/usr/bin/env bash
# Copyright 2026 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Bootstraps the two Rucio Storage Elements (RSEs) after `gcluster deploy`:
#   - SITE1_XROOTD (Project 1): XRootD/WebDAV endpoint backed by GKE POSIX disk
#   - SITE2_GCS    (Project 2): GCS bucket via keyless Cross-Project Workload Identity
#                               (default: `workload-identity`, zero static/HMAC keys)
#                               or optional S3/HMAC signed URLs (`--auth-mode hmac`)
#
# Usage:
#   ./scripts/bootstrap-sites.sh \
#     --site1-project <site1-project-id> \
#     --site1-region <site1-region> \
#     --deployment-name <deployment-name> \
#     [--namespace rucio] \
#     [--auth-mode workload-identity|hmac]

set -euo pipefail

SITE1_PROJECT_ID=""
SITE1_REGION=""
DEPLOYMENT_NAME=""
NAMESPACE="rucio"
AUTH_MODE="workload-identity"
SITE2_SA_EMAIL=""
SITE2_BUCKET=""
SITE2_PROJECT_ID=""
SITE2_REGION=""
TMP_DIR=""

cleanup() {
  if [[ -n "${TMP_DIR}" && -d "${TMP_DIR}" ]]; then
    rm -rf "${TMP_DIR}"
  fi
}
trap cleanup EXIT

usage() {
  cat <<'EOF'
Usage: bootstrap-sites.sh [options]

Options:
  --site1-project <id>     Site 1 GCP project ID (alias: --project1; optional if kubectl context is set)
  --site1-region <region>  Site 1 GCP region (alias: --region1; optional if kubectl context is set)
  --deployment-name <name> Cluster Toolkit deployment_name (default: inferred from context)
  --namespace <ns>         Kubernetes namespace for Rucio (default: rucio)
  --auth-mode <mode>       Site 2 GCS auth mode: 'workload-identity' (default, keyless) or 'hmac'
  --site2-sa-email <email> Site 2 GCS service account email (used in 'hmac' mode; auto-detected from KSA)
  --site2-bucket <name>    Site 2 GCS bucket name (default: auto-detected from rucio-client pod)
  --site2-project <id>     Site 2 GCP project ID (default: auto-detected from rucio-client pod)
  --site2-region <region>  Site 2 GCP region (default: auto-detected from rucio-client pod)
  -h, --help               Show this help message
EOF
}

require_arg() {
  if [[ $# -lt 2 || -z "$2" ]]; then
    echo "ERROR: option '$1' requires a non-empty value." >&2
    usage >&2
    exit 1
  fi
}

get_running_pod() {
  local selector="$1"
  local pod
  pod="$(kubectl -n "${NAMESPACE}" get pod -l "${selector}" \
    --field-selector=status.phase=Running \
    -o jsonpath='{.items[0].metadata.name}')"
  if [[ -z "${pod}" ]]; then
    echo "ERROR: no Running pod found matching selector '${selector}' in namespace '${NAMESPACE}'." >&2
    exit 1
  fi
  printf '%s' "${pod}"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --site1-project|--project1) require_arg "$@"; SITE1_PROJECT_ID="$2"; shift 2 ;;
    --site1-region|--region1)   require_arg "$@"; SITE1_REGION="$2"; shift 2 ;;
    --deployment-name)          require_arg "$@"; DEPLOYMENT_NAME="$2"; shift 2 ;;
    --namespace)                require_arg "$@"; NAMESPACE="$2"; shift 2 ;;
    --auth-mode)                require_arg "$@"; AUTH_MODE="$2"; shift 2 ;;
    --site2-sa-email)           require_arg "$@"; SITE2_SA_EMAIL="$2"; shift 2 ;;
    --site2-bucket)             require_arg "$@"; SITE2_BUCKET="$2"; shift 2 ;;
    --site2-project)            require_arg "$@"; SITE2_PROJECT_ID="$2"; shift 2 ;;
    --site2-region)             require_arg "$@"; SITE2_REGION="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ "${AUTH_MODE}" != "workload-identity" && "${AUTH_MODE}" != "hmac" ]]; then
  echo "ERROR: --auth-mode must be 'workload-identity' or 'hmac' (got '${AUTH_MODE}')." >&2
  exit 1
fi

for cmd in kubectl gcloud python3; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: required CLI '${cmd}' not found in PATH." >&2
    exit 1
  fi
done

if [[ -n "${SITE1_PROJECT_ID}" && -n "${SITE1_REGION}" && -n "${DEPLOYMENT_NAME}" ]]; then
  echo "==> Fetching GKE credentials for cluster '${DEPLOYMENT_NAME}' in ${SITE1_PROJECT_ID} (${SITE1_REGION})..."
  gcloud container clusters get-credentials "${DEPLOYMENT_NAME}" \
    --region "${SITE1_REGION}" \
    --project "${SITE1_PROJECT_ID}" \
    --quiet
fi

echo "==> Waiting for core Rucio, FTS3, Site 1 XRootD, and Site 2 GCS gateway deployments in namespace '${NAMESPACE}'..."
kubectl -n "${NAMESPACE}" rollout status deployment/server-rucio-server --timeout=300s
kubectl -n "${NAMESPACE}" rollout status deployment/fts-server --timeout=300s
kubectl -n "${NAMESPACE}" rollout status deployment/site1-xrootd --timeout=300s
if [[ "${AUTH_MODE}" == "workload-identity" ]]; then
  kubectl -n "${NAMESPACE}" rollout status deployment/site2-gcs-gateway --timeout=300s
fi
kubectl -n "${NAMESPACE}" rollout status deployment/rucio-client --timeout=300s

CLIENT_POD="$(get_running_pod "app=rucio-client")"
echo "==> Using client pod: ${CLIENT_POD}"

# Auto-detect Site 2 metadata injected into rucio-client by Cluster Toolkit.
if [[ -z "${SITE2_BUCKET}" ]]; then
  SITE2_BUCKET="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- printenv SITE2_GCS_BUCKET)"
fi
if [[ -z "${SITE2_PROJECT_ID}" ]]; then
  SITE2_PROJECT_ID="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- printenv SITE2_PROJECT_ID)"
fi
if [[ -z "${SITE2_REGION}" ]]; then
  SITE2_REGION="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- printenv SITE2_REGION)"
fi

echo "==> Site 1 RSE: SITE1_XROOTD (GKE POSIX PVC via xrd1:1094)"
echo "==> Site 2 RSE: SITE2_GCS (Project: ${SITE2_PROJECT_ID}, Bucket: gs://${SITE2_BUCKET}, Region: ${SITE2_REGION}, Auth: ${AUTH_MODE})"

echo "==> Verifying Rucio server connectivity..."
kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio whoami

if [[ "${AUTH_MODE}" == "workload-identity" ]]; then
  echo "==> Registering SITE1_XROOTD and keyless SITE2_GCS (via site2-gcs:8443 Workload Identity gateway)..."
  # shellcheck disable=SC2016
  kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- /bin/bash -ec '
    run_idempotent() {
      local err
      if ! err="$("$@" 2>&1 >/dev/null)"; then
        if grep -qiE "already exists|duplicate" <<<"${err}"; then
          return 0
        fi
        echo "${err}" >&2
        return 1
      fi
    }

    # Site 1: XRootD + HTTPS/WebDAV backed by GKE Persistent Disk POSIX storage
    run_idempotent rucio rse add SITE1_XROOTD
    run_idempotent rucio rse protocol add SITE1_XROOTD --hostname xrd1 \
      --scheme davs --prefix //rucio --port 1094 \
      --impl rucio.rse.protocols.gfal.Default \
      --domain-json "{\"wan\": {\"read\": 1, \"write\": 1, \"delete\": 1, \"third_party_copy_read\": 1, \"third_party_copy_write\": 1}, \"lan\": {\"read\": 2, \"write\": 2, \"delete\": 2}}"
    run_idempotent rucio rse protocol add SITE1_XROOTD --hostname xrd1 \
      --scheme root --prefix //rucio --port 1094 \
      --impl rucio.rse.protocols.gfal.Default \
      --domain-json "{\"wan\": {\"read\": 2, \"write\": 2, \"delete\": 2, \"third_party_copy_read\": 2, \"third_party_copy_write\": 2}, \"lan\": {\"read\": 1, \"write\": 1, \"delete\": 1}}"
    run_idempotent rucio rse attribute set SITE1_XROOTD --key fts --value https://fts:8446

    # Site 2: Project 2 GCS bucket via keyless Cross-Project GKE Workload Identity WebDAV gateway
    run_idempotent rucio rse add SITE2_GCS
    run_idempotent rucio rse protocol add SITE2_GCS --hostname site2-gcs \
      --scheme davs --prefix / --port 8443 \
      --impl rucio.rse.protocols.gfal.Default \
      --domain-json "{\"wan\": {\"read\": 1, \"write\": 1, \"delete\": 1, \"third_party_copy_read\": 1, \"third_party_copy_write\": 1}, \"lan\": {\"read\": 1, \"write\": 1, \"delete\": 1}}"
    run_idempotent rucio rse attribute set SITE2_GCS --key fts --value https://fts:8446
    run_idempotent rucio rse attribute set SITE2_GCS --key skip_upload_stat --value True
    run_idempotent rucio rse attribute set SITE2_GCS --key verify_checksum --value False

    # Bidirectional network links between Site 1 and Site 2
    rucio rse distance set SITE1_XROOTD SITE2_GCS --distance 1 --bidirectional

    # Quotas and demo scope
    rucio account limit set root --rse SITE1_XROOTD --bytes infinity
    rucio account limit set root --rse SITE2_GCS --bytes infinity
    run_idempotent rucio scope add --account root test
  '

  # Configure FTS3 to use HTTP streaming (GET -> PUT) for the keyless WebDAV-to-GCS gateway,
  # since rclone serve webdav does not implement WLCG HTTP-TPC COPY verbs. Setting tpc_support
  # to NONE on davs://site2-gcs triggers streaming for transfers to/from Site 2 while keeping
  # HTTP-TPC enabled on davs://xrd1 for any future TPC-capable sites.
  echo "==> Configuring FTS3 streaming copy mode for Site 2 WebDAV gateway..."
  FTS_POD="$(get_running_pod "app=fts,tier=server")"
  # shellcheck disable=SC2016
  kubectl -n "${NAMESPACE}" exec "${FTS_POD}" -- /bin/bash -ec '
    CERT=/etc/grid-security/hostcert.pem
    KEY=/etc/grid-security/hostkey.pem
    CACERT=/etc/grid-security/certificates/8cb4c2b6.0

    curl -fsS --cert "${CERT}" --key "${KEY}" --cacert "${CACERT}" \
      -H "Content-Type: application/json" -H "Accept: application/json" \
      -X POST "https://fts:8446/config/se" \
      -d "{\"davs://site2-gcs\":{\"se_info\":{\"tpc_support\":\"NONE\"}}}" >/dev/null
  '
else
  # Optional HMAC/S3-signed-URL mode (only for GCP orgs that permit SA HMAC keys).
  # The gateway GSA is created in Site 1 (Project 1) and granted bucket-scoped
  # roles/storage.objectUser on Site 2 (Project 2). GCS requires HMAC keys to be
  # created in the SA owning project.
  if [[ -z "${SITE2_SA_EMAIL}" ]]; then
    SITE2_SA_EMAIL="$(kubectl -n "${NAMESPACE}" get serviceaccount site2-gcs-gateway \
      -o jsonpath='{.metadata.annotations.iam\.gke\.io/gcp-service-account}' 2>/dev/null || true)"
  fi
  if [[ -z "${SITE2_SA_EMAIL}" ]]; then
    if [[ -z "${DEPLOYMENT_NAME}" || -z "${SITE1_PROJECT_ID}" ]]; then
      echo "ERROR: could not auto-detect Site 2 SA email; pass --site2-sa-email or both --deployment-name and --site1-project." >&2
      exit 1
    fi
    SITE2_SA_EMAIL="${DEPLOYMENT_NAME}-site2-gcs@${SITE1_PROJECT_ID}.iam.gserviceaccount.com"
  fi
  SITE2_SA_PROJECT="$(python3 -c '
import sys
email = sys.argv[1]
if "@" in email and email.endswith(".iam.gserviceaccount.com"):
    print(email.split("@", 1)[1].removesuffix(".iam.gserviceaccount.com"))
' "${SITE2_SA_EMAIL}")"
  if [[ -z "${SITE2_SA_PROJECT}" ]]; then
    SITE2_SA_PROJECT="${SITE1_PROJECT_ID}"
  fi
  if [[ -z "${SITE2_SA_PROJECT}" ]]; then
    echo "ERROR: could not determine owning GCP project for service account '${SITE2_SA_EMAIL}'." >&2
    exit 1
  fi
  echo "==> Site 2 SA:  ${SITE2_SA_EMAIL} (owning project: ${SITE2_SA_PROJECT})"

  if [[ -n "${GCS_HMAC_ACCESS_ID:-}" && -n "${GCS_HMAC_SECRET:-}" ]]; then
    echo "==> Reusing HMAC key provided via GCS_HMAC_ACCESS_ID / GCS_HMAC_SECRET."
    HMAC_ACCESS_ID="${GCS_HMAC_ACCESS_ID}"
    HMAC_SECRET="${GCS_HMAC_SECRET}"
  else
    echo "==> Creating GCS S3-interoperability HMAC key for ${SITE2_SA_EMAIL} in project ${SITE2_SA_PROJECT}..."
    HMAC_JSON="$(gcloud storage hmac create "${SITE2_SA_EMAIL}" --project="${SITE2_SA_PROJECT}" --format=json --quiet)"
    HMAC_ACCESS_ID="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d["metadata"]["accessId"])' <<<"${HMAC_JSON}")"
    HMAC_SECRET="$(python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d["secret"])' <<<"${HMAC_JSON}")"
    echo "    Created HMAC Access ID: ${HMAC_ACCESS_ID}"
    echo "    Teardown commands (save this Access ID):"
    echo "      gcloud storage hmac update ${HMAC_ACCESS_ID} --deactivate --project ${SITE2_SA_PROJECT}"
    echo "      gcloud storage hmac delete ${HMAC_ACCESS_ID} --project ${SITE2_SA_PROJECT}"
  fi

  echo "==> Registering SITE1_XROOTD and SITE2_GCS (direct S3/HMAC signed URLs)..."
  # shellcheck disable=SC2016
  kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- env \
    SITE2_BUCKET="${SITE2_BUCKET}" \
    /bin/bash -ec '
      run_idempotent() {
        local err
        if ! err="$("$@" 2>&1 >/dev/null)"; then
          if grep -qiE "already exists|duplicate" <<<"${err}"; then
            return 0
          fi
          echo "${err}" >&2
          return 1
        fi
      }

      run_idempotent rucio rse add SITE1_XROOTD
      run_idempotent rucio rse protocol add SITE1_XROOTD --hostname xrd1 \
        --scheme davs --prefix //rucio --port 1094 \
        --impl rucio.rse.protocols.gfal.Default \
        --domain-json "{\"wan\": {\"read\": 1, \"write\": 1, \"delete\": 1, \"third_party_copy_read\": 1, \"third_party_copy_write\": 1}, \"lan\": {\"read\": 2, \"write\": 2, \"delete\": 2}}"
      run_idempotent rucio rse protocol add SITE1_XROOTD --hostname xrd1 \
        --scheme root --prefix //rucio --port 1094 \
        --impl rucio.rse.protocols.gfal.Default \
        --domain-json "{\"wan\": {\"read\": 2, \"write\": 2, \"delete\": 2, \"third_party_copy_read\": 2, \"third_party_copy_write\": 2}, \"lan\": {\"read\": 1, \"write\": 1, \"delete\": 1}}"
      run_idempotent rucio rse attribute set SITE1_XROOTD --key fts --value https://fts:8446

      run_idempotent rucio rse add SITE2_GCS
      run_idempotent rucio rse protocol add SITE2_GCS --hostname storage.googleapis.com \
        --scheme https --prefix "/${SITE2_BUCKET}" --port 443 \
        --impl rucio.rse.protocols.gfal.NoRename \
        --domain-json "{\"wan\": {\"read\": 1, \"write\": 1, \"delete\": 1, \"third_party_copy_read\": 1, \"third_party_copy_write\": 1}, \"lan\": {\"read\": 1, \"write\": 1, \"delete\": 1}}"
      run_idempotent rucio rse attribute set SITE2_GCS --key fts --value https://fts:8446
      run_idempotent rucio rse attribute set SITE2_GCS --key sign_url --value s3
      run_idempotent rucio rse attribute set SITE2_GCS --key s3_url_style --value path
      run_idempotent rucio rse attribute set SITE2_GCS --key skip_upload_stat --value True
      run_idempotent rucio rse attribute set SITE2_GCS --key verify_checksum --value False
      run_idempotent rucio rse attribute set SITE2_GCS --key is_object_store --value True

      rucio rse distance set SITE1_XROOTD SITE2_GCS --distance 1 --bidirectional

      rucio account limit set root --rse SITE1_XROOTD --bytes infinity
      rucio account limit set root --rse SITE2_GCS --bytes infinity
      python3 -c "
from rucio.client import Client
from rucio.common.exception import Duplicate
c = Client()
try:
    c.add_account_attribute(\"root\", \"sign-url\", True)
except Duplicate:
    pass
"
      run_idempotent rucio scope add --account root test
    '

  SITE2_RSE_ID="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- python3 -c 'from rucio.client import Client; print(Client().get_rse("SITE2_GCS")["id"])')"
  echo "==> Resolved SITE2_GCS rse_id: ${SITE2_RSE_ID}"

  # Write sensitive credentials to 0600 temporary files so secrets are not exposed in process argv.
  TMP_DIR="$(mktemp -d)"
  chmod 0700 "${TMP_DIR}"
  RSE_ACCOUNTS_FILE="${TMP_DIR}/rse-accounts.cfg"
  FTS_CREDS_FILE="${TMP_DIR}/fts-cloud-creds.json"
  touch "${RSE_ACCOUNTS_FILE}" "${FTS_CREDS_FILE}"
  chmod 0600 "${RSE_ACCOUNTS_FILE}" "${FTS_CREDS_FILE}"

  python3 -c '
import json, sys
rse_id, region = sys.argv[1], sys.argv[2]
rse_file, fts_file = sys.argv[3], sys.argv[4]
lines = sys.stdin.read().splitlines()
access_id, secret = lines[0], lines[1]
with open(rse_file, "w") as f:
    json.dump({
        rse_id: {
            "access_key": access_id,
            "secret_key": secret,
            "signature_version": "s3v4",
            "region": region,
        }
    }, f, indent=2)
with open(fts_file, "w") as f:
    json.dump({
        "user_dn": "/CN=server-rucio-server",
        "vo_name": "*",
        "access_key": access_id,
        "secret_key": secret,
    }, f)
' "${SITE2_RSE_ID}" "${SITE2_REGION}" "${RSE_ACCOUNTS_FILE}" "${FTS_CREDS_FILE}" <<EOF
${HMAC_ACCESS_ID}
${HMAC_SECRET}
EOF

  echo "==> Updating Kubernetes Secret 'rucio-rse-accounts' and reloading Rucio server/daemons..."
  kubectl -n "${NAMESPACE}" create secret generic rucio-rse-accounts \
    --from-file="rse-accounts.cfg=${RSE_ACCOUNTS_FILE}" \
    --dry-run=client -o yaml | kubectl apply -f -

  kubectl -n "${NAMESPACE}" rollout restart deployment/server-rucio-server
  kubectl -n "${NAMESPACE}" rollout restart deployment -l app-group=rucio-daemons
  kubectl -n "${NAMESPACE}" rollout status deployment/server-rucio-server --timeout=300s
  for deploy in $(kubectl -n "${NAMESPACE}" get deployment -l app-group=rucio-daemons -o name); do
    kubectl -n "${NAMESPACE}" rollout status "${deploy}" --timeout=300s
  done

  echo "==> Configuring FTS3 cloud storage credentials for S3:storage.googleapis.com..."
  FTS_POD="$(get_running_pod "app=fts,tier=server")"
  # shellcheck disable=SC2016
  kubectl -n "${NAMESPACE}" exec -i "${FTS_POD}" -- /bin/bash -ec '
    CERT=/etc/grid-security/hostcert.pem
    KEY=/etc/grid-security/hostkey.pem
    CACERT=/etc/grid-security/certificates/8cb4c2b6.0

    curl -fsS --cert "${CERT}" --key "${KEY}" --cacert "${CACERT}" \
      -H "Content-Type: application/json" \
      -X POST "https://fts:8446/config/cloud_storage" \
      -d "{\"storage_name\":\"S3:storage.googleapis.com\"}" >/dev/null || true

    curl -fsS --cert "${CERT}" --key "${KEY}" --cacert "${CACERT}" \
      -H "Content-Type: application/json" \
      -X POST "https://fts:8446/config/cloud_storage/S3:storage.googleapis.com" \
      --data-binary @- >/dev/null
  ' <"${FTS_CREDS_FILE}"
fi

# Trigger an immediate FTS proxy delegation job if x509up is still empty.
X509_LEN="$(kubectl -n "${NAMESPACE}" get secret x509up -o jsonpath='{.data.x509up}' | wc -c)"
if [[ "${X509_LEN}" -lt 20 ]]; then
  CRONJOB="$(kubectl -n "${NAMESPACE}" get cronjob -o name | grep -E 'renew-fts-proxy' | head -n 1 || true)"
  if [[ -n "${CRONJOB}" ]]; then
    echo "==> Triggering initial FTS proxy delegation from ${CRONJOB}..."
    JOB_NAME="fts-proxy-init-$(date +%s)"
    kubectl -n "${NAMESPACE}" create job --from="${CRONJOB}" "${JOB_NAME}"
    kubectl -n "${NAMESPACE}" wait --for=condition=complete --timeout=120s "job/${JOB_NAME}"
    # Restart proxy-consuming daemons so the freshly populated x509up is visible immediately
    # without waiting for kubelet's periodic Secret sync interval (subsequent renewals auto-sync).
    echo "==> Reloading proxy-consuming Rucio daemons for immediate proxy pickup..."
    for daemon in conveyor-transfer-submitter conveyor-poller reaper; do
      deploy="$(kubectl -n "${NAMESPACE}" get deployment -l "app-group=rucio-daemons,rucio-daemon=${daemon}" -o name)"
      if [[ -n "${deploy}" ]]; then
        kubectl -n "${NAMESPACE}" rollout restart "${deploy}"
        kubectl -n "${NAMESPACE}" rollout status "${deploy}" --timeout=300s
      fi
    done
  fi
fi

echo ""
echo "==================================================================="
echo "Bootstrap complete!"
echo "  Site 1 RSE (Project 1): SITE1_XROOTD (XRootD + WebDAV on GKE PVC)"
echo "  Site 2 RSE (Project 2): SITE2_GCS    (gs://${SITE2_BUCKET}, auth: ${AUTH_MODE})"
echo ""
echo "Endpoints:"
kubectl -n "${NAMESPACE}" get svc server-rucio-server webui-rucio-webui fts xrd1 site2-gcs
echo ""
echo "Next step: run ./scripts/test-transfer.sh --namespace ${NAMESPACE}"
echo "==================================================================="
