#!/bin/bash
# ms/land-check.sh lets an approved sync land only when an admin approved the
# tested head of a ready PR and the source branch has not moved.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ms/land-check.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; FAILS=$((FAILS + 1)); }

HEAD_SHA="$(printf 'h%.0s' {1..40} | tr h a)"
OLD_HEAD="$(printf 'b%.0s' {1..40})"
SRC_SHA="$(printf 'c%.0s' {1..40})"
NEW_BASE="$(printf 'd%.0s' {1..40})"
mkdir -p "$TMP/bin" "$TMP/gh"
# The fake gh answers from canned JSON in $TMP/gh and applies --jq with jq.
cat > "$TMP/bin/gh" <<'GH'
#!/bin/bash
jqx=""; args=()
while [ $# -gt 0 ]; do
  case "$1" in --jq) jqx="$2"; shift 2 ;; -R) shift 2 ;; --json) shift 2 ;; *) args+=("$1"); shift ;; esac
done
key="${args[*]}"
case "$key" in
  "pr view 7") f=pr ;;
  "api repos/m4ttstack/herdr/pulls/7/reviews?per_page=100") f=reviews ;;
  "api repos/m4ttstack/herdr/collaborators/"*"/permission") f=perm ;;
  "api repos/m4ttstack/herdr/git/ref/heads/"*) f=ref ;;
  "api repos/m4ttstack/herdr/actions/artifacts?name=tested-"*) f="artifacts-${key##*tested-}" ;;
  "api repos/m4ttstack/herdr/actions/runs/"*) f="run-${key##*/}" ;;
  "api repos/m4ttstack/herdr/contents/Cargo.toml?ref="*) f=cargo ;;
  *) echo "fake gh: unexpected: $key" >&2; exit 1 ;;
esac
[ -f "$GH_DIR/$f.json" ] || { echo "fake gh: HTTP 404 ($f)" >&2; exit 1; }
if [ -n "$jqx" ]; then jq -r "$jqx" "$GH_DIR/$f.json"; else cat "$GH_DIR/$f.json"; fi
GH
chmod +x "$TMP/bin/gh"

fixture() { # fixture [target]: a PR that may land
  local target="${1:-mattstack/1.0.0}"
  rm -f "$TMP/gh/"*.json
  jq -n --arg body "<!-- ms-sync source=mattstack/1.0.0 source_sha=$SRC_SHA new_base=$NEW_BASE target=$target head=$HEAD_SHA -->
body text" --arg head "$HEAD_SHA" \
    '{state:"OPEN", isDraft:false, isCrossRepository:false, headRefName:"ms/sync", baseRefName:"ms/sync-base", headRefOid:$head, body:$body}' > "$TMP/gh/pr.json"
  jq -n --arg old "$OLD_HEAD" --arg head "$HEAD_SHA" \
    '[{state:"APPROVED", commit_id:$old, user:{login:"m4ttheweric"}}, {state:"COMMENTED", commit_id:$head, user:{login:"coderabbitai[bot]"}}, {state:"APPROVED", commit_id:$head, user:{login:"m4ttheweric"}}]' > "$TMP/gh/reviews.json"
  echo '{"permission":"admin"}' > "$TMP/gh/perm.json"
  jq -n --arg s "$SRC_SHA" '{object:{sha:$s}}' > "$TMP/gh/ref.json"
  jq -n '{artifacts:[{expired:false, workflow_run:{id:42, head_branch:"mattstack/1.0.0"}}]}' > "$TMP/gh/artifacts-$HEAD_SHA.json"
  echo '{"conclusion":"success","path":".github/workflows/ms-upstream.yml"}' > "$TMP/gh/run-42.json"
  cargo_at "${target#mattstack/}"
}
cargo_at() { # cargo_at <version>: the head's Cargo.toml
  jq -n --arg c "$(printf '[package]\nname = "herdr"\nversion = "%s"\n' "$1" | base64)" '{content:$c, encoding:"base64"}' > "$TMP/gh/cargo.json"
}
edit() { # edit <file> <jq filter>
  jq "$2" "$TMP/gh/$1.json" > "$TMP/gh/$1.tmp" && mv "$TMP/gh/$1.tmp" "$TMP/gh/$1.json"
}
run() {
  OUT="$(GH_DIR="$TMP/gh" PATH="$TMP/bin:$PATH" REPO=m4ttstack/herdr DEFAULT_BRANCH=mattstack/1.0.0 "$SCRIPT" 7 2>"$TMP/err")"; CODE=$?
  ERR="$(cat "$TMP/err")"
}
val() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p"; }
refuses() { # refuses <label>
  run
  if [ "$CODE" -ne 0 ] && printf '%s%s' "$OUT" "$ERR" | grep -q '::error::'; then ok "refuses: $1 -- ${ERR##*may not land: }"; else bad "refuses: $1 (exit $CODE, out: $OUT, err: $ERR)"; fi
}

fixture; run
if [ "$CODE" -eq 0 ]; then ok "a good sync may land"; else bad "a good sync may land (exit $CODE: $ERR)"; fi
for kv in source=mattstack/1.0.0 source_sha="$SRC_SHA" target=mattstack/1.0.0 head="$HEAD_SHA" create=no; do
  if [ "$(val "${kv%%=*}")" = "${kv#*=}" ]; then ok "prints $kv"; else bad "prints $kv (got: $OUT)"; fi
done

fixture mattstack/1.1.0; run
if [ "$CODE" -eq 0 ] && [ "$(val create)" = yes ] && [ "$(val target)" = mattstack/1.1.0 ]; then ok "a version bump creates the new branch"; else bad "a version bump creates the new branch (exit $CODE, out: $OUT, err: $ERR)"; fi

fixture; edit pr '.isDraft=true'; refuses "a draft PR"
fixture; edit pr '.state="CLOSED"'; refuses "a closed PR"
fixture; edit pr '.headRefName="feature"'; refuses "a head other than ms/sync"
fixture; edit pr '.isCrossRepository=true'; refuses "a head branch from another repo"
fixture; edit pr '.baseRefName="mattstack/1.0.0"'; refuses "a base other than ms/sync-base"
# Matt hand-fixes a draft: the head moves past the one the marker records, and
# lands once an admin approves that head and a default-branch run tested it.
fixture; edit pr ".body |= sub(\"head=$HEAD_SHA\"; \"head=$OLD_HEAD\")"; run
if [ "$CODE" -eq 0 ] && [ "$(val head)" = "$HEAD_SHA" ]; then ok "a hand-fixed head lands as the PR head"; else bad "a hand-fixed head lands as the PR head (exit $CODE, out: $OUT, err: $ERR)"; fi
fixture; edit pr '.body="no marker here"'; refuses "a body without the marker"
fixture; edit reviews "del(.[2])"; refuses "an approval of an older head"
fixture; edit reviews '[]'; refuses "no approval"
fixture; edit reviews ". + [{state:\"CHANGES_REQUESTED\", commit_id:\"$HEAD_SHA\", user:{login:\"m4ttheweric\"}}]"; refuses "an admin who approved, then asked for changes"
fixture; edit reviews ". + [{state:\"COMMENTED\", commit_id:\"$HEAD_SHA\", user:{login:\"m4ttheweric\"}}]"; run
if [ "$CODE" -eq 0 ]; then ok "a comment after an approval does not withdraw it"; else bad "a comment after an approval does not withdraw it ($ERR)"; fi
fixture; cargo_at 1.1.0; refuses "a marker target that is not the head's version"
fixture; echo '{"permission":"write"}' > "$TMP/gh/perm.json"; refuses "an approver without admin"
fixture; edit ref ".object.sha=\"$OLD_HEAD\""; refuses "a source branch that moved"
fixture; rm "$TMP/gh/artifacts-$HEAD_SHA.json"; refuses "no tested artifact"
fixture; edit "artifacts-$HEAD_SHA" '.artifacts=[]'; refuses "an empty artifact list"
fixture; edit "artifacts-$HEAD_SHA" '.artifacts[0].workflow_run.head_branch="ms/sync"'; refuses "an artifact from a run on ms/sync"
fixture; edit run-42 '.conclusion="failure"'; refuses "an artifact from a failed run"
fixture; edit run-42 '.path=".github/workflows/ci.yml"'; refuses "an artifact from another workflow"
fixture; edit "artifacts-$HEAD_SHA" '.artifacts[0].expired=true'; refuses "an expired artifact"

[ "$FAILS" -eq 0 ] || { echo "land-check.sh: $FAILS check(s) failed" >&2; exit 1; }
echo "PASS: land-check"
