# rhoai-init Quay tagging safeguards (RHOAIENG-97056)

## Context sources

| Input | Source | Notes |
| --- | --- | --- |
| Event type (PR-like / push-like) | PipelineRun annotation `pipelinesascode.tekton.dev/event-type` | Native push events (`push`, `incoming`) are push-like. GitOps comment events (`test-comment`, `test-all-comment`, `retest-comment`, `retest-all-comment`, `cancel-comment`, `cancel-all-comment`, `on-comment`) are push-like only when source and target branches match and the PipelineRun is an `-on-push-` run; the same event on a PR PipelineRun remains PR-like. Also mirrored in `results.tekton.dev/recordSummaryAnnotations` (`eventType`) for legacy slack/CPE logic in rhoai-init. |
| PaC source/target branches | `pipelinesascode.tekton.dev/source-branch` and `pipelinesascode.tekton.dev/branch` | Commit-comment push commands have matching source and target branches; PR comments do not. Both are normalized for an optional `refs/heads/` prefix. |
| Original PipelineRun name | `pipelinesascode.tekton.dev/original-prname` | Stable template name used to distinguish `*-on-push` from `*-on-pull-request`; do not infer this from the generated run name because PaC may append a suffix directly to `-on-push`. |
| Governing repository | `pipelinesascode.tekton.dev/repo-url` | Target repository for PAC (fork PRs keep RHDS target URL; `source-repo-url` is the fork clone source and is not used for authorization) |
| Build branch | `build.appstudio.redhat.com/target_branch` | Matches release branch names such as `rhoai-3.6`, `rhoai-2.25.13`, and their `-ea.N` variants. Release tags must match the branch exactly, or for z-streams the minor tag `rhoai-X.Y` may publish from patch branch `rhoai-X.Y.Z` (same major.minor / EA suffix). Tag-triggered builds carry the full tag ref here (e.g. `refs/tags/v3.5.7-rc.1+b.1`); release tags are allowed on refs matching `vX.Y[.Z|.EAZ][-rc.N][+b.N]` when the tag matches the ref's release stream (`rhoai-X.Y` on `vX.Y.Z`, matching EA suffix, exact version for patch tags) |
| Primary publication image | Task param `image-output` (pipeline `output-image`) | Parsed into registry, namespace, name, and tag |
| Additional publication tags | Task param `additional-tags` (pipeline `additional-tags`) | Forwarded via step `args` (`$(params.additional-tags[*])`) because Tekton does not expand array params in `env.value`; assembled as `ADDITIONAL_TAGS` in the script before validation |

## Temporary proof-of-concept exception: centralized PR builds

This is a **temporary exception** to support the `rhoai-rhtap/rhoai-builds` proof-of-concept effort, not a permanent expansion of publication authorization. Remove the exception when the proof of concept ends.

The exact governing repository `rhoai-rhtap/rhoai-builds` may publish non-release tags to `quay.io/rhoai` for PR-like events, including comment/retest triggers. This supports centralized PipelineRuns such as the KubeRay controller PR build (`on-p01-pr-<number>` primary and additional tags). The exception does not authorize other repositories in `rhoai-rhtap`, push/incoming events, or release tags in either the primary image or `additional-tags`. The governing PaC repository remains the authorization source, not the cloned source repository.

## Execution order

`rhoai-init` remains the first task in RHOAI container/FBC pipelines (`runBefore` clone/build). Safeguards run immediately after required parameters are present and **before** CPE derivation, Slack formatting, or any downstream task (including `init` / `buildah` / `apply-tags`).

## Interface change

Version **0.4** adds optional `additional-tags` (array, default `[]`). Konflux-central pipeline CRDs pass `$(params.additional-tags[*])` into `rhoai-init` so additional tags cannot bypass validation.

## Tests

`konflux-tekton-tasks/rhoai-init/scripts/validate-quay-tagging_test.sh` exercises the shared shell logic used in 0.4.
