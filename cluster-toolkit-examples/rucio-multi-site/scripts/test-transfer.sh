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
# End-to-end bidirectional transfer verification:
#   1. Upload a scientific dataset to SITE1_XROOTD (Project 1 POSIX disk).
#   2. Add a Rucio replication rule to SITE2_GCS (Project 2 GCS bucket).
#   3. Wait for FTS3 + Rucio daemons to complete the transfer and verify the object in GCS.
#   4. Upload a new file to SITE2_GCS (via the keyless WebDAV gateway, or S3 signed URL in hmac mode).
#   5. Add a Rucio replication rule back to SITE1_XROOTD and verify it arrives on Site 1 POSIX disk.

set -euo pipefail

NAMESPACE="rucio"
TIMEOUT_SECONDS=300

usage() {
  echo "Usage: test-transfer.sh [--namespace rucio] [--timeout 300]"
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
    --namespace) require_arg "$@"; NAMESPACE="$2"; shift 2 ;;
    --timeout)   require_arg "$@"; TIMEOUT_SECONDS="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; usage >&2; exit 1 ;;
  esac
done

for cmd in kubectl gcloud; do
  if ! command -v "${cmd}" >/dev/null 2>&1; then
    echo "ERROR: required CLI '${cmd}' not found in PATH." >&2
    exit 1
  fi
done

CLIENT_POD="$(get_running_pod "app=rucio-client")"
XRD_POD="$(get_running_pod "app=xrd1")"
SITE2_BUCKET="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- printenv SITE2_GCS_BUCKET)"
SITE2_PROJECT_ID="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- printenv SITE2_PROJECT_ID)"
RUN_ID="$(date +%Y%m%d%H%M%S)"

wait_for_rule() {
  local rule_id="$1"
  local label="$2"
  local elapsed=0
  echo "==> Waiting for rule ${rule_id} (${label}) to reach state OK (timeout: ${TIMEOUT_SECONDS}s)..."
  while [[ "${elapsed}" -lt "${TIMEOUT_SECONDS}" ]]; do
    local state
    state="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- \
      python3 -c 'import sys; from rucio.client import Client; print(Client().get_replication_rule(sys.argv[1])["state"])' "${rule_id}")"
    echo "    [${elapsed}s] Rule ${rule_id} state: ${state}"
    if [[ "${state}" == "OK" ]]; then
      return 0
    fi
    if [[ "${state}" == "SUSPENDED" ]]; then
      echo "ERROR: Rule ${rule_id} entered SUSPENDED state:" >&2
      kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio rule show "${rule_id}" >&2
      return 1
    fi
    sleep 10
    elapsed=$((elapsed + 10))
  done
  echo "ERROR: Timed out waiting for rule ${rule_id}." >&2
  kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio rule show "${rule_id}" >&2
  return 1
}

echo "==================================================================="
echo "Direction 1: SITE1_XROOTD (Project 1) -> SITE2_GCS (Project 2)"
echo "==================================================================="

FILE_S1="site1-sample-${RUN_ID}.bin"
DATASET_S1="test:site1-dataset-${RUN_ID}"

echo "==> Generating 5 MiB test file and uploading to SITE1_XROOTD..."
# shellcheck disable=SC2016
kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- env \
  FILE_NAME="${FILE_S1}" DATASET_NAME="${DATASET_S1}" \
  /bin/bash -ec '
    trap "rm -f \"/tmp/${FILE_NAME}\"" EXIT
    dd if=/dev/urandom of="/tmp/${FILE_NAME}" bs=1M count=5 status=none
    rucio upload --rse SITE1_XROOTD --scope test "/tmp/${FILE_NAME}"
    rucio did add --type dataset "${DATASET_NAME}"
    rucio did content add --to-did "${DATASET_NAME}" "test:${FILE_NAME}"
  '

echo "==> Creating replication rule: ${DATASET_S1} -> SITE2_GCS..."
RULE_1_TO_2="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio rule add "${DATASET_S1}" --rses SITE2_GCS --copies 1 | tail -n 1 | tr -d '\r\n ')"
wait_for_rule "${RULE_1_TO_2}" "SITE1_XROOTD -> SITE2_GCS"

echo "==> Replicas for test:${FILE_S1}:"
kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio replica list file "test:${FILE_S1}"

echo "==> Verifying physical object in Project 2 GCS bucket (gs://${SITE2_BUCKET}):"
gcloud storage ls -r "gs://${SITE2_BUCKET}/" --project="${SITE2_PROJECT_ID}" --quiet | grep "${FILE_S1}"

echo ""
echo "==================================================================="
echo "Direction 2: SITE2_GCS (Project 2) -> SITE1_XROOTD (Project 1)"
echo "==================================================================="

FILE_S2="site2-sample-${RUN_ID}.bin"
DATASET_S2="test:site2-dataset-${RUN_ID}"

echo "==> Generating 5 MiB test file and uploading to SITE2_GCS..."
# shellcheck disable=SC2016
kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- env \
  FILE_NAME="${FILE_S2}" DATASET_NAME="${DATASET_S2}" \
  /bin/bash -ec '
    trap "rm -f \"/tmp/${FILE_NAME}\"" EXIT
    dd if=/dev/urandom of="/tmp/${FILE_NAME}" bs=1M count=5 status=none
    rucio upload --rse SITE2_GCS --scope test "/tmp/${FILE_NAME}"
    rucio did add --type dataset "${DATASET_NAME}"
    rucio did content add --to-did "${DATASET_NAME}" "test:${FILE_NAME}"
  '

echo "==> Creating replication rule: ${DATASET_S2} -> SITE1_XROOTD..."
RULE_2_TO_1="$(kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio rule add "${DATASET_S2}" --rses SITE1_XROOTD --copies 1 | tail -n 1 | tr -d '\r\n ')"
wait_for_rule "${RULE_2_TO_1}" "SITE2_GCS -> SITE1_XROOTD"

echo "==> Replicas for test:${FILE_S2}:"
kubectl -n "${NAMESPACE}" exec "${CLIENT_POD}" -- rucio replica list file "test:${FILE_S2}"

echo "==> Verifying physical file on Site 1 POSIX volume (/rucio inside ${XRD_POD}):"
kubectl -n "${NAMESPACE}" exec "${XRD_POD}" -- find /rucio -name "${FILE_S2}" -ls

echo ""
echo "==================================================================="
echo "SUCCESS: Bidirectional Rucio + FTS3 transfers verified across both"
echo "GCP projects (SITE1_XROOTD <-> SITE2_GCS)!"
echo "==================================================================="
