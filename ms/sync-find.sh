#!/bin/bash
# Decides whether this week's upstream sync runs, and prints what it runs on as
# key=value lines for $GITHUB_OUTPUT:
#   action       none (upstream master is the fork's base), sync, or skip (an
#                open sync PR carries commits the workflow did not write)
#   reason       one line
#   source       the newest mattstack/<x.y.z> branch; source_sha its head
#   old_base     merge-base of source and upstream master
#   new_base     upstream master's head
#   old_version, new_version   Cargo.toml at source and at new_base
#   target       mattstack/<new_version>
#   pr           the open PR whose head is ms/sync, or empty
#   sync_head    ms/sync's head now, or empty; publish pushes with this lease
# Env: REPO_URL (the fork's git URL), UPSTREAM_URL, REPO (owner/name for gh),
# and SOURCE_OVERRIDE to sync another fork branch (testing the fix rounds).
# Exit 1 with ::error:: when the source is not on upstream master's line.
set -euo pipefail

: "${REPO_URL:?}" "${UPSTREAM_URL:?}" "${REPO:?}"
BOT_EMAIL='41898283+github-actions[bot]@users.noreply.github.com'
MAX_FORK_COMMITS=15
fail() { echo "::error::ms/sync-find.sh: $*" >&2; exit 1; }

DIR="$(mktemp -d)"
trap 'rm -rf "$DIR"' EXIT
git clone -q --bare "$REPO_URL" "$DIR/repo.git"
export GIT_DIR="$DIR/repo.git"
git fetch -q --no-tags "$UPSTREAM_URL" "+refs/heads/master:refs/upstream/master"

if [ -n "${SOURCE_OVERRIDE:-}" ]; then
  SOURCE="$SOURCE_OVERRIDE"
  git check-ref-format --branch "$SOURCE" >/dev/null 2>&1 && git rev-parse -q --verify "refs/heads/$SOURCE" >/dev/null \
    || fail "no branch $SOURCE in the fork"
else
  SOURCE="$(git for-each-ref --format='%(refname:strip=2)' 'refs/heads/mattstack/' \
    | grep -E '^mattstack/[0-9]+\.[0-9]+\.[0-9]+$' | sort -V | tail -1 || true)"
  [ -n "$SOURCE" ] || fail "no mattstack/<x.y.z> branch in the fork"
fi
SOURCE_SHA="$(git rev-parse "refs/heads/$SOURCE")"
NEW_BASE="$(git rev-parse refs/upstream/master)"
OLD_BASE="$(git merge-base "$SOURCE_SHA" "$NEW_BASE")" || fail "$SOURCE shares no history with upstream master"
FORK_COMMITS="$(git rev-list --count "$OLD_BASE..$SOURCE_SHA")"
[ "$FORK_COMMITS" -le "$MAX_FORK_COMMITS" ] \
  || fail "$SOURCE has $FORK_COMMITS commits past its merge-base with upstream master (more than $MAX_FORK_COMMITS), so it is not on master's line; rebase it by hand first"

[ "$(git rev-list --merges --count "$OLD_BASE..$SOURCE_SHA")" = 0 ] \
  || fail "$SOURCE has a merge commit past its merge-base with upstream master; the fork's commits are replayed one by one, so land fork changes squashed or rebased, never merged"

cargo_version() { git show "$1:Cargo.toml" | sed -n 's/^version = "\(.*\)"$/\1/p' | head -1; }
OLD_VERSION="$(cargo_version "$SOURCE_SHA")"
NEW_VERSION="$(cargo_version "$NEW_BASE")"
VERSION_RE='^[0-9]+\.[0-9]+\.[0-9]+$'
[[ "$NEW_VERSION" =~ $VERSION_RE ]] || fail "upstream master's Cargo.toml version is not x.y.z"
[[ "$OLD_VERSION" =~ $VERSION_RE ]] || fail "$SOURCE's Cargo.toml version is not x.y.z"
SYNC_HEAD="$(git rev-parse -q --verify refs/heads/ms/sync || true)"
PR="$(gh pr list -R "$REPO" --head ms/sync --state open --json number,isCrossRepository \
  --jq '[.[] | select(.isCrossRepository | not)][0].number // ""')"

ACTION=sync
REASON="upstream master moved from ${OLD_BASE:0:8} to ${NEW_BASE:0:8}"
if [ "$NEW_BASE" = "$OLD_BASE" ]; then
  ACTION=none
  REASON="upstream master is still ${NEW_BASE:0:8}, $SOURCE's base"
elif [ -n "$PR" ] && git rev-parse -q --verify refs/heads/ms/sync >/dev/null; then
  # Any doubt leaves the PR alone: a refresh force-pushes ms/sync.
  HAND=yes
  if SYNC_BASE="$(git merge-base refs/heads/ms/sync "$NEW_BASE")" \
    && COMMITTERS="$(git log --format=%ce "$SYNC_BASE..refs/heads/ms/sync")"; then
    HAND="$(printf '%s\n' "$COMMITTERS" | grep -vxF -e "$BOT_EMAIL" -e '' || true)"
  fi
  if [ -n "$HAND" ]; then
    ACTION=skip
    REASON="sync PR #$PR carries commits the workflow did not write; it is left for a person to finish"
  fi
fi

cat <<OUT
action=$ACTION
reason=$REASON
source=$SOURCE
source_sha=$SOURCE_SHA
old_base=$OLD_BASE
new_base=$NEW_BASE
old_version=$OLD_VERSION
new_version=$NEW_VERSION
target=mattstack/$NEW_VERSION
pr=$PR
sync_head=$SYNC_HEAD
OUT
