#!/bin/bash
# ms/land-check.sh <pr>: decides whether an approved sync PR may land. Trusts
# nothing from the event that started the land run: every fact is read again
# from the GitHub API. Env: REPO (owner/name), DEFAULT_BRANCH.
# The head may be past the one the body's marker records (Matt fixed a draft by
# hand); what lands is the PR head an admin approved and a default-branch
# ms-upstream run tested.
# On success prints key=value lines: source, source_sha, target, head, and
# create (yes when target is a new branch). Otherwise exit 1 with ::error::.
set -euo pipefail

PR="${1:-}"
refuse() { echo "::error::ms/land-check.sh: PR #$PR may not land: $*" >&2; exit 1; }
[[ "$PR" =~ ^[0-9]+$ ]] || refuse "the PR number is not a number"
: "${REPO:?}" "${DEFAULT_BRANCH:?}"
SHA_RE='^[0-9a-f]{40}$'
BRANCH_RE='^mattstack/[0-9]+\.[0-9]+\.[0-9]+$'

PR_FACTS="$(gh pr view "$PR" -R "$REPO" --json state,isDraft,isCrossRepository,headRefName,baseRefName,headRefOid \
  --jq '[.state, .isDraft, .isCrossRepository, .headRefName, .baseRefName, .headRefOid] | @tsv')" || refuse "cannot read the PR"
IFS=$'\t' read -r STATE DRAFT CROSS HEAD_REF BASE_REF HEAD <<<"$PR_FACTS"
[ "$STATE" = OPEN ] || refuse "it is $STATE, not open"
[ "$DRAFT" = false ] || refuse "it is a draft"
[ "$CROSS" = false ] || refuse "its head branch is in another repo"
[ "$HEAD_REF" = ms/sync ] || refuse "its head is $HEAD_REF, not ms/sync"
[[ "$HEAD" =~ $SHA_RE ]] || refuse "its head sha is unreadable"

MARKER="$(gh pr view "$PR" -R "$REPO" --json body --jq '.body' | head -1)" || refuse "cannot read the PR body"
MARKER_RE='^<!-- ms-sync source=([^ ]+) source_sha=([^ ]+) new_base=([^ ]+) target=([^ ]+) head=([^ ]+) -->$'
MARKER="${MARKER%$'\r'}"
[[ "$MARKER" =~ $MARKER_RE ]] || refuse "its body does not start with the ms-sync marker"
SOURCE="${BASH_REMATCH[1]}" SOURCE_SHA="${BASH_REMATCH[2]}" TARGET="${BASH_REMATCH[4]}"
[[ "$SOURCE" =~ $BRANCH_RE ]] && [[ "$TARGET" =~ $BRANCH_RE ]] || refuse "the marker's branches are not mattstack/<x.y.z>"
[[ "$SOURCE_SHA" =~ $SHA_RE ]] || refuse "the marker's source_sha is not a sha"
[ "$BASE_REF" = ms/sync-base ] || refuse "it targets $BASE_REF, not ms/sync-base"

# Each reviewer's latest approve-or-change-request decision counts; a comment
# withdraws nothing. An admin's approval of exactly this head is required, and
# an admin's outstanding change request blocks.
DECISIONS="$(gh api "repos/$REPO/pulls/$PR/reviews?per_page=100" \
  --jq '[.[] | select(.state == "APPROVED" or .state == "CHANGES_REQUESTED" or .state == "DISMISSED")]
        | group_by(.user.login) | map(last) | .[] | [.state, .commit_id, .user.login] | @tsv')" \
  || refuse "cannot read its reviews"
APPROVED_BY=""
while IFS=$'\t' read -r STATE_R REVIEWED LOGIN; do
  [ -n "${LOGIN:-}" ] || continue
  [ "$STATE_R" != DISMISSED ] || continue
  PERMISSION="$(gh api "repos/$REPO/collaborators/$LOGIN/permission" --jq .permission)" || refuse "cannot read $LOGIN's permission"
  [ "$PERMISSION" = admin ] || continue
  [ "$STATE_R" != CHANGES_REQUESTED ] || refuse "$LOGIN asked for changes"
  [ "$REVIEWED" = "$HEAD" ] && APPROVED_BY="$LOGIN"
done <<<"$DECISIONS"
[ -n "$APPROVED_BY" ] || refuse "no repo admin approved the head ${HEAD:0:8}"

# The branch it lands on comes from the approved head itself, so editing the
# body after the approval cannot point the landing somewhere else.
HEAD_VERSION="$(gh api "repos/$REPO/contents/Cargo.toml?ref=$HEAD" --jq .content | base64 -d 2>/dev/null \
  | sed -n 's/^version = "\(.*\)"$/\1/p' | head -1)" || refuse "cannot read Cargo.toml at the head"
[ "$TARGET" = "mattstack/$HEAD_VERSION" ] || refuse "the marker's target $TARGET is not mattstack/$HEAD_VERSION, the head's version"

NOW="$(gh api "repos/$REPO/git/ref/heads/$SOURCE" --jq .object.sha)" || refuse "cannot read $SOURCE"
[ "$NOW" = "$SOURCE_SHA" ] || refuse "$SOURCE moved to ${NOW:0:8} after the sync was built from ${SOURCE_SHA:0:8}"

RUNS="$(gh api "repos/$REPO/actions/artifacts?name=tested-$HEAD" \
  --jq '.artifacts[] | select(.expired | not) | [.workflow_run.id, .workflow_run.head_branch] | @tsv')" \
  || refuse "cannot read the test artifacts"
TESTED=""
while IFS=$'\t' read -r RUN_ID RUN_BRANCH; do
  [ -n "$RUN_ID" ] && [ "$RUN_BRANCH" = "$DEFAULT_BRANCH" ] || continue
  RUN="$(gh api "repos/$REPO/actions/runs/$RUN_ID" --jq '[.conclusion, .path] | @tsv')" || continue
  [ "$RUN" = $'success\t.github/workflows/ms-upstream.yml' ] && { TESTED=yes; break; }
done <<<"$RUNS"
[ -n "$TESTED" ] || refuse "no successful ms-upstream run on $DEFAULT_BRANCH tested ${HEAD:0:8}"

CREATE=no
[ "$TARGET" = "$SOURCE" ] || CREATE=yes
cat <<OUT
source=$SOURCE
source_sha=$SOURCE_SHA
target=$TARGET
head=$HEAD
create=$CREATE
OUT
