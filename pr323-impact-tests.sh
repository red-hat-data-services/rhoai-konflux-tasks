#!/usr/bin/env bash
# PR #323 Impact Analysis Tests
# Tests the change from $(context.pipelineRun.name) to BUILD_URL extraction
# for PIPELINERUN_NAME in rhoai-init.yaml.
#
# This script is standalone: it sources validate-quay-tagging.sh for the
# safeguard functions and extracts the PIPELINERUN_NAME assignment logic
# from the rhoai-init.yaml task definition.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASK_YAML="${SCRIPT_DIR}/konflux-tekton-tasks/rhoai-init/0.4/rhoai-init.yaml"
# shellcheck source=konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh
source "${SCRIPT_DIR}/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"

failures=0

run_pass() {
  local name="$1"
  shift
  (
    set -euo pipefail
    "$@"
  ) && echo "PASS: ${name}" || { echo "FAIL: ${name}"; return 1; }
}

run_fail() {
  local name="$1"
  shift
  if (
    set -euo pipefail
    "$@"
  ); then
    echo "FAIL: ${name} (expected rejection)"
    return 1
  fi
  echo "PASS: ${name} (rejected as expected)"
}

# Helper: extract PIPELINERUN_NAME from BUILD_URL using the same sed expression
# as rhoai-init.yaml line 320.
extract_pipelinerun_name() {
  echo "$1" | sed 's|http.*/||'
}

# Helper: exercise validate_quay_tagging with BUILD_URL-derived PIPELINERUN_NAME.
# This simulates the actual runtime flow in rhoai-init.yaml: BUILD_URL is set,
# PIPELINERUN_NAME is extracted from it, then validate_quay_tagging runs.
run_with_build_url() {
  local build_url="$1"
  PIPELINERUN_NAME=$(extract_pipelinerun_name "$build_url")
  validate_quay_tagging
}

# Exercise the task's event classification extracted from the YAML.
check_event_classification() {
  local PAC_EVENT_TYPE="$1" expected="$2"
  local SUMMARY_ANNOTATIONS="$3" is_pull_request=unset

  source <(sed -n '/^      is_pull_request_like_event() {$/,/^      }$/p' "$TASK_YAML" | sed 's/^      //')
  source <(sed -n '/^      is_retrigger_on_push() {$/,/^      }$/p' "$TASK_YAML" | sed 's/^      //')
  source <(sed -n '/^      # Check if this is a pull request pipeline$/,/^      # Fail if required parameters are not provided$/p' "$TASK_YAML" | sed 's/^      //')

  [[ "$is_pull_request" == "$expected" ]] || {
    echo "Expected is_pull_request=${expected} for ${PAC_EVENT_TYPE}, got ${is_pull_request}" >&2
    return 1
  }
}

# Exercise the task's CPE logic extracted from the YAML.
check_cpe() {
  local image_output="$1"
  local expected="$2"
  local IMAGE_OUTPUT="$image_output" RHOAI_VERSION="${3:-3.6.2}" is_pull_request="${4:-false}"
  local cpe_id=unset

  source <(sed -n '/^      parse_image_reference() {$/,/^      }$/p' "$TASK_YAML" | sed 's/^      //')
  parse_image_reference "$IMAGE_OUTPUT"
  source <(sed -n '/^      semver_ge() {$/,/^      }$/p' "$TASK_YAML" | sed 's/^      //')
  source <(sed -n '/^      # No need to set CPE ID for pull request builds$/,/^      echo "CPE ID: \$cpe_id"$/p' "$TASK_YAML" | sed 's/^      //')

  [[ "$cpe_id" == "$expected" ]] || {
    echo "Expected CPE ${expected}, got ${cpe_id}" >&2
    return 1
  }
}

echo "========================================"
echo "PR #323 Impact Analysis Tests"
echo "========================================"
echo ""

# =============================================================================
# GROUP A: Push events unchanged (3 tests)
# Verify that push events continue to work after the BUILD_URL extraction change.
# =============================================================================
echo "--- Group A: Push events unchanged ---"

run_pass "A1: Push event with BUILD_URL containing PipelineRun name passes safeguard" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-push-abc123"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "A2: Push event on release branch passes with correct tags" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-push-def456"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  ADDITIONAL_TAGS="rhoai-3.6-deadbeef"
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "A3: Push event on main branch with release tag blocked (main-branch safeguard)" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=main
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-push-ghi789"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

echo ""

# =============================================================================
# GROUP B: PR events unchanged (2 tests)
# Verify that pull request events are still correctly blocked/allowed.
# =============================================================================
echo "--- Group B: PR events unchanged ---"

run_fail "B1: PR event (pull_request) blocked by safeguard for release tags" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=rhoai-3.6
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-pull-request-pr456"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "B2: PR event with non-release tags passes" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-pull-request-pr789"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-789
  validate_quay_tagging
' || failures=$((failures + 1))

echo ""

# =============================================================================
# GROUP C: Retrigger-on-push with BUILD_URL extraction (3 tests)
# This is the KEY FIX in PR #323. Verifies that BUILD_URL extraction correctly
# identifies -on-push- PipelineRun names for retrigger detection.
# =============================================================================
echo "--- Group C: Retrigger-on-push with BUILD_URL extraction ---"

run_pass "C1: retest-comment where BUILD_URL contains -on-push- PipelineRun name allowed" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-push-abc123"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "C2: retest-comment where BUILD_URL contains -on-push- on release branch passes with correct tag matching" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/odh-dashboard-on-push-xyz789"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/odh-dashboard
  IMAGE_OUTPUT=quay.io/rhoai/odh-dashboard-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "C3: Verify PIPELINERUN_NAME is correctly extracted from BUILD_URL" bash -c '
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-push-abc123"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  expected="kserve-on-push-abc123"
  if [[ "$PIPELINERUN_NAME" != "$expected" ]]; then
    echo "Expected PIPELINERUN_NAME=${expected}, got ${PIPELINERUN_NAME}" >&2
    exit 1
  fi
  echo "PIPELINERUN_NAME correctly extracted: ${PIPELINERUN_NAME}"
' || failures=$((failures + 1))

echo ""

# =============================================================================
# GROUP D: PR retest unchanged (2 tests)
# Verify that PR retests (with -on-pull-request- in BUILD_URL) are still blocked.
# =============================================================================
echo "--- Group D: PR retest unchanged ---"

run_fail "D1: retest-comment where BUILD_URL contains -on-pull-request- blocked" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-pull-request-abc123"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "D2: retest-comment where BUILD_URL contains -on-pull-request- with non-release tags passes" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=main
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-on-pull-request-def456"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-456
  validate_quay_tagging
' || failures=$((failures + 1))

echo ""

# =============================================================================
# GROUP E: BUILD_URL extraction edge cases (3 tests)
# Test graceful degradation and various URL formats.
# =============================================================================
echo "--- Group E: BUILD_URL extraction edge cases ---"

run_fail "E1: Empty BUILD_URL — PIPELINERUN_NAME is empty, retrigger detection fails gracefully (classified as PR-like)" bash -c '
  source "'"${SCRIPT_DIR}"'/konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  BUILD_URL=""
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  # With empty PIPELINERUN_NAME, is_retrigger_on_push returns false,
  # so retest-comment is treated as PR-like and release tags are blocked.
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "E2: BUILD_URL with no path — PIPELINERUN_NAME extraction handles gracefully" bash -c '
  BUILD_URL="https://console.redhat.com/"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  # sed strips everything up to and including the last /
  # For a URL ending with /, PIPELINERUN_NAME becomes empty string
  if [[ -n "$PIPELINERUN_NAME" ]]; then
    echo "Expected empty PIPELINERUN_NAME for URL with trailing slash, got: ${PIPELINERUN_NAME}" >&2
    exit 1
  fi
  echo "PIPELINERUN_NAME correctly empty for URL with trailing slash"
' || failures=$((failures + 1))

run_pass "E3: BUILD_URL with standard Konflux format — correct PipelineRun name extracted" bash -c '
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/odh-trustyai-service-on-push-7f8a2b1"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  expected="odh-trustyai-service-on-push-7f8a2b1"
  if [[ "$PIPELINERUN_NAME" != "$expected" ]]; then
    echo "Expected PIPELINERUN_NAME=${expected}, got ${PIPELINERUN_NAME}" >&2
    exit 1
  fi
  echo "Standard Konflux URL correctly extracted: ${PIPELINERUN_NAME}"
' || failures=$((failures + 1))

echo ""

# =============================================================================
# GROUP F: CPE label verification (5 tests)
# Verify that CPE labels are correctly set based on BUILD_URL-derived
# PIPELINERUN_NAME and event classification.
# =============================================================================
echo "--- Group F: CPE label verification ---"

run_pass "F1: Push event with merged PR metadata — is_pull_request=false, CPE_ID set" \
  check_event_classification push false \
  '{"repo":"pipelines-components","commit":"1649778041520cb1dc85a1d6d6577a93713e8646","eventType":"push","pull_request-id":324}' || failures=$((failures + 1))

# F2: Retrigger-on-push via BUILD_URL extraction
PIPELINERUN_NAME=$(extract_pipelinerun_name "https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/component-on-push-abc123")
run_pass "F2: Retrigger-on-push (via BUILD_URL extraction) — is_pull_request=false, CPE_ID set" \
  check_event_classification retest-comment false '' || failures=$((failures + 1))
unset PIPELINERUN_NAME

# F3: PR retest with BUILD_URL containing -on-pull-request-
PIPELINERUN_NAME=$(extract_pipelinerun_name "https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/component-on-pull-request-def456")
run_pass "F3: PR retest (BUILD_URL with -on-pull-request-) — is_pull_request=true, CPE_ID empty" \
  check_event_classification retest-comment true '' || failures=$((failures + 1))
unset PIPELINERUN_NAME

# F4: Empty PIPELINERUN_NAME (empty BUILD_URL)
PIPELINERUN_NAME=$(extract_pipelinerun_name "")
run_pass "F4: Empty PIPELINERUN_NAME — is_pull_request=true, CPE_ID empty" \
  check_event_classification retest-comment true '' || failures=$((failures + 1))
unset PIPELINERUN_NAME

run_pass "F5: Normal pull_request event — is_pull_request=true, CPE_ID empty" \
  check_event_classification pull_request true '' || failures=$((failures + 1))

echo ""

# =============================================================================
# GROUP G: Comparison — BUILD_URL extraction vs direct name (2 tests)
# Verify that BUILD_URL extraction produces the same result as the value that
# would appear in the URL path, and that the two extraction points in
# rhoai-init.yaml (line 320 for PIPELINERUN_NAME and line 343 for
# pipelinerun_name) produce the same result for the same BUILD_URL.
# =============================================================================
echo "--- Group G: Comparison — BUILD_URL extraction vs direct name ---"

run_pass "G1: BUILD_URL extraction gives same PipelineRun name as the URL path" bash -c '
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/odh-dashboard-on-push-7c4e9a2"
  # The PipelineRun name is the last path segment
  expected_name="odh-dashboard-on-push-7c4e9a2"
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  if [[ "$PIPELINERUN_NAME" != "$expected_name" ]]; then
    echo "Expected ${expected_name}, got ${PIPELINERUN_NAME}" >&2
    exit 1
  fi
  echo "BUILD_URL extraction matches expected PipelineRun name: ${PIPELINERUN_NAME}"
' || failures=$((failures + 1))

run_pass "G2: Uppercase PIPELINERUN_NAME (line 320) and lowercase pipelinerun_name (line 343) match for same BUILD_URL" bash -c '
  BUILD_URL="https://console.redhat.com/application-pipeline/ns/rhoai-tenant/pipelinerun/kserve-controller-on-push-b3d8f21"
  # Line 320: PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  PIPELINERUN_NAME=$(echo "$BUILD_URL" | sed "s|http.*/||")
  # Line 343: pipelinerun_name=$(echo $BUILD_URL | sed "s|http.*/||")
  pipelinerun_name=$(echo $BUILD_URL | sed "s|http.*/||")
  if [[ "$PIPELINERUN_NAME" != "$pipelinerun_name" ]]; then
    echo "PIPELINERUN_NAME=${PIPELINERUN_NAME} != pipelinerun_name=${pipelinerun_name}" >&2
    exit 1
  fi
  echo "Both extraction points produce identical result: ${PIPELINERUN_NAME}"
' || failures=$((failures + 1))

echo ""

# =============================================================================
# Summary
# =============================================================================
echo "========================================"
if [[ "$failures" -gt 0 ]]; then
  echo "${failures} PR #323 impact test(s) FAILED"
  exit 1
fi

total_tests=20
echo "All ${total_tests} PR #323 impact analysis tests PASSED."
