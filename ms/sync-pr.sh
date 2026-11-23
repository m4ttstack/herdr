#!/bin/bash
# Writes the sync PR body and opens the PR, or refreshes the open one.
# Env, from ms/sync-find.sh: SOURCE SOURCE_SHA OLD_BASE NEW_BASE OLD_VERSION
# NEW_VERSION TARGET PR (empty for a new PR). Also SYNC_SHA (the tested ms/sync
# head), NOTES_DIR (round-<n>.md per fix round), TEST_RESULT (pass or fail),
# TEST_LOG (the last test job's output) and REPO. Runs in a clone holding all
# four shas. The body's first line is a marker ms/land-check.sh parses.
# The PR's base is ms/sync-base, which publish keeps at NEW_BASE: the PR then
# shows only the fork commits and can never conflict, so approving it always
# fires ms-sync-signal. It is never merged; landing closes it.
set -euo pipefail

for v in SOURCE SOURCE_SHA OLD_BASE NEW_BASE OLD_VERSION NEW_VERSION TARGET SYNC_SHA NOTES_DIR TEST_RESULT TEST_LOG REPO; do
  [ -n "${!v:-}" ] || { echo "ms/sync-pr.sh: $v is not set" >&2; exit 2; }
done
PR="${PR:-}"
case "$TEST_RESULT" in pass|fail) ;; *) echo "ms/sync-pr.sh: TEST_RESULT must be pass or fail" >&2; exit 2 ;; esac

BODY="$(mktemp)"
trap 'rm -f "$BODY"' EXIT

# GitHub refuses a PR body over 65536 characters, so each open-ended section
# gets a share of that and says when it was cut.
cap() { # cap <bytes>: stdin, cut to <bytes>
  local part
  part="$(mktemp)"
  cat > "$part"
  if [ "$(wc -c < "$part")" -le "$1" ]; then cat "$part"
  else head -c "$1" "$part"; echo; echo "… (cut to fit: $(( $(wc -c < "$part") - $1 )) more bytes)"; fi
  rm -f "$part"
}
TITLE="sync: upstream master ${NEW_BASE:0:8}"
FENCE='````'
{
  echo "<!-- ms-sync source=$SOURCE source_sha=$SOURCE_SHA new_base=$NEW_BASE target=$TARGET head=$SYNC_SHA -->"
  echo "Rebases \`$SOURCE\` onto upstream master \`${NEW_BASE:0:8}\` (was \`${OLD_BASE:0:8}\`). Approving this PR lands it on \`$TARGET\` and runs ms-release; it is never merged with the button."
  echo
  if [ "$OLD_VERSION" != "$NEW_VERSION" ]; then
    echo "**Version $OLD_VERSION → $NEW_VERSION.** Lands on a new branch $TARGET; switch the default branch to it after landing."
    echo
  fi
  echo "## Upstream range"
  echo
  echo "<details><summary>$(git rev-list --count "$OLD_BASE..$NEW_BASE") upstream commits, ${OLD_BASE:0:8}..${NEW_BASE:0:8}</summary>"
  echo
  echo "$FENCE"
  git log --oneline --no-decorate "$OLD_BASE..$NEW_BASE" | cap 15000
  echo "$FENCE"
  echo
  echo "</details>"
  echo
  echo "## Fork commits, before and after"
  echo
  echo "$FENCE"
  git range-diff --no-color "$OLD_BASE..$SOURCE_SHA" "$NEW_BASE..$SYNC_SHA" | cap 25000
  echo "$FENCE"
  echo
  echo "## Fix rounds"
  echo
  ROUNDS=0
  for n in 1 2 3; do
    [ -f "$NOTES_DIR/round-$n.md" ] || continue
    ROUNDS=$((ROUNDS + 1))
    echo "### Round $n"
    echo
    cap 4000 < "$NOTES_DIR/round-$n.md"
    echo
  done
  [ "$ROUNDS" -gt 0 ] || { echo "None: the rebase was clean and the tests passed."; echo; }
  echo "## Tests"
  echo
  if [ "$TEST_RESULT" = pass ]; then
    echo "Passed on \`${SYNC_SHA:0:8}\`: cargo nextest, ms/tests, and rustfmt on fork-touched files."
  else
    echo "**Failed** on \`${SYNC_SHA:0:8}\` after the last fix round. This PR stays a draft until the failures are fixed by hand on \`ms/sync\`."
    echo
    echo 'To fix it by hand, push to `ms/sync` with each fix folded into the fork commit it belongs to (`git commit --fixup=<sha>`, then `git rebase -i --autosquash` onto the new base), or in one commit titled `ms: adapt to upstream master`. Any other commit fails the retest that the push starts.'
    echo
    echo "$FENCE"
    tail -n 60 "$TEST_LOG" | cap 6000
    echo "$FENCE"
  fi
} > "$BODY"

if [ -z "$PR" ]; then
  DRAFT=()
  [ "$TEST_RESULT" = pass ] || DRAFT=(--draft)
  gh pr create -R "$REPO" --base ms/sync-base --head ms/sync --title "$TITLE" --body-file "$BODY" --reviewer m4ttheweric ${DRAFT[@]+"${DRAFT[@]}"}
else
  gh pr edit "$PR" -R "$REPO" --title "$TITLE" --body-file "$BODY"
  if [ "$TEST_RESULT" = pass ]; then
    gh pr ready "$PR" -R "$REPO"
  else
    gh pr ready "$PR" -R "$REPO" --undo
  fi
fi
