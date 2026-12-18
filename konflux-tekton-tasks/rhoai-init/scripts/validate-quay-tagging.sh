#!/usr/bin/env bash
# Quay publication safeguards for rhoai-init (RHOAIENG-97056).
# Sourced by unit tests; the same logic is embedded in rhoai-init 0.4.

readonly RELEASE_TAG_REGEX='^rhoai-[0-9]+\.[0-9]+(\.[0-9]+)?(-ea\.[0-9]+)?$'
readonly RELEASE_BRANCH_REGEX='^rhoai-[0-9]+\.[0-9]+(\.[0-9]+)?(-ea\.[0-9]+)?$'
# Release/RC git tag refs pushed by release automation, e.g. refs/tags/v3.5.7-rc.1+b.1
readonly RC_TAG_REF_REGEX='^refs/tags/v[0-9]+\.[0-9]+(\.[0-9]+|\.EA[0-9]+)?(-rc\.[0-9]+)?(\+b\.[0-9]+)?$'
readonly RHDS_GITHUB_ORG='red-hat-data-services'

fail_validation() {
  echo "ERROR: Quay tagging safeguard violated: $1" >&2
  exit 1
}

fail_missing_context() {
  echo "ERROR: Quay tagging safeguard: missing or malformed required context: $1" >&2
  exit 1
}

is_release_tag() {
  [[ "$1" =~ $RELEASE_TAG_REGEX ]]
}

is_release_branch() {
  [[ "$1" =~ $RELEASE_BRANCH_REGEX ]]
}

# True when the PaC target is a release/RC git tag ref (refs/tags/vX.Y[.Z|.EAZ]
# [-rc.N][+b.N]) rather than a branch. Release automation pushes these tags to
# trigger RC/nightly builds (e.g. v3.5.7-rc.1+b.1 for the 3.5.7 RC).
is_rc_tag_ref() {
  [[ "$1" =~ $RC_TAG_REF_REGEX ]]
}

# True when a release tag matches the release stream of an RC tag ref
# (rhoai-X.Y on vX.Y.Z, matching EA suffix; exact version for patch tags),
# mirroring release_tag_matches_branch for tag-triggered builds.
release_tag_matches_rc_ref() {
  local tag="$1"
  local ref="$2"

  if ! is_rc_tag_ref "$ref"; then
    return 1
  fi

  # Parse the ref version: vX.Y[.Z|.EAZ][-rc.N][+b.N]
  local ref_minor="" ref_patch="" ref_ea_num=""
  if [[ "$ref" =~ ^refs/tags/v([0-9]+)\.([0-9]+)(\.([0-9]+)|\.EA([0-9]+))? ]]; then
    ref_minor="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
    ref_patch="${BASH_REMATCH[4]}"
    ref_ea_num="${BASH_REMATCH[5]}"
  else
    return 1
  fi
  local ref_ea=""
  [[ -n "$ref_ea_num" ]] && ref_ea="-ea.${ref_ea_num}"

  # Minor-stream tag rhoai-X.Y[-ea.N]: same major.minor and EA suffix;
  # the z patch component is ignored (rhoai-X.Y from vX.Y.Z).
  if [[ "$tag" =~ ^rhoai-([0-9]+\.[0-9]+)(-ea\.[0-9]+)?$ ]]; then
    local tag_minor="${BASH_REMATCH[1]}" tag_ea="${BASH_REMATCH[2]}"
    [[ "$tag_minor" == "$ref_minor" && "$tag_ea" == "$ref_ea" ]] && return 0
    return 1
  fi

  # Patch tag rhoai-X.Y.Z[-ea.N]: require the exact same ref version.
  if [[ "$tag" =~ ^rhoai-([0-9]+\.[0-9]+)\.([0-9]+)(-ea\.[0-9]+)?$ ]]; then
    local tag_minor="${BASH_REMATCH[1]}" tag_patch="${BASH_REMATCH[2]}" tag_ea="${BASH_REMATCH[3]}"
    [[ "$tag_minor" == "$ref_minor" && "$tag_patch" == "$ref_patch" && "$tag_ea" == "$ref_ea" ]] && return 0
    return 1
  fi

  return 1
}

# True when tag equals branch, or z-stream publishes minor tag rhoai-X.Y[-ea.N]
# from patch branch rhoai-X.Y.Z[-ea.N] (same major.minor and EA suffix).
release_tag_matches_branch() {
  local tag="$1"
  local branch="$2"

  if [[ "$tag" == "$branch" ]]; then
    return 0
  fi

  local tag_base="" tag_ea="" branch_base="" branch_ea=""
  if [[ "$tag" =~ ^rhoai-([0-9]+\.[0-9]+)(-ea\.[0-9]+)?$ ]]; then
    tag_base="${BASH_REMATCH[1]}"
    tag_ea="${BASH_REMATCH[2]}"
  else
    return 1
  fi

  if [[ "$branch" =~ ^rhoai-([0-9]+\.[0-9]+)\.([0-9]+)(-ea\.[0-9]+)?$ ]]; then
    branch_base="${BASH_REMATCH[1]}"
    branch_ea="${BASH_REMATCH[3]}"
    if [[ "$tag_base" == "$branch_base" && "$tag_ea" == "$branch_ea" ]]; then
      return 0
    fi
  fi

  return 1
}

is_push_like_event() {
  [[ "$1" == "push" || "$1" == "incoming" || "$1" == "Push" || "$1" == "Tag Push" ]]
}

is_pull_request_like_event() {
  [[ "$1" == "pull_request" || "$1" == "pull_request_labeled" || "$1" == "on-comment" || "$1" == "retest-comment" || "$1" == "test-all-comment" || "$1" == "retest-all-comment" || "$1" == "test-comment" || "$1" == "Merge Request" || "$1" == "MergeRequest" ]]
}

# True when a commit-comment GitOps command created an on-push PipelineRun.
# PaC uses the same comment event types for commit comments and PR comments;
# matching source/target branches distinguish commit comments from PR comments.
# original-prname is the stable template name; the generated PipelineRun name
# may append a suffix directly to "-on-push" (for example, "-on-pushxv4hz").
is_retrigger_on_push() {
  case "$1" in
    test-comment|test-all-comment|retest-comment|retest-all-comment|cancel-comment|cancel-all-comment|on-comment) ;;
    *) return 1 ;;
  esac
  [[ -n "${PAC_SOURCE_BRANCH:-}" && -n "${PAC_TARGET_BRANCH:-}" ]] || return 1
  [[ "${PAC_SOURCE_BRANCH#refs/heads/}" == "${PAC_TARGET_BRANCH#refs/heads/}" ]] || return 1
  local pipeline_name="${PAC_ORIGINAL_PRNAME:-${PIPELINERUN_NAME:-}}"
  [[ -n "$pipeline_name" ]] || return 1
  if [[ -n "${PAC_ORIGINAL_PRNAME:-}" ]]; then
    [[ "$pipeline_name" == *"-on-push" ]] || return 1
  else
    # Older PipelineRuns may not expose original-prname. Keep a safe
    # compatibility fallback for PaC's generated -on-push<suffix> name.
    [[ "$pipeline_name" == *"-on-push"* ]] || return 1
  fi
  [[ "$pipeline_name" != *"-on-pull-request"* ]]
}

normalize_github_repo_url() {
  local url="${1%/}"
  url="${url%.git}"
  url="${url#https://}"
  url="${url#http://}"
  url="${url#github.com/}"
  url="${url#www.github.com/}"
  echo "$url"
}

parse_image_reference() {
  local image_ref="$1"
  local registry path_with_tag image_path

  registry="${image_ref%%/*}"
  if [[ "$registry" == "$image_ref" || -z "$registry" ]]; then
    fail_missing_context "image reference must include a registry and path (got: ${image_ref})"
  fi

  path_with_tag="${image_ref#*/}"
  if [[ "$path_with_tag" == *":"* ]]; then
    IMAGE_REGISTRY="$registry"
    IMAGE_PATH="${path_with_tag%:*}"
    IMAGE_TAG="${path_with_tag##*:}"
  else
    IMAGE_REGISTRY="$registry"
    IMAGE_PATH="$path_with_tag"
    IMAGE_TAG=""
  fi

  IMAGE_NAME="${IMAGE_PATH##*/}"
  IMAGE_NAMESPACE="${IMAGE_PATH%/*}"
  if [[ "$IMAGE_NAMESPACE" == "$IMAGE_PATH" ]]; then
    IMAGE_NAMESPACE=""
  fi
}

publishes_to_rhoai_quay_namespace() {
  [[ "${IMAGE_REGISTRY}" == "quay.io" && "${IMAGE_NAMESPACE}" == "rhoai" ]]
}

collect_publication_tags() {
  PUBLICATION_TAGS=()
  if [[ -n "${IMAGE_TAG}" ]]; then
    PUBLICATION_TAGS+=("${IMAGE_TAG}")
  fi
  if [[ -n "${ADDITIONAL_TAGS:-}" ]]; then
    # Tekton array params expand to a whitespace-separated list in rhoai-init.
    local -a extra=()
    read -r -a extra <<< "${ADDITIONAL_TAGS}"
    local tag
    for tag in "${extra[@]}"; do
      [[ -n "$tag" ]] && PUBLICATION_TAGS+=("$tag")
    done
  fi
}

validate_quay_tagging() {
  local event_type="${PAC_EVENT_TYPE:-}"
  local target_branch="${TARGET_BRANCH:-}"
  local governing_repo_url="${GOVERNING_REPO_URL:-}"
  local image_output="${IMAGE_OUTPUT:-}"

  if [[ -z "$event_type" ]]; then
    fail_missing_context "event type (pipelinesascode.tekton.dev/event-type)"
  fi
  if [[ -z "$target_branch" ]]; then
    fail_missing_context "target branch (build.appstudio.redhat.com/target_branch)"
  fi
  if [[ -z "$governing_repo_url" ]]; then
    fail_missing_context "governing repository URL (pipelinesascode.tekton.dev/repo-url)"
  fi
  if [[ -z "$image_output" ]]; then
    fail_missing_context "primary image output (image-output parameter)"
  fi

  if ! is_pull_request_like_event "$event_type" && ! is_push_like_event "$event_type"; then
    fail_missing_context "unsupported event type '${event_type}'"
  fi

  parse_image_reference "$image_output"
  collect_publication_tags

  if [[ ${#PUBLICATION_TAGS[@]} -eq 0 ]]; then
    fail_missing_context "at least one publication tag (primary image tag or additional-tags)"
  fi

  local governing_slug
  governing_slug="$(normalize_github_repo_url "$governing_repo_url")"
  local governing_org="${governing_slug%%/*}"
  local is_rhds=false
  if [[ "$governing_org" == "$RHDS_GITHUB_ORG" ]]; then
    is_rhds=true
  fi

  # TEMPORARY PoC exception: centralized builds may publish PR snapshots, never releases.
  # Remove this exception when the rhoai-rhtap/rhoai-builds proof of concept ends.
  local is_builds_pr=false
  if [[ "$governing_slug" == "rhoai-rhtap/rhoai-builds" ]] && is_pull_request_like_event "$event_type" && ! is_retrigger_on_push "$event_type"; then
    is_builds_pr=true
  fi

  if publishes_to_rhoai_quay_namespace && [[ "$is_rhds" == "false" && "$is_builds_pr" == "false" ]]; then
    fail_validation "non-RHDS governing repository '${governing_slug}' cannot publish to quay.io/rhoai outside the rhoai-rhtap/rhoai-builds PR exception (event=${event_type}, branch=${target_branch}, image=${image_output})"
  fi

  local tag
  for tag in "${PUBLICATION_TAGS[@]}"; do
    if is_pull_request_like_event "$event_type" && ! is_retrigger_on_push "$event_type" && is_release_tag "$tag"; then
      fail_validation "pull request builds must not publish release tag '${tag}' (event=${event_type}, branch=${target_branch}, governing_repo=${governing_slug})"
    fi

    if { is_push_like_event "$event_type" || is_retrigger_on_push "$event_type"; } && [[ "$target_branch" == "main" ]] && is_release_tag "$tag"; then
      fail_validation "main-branch push builds must not publish release tag '${tag}' (branch=${target_branch}, governing_repo=${governing_slug})"
    fi

    if { is_push_like_event "$event_type" || is_retrigger_on_push "$event_type"; } && is_release_tag "$tag"; then
      if is_release_branch "$target_branch"; then
        if ! release_tag_matches_branch "$tag" "$target_branch"; then
          fail_validation "release tag '${tag}' must match release branch '${target_branch}' or its minor stream (rhoai-X.Y on rhoai-X.Y.Z) (governing_repo=${governing_slug})"
        fi
      elif is_rc_tag_ref "$target_branch"; then
        if ! release_tag_matches_rc_ref "$tag" "$target_branch"; then
          fail_validation "release tag '${tag}' must match the release stream of tag ref '${target_branch}' (rhoai-X.Y on vX.Y.Z, matching EA suffix; exact version for patch tags) (governing_repo=${governing_slug})"
        fi
      else
        fail_validation "release tag '${tag}' is only allowed on release branches matching ${RELEASE_BRANCH_REGEX} or release tag refs matching ${RC_TAG_REF_REGEX} (branch=${target_branch})"
      fi
    fi
  done

  echo "Quay tagging safeguards passed (event=${event_type}, branch=${target_branch}, governing_repo=${governing_slug}, tags=${PUBLICATION_TAGS[*]})"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  validate_quay_tagging
fi
