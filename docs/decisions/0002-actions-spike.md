# 0002: Actions spike

This record answers the questions that plan task 3 of epic
[vergil-project/.github#2172](https://github.com/vergil-project/.github/issues/2172) (spec section
7.4, "The Actions spike") leaves to a probe on the live forge. The fix-forward CI (plan task F3), the
placeholder check (tasks 11a to 11p) and the trial migration (T1) build on it. Each answer ends with
what later tasks use.

## Sources

The record is written from one comment only, the host session's results on
[vergil-project/vergil-services#93](https://github.com/vergil-project/vergil-services/issues/93)
(comment 7780452534), cited below as "the results", with the probe number. The owner's host session
ran the probes on 2026-12-16, against the live forge, in the org `home`: in `home/playground`, and in
a throwaway repo `home/spike-shared` that the owner created for probes 1 and 5 and has since deleted.

Every forge action was taken as `agent-user`, the identity the fleet's agents and jobs use, except
where `pmoore`, the owner, is named. Security-sensitive notes from the probes are held by the owner
and are not part of this record.

Environment: macOS 26.5.2 on arm64, Lima 2.3.1, the `services` VM; Forgejo `17.0.2+gitea-1.22.0`,
rootless; runner `services-runner`, forgejo-runner v13.3.0, rootless Podman under uid 2000, labels
`debian` and `node`.

## Summary

| Question | Answer |
|---|---|
| 1. Cross-repo workflows and actions | Both run. A reusable workflow takes the short form `owner/repo/path@ref`; a composite action takes the full forge URL. Neither form works for both. |
| 2. Action and image resolution | Actions come from `https://data.forgejo.org`, images from docker.io, both over the job runtime's `job_out` route. Jobs keep that route for now; serving both from the forge is follow-on work outside this epic. |
| 3. The `node` label | `actions/checkout@v4` runs on `node` (Node v22.24.0). It fails on `debian`, which has no Node. |
| 4. Artifacts and statuses | `PLACEHOLDER_CONTEXT` is `ci / validate (pull_request)`. `upload-artifact@v3` works; v4 does not. |
| 5. `Closes` across repos | A PR merged into a non-default branch with `Closes home/<repo>#<n>` closes that issue. |
| 6. Both workflow directories | Only `.forgejo/workflows/` runs when it exists. |
| 7. A shared-workflow repo | None exists on the forge. |

## 1. Cross-repo reusable workflows and actions

The results, probe 1. `home/spike-shared` held a reusable workflow (`on: workflow_call`) and a
composite action (`hello/action.yml`). `home/playground` called each, once with the short form and
once with the full URL, one workflow per call.

| Form | Reusable workflow | Composite action |
|---|---|---|
| `home/spike-shared/...@main` | Resolved and ran (run 40) | Failed (run 39) |
| `http://forge.home.arpa:3300/home/spike-shared/...@main` | Never ran: the run stayed `waiting` with no job assigned, and was cancelled after 20 minutes (run 42) | Resolved and ran (run 41) |

- The forge expands a short-form reusable workflow itself, into a job of the calling run (`shared-job`,
  event `workflow_call`).
- A short-form action is looked up under `DEFAULT_ACTIONS_URL`, not on the forge. Run 39 cloned
  `https://data.forgejo.org/home/spike-shared`, which does not exist there.
- The runner cloned the full-URL action from the forge, although the org is visible only to signed-in
  users (`REQUIRE_SIGNIN_VIEW`).

**For later tasks:** reference a reusable workflow on the forge as
`uses: <owner>/<repo>/.forgejo/workflows/<file>.yml@<ref>`, and an action on the forge as
`uses: http://forge.home.arpa:3300/<owner>/<repo>[/<path>]@<ref>`. Never use the short form for an
action that lives on the forge.

## 2. Action and image resolution

The results, probe 2. A job ran `actions/checkout@v4` on each label (run 37). The runner's journal,
the job logs and Podman's pull events in the VM were read; nothing was changed.

- **Actions.** The forge sends each task its actions URL, `https://data.forgejo.org`, Forgejo's
  default, since `[actions]` in `services/forgejo/app.ini.tmpl` sets only `ENABLED`. The runner
  cloned `https://data.forgejo.org/actions/checkout` at `v4`.
- **Images.** Rootless Podman pulled each job image from docker.io; no registry mirror is configured.
- **Route.** The runner daemon and its job containers both run as uid 2000, so the action clones and
  the image pulls both go through the `job_out` chain in `lima/services.yaml`: DNS through the
  resolver stub, then its final `accept`, to the internet. The forge is reached through `forge_dnat`.
  This is read from the ruleset and the fetches seen; no packet counters were read.

To serve these itself, the forge would have to hold:

| What | Today's source | Resolved to on 2026-12-16 |
|---|---|---|
| `actions/checkout`, `v4` | `https://data.forgejo.org/actions/checkout` | `11d5960a326750d5838078e36cf38b85af677262` |
| `actions/upload-artifact`, `v3` | `https://data.forgejo.org/actions/upload-artifact` | `ff15f0306b3f739f7b6fd43fb5d26cd321bd4de5` |
| Image for `debian` | docker.io | `docker.io/library/debian:bookworm-20261123@sha256:1d04200c2ece1d4d75a2a6f8e11ebce7d86a2ae28b34bb2c9cbb3ee9f4953e75` |
| Image for `node` | docker.io | `docker.io/library/node:22.24.0-bookworm@sha256:a9d1a8d55c021ed343f07bf360b214da01a663c00e1ea1ab925e64b296611a31` |

That is: an `actions` org on the forge holding those repos with their tags, `DEFAULT_ACTIONS_URL`
pointing at the forge, and a registry the job runtime pulls the two images from.

**Decision:** jobs keep the `job_out` route for now, fetching actions from `https://data.forgejo.org`
and images from docker.io. Serving actions and images from the forge, with the route closed, is
follow-on work outside this epic; the owner has filed it, with the wider goal of mirroring the fleet's
external dependencies, as intake item
[vergil-project/.github#2209](https://github.com/vergil-project/.github/issues/2209). F3's CI
follows this record.

## 3. The `node` label

The results, probe 3 (the `node-checkout` job of run 37). On the `node` label, `actions/checkout@v4`
checked out the pushed commit from the forge and the job saw Node `v22.24.0`, npm `10.9.9`, git
`2.39.5` and Debian 12 (bookworm). The same step on the `debian` label failed with `node` not found
in `$PATH` (exit 127).

**For later tasks:** any job that uses a Node-based action, `actions/checkout` included, runs on
`node`.

## 4. Artifacts and commit statuses

The results, probe 4. `home/playground` PR #12 into `develop` ran a workflow named `ci` with one job,
`validate`, on `pull_request`, on the `node` label.

- **The status context** each head of the PR carried, read from
  `GET /api/v1/repos/home/playground/commits/<sha>/statuses`, is exactly
  `ci / validate (pull_request)` (28 bytes). The forge posts it three times per run: `Waiting to
  run`, `Has started running`, then the final state.
- **Artifacts.** `actions/upload-artifact@v4` fails: it reports that artifact v2 and
  `upload-artifact@v4` are not supported on GHES. `actions/upload-artifact@v3` uploads, and the
  artifact is listed by `GET /repos/home/playground/actions/artifacts` and downloads as a zip.

**For later tasks:** `PLACEHOLDER_CONTEXT = ci / validate (pull_request)`, the context of a job
`validate` in a workflow named `ci`, triggered by `pull_request`. Use `actions/upload-artifact@v3`
(and the matching v3 download), never v4.

## 5. `Closes` across repos on a non-default branch

The results, probe 5. `home/playground`'s default branch is `develop`, so the PR went into `main`,
its non-default branch, with the owner's agreement. `agent-user` opened `home/spike-shared#1` and
PR `home/playground#13` into `main` with the body `Closes home/spike-shared#1`.

- `agent-user` could not merge it (405, `User not allowed to merge PR`), as `main`'s protection
  intends; the owner merged it as `pmoore`.
- `home/spike-shared#1` closed in the same second as the merge, by `pmoore`, the merger.

**For later tasks:** a PR merged into a non-default branch closes an issue in another repo of the
same forge named as `Closes <owner>/<repo>#<n>`. The close is attributed to whoever merged.

## 6. Both workflow directories

The results, probe 6. One push to `home/playground` carried both `.forgejo/workflows/ci.yml` and
`.github/workflows/other.yml`, each triggered by that push. Exactly one run was created, from
`.forgejo/workflows/ci.yml` (run 38).

**For later tasks:** when a repo has `.forgejo/workflows/`, the forge ignores `.github/workflows/`,
so a migrated repo can keep its GitHub workflows beside the placeholder. Not tested: a repo with
`.github/workflows/` and no `.forgejo/workflows/`.

## 7. A shared-workflow repo

The results, probe 7. The owner's Explore listing as `pmoore` showed `home/playground` and
`home/spike-shared` only; `vergil-project` and `vergil-project-trial` hold no repos.

**Answer:** no shared-workflow repo exists on the forge. `agent-user`'s token cannot list an org's
repos, for want of the `read:organization` scope; the owner has deferred that as intake item
[vergil-project/.github#2210](https://github.com/vergil-project/.github/issues/2210).

## Clean-up

The throwaway workflows lived only on spike branches, which were deleted, and the reusable workflow
and action were removed from `home/spike-shared`, which the owner then deleted. PR #12 was closed
unmerged, the artifact deleted and run 42 cancelled. The PR #13 merge left `spike-93-closes.txt` on
`home/playground`'s `main`; the owner chose to keep it, since `home/playground` is a scratch repo to be
deleted once the move is done. Runs 37 to 46 stay in the playground's Actions history.
