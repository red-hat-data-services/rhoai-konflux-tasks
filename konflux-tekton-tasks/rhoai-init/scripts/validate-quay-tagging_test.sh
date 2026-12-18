#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TASK_YAML="${SCRIPT_DIR}/../0.4/rhoai-init.yaml"
# shellcheck source=validate-quay-tagging.sh
source "${SCRIPT_DIR}/validate-quay-tagging.sh"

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

base_rhds_pr() {
  PAC_EVENT_TYPE=pull_request
  TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-123
  ADDITIONAL_TAGS=""
}

base_rhds_release_push() {
  PAC_EVENT_TYPE=push
  TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  ADDITIONAL_TAGS=""
}

failures=0

commit_comment_push_release() {
  PAC_EVENT_TYPE=test-comment
  PIPELINERUN_NAME=component-on-pushxv4hz
  PAC_ORIGINAL_PRNAME=component-on-push
  PAC_SOURCE_BRANCH=rhoai-3.7-ea.1
  PAC_TARGET_BRANCH=rhoai-3.7-ea.1
  TARGET_BRANCH=rhoai-3.7-ea.1
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/notebooks
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.7-ea.1
  validate_quay_tagging
}

pr_comment_release() {
  PAC_EVENT_TYPE=test-comment
  PIPELINERUN_NAME=component-on-pull-requestabc123
  PAC_ORIGINAL_PRNAME=component-on-pull-request
  PAC_SOURCE_BRANCH=feature
  PAC_TARGET_BRANCH=main
  TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/notebooks
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.7-ea.1
  validate_quay_tagging
}

# Exercise the CPE logic embedded in the Tekton task with its own image parser.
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

# Exercise the task's event classification and its downstream CPE behavior.
check_event_classification() {
  local PAC_EVENT_TYPE="$1" expected="$2"
  local SUMMARY_ANNOTATIONS="$3" is_pull_request=unset
  local expected_cpe='cpe:/a:redhat:openshift_ai:3.6::el9'

  source <(sed -n '/^      is_pull_request_like_event() {$/,/^      }$/p' "$TASK_YAML" | sed 's/^      //')
  source <(sed -n '/^      is_retrigger_on_push() {$/,/^      }$/p' "$TASK_YAML" | sed 's/^      //')
  source <(sed -n '/^      # Check if this is a pull request pipeline$/,/^      # Fail if required parameters are not provided$/p' "$TASK_YAML" | sed 's/^      //')

  [[ "$is_pull_request" == "$expected" ]] || {
    echo "Expected is_pull_request=${expected} for ${PAC_EVENT_TYPE}, got ${is_pull_request}" >&2
    return 1
  }
  if [[ "$expected" == "true" ]]; then
    expected_cpe=''
  fi
  check_cpe quay.io/rhoai/odh-automl-rhel9:rhoai-3.6 "$expected_cpe" 3.6.0 "$is_pull_request"
}

run_pass "merged PR push retains release CPE" \
  check_event_classification push false \
  '{"repo":"pipelines-components","commit":"1649778041520cb1dc85a1d6d6577a93713e8646","eventType":"push","pull_request-id":324}' || failures=$((failures + 1))
for event in push incoming Push "Tag Push"; do
  run_pass "${event} ignores PR summary metadata" \
    check_event_classification "$event" false '{"eventType":"pull_request","pull_request-id":324}' || failures=$((failures + 1))
done
for event in pull_request pull_request_labeled on-comment retest-comment retest-all-comment test-comment "Merge Request" MergeRequest; do
  run_pass "${event} is a PR without summary metadata" \
    check_event_classification "$event" true '' || failures=$((failures + 1))
done
# Commit-comment GitOps commands on an on-push pipeline are push-like.
for event in test-comment test-all-comment retest-comment retest-all-comment cancel-comment cancel-all-comment on-comment; do
  PIPELINERUN_NAME="component-on-pushxv4hz"
  PAC_ORIGINAL_PRNAME="component-on-push"
  PAC_SOURCE_BRANCH=rhoai-3.7-ea.1
  PAC_TARGET_BRANCH=refs/heads/rhoai-3.7-ea.1
  run_pass "${event} on matching on-push pipeline classified as non-PR" \
    check_event_classification "${event}" false '' || failures=$((failures + 1))
done
unset PIPELINERUN_NAME PAC_ORIGINAL_PRNAME PAC_SOURCE_BRANCH PAC_TARGET_BRANCH
# A PR comment remains PR-like even if it uses the same PaC event name.
PIPELINERUN_NAME="component-on-pull-request-abc123"
PAC_SOURCE_BRANCH=feature
PAC_TARGET_BRANCH=main
run_pass "test-comment on on-pull-request pipeline classified as PR" \
  check_event_classification test-comment true '' || failures=$((failures + 1))
unset PIPELINERUN_NAME PAC_ORIGINAL_PRNAME PAC_SOURCE_BRANCH PAC_TARGET_BRANCH
# Matching branches alone cannot override a non-push PipelineRun name.
PIPELINERUN_NAME="component-on-pull-request-abc123"
PAC_SOURCE_BRANCH=main
PAC_TARGET_BRANCH=refs/heads/main
run_pass "retest-comment on on-pull-request pipeline classified as PR" \
  check_event_classification retest-comment true '' || failures=$((failures + 1))
unset PIPELINERUN_NAME PAC_ORIGINAL_PRNAME PAC_SOURCE_BRANCH PAC_TARGET_BRANCH

run_pass "PR case: RHEL 9 dashboard" \
  check_cpe quay.io/rhoai/odh-dashboard-rhel9:rhoai-3.3 'cpe:/a:redhat:openshift_ai:3.3::el9' 3.3 || failures=$((failures + 1))
run_pass "PR case: RHEL 8 dashboard" \
  check_cpe quay.io/rhoai/odh-dashboard-rhel8:rhoai-2.16 'cpe:/a:redhat:openshift_ai:2.16::el8' 2.16 || failures=$((failures + 1))
run_pass "PR case: RHEL 10 dashboard" \
  check_cpe quay.io/rhoai/odh-dashboard-rhel10:rhoai-4.0 'cpe:/a:redhat:openshift_ai:4.0::el10' 4.0 || failures=$((failures + 1))
run_fail "PR case: dashboard without RHEL suffix" \
  check_cpe quay.io/rhoai/odh-dashboard:rhoai-3.3 'cpe:/a:redhat:openshift_ai:3.3::el9' 3.3 || failures=$((failures + 1))
run_pass "Bundle image: RHEL 8 for RHOAI < 2.20" \
  check_cpe quay.io/rhoai/odh-operator-bundle:rhoai-2.16 'cpe:/a:redhat:openshift_ai:2.16::el8' 2.16 || failures=$((failures + 1))
run_pass "Bundle image: RHEL 9 for RHOAI >= 2.20" \
  check_cpe quay.io/rhoai/odh-operator-bundle:rhoai-2.25 'cpe:/a:redhat:openshift_ai:2.25::el9' 2.25 || failures=$((failures + 1))
run_pass "Bundle image: RHEL 9 at RHOAI 3.7 (< 3.8)" \
  check_cpe quay.io/rhoai/odh-operator-bundle:rhoai-3.7 'cpe:/a:redhat:openshift_ai:3.7::el9' 3.7 || failures=$((failures + 1))
run_pass "Bundle image: RHEL 10 for RHOAI >= 3.8" \
  check_cpe quay.io/rhoai/odh-operator-bundle:rhoai-3.8 'cpe:/a:redhat:openshift_ai:3.8::el10' 3.8 || failures=$((failures + 1))
run_pass "Bundle image: RHEL 10 for RHOAI 4.0" \
  check_cpe quay.io/rhoai/odh-operator-bundle:rhoai-4.0 'cpe:/a:redhat:openshift_ai:4.0::el10' 4.0 || failures=$((failures + 1))
run_pass "Chart image: RHEL 9 for RHOAI >= 2.20" \
  check_cpe quay.io/rhoai/odh-dashboard-chart:rhoai-3.6 'cpe:/a:redhat:openshift_ai:3.6::el9' 3.6 || failures=$((failures + 1))
run_pass "Chart image: RHEL 10 for RHOAI >= 3.8" \
  check_cpe quay.io/rhoai/odh-dashboard-chart:rhoai-3.8 'cpe:/a:redhat:openshift_ai:3.8::el10' 3.8 || failures=$((failures + 1))
run_pass "Fragment image: RHEL 9 for RHOAI >= 2.20" \
  check_cpe quay.io/rhoai/odh-fragment-catalog:rhoai-3.6 'cpe:/a:redhat:openshift_ai:3.6::el9' 3.6 || failures=$((failures + 1))
run_pass "Fragment image: RHEL 10 for RHOAI >= 3.8" \
  check_cpe quay.io/rhoai/odh-fragment-catalog:rhoai-3.8 'cpe:/a:redhat:openshift_ai:3.8::el10' 3.8 || failures=$((failures + 1))
run_pass "PR case: TrustyAI image" \
  check_cpe quay.io/rhoai/odh-trustyai-nemo-guardrails-server-rhel9:rhoai-3.3 'cpe:/a:redhat:openshift_ai:3.3::el9' 3.3 || failures=$((failures + 1))
run_pass "CPE accepts the operator image name" \
  check_cpe quay.io/rhoai/odh-rhel9-operator:rhoai-2.25 'cpe:/a:redhat:openshift_ai:2.25::el9' 2.25 || failures=$((failures + 1))
run_pass "CPE uses the operator image name, not its tag" \
  check_cpe quay.io/rhoai/odh-rhel9-operator:build-rhel10 'cpe:/a:redhat:openshift_ai:3.6::el9' || failures=$((failures + 1))

run_pass "CPE uses image-name suffix, not tag" \
  check_cpe quay.io/rhoai/some-image-rhel9:build-rhel10 'cpe:/a:redhat:openshift_ai:3.6::el9' || failures=$((failures + 1))
run_pass "CPE uses image-name suffix, not registry or namespace" \
  check_cpe registry-rhel10.example/team-rhel10/some-image-rhel9:build 'cpe:/a:redhat:openshift_ai:3.6::el9' || failures=$((failures + 1))
run_pass "CPE accepts a two-digit RHEL suffix" \
  check_cpe quay.io/rhoai/some-image-rhel10:build 'cpe:/a:redhat:openshift_ai:3.6::el10' || failures=$((failures + 1))
run_fail "CPE rejects RHEL suffix only in tag" \
  check_cpe quay.io/rhoai/some-image:build-rhel10 'cpe:/a:redhat:openshift_ai:3.6::el10' || failures=$((failures + 1))
run_fail "CPE rejects RHEL suffix only in namespace" \
  check_cpe quay.io/team-rhel10/some-image:build 'cpe:/a:redhat:openshift_ai:3.6::el10' || failures=$((failures + 1))
run_fail "CPE rejects RHEL suffix only in registry" \
  check_cpe registry-rhel10.example/rhoai/some-image:build 'cpe:/a:redhat:openshift_ai:3.6::el10' || failures=$((failures + 1))
run_pass "CPE accepts a hyphen-delimited RHEL marker within the image name" \
  check_cpe quay.io/rhoai/some-image-rhel9-debug:build 'cpe:/a:redhat:openshift_ai:3.6::el9' || failures=$((failures + 1))
run_fail "CPE rejects a RHEL marker without a trailing delimiter" \
  check_cpe quay.io/rhoai/some-image-rhel9debug:build 'cpe:/a:redhat:openshift_ai:3.6::el9' || failures=$((failures + 1))

run_pass "RHDS commit-comment test on-push release tag" commit_comment_push_release || failures=$((failures + 1))

run_fail "RHDS PR test comment release tag" pr_comment_release || failures=$((failures + 1))

run_pass "RHDS PR on-pr tag" base_rhds_pr validate_quay_tagging || failures=$((failures + 1))

run_fail "RHDS PR GA release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS PR EA release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6-ea.1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS PR additional GA tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-123
  ADDITIONAL_TAGS="rhoai-3.6"
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS PR additional EA tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-123
  ADDITIONAL_TAGS="rhoai-3.6-ea.1"
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RHDS PR multiple permitted additional tags" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-123
  ADDITIONAL_TAGS="pr-snapshot-1 pr-snapshot-2"
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS PR multiple additional tags with release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-123
  ADDITIONAL_TAGS="pr-snapshot-1 rhoai-3.6"
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RHDS release push matching tag" base_rhds_release_push validate_quay_tagging || failures=$((failures + 1))

run_pass "RHDS release incoming (nudge) matching tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=incoming TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/distributed-workloads.git
  IMAGE_OUTPUT=quay.io/rhoai/odh-th-torch-rocm-py312-rhel9:rhoai-3.6
  ADDITIONAL_TAGS="rhoai-3.6-deadbeef"
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RHDS PR on-comment (/build-konflux) on-pr tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=on-comment TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/llama-stack-provider-trustyai-garak.git
  IMAGE_OUTPUT=quay.io/rhoai/odh-trustyai-garak-lls-provider-dsp-rhel9:on-pr-736
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "on-comment with release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=on-comment TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/llama-stack-provider-trustyai-garak.git
  IMAGE_OUTPUT=quay.io/rhoai/odh-trustyai-garak-lls-provider-dsp-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RHDS PR retest-all-comment on-pr tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-all-comment TARGET_BRANCH=stable
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/odh-dashboard.git
  IMAGE_OUTPUT=quay.io/rhoai/odh-core-bff-rhel9:on-pr-2696
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RHDS EA release push matching tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6-ea.1
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6-ea.1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS release push mismatched GA tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS EA branch wrong EA tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6-ea.1
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6-ea.2
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS EA branch GA tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6-ea.1
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RHDS GA branch EA tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6-ea.1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "main push release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "main push EA release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6-ea.1
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RHDS RC tag push publishes stream tag (fbc-fragment nightly)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.5.7-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RC tag push additional tags alongside stream tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.5.7-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5
  ADDITIONAL_TAGS="rhoai-3.5-abc12345 latest-rc"
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "final version tag push publishes stream tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.5.7
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RC tag push publishes patch tag of exact version" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.5.7-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5.7
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "RC EA tag push publishes EA stream tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.4.EA1-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.4-ea.1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RC tag push mismatched stream" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.6.0-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RC tag push patch mismatch" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.5.6-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5.7
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "RC EA tag push GA stream tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/v3.4.EA1-rc.1+b.1
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.4
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "arbitrary tag ref with release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE="Tag Push" TARGET_BRANCH=refs/tags/nightly-20261216
  GOVERNING_REPO_URL=https://gitlab.cee.redhat.com/rhoai/private/RHOAI-Build-Config
  IMAGE_OUTPUT=quay.io/rhoai-private/rhoai-fbc-fragment:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "fork PR targeting RHDS" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-99
  validate_quay_tagging
' || failures=$((failures + 1))

# Cover the temporary PoC exception using the centralized KubeRay PipelineRun's repo and tags.
builds_pr_case() {
  base_rhds_pr
  PAC_EVENT_TYPE="$1"
  GOVERNING_REPO_URL="${4:-https://github.com/rhoai-rhtap/rhoai-builds}"
  IMAGE_OUTPUT="quay.io/rhoai/odh-kuberay-operator-controller-rhel9:$2"
  ADDITIONAL_TAGS="${3:-}"
  validate_quay_tagging
}

for event in pull_request pull_request_labeled on-comment retest-comment retest-all-comment test-comment "Merge Request" MergeRequest; do
  run_pass "builds ${event} KubeRay PR snapshot" \
    builds_pr_case "$event" on-p01-pr-1 on-p01-pr-1 || failures=$((failures + 1))
  for release in rhoai-3.6 rhoai-3.6-ea.1 rhoai-2.25.13 rhoai-2.25.13-ea.1; do
    run_fail "builds ${event} primary ${release}" \
      builds_pr_case "$event" "$release" || failures=$((failures + 1))
    run_fail "builds ${event} additional ${release}" \
      builds_pr_case "$event" on-p01-pr-1 "on-p01-pr-1 $release" || failures=$((failures + 1))
  done
done
run_pass "builds PR normalized repository URL" \
  builds_pr_case pull_request on-p01-pr-1 on-p01-pr-1 https://github.com/rhoai-rhtap/rhoai-builds.git/ || failures=$((failures + 1))
for event in push incoming Push "Tag Push"; do
  run_fail "builds ${event} snapshot not authorized" \
    builds_pr_case "$event" on-p01-pr-1 || failures=$((failures + 1))
done
for repo in rhoai-rhtap/another-repo rhoai-rhtap/rhoai-builds-other another-org/rhoai-builds; do
  run_fail "builds PR exception excludes ${repo}" \
    builds_pr_case pull_request on-p01-pr-1 "" "https://github.com/${repo}" || failures=$((failures + 1))
done

run_fail "non-RHDS PR to rhoai namespace" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/some-org/some-repo
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "non-RHDS push to rhoai namespace" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/some-org/some-repo
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "governing repo URL normalization" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=http://github.com/red-hat-data-services/kserve.git/
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "missing target branch" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request
  TARGET_BRANCH=
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "missing governing repo URL" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "malformed image reference" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=not-a-valid-image-ref
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "missing event type" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  unset PAC_EVENT_TYPE
  TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

# Patch releases must follow the same publication safeguards as minor releases.
patch_release_case() {
  base_rhds_release_push
  PAC_EVENT_TYPE="$1"
  TARGET_BRANCH="$2"
  IMAGE_OUTPUT="quay.io/rhoai/some-image-rhel9:$3"
  ADDITIONAL_TAGS="${4:-}"
  validate_quay_tagging
}

for release in rhoai-2.25.13 rhoai-2.25.13-ea.1; do
  run_pass "release branch ${release}" is_release_branch "$release" || failures=$((failures + 1))
  run_pass "release tag ${release}" is_release_tag "$release" || failures=$((failures + 1))
  for event in push incoming Push "Tag Push"; do
    run_pass "${event} matching ${release}" patch_release_case "$event" "$release" "$release" || failures=$((failures + 1))
    run_pass "${event} additional ${release}" patch_release_case "$event" "$release" snapshot "$release" || failures=$((failures + 1))
    run_fail "${event} mismatched ${release}" patch_release_case "$event" rhoai-2.25.12 "$release" || failures=$((failures + 1))
    run_fail "${event} minor branch with ${release}" patch_release_case "$event" rhoai-2.25 "$release" || failures=$((failures + 1))
    run_fail "${event} main with ${release}" patch_release_case "$event" main "$release" || failures=$((failures + 1))
  done
  for event in pull_request pull_request_labeled on-comment retest-comment retest-all-comment test-comment "Merge Request" MergeRequest; do
    run_fail "${event} primary ${release}" patch_release_case "$event" "$release" "$release" || failures=$((failures + 1))
    run_fail "${event} additional ${release}" patch_release_case "$event" "$release" on-pr-123 "$release" || failures=$((failures + 1))
  done
done

# Z-streams publish minor tags (rhoai-X.Y) from patch branches (rhoai-X.Y.Z).
for event in push incoming Push "Tag Push"; do
  run_pass "${event} z-stream minor tag on patch branch" \
    patch_release_case "$event" rhoai-2.25.13 rhoai-2.25 || failures=$((failures + 1))
  run_pass "${event} z-stream minor tag as additional on patch branch" \
    patch_release_case "$event" rhoai-2.25.13 snapshot rhoai-2.25 || failures=$((failures + 1))
  run_pass "${event} z-stream EA minor tag on patch EA branch" \
    patch_release_case "$event" rhoai-2.25.13-ea.1 rhoai-2.25-ea.1 || failures=$((failures + 1))
  run_pass "${event} odh-operator z-stream case" bash -c '
    source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
    PAC_EVENT_TYPE='"$(printf '%q' "${event}")"'
    TARGET_BRANCH=rhoai-2.25.13
    GOVERNING_REPO_URL=https://github.com/red-hat-data-services/rhods-operator
    IMAGE_OUTPUT=quay.io/rhoai/odh-rhel9-operator:rhoai-2.25
    validate_quay_tagging
  ' || failures=$((failures + 1))
  run_fail "${event} z-stream wrong minor on patch branch" \
    patch_release_case "$event" rhoai-2.25.13 rhoai-2.24 || failures=$((failures + 1))
  run_fail "${event} z-stream GA tag on EA patch branch" \
    patch_release_case "$event" rhoai-2.25.13-ea.1 rhoai-2.25 || failures=$((failures + 1))
  run_fail "${event} z-stream EA tag on GA patch branch" \
    patch_release_case "$event" rhoai-2.25.13 rhoai-2.25-ea.1 || failures=$((failures + 1))
done

for branch in rhoai-2.25. rhoai-2.25.x rhoai-2.25.13.1 rhoai-2.25.13-extra prefix-rhoai-2.25.13; do
  run_fail "invalid release branch ${branch}" is_release_branch "$branch" || failures=$((failures + 1))
  run_fail "invalid release tag ${branch}" is_release_tag "$branch" || failures=$((failures + 1))
done

# Retrigger-on-push: retest-comment with an on-push pipeline name passes release tag validation
run_pass "retest-comment retrigger on push allows release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# Retrigger-on-pull-request: retest-comment with an on-pull-request pipeline name blocks release tags
run_fail "retest-comment retrigger on pull-request blocks release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-pull-request-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# Retrigger-on-push: retest-comment without PIPELINERUN_NAME blocks release tags (safe default)
run_fail "retest-comment without pipeline name blocks release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# False positive: component name contains -on-push- but pipeline is on-pull-request
run_fail "component name with on-push in PR pipeline blocks release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-demo-on-pull-request-xyz12"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# Retrigger-on-push from main branch must be blocked
run_fail "retrigger on push from main blocks release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=main PAC_SOURCE_BRANCH=main PAC_TARGET_BRANCH=main
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# Retrigger-on-push with mismatched branch/tag must be blocked
run_fail "retrigger on push with mismatched tag blocks release" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

# === Impact Analysis Tests: Comprehensive scenario coverage ===

# --- Group A: Push event behavior — verify UNCHANGED ---
run_pass "A1: push + release branch + matching release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "A2: push + main + release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "A3: push + release branch + non-release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=push TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:snapshot-abc123
  validate_quay_tagging
' || failures=$((failures + 1))

# --- Group B: PR event behavior — verify UNCHANGED ---
run_fail "B1: pull_request + release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "B2: pull_request + non-release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=main
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:on-pr-456
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "B3: on-comment + release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=on-comment TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "B4: retest-all-comment + release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-all-comment TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# --- Group C: Retrigger-on-push — new behavior (the core change) ---
run_pass "C1: retest-comment + on-push pipeline + release branch + matching tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "C2: retest-comment + on-push pipeline + release branch + non-release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:snapshot-def456
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "C3: retest-comment + on-push pipeline + main + release tag (main-branch block)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=main PAC_SOURCE_BRANCH=main PAC_TARGET_BRANCH=main
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "C4: retest-comment + on-push pipeline + mismatched branch/tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.5
  validate_quay_tagging
' || failures=$((failures + 1))

# --- Group D: PR retest — verify UNCHANGED (not affected by our change) ---
run_fail "D1: retest-comment + on-pull-request pipeline + release tag" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-pull-request-abc123"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "D2: retest-comment + no PIPELINERUN_NAME + release tag (safe default)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  unset PIPELINERUN_NAME
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_fail "D3: retest-comment + empty PIPELINERUN_NAME + release tag (safe default)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME=""
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# --- Group E: False positive protection ---
run_fail "E1: on-push in component name but on-pull-request pipeline blocks release" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-demo-on-pull-request-xyz12"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

run_pass "E2: double on-push in pipeline name still treated as push-like" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-on-push-abc12"
  GOVERNING_REPO_URL=https://github.com/red-hat-data-services/kserve
  IMAGE_OUTPUT=quay.io/rhoai/some-image-rhel9:rhoai-3.6
  validate_quay_tagging
' || failures=$((failures + 1))

# --- Group F: rhoai-builds exception behavior ---

# F1: retrigger-on-push for rhoai-builds — exception does NOT apply (is_retrigger_on_push
# overrides is_pull_request_like_event, so is_builds_pr stays false and namespace guard blocks)
run_fail "F1: rhoai-builds retrigger-on-push not exempted (push-like, exception inapplicable)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6 PAC_SOURCE_BRANCH=rhoai-3.6 PAC_TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-push-abc123"
  GOVERNING_REPO_URL=https://github.com/rhoai-rhtap/rhoai-builds
  IMAGE_OUTPUT=quay.io/rhoai/odh-kuberay-operator-controller-rhel9:on-p01-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

# F2: rhoai-builds + retest-comment + on-pull-request = genuine PR retest, exception applies
run_pass "F2: rhoai-builds retest on-pull-request is genuine PR (exception applies)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=retest-comment TARGET_BRANCH=rhoai-3.6
  PIPELINERUN_NAME="component-on-pull-request-abc123"
  GOVERNING_REPO_URL=https://github.com/rhoai-rhtap/rhoai-builds
  IMAGE_OUTPUT=quay.io/rhoai/odh-kuberay-operator-controller-rhel9:on-p01-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

# F3: rhoai-builds + pull_request = normal PR, exception applies (unchanged behavior)
run_pass "F3: rhoai-builds normal pull_request still exempted (unchanged)" bash -c '
  source "'"${SCRIPT_DIR}"'/validate-quay-tagging.sh"
  PAC_EVENT_TYPE=pull_request TARGET_BRANCH=rhoai-3.6
  GOVERNING_REPO_URL=https://github.com/rhoai-rhtap/rhoai-builds
  IMAGE_OUTPUT=quay.io/rhoai/odh-kuberay-operator-controller-rhel9:on-p01-pr-1
  validate_quay_tagging
' || failures=$((failures + 1))

# --- Group G: Event classification — only commit-comment GitOps events can override PR-like classification ---

# G1: push event with PIPELINERUN_NAME containing -on-push- still classified as non-PR
# (native push events remain push-like without the comment override)
PIPELINERUN_NAME="component-on-push-abc123"
run_pass "G1: push event still non-PR even with on-push pipeline name set" \
  check_event_classification push false '' || failures=$((failures + 1))
unset PIPELINERUN_NAME

# G2: pull_request event with PIPELINERUN_NAME containing -on-push- still classified as PR
# (native pull_request events remain PR-like)
PIPELINERUN_NAME="component-on-push-abc123"
run_pass "G2: pull_request event still PR even with on-push pipeline name set" \
  check_event_classification pull_request true '' || failures=$((failures + 1))
unset PIPELINERUN_NAME

if [[ "$failures" -gt 0 ]]; then
  echo "${failures} test(s) failed"
  exit 1
fi

echo "All validate-quay-tagging tests passed."
