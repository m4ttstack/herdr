#!/bin/bash
# ms/sync-pr.sh writes the sync PR body and opens or refreshes the PR.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ms/sync-pr.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; FAILS=$((FAILS + 1)); }
R="$TMP/repo"
g() { git -C "$R" -c user.name=test -c user.email=test@example.com "$@"; }

git init -q -b master "$R"
printf 'a\n' > "$R/a.txt"; g add -A; g commit -qm "u0"; OLD_BASE="$(g rev-parse HEAD)"
printf 'b\n' > "$R/b.txt"; g add -A; g commit -qm "fix: upstream thing"; NEW_BASE="$(g rev-parse HEAD)"
g switch -q -c source "$OLD_BASE"; printf 'f\n' > "$R/f.txt"; g add -A; g commit -qm "feat: fork"; SOURCE_SHA="$(g rev-parse HEAD)"
g switch -q -c sync "$NEW_BASE"; g cherry-pick source >/dev/null; SYNC_SHA="$(g rev-parse HEAD)"

mkdir -p "$TMP/bin" "$TMP/notes"
cat > "$TMP/bin/gh" <<'GH'
#!/bin/bash
echo "$*" >> "$GH_LOG"
while [ $# -gt 0 ]; do
  if [ "$1" = "--body-file" ]; then cp "$2" "$GH_BODY"; fi
  shift
done
GH
chmod +x "$TMP/bin/gh"
printf 'line one\nthe last test line\n' > "$TMP/test.log"

run() { # run [VAR=value ...]: runs the script with the fixture env plus overrides
  : > "$TMP/gh.log"; rm -f "$TMP/body.md"
  (cd "$R" && env GH_LOG="$TMP/gh.log" GH_BODY="$TMP/body.md" PATH="$TMP/bin:$PATH" REPO=m4ttstack/herdr \
    SOURCE=mattstack/1.0.0 SOURCE_SHA="$SOURCE_SHA" OLD_BASE="$OLD_BASE" NEW_BASE="$NEW_BASE" \
    OLD_VERSION=1.0.0 NEW_VERSION=1.0.0 TARGET=mattstack/1.0.0 PR= SYNC_SHA="$SYNC_SHA" \
    NOTES_DIR="$TMP/notes" TEST_RESULT=pass TEST_LOG="$TMP/test.log" "$@" "$SCRIPT" >/dev/null 2>"$TMP/err")
  CODE=$?
}
has() { grep -qF -- "$2" "$1"; }
check() { # check <label> <file> <text> [absent]
  if [ -z "${4:-}" ]; then
    if has "$2" "$3"; then ok "$1"; else bad "$1 (no \"$3\" in $(basename "$2"); exit $CODE: $(cat "$TMP/err"))"; fi
  else
    if ! has "$2" "$3"; then ok "$1"; else bad "$1 (\"$3\" present)"; fi
  fi
}

run
check "new PR: creates" "$TMP/gh.log" "pr create"
check "new PR: base is ms/sync-base" "$TMP/gh.log" "--base ms/sync-base"
check "new PR: head is ms/sync" "$TMP/gh.log" "--head ms/sync"
check "new PR: asks Matt to review" "$TMP/gh.log" "--reviewer m4ttheweric"
check "new PR on pass: not a draft" "$TMP/gh.log" "--draft" absent
check "new PR: title" "$TMP/gh.log" "sync: upstream master ${NEW_BASE:0:8}"
MARKER="<!-- ms-sync source=mattstack/1.0.0 source_sha=$SOURCE_SHA new_base=$NEW_BASE target=mattstack/1.0.0 head=$SYNC_SHA -->"
if [ "$(head -1 "$TMP/body.md" 2>/dev/null)" = "$MARKER" ]; then ok "the body starts with the marker"; else bad "the body starts with the marker (got: $(head -1 "$TMP/body.md" 2>&1))"; fi
check "the body lists upstream's commits" "$TMP/body.md" "fix: upstream thing"
check "the body holds the range-diff" "$TMP/body.md" "feat: fork"
check "no version line without a bump" "$TMP/body.md" "Lands on a new branch" absent
check "the body names the branch it lands on" "$TMP/body.md" 'lands it on `mattstack/1.0.0`'

run TEST_RESULT=fail
check "new PR on fail: a draft" "$TMP/gh.log" "--draft"
check "new PR on fail: the body has the test log's tail" "$TMP/body.md" "the last test line"
check "new PR on fail: the body says how to shape a hand fix" "$TMP/body.md" "git commit --fixup"

run PR=7
check "existing PR: edits it" "$TMP/gh.log" "pr edit 7"
check "existing PR on pass: marks it ready" "$TMP/gh.log" "pr ready 7"
check "existing PR on pass: not undone" "$TMP/gh.log" "--undo" absent
check "existing PR: no new PR" "$TMP/gh.log" "pr create" absent

run PR=7 TEST_RESULT=fail
check "existing PR on fail: back to draft" "$TMP/gh.log" "--undo"

run NEW_VERSION=1.1.0 TARGET=mattstack/1.1.0
check "a version bump names the new branch" "$TMP/body.md" "Lands on a new branch mattstack/1.1.0"

printf -- '- resolved y.txt: kept the fork line\n' > "$TMP/notes/round-1.md"
run
check "round notes are in the body" "$TMP/body.md" "resolved y.txt: kept the fork line"

# GitHub refuses a body over 65536 characters, so long sections are cut.
head -c 200000 /dev/zero | tr '\0' 'n' | fold -w 100 > "$TMP/notes/round-2.md"
awk 'BEGIN { for (i = 0; i < 3000; i++) printf "%0100d\n", i }' > "$TMP/test.log"
run TEST_RESULT=fail
SIZE="$(wc -c < "$TMP/body.md" | tr -d ' ')"
if [ "$SIZE" -le 65000 ]; then ok "a huge body is cut under GitHub's limit ($SIZE)"; else bad "a huge body is cut under GitHub's limit (got $SIZE)"; fi
check "a cut section says so" "$TMP/body.md" "cut to fit"

[ "$FAILS" -eq 0 ] || { echo "sync-pr.sh: $FAILS check(s) failed" >&2; exit 1; }
echo "PASS: sync-pr"
