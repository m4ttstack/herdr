# Weekly upstream sync for the mattstack herdr fork

## Why

The fork carries a short stack of mattstack commits on top of herdrdev/herdr.
Upstream stopped tagging releases after v0.9.5 (Oct 14) while `master` kept
moving, and the fork's nightly watched only release tags, so six weeks of
upstream fixes piled up unnoticed. The 2026-11-30 sync (PR #2, v0.9.5-ms.4) was
done by hand and needed four fixes: two textual conflicts, one compile break and
one test update.

Matt wants syncing to happen without anyone remembering to do it. Each week a
pull request should appear with the fork rebased onto upstream `master`, built
and tested. His approval is the only step a person takes: approving lands the
sync and publishes the next `-ms.N` build.

## Goals

- Once a week, if upstream `master` has moved past the fork's base, produce a
  tested sync PR without a person starting it.
- Resolve rebase conflicts, compile breaks and test failures with a Claude agent
  running on Matt's Claude subscription, for up to 3 rounds.
- On Matt's approval: replace the fork branch with the sync and run
  `ms-release`.

## Non-goals

- Tracking upstream release tags. The base is always upstream `master`'s head.
- Linux or Windows builds. The fork ships macOS only.
- Changing how `ms-release` builds, signs or publishes.

## Anti-goals (failure even if it works)

- Any secret (the Claude token or a write token) in a job that runs upstream
  code. Upstream's build scripts, tests and `cargo check` all run upstream code.
- A release Matt did not approve.
- A sync that silently drops, merges or rewrites away a fork commit to make a
  conflict go away.

## Constraints from the current fork

- `mattstack/<version>` is the fork branch. `ms-release` builds only a branch
  whose name matches the `Cargo.toml` version, refuses a base older than the
  newest published one, and runs its build only on the `herdr-signer` runner.
  That runner's `ms/runner/job-started.sh` takes only a `workflow_dispatch` of
  `ms-release.yml` on a `mattstack/*` branch.
- `ms/rebase-onto.sh` today takes a `v*` tag and reads the old base from the
  `Cargo.toml` version tag. Since PR #2 the base is an upstream `master` commit
  and `Cargo.toml` still says 0.9.5, so that lookup is wrong.
- Issues are turned off on m4ttstack/herdr, so `ms/upstream-issue.sh` cannot
  report anywhere.
- The fork has no Actions secrets. The default token cannot push a branch whose
  new commits change `.github/workflows`, and upstream commits do.
- A rebase rewrites history, so a sync PR cannot be merged with the merge
  button. Landing means force-pushing the fork branch to the PR head.
- Upstream bumps `Cargo.toml` on `master` when it releases. A sync across such a
  bump yields a new version, so the result belongs on a new `mattstack/<new>`
  branch, not the old one.

## Approaches

- **A. Extend the fork's GitHub workflow (chosen).** Git-only rebase, a
  no-secrets build-and-test job, an agent job holding only the Claude token that
  edits files and never builds, and those last two repeated as a fixed chain of
  rounds. A second workflow lands and releases on approval. It keeps the rule
  that no secret sits next to upstream code; the cost is more workflow YAML.
- **B. Scheduled cloud Claude task.** Much less plumbing, and the agent can
  build and retry freely, but it holds a push token while running upstream's
  build code. Rejected: that is the exact exposure the fork's workflows were
  hardened against, and the fork publishes signed releases.
- **C. Local scheduled `claude -p` on a Mac.** No token in GitHub, but it runs
  only when that Mac is awake, and on the mini it would put upstream code on the
  signing machine. Rejected.

## Design

### 1. Trigger and find (`ms-upstream.yml`, rewritten)

- Weekly cron (Monday 09:00 UTC) plus `workflow_dispatch`. The nightly
  tag-watching run is removed.
- `find` (ubuntu, no secrets, runs no repo code): the source is the newest
  `mattstack/*` branch. The base is `git merge-base <source> upstream/master`.
  Stop when upstream `master` equals the base.
- If an open sync PR exists, the run refreshes it onto the newest upstream
  `master`, rather than leaving a stale one or opening a second.
- Outputs: source branch and sha, old base, new base (upstream `master` sha),
  and the upstream `Cargo.toml` version at the new base.

### 2. `ms/rebase-onto.sh` takes a commit

- Accepts any upstream commit (a tag still works). The old base comes from
  `git merge-base HEAD <target>`, not from the `Cargo.toml` version.
- Takes the output branch name as an argument, so the workflow can write
  `ms/sync`.
- Keeps today's exit codes (0 clean, 3 conflict, 4 other), the README
  resolution, and the README version rewrite, now driven by the version change.
- When it stops on a conflict it leaves the stopped rebase for the agent, with a
  flag, instead of cleaning up. The workflow's git-only job calls it that way;
  local use keeps today's clean-up behaviour.

### 3. Rounds

The workflow is a fixed chain:

```
rebase ─┬─ clean ──────────────► test-0
        └─ conflict ─► fix-1 ──► test-1
test-0 fails ──────────► fix-1 ──► test-1
test-N fails (N < 3) ──► fix-(N+1) ──► test-(N+1)
```

At most 3 fix rounds run in total. Each job hands the next a git bundle of the
`ms/sync` branch as an artifact; a fix job may also carry a stopped rebase.

- **rebase** (ubuntu, no secrets): clone, run `ms/rebase-onto.sh <new base>`.
  Git itself runs no repo code.
- **test-N** (macos, no secrets): unbundle, `cargo nextest run --locked
  --no-fail-fast`, the `ms/tests/*.sh` scripts and `cargo fmt --check`. Upload
  the pass or fail result and the error output (trimmed) as an artifact.
- **fix-N** (ubuntu, holds only the Claude token): runs `claude-code-action`
  with `claude_code_oauth_token`. The prompt names the job (finish the stopped
  rebase, or fix the attached build or test errors) and the rules:
  - change only what the conflict or error needs;
  - put each fix into the fork commit it belongs to, as a fixup that gets
    autosquashed;
  - never drop, merge, reorder or rename a fork commit;
  - write a short note of what it changed and why.

  Tools are limited to reading and editing files plus a fixed set of git
  subcommands. There is no network tool, no `cargo`, `just`, `make`, or any
  build or test command. The agent never runs upstream code, and source text
  steering it cannot reach the network.
- The agent may not touch the fork's own tooling: `ms/**` and
  `.github/workflows/ms-*.yml`. Those hold the security guards. Publish refuses
  any change under those paths compared with the source.
- A fix that belongs to no fork commit (upstream code needing an adjustment only
  the fork's build hits) goes into one extra trailing commit,
  `ms: adapt to upstream master`. It is the only commit the agent may add.
- `cargo fmt --check` gates only the files the fork commits touch, since
  upstream's own formatting is not the fork's to fix.
- If test-3 still fails, the run publishes a **draft** PR carrying the last
  errors.

### 4. Publish

- **publish** (ubuntu, `MS_PUSH_TOKEN`, runs no upstream code): unbundle and
  check three things.
  - The fork commits are the source's commits: same count, same subjects, same
    order, plus at most the one `ms: adapt to upstream master` commit. A
    mismatch fails the run.
  - Nothing under `ms/**` or `.github/workflows/ms-*.yml` differs from the
    source.
  - The tree is the one the last test job tested.

  Then force-push `ms/sync` with `MS_PUSH_TOKEN`, and open or update the PR with
  the workflow token, so the PR's author is `github-actions`, not Matt. A PR
  opened with Matt's own token would be his, and GitHub does not let an author
  approve their own PR. This needs the repo setting "Allow GitHub Actions to
  create and approve pull requests", which is off today.
- The PR targets `ms/sync-base`, which publish keeps at the new upstream base,
  not the source branch. It is for review only and never merged, so its diff is
  just the rebased fork commits, and it can never conflict (GitHub runs no
  `pull_request_review` workflow on a conflicting PR). Landing replaces the
  source branch, or creates `mattstack/<new version>`, and closes the PR.
- A push to `ms/sync` by anyone other than the workflow (Matt fixing a draft
  by hand) triggers a test job on that head, with no secrets. The weekly refresh
  skips a sync PR whose head carries commits the workflow did not write, and
  leaves a comment saying so.
- PR body:
  - the upstream range taken (old base to new base, with a commit list);
  - `git range-diff` of the fork commits, before against after;
  - each fix round's note, and the test result;
  - when the version changed, a line saying the sync lands on a new
    `mattstack/<new version>` branch.
- Review is requested from Matt. Draft when tests failed.

### 5. Land and release (`ms-sync-land.yml`, new)

Landing runs in two steps, because a `pull_request_review` run uses the
workflow file from the PR's own branch, which carries upstream's and possibly
agent-edited YAML. That run must never see a secret.

- **Step 1, the signal** (`pull_request_review`, no secrets, read-only token
  plus `actions: write`): on an approval of a ready (non-draft) PR whose head is
  `ms/sync`, dispatch `ms-sync-land.yml` on the default branch with the PR
  number. It decides nothing.
- **Step 2, the land** (`workflow_dispatch` on the default branch, in the
  `ms-land` environment): re-reads everything from the GitHub API, trusting
  nothing from step 1, and refuses unless:
  - the PR has an approving review by a repo admin;
  - that review's commit is the PR head, and the PR is not a draft;
  - the source branch still points at the sha recorded in the PR (nobody moved
    it since);
  - that head passed its last test job.
- Force-push the target with a lease on the recorded sha. The target is the
  source branch, or `mattstack/<new version>` when `Cargo.toml` changed (created
  fresh, and the old branch is left as it is).
- Comment on the PR (it shows as merged, as PR #2 did) and dispatch
  `ms-release.yml` with `--ref mattstack/<v>` and `branch=mattstack/<v>`. A
  `workflow_dispatch` from the workflow token is allowed, and it satisfies the
  runner's guard, which stays unchanged.
- **Version bump:** the weekly cron runs from the default branch, so after a
  bump the default branch must move to `mattstack/<new version>`. The land job
  does not hold the admin right for that. It posts a PR comment telling Matt to
  switch the default branch. This happens once per upstream release.

### 6. Secrets, in environments (Matt sets these)

Repo-wide secrets would reach any workflow file on any pushed branch, including
upstream's own workflows inside `ms/sync`. So both secrets live in GitHub
environments whose deployment branches are limited to `mattstack/*`. Only jobs
started from the fork's own branches (the cron, and the land dispatch) can use
them.

- Environment `ms-agent`, secret `CLAUDE_CODE_OAUTH_TOKEN`: from
  `claude setup-token`, on Matt's personal subscription. Used only by fix jobs.
- Environment `ms-land`, secret `MS_PUSH_TOKEN`: a fine-grained token for
  m4ttstack/herdr only, with Contents, Workflows and Pull requests write. Used
  by publish and land.
- Repo setting "Allow GitHub Actions to create and approve pull requests": on.
- The workflow token's default stays read-only (it is today). Each job asks for
  only the permissions it needs.

### 7. Removed

- The tag-watching `find` logic, `ms/upstream-issue.sh`, and their tests.

## Left to the builder

- Exact job layout for the round chain, and how artifacts carry a stopped
  rebase between jobs.
- The agent prompt wording and the exact git subcommand allowlist.
- Pinning `claude-code-action` and every other action by full sha, as the
  fork's workflows already do.
- A `dry_run` dispatch input that stops before publish, for testing the chain.
- Tests in `ms/tests/`: `rebase-onto.sh` with a commit target and the
  leave-stopped flag; the publish commit-list check; the land guards;
  `workflows.sh` structural checks for "no secret in a job that runs upstream
  code".

## My calls (not discussed)

- Monday 09:00 UTC; refresh an open sync PR rather than skip or open a second.
- The fixed branch name `ms/sync`.
- `cargo fmt --check` in the test gate.
- An approval on a draft PR does nothing; Matt marks it ready first.
- A version bump lands on a new `mattstack/<new>` branch and leaves the old one;
  switching the default branch stays a manual step, prompted by a PR comment.
- The PR is opened by `github-actions` so Matt can approve it.
- Landing is split into a secret-less signal and a land run on the default
  branch; secrets live in branch-limited environments.
- The agent is barred from `ms/**` and `ms-*.yml`; it may add one
  `ms: adapt to upstream master` commit; the format gate covers fork-touched
  files only.
- A hand push to `ms/sync` is retested, and the weekly refresh never overwrites
  it.
- `ms/runner/job-started.sh` stays as it is.
