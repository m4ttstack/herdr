# Weekly Upstream Sync Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans (Native, or its Native with reviews variant) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A weekly GitHub workflow rebases the fork onto upstream `master`. A Claude agent fixes conflicts and build or test failures in up to 3 rounds, and the result opens as a PR. Approving it lands the sync and runs `ms-release`.

**Architecture:** The logic lives in small bash scripts under `ms/`, each tested with real git repos and a fake `gh` on `PATH`, in the style of `ms/tests/*.sh`. The workflows only wire scripts to jobs, and every job runs one of two ways:
- it runs upstream code with no secrets;
- or it holds one secret and runs no upstream code.

Landing is a secret-less signal workflow that dispatches a land workflow on the default branch.

**Tech Stack:** bash, git, `gh`, GitHub Actions, `anthropics/claude-code-action`, ruby (YAML checks in `ms/tests/workflows.sh`), cargo-nextest.

**Spec:** `ms/docs/2026-11-30-weekly-upstream-sync-design.md`

## Global Constraints

- Every secret lives in an environment: `CLAUDE_CODE_OAUTH_TOKEN` in `ms-agent`, `MS_PUSH_TOKEN` in `ms-land`. No job that runs upstream code (`rebase` excepted, which runs only git) names an environment or reads `secrets.`.
- The workflow-wide `permissions` stays `contents: read`; jobs widen only what they need.
- Pin every action by full commit sha, with a `# vX.Y.Z` comment, as the existing fork workflows do.
- Checkout uses `persist-credentials: false` everywhere.
- The agent may not change `ms/**` or `.github/workflows/ms-*.yml`. It may add exactly one extra commit, subject `ms: adapt to upstream master`.
- The sync branch is `ms/sync`. The cron is `0 9 * * 1`. Fix rounds are capped at 3.
- The PR is opened with `github.token` (author `github-actions`), and review is requested from `m4ttheweric`.
- Commits follow the repo's style: lowercase conventional, with no AI co-author lines. The messages below are the agreed ones.
- Run `bash ms/tests/<file>.sh` from the repo root. Every script prints `ok`/`FAIL` lines and exits non-zero on any FAIL.

## Review Focus

1. **The source is not on upstream `master`'s line** (as the fork was before PR #2). The merge-base then sits far back, and the rebase replays upstream's own release-branch commits. `ms/sync-find.sh` must refuse when the source has more than 15 commits past the merge-base. Test in Task 3.
2. **The agent "resolves" a conflict by dropping or merging a fork commit, or by editing `ms/`.** `ms/sync-check.sh guard` must fail both. Tests in Task 2.
3. **Matt hand-fixes a draft PR, then Monday's cron runs.** The refresh must not force-push over his commits. Test in Task 3 (`action=skip`).
4. **Approval of an old head.** Matt approves commit A, the workflow refreshes to B, and the approval event arrives. Land must refuse, because the review commit is not the head. Test in Task 5.
5. **The source branch moved after the PR opened** (someone landed something by hand). Land must refuse rather than force-push over it. Test in Task 5.

---

### Task 1: `ms/rebase-onto.sh` takes a commit, a branch name, and can leave a stopped rebase

**Files:**
- Modify: `ms/rebase-onto.sh`
- Test: `ms/tests/rebase-onto.sh`

**Interfaces:**
- Produces: `ms/rebase-onto.sh [--branch NAME] [--keep-stopped] <upstream-ref>`
  - `<upstream-ref>` is any commit-ish (tag or sha).
  - The old base is `git merge-base HEAD <upstream-ref>`. It is no longer the `v$OLD_VERSION` tag.
  - `NEW_VERSION` comes from `git show <upstream-ref>:Cargo.toml`. The default branch name is `mattstack/$NEW_VERSION`; `--branch` overrides it. An existing local branch of that name is exit 2.
  - The README version rewrite runs only when `OLD_VERSION != NEW_VERSION`, and rewrites `OLD_VERSION` to `NEW_VERSION` as today. The upstream link uses `v$NEW_VERSION`, unchanged.
  - Exit codes are unchanged: 0 clean, 3 conflict (subject on stderr), 4 other, 2 bad input.
  - With `--keep-stopped`, exit 3 leaves the rebase stopped on the named branch: no clean-up, `rebase-merge` present.

- [ ] **Step 1: Add failing cases to `ms/tests/rebase-onto.sh`**, reusing its fixture repo. The existing tag cases must still pass. New cases:
  - `"$SCRIPT" "$(g rev-parse v1.0.1)"` (a sha) exits 0, and `mattstack/1.0.1` has subjects `fork two: y|fork one: x|fork identity: readme|`.
  - `"$SCRIPT" --branch ms/sync v1.0.1` exits 0, creates `ms/sync` with the same three subjects, and does not create `mattstack/1.0.1`.
  - An upstream commit on `main` with an unchanged `Cargo.toml` version, rebased with `--branch ms/sync`: exits 0, and `README.md` on `ms/sync` is byte-identical to the source's.
  - `"$SCRIPT" --keep-stopped v1.0.2` exits 3, stderr contains `fork two: y`, `.git/rebase-merge` exists, and `git status --porcelain` shows `UU y.txt`.

- [ ] **Step 2: Run `bash ms/tests/rebase-onto.sh`.** Expected: the new cases FAIL and the old cases pass.

- [ ] **Step 3: Implement the interface above in `ms/rebase-onto.sh`.** Parse flags before the ref. Replace the `OLD_BASE` tag lookup with the merge-base. In `on_exit`, skip `clean_up` when `KEEP_STOPPED` is set and the exit code is 3. Leave the usage `case` that requires a `v*` tag only as the fallback for no argument.

- [ ] **Step 4: Run `bash ms/tests/rebase-onto.sh`.** Expected: all `ok`, exit 0.

- [ ] **Step 5: Commit**

```bash
git add ms/rebase-onto.sh ms/tests/rebase-onto.sh
git commit -m "feat(ms): rebase-onto takes an upstream commit, a branch name, and can leave a stopped rebase"
```

### Task 2: `ms/sync-check.sh`, the publish guard and the format gate

**Files:**
- Create: `ms/sync-check.sh`
- Test: `ms/tests/sync-check.sh`

**Interfaces:**
- Produces: `ms/sync-check.sh guard <source_base> <source> <new_base> <sync>`. Exit 0 when:
  - the subjects of `new_base..sync` (oldest first) equal the subjects of `source_base..source`, optionally followed by exactly one `ms: adapt to upstream master`;
  - and `git diff --quiet <source> <sync> -- ms ':(glob).github/workflows/ms-*.yml'` succeeds.

  Otherwise exit 1, with one `ms/sync-check.sh: …` line per failure on stderr.
- Produces: `ms/sync-check.sh fmt <base>`. Runs `cargo fmt --check -- <files>` over the `*.rs` files changed in `<base>..HEAD` that still exist, and exits with cargo's code. No files means exit 0, printing `no fork-touched rust files`.

- [ ] **Step 1: Write `ms/tests/sync-check.sh`.** Build a temp repo: an upstream line `b0 → b1`; a source with 2 fork commits on `b0`, one of them adding `ms/tool.sh`; and sync branches on `b1`. Cases:
  - Same two subjects: `guard` exits 0.
  - Same two plus `ms: adapt to upstream master`: exit 0.
  - Same two plus `fix: other`: exit 1, and stderr names `fix: other`.
  - Only one of the two (a dropped commit): exit 1.
  - The two in swapped order: exit 1.
  - `ms/tool.sh` content changed on sync: exit 1, and stderr names `ms/tool.sh`.
  - `.github/workflows/ms-upstream.yml` changed on sync: exit 1.
  - `.github/workflows/ci.yml` changed on sync: exit 0.
  - `fmt` with no `.rs` changes: exit 0, stdout `no fork-touched rust files`.

  Skip the `fmt` cargo case when `cargo` is missing.

- [ ] **Step 2: Run `bash ms/tests/sync-check.sh`.** Expected: FAIL, because the script doesn't exist yet.

- [ ] **Step 3: Implement `ms/sync-check.sh`** to the interface. Compare the subject lists with `git log --reverse --format=%s`.

- [ ] **Step 4: Run `bash ms/tests/sync-check.sh`.** Expected: all `ok`.

- [ ] **Step 5: Commit**

```bash
git add ms/sync-check.sh ms/tests/sync-check.sh
git commit -m "feat(ms): sync-check guards fork commits and ms tooling, and formats only fork-touched files"
```

### Task 3: `ms/sync-find.sh` decides whether this week syncs

**Files:**
- Create: `ms/sync-find.sh`
- Test: `ms/tests/sync-find.sh`

**Interfaces:**
- Consumes: env `REPO_URL` (the fork's git URL), `UPSTREAM_URL`, `REPO` (`owner/name` for `gh`).
- Produces: `key=value` lines on stdout. The workflow appends them to `$GITHUB_OUTPUT`.
  - `action`: `none`, `sync` or `skip`.
  - `reason`: one line.
  - `source`: the newest `mattstack/<x.y.z>` by `sort -V`.
  - `source_sha`, `old_base` (`merge-base source upstream/master`), `new_base` (upstream `master` sha).
  - `old_version` and `new_version` (from `Cargo.toml`), and `target` (`mattstack/$new_version`).
  - `pr`: the open PR number with head `ms/sync`, or empty.
- Rules:
  - `none` when `new_base == old_base`.
  - `skip` when an open sync PR exists and any commit in `merge-base(ms/sync, new_base)..ms/sync` has a committer email other than `41898283+github-actions[bot]@users.noreply.github.com`.
  - Exit 1 with `::error::` when `old_base..source` holds more than 15 commits.
  - Otherwise `sync`.
- `gh` call used: `gh pr list -R "$REPO" --head ms/sync --state open --json number --jq '.[0].number // ""'`.

- [ ] **Step 1: Write `ms/tests/sync-find.sh`.** Use bare local repos as `REPO_URL` and `UPSTREAM_URL` (`file://`), and a fake `gh` script first on `PATH` that echoes a number set by the test (`FAKE_PR`). Cases:
  - Upstream unmoved: `action=none`.
  - Upstream moved: `action=sync`, `old_base` is the old upstream sha, `new_base` the new one, `target=mattstack/1.0.0` when `Cargo.toml` is unchanged.
  - Upstream bumped `Cargo.toml` to 1.1.0: `new_version=1.1.0` and `target=mattstack/1.1.0`.
  - Open PR, with `ms/sync` holding only bot-committed commits: `action=sync` and `pr=7`.
  - Open PR, with one commit on `ms/sync` committed as `matt@example.com`: `action=skip`.
  - The source sits on a side line with 16 commits past the merge-base: exit 1, and stdout or stderr contains `::error::`.

- [ ] **Step 2: Run it.** Expected: FAIL.

- [ ] **Step 3: Implement `ms/sync-find.sh`.** Work in a temp clone of `REPO_URL`, and fetch `UPSTREAM_URL` `master` with `--no-tags`.

- [ ] **Step 4: Run it.** Expected: all `ok`.

- [ ] **Step 5: Commit**

```bash
git add ms/sync-find.sh ms/tests/sync-find.sh
git commit -m "feat(ms): sync-find decides whether upstream master moved and whether a sync PR may be refreshed"
```

### Task 4: `ms/sync-pr.sh` writes the PR body and opens or updates the PR

**Files:**
- Create: `ms/sync-pr.sh`
- Test: `ms/tests/sync-pr.sh`

**Interfaces:**
- Consumes: env vars.
  - From Task 3: `SOURCE`, `SOURCE_SHA`, `OLD_BASE`, `NEW_BASE`, `OLD_VERSION`, `NEW_VERSION`, `TARGET`, `PR` (may be empty).
  - `SYNC_SHA`.
  - `NOTES_DIR`: holds `round-1.md` to `round-3.md`, whichever exist.
  - `TEST_RESULT` (`pass` or `fail`) and `TEST_LOG` (a file).
  - `REPO`, plus the cwd: a clone containing all four shas.
- Produces:
  - The body has a first line `<!-- ms-sync source=$SOURCE source_sha=$SOURCE_SHA new_base=$NEW_BASE target=$TARGET head=$SYNC_SHA -->`. Task 5 parses it.
  - Sections: the upstream range, a `git log --oneline OLD_BASE..NEW_BASE` list in a details block, `git range-diff OLD_BASE..SOURCE_SHA NEW_BASE..SYNC_SHA` in a code block, each round's notes, and the test result. A failed result adds the last 60 lines of `TEST_LOG`.
  - A version-bump line when `OLD_VERSION != NEW_VERSION`: `Lands on a new branch $TARGET; switch the default branch to it after landing.`
  - Title: `sync: upstream master ${NEW_BASE:0:8}`.
  - `gh` calls:
    - new PR: `gh pr create -R "$REPO" --base "$SOURCE" --head ms/sync --title … --body-file … --reviewer m4ttheweric`, plus `--draft` on fail;
    - existing PR: `gh pr edit "$PR" -R "$REPO" --title … --body-file …`, then `gh pr ready "$PR" -R "$REPO"` on pass or `gh pr ready --undo` on fail.

- [ ] **Step 1: Write `ms/tests/sync-pr.sh`.** Use a fake `gh` that appends its argv to a log file and copies any `--body-file` content aside. Cases:
  - New PR on pass: the log has `pr create`, `--base mattstack/1.0.0`, `--head ms/sync`, `--reviewer m4ttheweric`, and no `--draft`.
  - New PR on fail: the log has `--draft`, and the body contains the last line of `TEST_LOG`.
  - Existing `PR=7` on pass: the log has `pr edit 7` and `pr ready 7`, without `--undo`.
  - The body's first line matches the marker exactly, with the test's shas.
  - A version bump: the body contains `Lands on a new branch mattstack/1.1.0`.
  - With `NOTES_DIR/round-1.md`: its text is in the body.

- [ ] **Step 2: Run it.** Expected: FAIL.

- [ ] **Step 3: Implement `ms/sync-pr.sh`.**

- [ ] **Step 4: Run it.** Expected: all `ok`.

- [ ] **Step 5: Commit**

```bash
git add ms/sync-pr.sh ms/tests/sync-pr.sh
git commit -m "feat(ms): sync-pr opens or refreshes the sync PR with the range, range-diff, fix notes and test result"
```

### Task 5: `ms/land-check.sh` decides whether an approved sync may land

**Files:**
- Create: `ms/land-check.sh`
- Test: `ms/tests/land-check.sh`

**Interfaces:**
- Consumes: `ms/land-check.sh <pr-number>`, with env `REPO` and `DEFAULT_BRANCH`. Reads the PR body marker from Task 4.
- Produces, on success, `key=value` lines on stdout: `source`, `source_sha`, `target`, `head` and `create` (`yes` when `target != source`). On any refusal: exit 1 and `::error::<reason>`.
- Refuses unless all of these hold:
  1. The PR is open, not a draft, its head ref is `ms/sync`, and the marker's `head` equals the PR head sha.
  2. The newest approving review has `commit_id ==` the head sha, and its author has `admin` on `gh api repos/$REPO/collaborators/<login>/permission --jq .permission`.
  3. `gh api repos/$REPO/git/ref/heads/$SOURCE --jq .object.sha` equals the marker's `source_sha`.
  4. An artifact named `tested-<head>` exists. It must come from a successful run of `ms-upstream.yml` whose `head_branch` is `$DEFAULT_BRANCH`. Query: `gh api "repos/$REPO/actions/artifacts?name=tested-<head>"`, then check `workflow_run.head_branch`. Read the run's conclusion with `gh api repos/$REPO/actions/runs/<id> --jq .conclusion`.

- [ ] **Step 1: Write `ms/tests/land-check.sh`.** The fake `gh` dispatches on its argv to canned JSON in temp files the test writes. Start from a passing fixture, then one case per refusal; each case changes exactly one fact:
  - the PR is a draft;
  - the review's `commit_id` is an older sha (Review Focus 4);
  - the reviewer's permission is `write`;
  - the source ref sha differs from the marker (Review Focus 5);
  - no artifact;
  - the artifact's run is on `ms/sync`, not the default branch;
  - the artifact's run conclusion is `failure`.

  The passing fixture prints `target=mattstack/1.0.0` and `create=no`. A fixture with marker `target=mattstack/1.1.0` prints `create=yes`.

- [ ] **Step 2: Run it.** Expected: FAIL.

- [ ] **Step 3: Implement `ms/land-check.sh`.**

- [ ] **Step 4: Run it.** Expected: all `ok`.

- [ ] **Step 5: Commit**

```bash
git add ms/land-check.sh ms/tests/land-check.sh
git commit -m "feat(ms): land-check refuses a sync unless an admin approved the tested head and the source is unmoved"
```

### Task 6: The weekly workflow and the agent prompt

**Files:**
- Rewrite: `.github/workflows/ms-upstream.yml`
- Create: `ms/sync-agent-prompt.md`
- Delete: `ms/upstream-issue.sh`, `ms/tests/upstream-issue.sh`
- Modify: `ms/tests/workflows.sh` (replace the nightly block), `README.md` (one "What's different" bullet: **Weekly upstream sync.**)

**Interfaces:**
- Consumes: Tasks 1-4 scripts.
- Produces:
  - Workflow `ms-upstream`, with triggers `schedule: 0 9 * * 1` and `workflow_dispatch`. Inputs:
    - `dry_run`: boolean;
    - `retest_sha`: string. It exits at once when a `tested-<sha>` artifact already exists, so publish's own push to `ms/sync` doesn't retest a commit that passed.
    - `source`: string, optional. Overrides `sync-find.sh`'s choice of the newest `mattstack/*`, and is passed as env `SOURCE_OVERRIDE`. Used to test the fix path. Add `SOURCE_OVERRIDE` support and one test case for it to Task 3's script.
  - Artifacts `repo-<n>.tar` (the whole repo dir, `.git` included, so a stopped rebase survives), `errors-<n>.txt`, `notes-<n>.md`, and `tested-<sha>`. The last one is a file containing the sha, uploaded only by a fully passing test job. Task 5 depends on it.
- Jobs and what each may hold:
  - `find` (ubuntu, no secrets): runs `ms/sync-find.sh`; with `retest_sha` set, skips straight to a test of that sha.
  - `rebase` (ubuntu, no secrets): clone, `ms/rebase-onto.sh --branch ms/sync --keep-stopped <new_base>`, tar.
  - `test-0` to `test-3` (macos-latest, no secrets, `permissions: {}` except `actions: write` for artifacts):
    - untar;
    - fail fast if a rebase is still stopped;
    - `cargo nextest run --locked --no-fail-fast`, every `ms/tests/*.sh`, and `ms/sync-check.sh fmt <new_base>`;
    - write `errors-<n>.txt` (failing test names plus the last 200 lines);
    - on pass, upload `tested-<sha>`.
  - `fix-1` to `fix-3` (ubuntu, `environment: ms-agent`, `permissions: contents: read`):
    - untar, then run `claude-code-action` with `claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}`, the prompt from `ms/sync-agent-prompt.md` filled with the mode (`conflict` or `failure`) and `errors-<n-1>.txt`, and `GIT_SEQUENCE_EDITOR=true`;
    - `claude_args: --allowedTools "Read,Edit,Write,Glob,Grep,Bash(git status:*),Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git add:*),Bash(git rm:*),Bash(git commit:*),Bash(git rebase --continue:*),Bash(git rebase -i --autosquash:*)"`;
    - afterwards, assert no rebase is in progress and `ms/sync` exists, then tar.

    `fix-1` runs if `rebase` stopped on a conflict or `test-0` failed. `fix-n` (n > 1) runs if `test-(n-1)` failed.
  - `publish` (ubuntu, `environment: ms-land`; skipped when `dry_run`; runs after whichever test ran last):
    - untar and run `ms/sync-check.sh guard`;
    - check that the tree equals the tree that test job recorded;
    - push `ms/sync` with `MS_PUSH_TOKEN`;
    - run `ms/sync-pr.sh` with `GH_TOKEN: ${{ github.token }}` and `permissions: pull-requests: write`.

    It runs on pass, or after the last test failed (that makes the draft).
- The prompt file states, in this order:
  - the job: finish the stopped rebase, or fix the attached errors;
  - change only what the conflict or error needs;
  - a fix belongs in the fork commit it concerns, as `git commit --fixup=<sha>` then `git rebase -i --autosquash <new_base>`;
  - only when no fork commit fits, one commit `ms: adapt to upstream master`;
  - never drop, merge, reorder or rename a fork commit;
  - never edit `ms/` or `.github/workflows/ms-*.yml`;
  - you cannot build or run tests; reason from the errors;
  - write `notes.md`: one bullet per change, with file and why.

- [ ] **Step 1: Replace the nightly block in `ms/tests/workflows.sh`** with checks on the new `ms-upstream.yml`:
  - Workflow `permissions == {contents: read}`.
  - Every job that names a `secrets.` value has an `environment` (`fix-*` → `ms-agent`, `publish` → `ms-land`), and no other job does.
  - No job whose name starts `test-` or `rebase` has an `environment`, a `secrets.` reference, or `github.token`.
  - `publish` has `if:` guarding `dry_run`.
  - Every `uses:` is pinned to a 40-hex sha.
  - Every checkout has `persist-credentials: false`.
  - The cron is `0 9 * * 1`.
  - No step references `ms/upstream-issue.sh`.

- [ ] **Step 2: Run `bash ms/tests/workflows.sh`.** Expected: the new block FAILs against the old workflow.

- [ ] **Step 3: Write `ms-upstream.yml` and `ms/sync-agent-prompt.md`**, delete the issue script and its test, and add the README bullet. Look up the current `anthropics/claude-code-action` release sha with `gh api repos/anthropics/claude-code-action/releases/latest`.

- [ ] **Step 4: Run `bash ms/tests/workflows.sh` and `actionlint .github/workflows/ms-upstream.yml`.** Expected: PASS and no findings.

- [ ] **Step 5: Commit**

```bash
git add -A .github/workflows/ms-upstream.yml ms/sync-agent-prompt.md ms/tests/workflows.sh README.md ms/upstream-issue.sh ms/tests/upstream-issue.sh
git commit -m "feat(ms): weekly upstream master sync with up to three agent fix rounds, replacing the nightly tag check"
```

### Task 7: Signal and land workflows

**Files:**
- Create: `.github/workflows/ms-sync-signal.yml`, `.github/workflows/ms-sync-land.yml`
- Modify: `ms/tests/workflows.sh` (add blocks), `README.md` (extend the bullet: approving lands and releases)

**Interfaces:**
- Consumes: `ms/land-check.sh` (Task 5); the `ms-upstream` `retest_sha` input (Task 6).
- Produces:
  - `ms-sync-signal`:
    - triggers: `pull_request_review: types [submitted]` and `push: branches [ms/sync]`;
    - one job, no environment, `permissions: actions: write`;
    - on an approved review of a non-draft PR with head `ms/sync`, it runs `gh workflow run ms-sync-land.yml --ref "$DEFAULT_BRANCH" -f pr=<n>`;
    - on a push, it runs `gh workflow run ms-upstream.yml --ref "$DEFAULT_BRANCH" -f retest_sha=<sha>`;
    - it decides nothing else.
  - `ms-sync-land`: `workflow_dispatch` (input `pr`); one job in `environment: ms-land` with `permissions: actions: write, pull-requests: write`. Steps:
    1. `ms/land-check.sh "$PR"` into `$GITHUB_OUTPUT`.
    2. Push with `MS_PUSH_TOKEN`: `git push --force-with-lease="refs/heads/$SOURCE:$SOURCE_SHA" origin "$HEAD:refs/heads/$SOURCE"`. When `create=yes`, instead create `refs/heads/$TARGET` with `--force-with-lease="refs/heads/$TARGET:"`, which requires that it not exist.
    3. `gh pr comment` saying it landed, plus the default-branch reminder when `create=yes`.
    4. `gh workflow run ms-release.yml --ref "$TARGET" -f branch="$TARGET"`.

- [ ] **Step 1: Add `ms/tests/workflows.sh` blocks:**
  - The signal job has no `environment`, no `secrets.` and `permissions == {actions: write}`, and its only `gh` commands are `workflow run ms-sync-land.yml` and `workflow run ms-upstream.yml`.
  - Land triggers only on `workflow_dispatch`, uses `environment: ms-land`, and runs `ms/land-check.sh` before any `git push`.
  - Its push uses `--force-with-lease=` and never a bare `--force`.
  - It dispatches `ms-release.yml` with `--ref`.

- [ ] **Step 2: Run `bash ms/tests/workflows.sh`.** Expected: the new blocks FAIL.

- [ ] **Step 3: Write both workflows and the README addition.**

- [ ] **Step 4: Run `bash ms/tests/workflows.sh`, `bash ms/tests/job-started.sh` (the runner guard must still accept a dispatched `ms-release`) and `actionlint` on both files.** Expected: PASS.

- [ ] **Step 5: Commit**

```bash
git add .github/workflows/ms-sync-signal.yml .github/workflows/ms-sync-land.yml ms/tests/workflows.sh README.md
git commit -m "feat(ms): approving the sync PR lands it on the default branch and runs ms-release"
```

### Task 8: Settings, then a live dry run and a real run

**Files:** none (repo settings and Actions runs).

- [ ] **Step 1: Push `ms/weekly-sync` and open a PR into `mattstack/0.9.5`.** Get it reviewed (CodeRabbit, or an Opus fallback if CodeRabbit is rate-limited) and merged, so the workflows are on the default branch. Scheduled and dispatched runs only use the default branch's files.

- [ ] **Step 2: Add Human Todos for Matt**, each with its exact steps:
  - run `claude setup-token`; create environment `ms-agent` (deployment branches: `mattstack/*`) with secret `CLAUDE_CODE_OAUTH_TOKEN`;
  - create a fine-grained token for `m4ttstack/herdr` only (Contents, Workflows, Pull requests: write); create environment `ms-land` (deployment branches: `mattstack/*`) with secret `MS_PUSH_TOKEN`;
  - turn on Settings → Actions → General → "Allow GitHub Actions to create and approve pull requests".

  Verify with `gh api repos/m4ttstack/herdr/environments --jq '[.environments[].name]'` (expect `ms-agent` and `ms-land`) and `gh api repos/m4ttstack/herdr/actions/permissions/workflow --jq .can_approve_pull_request_reviews` (expect `true`).

- [ ] **Step 3: Dry run.** `gh workflow run ms-upstream.yml -R m4ttstack/herdr --ref mattstack/0.9.5 -f dry_run=true`. Expected: either `find` reports `action=none` (upstream unmoved since `e8d7d970`), or the chain runs to its last test job and `publish` is skipped. Record which.

- [ ] **Step 4: Prove the fix path** by forcing a conflict, without waiting on upstream:
  - Push a throwaway branch `chaintest/conflict`: the current fork stack placed on an older upstream commit, with one fork commit edited so it conflicts with upstream `master`.
  - Dispatch `gh workflow run ms-upstream.yml -R m4ttstack/herdr --ref mattstack/0.9.5 -f dry_run=true -f source=chaintest/conflict`.
  - Expected: `fix-1` runs, `notes-1.md` lists the resolution, and a test job passes.
  - Delete the throwaway branch.

- [ ] **Step 5: Report to Matt:**
  - the dry-run and chain-test run URLs;
  - what each fix round did;
  - that the first real Monday run (or a dispatch without `dry_run`) will open a PR he can approve.
