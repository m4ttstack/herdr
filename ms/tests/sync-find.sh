#!/bin/bash
# ms/sync-find.sh decides whether upstream master moved past the fork's base,
# and whether an open sync PR may be refreshed.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ms/sync-find.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; FAILS=$((FAILS + 1)); }
W="$TMP/work"
g() { git -C "$W" -c user.name=test -c user.email=test@example.com "$@"; }
BOT='41898283+github-actions[bot]@users.noreply.github.com'

git init -q --bare "$TMP/fork.git"; git init -q --bare "$TMP/upstream.git"
git init -q -b master "$W"
printf '[package]\nname = "herdr"\nversion = "1.0.0"\n' > "$W/Cargo.toml"; printf 'a\n' > "$W/a.txt"
g add -A; g commit -qm "u0"; U0="$(g rev-parse HEAD)"
g push -q "$TMP/upstream.git" master
g switch -q -c mattstack/1.0.0
printf 'fork\n' > "$W/f1.txt"; g add -A; g commit -qm "fork: one"
printf 'fork\n' > "$W/f2.txt"; g add -A; g commit -qm "fork: two"
g push -q "$TMP/fork.git" mattstack/1.0.0

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/bin/bash
case "$*" in "pr list"*) ;; *) echo "fake gh: unexpected $*" >&2; exit 1 ;; esac
jqx=""; while [ $# -gt 0 ]; do [ "$1" = --jq ] && jqx="$2"; shift; done
json="${FAKE_PRS:-[]}"; [ -z "${FAKE_PR:-}" ] || json="[{\"number\":$FAKE_PR,\"isCrossRepository\":false}]"
printf '%s' "$json" | jq -r "$jqx"
GH
chmod +x "$TMP/bin/gh"

run() { # run: sets OUT, ERR, CODE
  ERR="$TMP/err"
  OUT="$(REPO_URL="file://$TMP/fork.git" UPSTREAM_URL="file://$TMP/upstream.git" REPO=m4ttstack/herdr PATH="$TMP/bin:$PATH" "$SCRIPT" 2>"$ERR")"; CODE=$?
  ERR="$(cat "$ERR")"
}
val() { printf '%s\n' "$OUT" | sed -n "s/^$1=//p"; }
expect() { # expect <label> <key> <value>
  if [ "$(val "$2")" = "$3" ]; then ok "$1: $2=$3"; else bad "$1: $2=$3 (got $2=$(val "$2"), exit $CODE, stderr: $ERR)"; fi
}

run
expect "upstream unmoved" action none

g switch -q master; printf 'b\n' > "$W/b.txt"; g add -A; g commit -qm "u1"; U1="$(g rev-parse HEAD)"; g push -q "$TMP/upstream.git" master
run
expect "upstream moved" action sync
expect "upstream moved" old_base "$U0"
expect "upstream moved" new_base "$U1"
expect "upstream moved" source mattstack/1.0.0
expect "upstream moved" source_sha "$(g rev-parse mattstack/1.0.0)"
expect "upstream moved" old_version 1.0.0
expect "upstream moved" new_version 1.0.0
expect "upstream moved" target mattstack/1.0.0
expect "upstream moved" pr ""
expect "no ms/sync yet" sync_head ""

printf '[package]\nname = "herdr"\nversion = "1.1.0"\n' > "$W/Cargo.toml"; g commit -qam "release: v1.1.0"; U2="$(g rev-parse HEAD)"; g push -q "$TMP/upstream.git" master
run
expect "a version bump" new_version 1.1.0
expect "a version bump" target mattstack/1.1.0

g switch -q -c ms/sync "$U2"
git -C "$W" -c user.name=test -c user.email=test@example.com -c "committer.email=$BOT" cherry-pick "$U0..mattstack/1.0.0" >/dev/null
g push -q "$TMP/fork.git" ms/sync
FAKE_PR=7 run
expect "an open bot-only PR" action sync
expect "an open bot-only PR" pr 7

printf 'hand\n' > "$W/h.txt"; g add -A; git -C "$W" -c user.name=matt -c user.email=matt@example.com commit -qm "fix: by hand"
g push -q "$TMP/fork.git" ms/sync
FAKE_PR=7 run
expect "an open PR with a hand commit" action skip
expect "an open PR with a hand commit" pr 7

# An open PR whose ms/sync shares no history with upstream is left alone.
g switch -q --orphan stray; printf 'stray\n' > "$W/s.txt"; g add -A
git -C "$W" -c user.name=test -c user.email=test@example.com -c "committer.email=$BOT" commit -qm "stray"
g push -q -f "$TMP/fork.git" stray:ms/sync
FAKE_PR=7 run
expect "an open PR on an unrelated ms/sync" action skip

# A version upstream's Cargo.toml should never hold stops the run.
g switch -q master
printf '[package]\nname = "herdr"\nversion = "1.2.0$(touch pwned)"\n' > "$W/Cargo.toml"; g commit -qam "odd version"; g push -q "$TMP/upstream.git" master
run
if [ "$CODE" -ne 0 ] && [ -z "$(val action)" ]; then ok "an odd upstream version stops the run"; else bad "an odd upstream version stops the run (exit $CODE, out: $OUT)"; fi
case "$ERR" in *"::error::"*) ok "an odd upstream version reports ::error::" ;; *) bad "an odd upstream version reports ::error:: (got: $ERR)" ;; esac
printf '[package]\nname = "herdr"\nversion = "1.2.0"\n' > "$W/Cargo.toml"; g commit -qam "release: v1.2.0"; g push -q "$TMP/upstream.git" master

# SOURCE_OVERRIDE picks the source branch, and sync_head is ms/sync's head.
g switch -q -c chaintest/conflict mattstack/1.0.0; printf 'chain\n' > "$W/c.txt"; g add -A; g commit -qm "fork: chain"
g push -q "$TMP/fork.git" chaintest/conflict
OUT="$(SOURCE_OVERRIDE=chaintest/conflict REPO_URL="file://$TMP/fork.git" UPSTREAM_URL="file://$TMP/upstream.git" REPO=m4ttstack/herdr PATH="$TMP/bin:$PATH" "$SCRIPT" 2>"$TMP/err")"; CODE=$?; ERR="$(cat "$TMP/err")"
expect "SOURCE_OVERRIDE" source chaintest/conflict
expect "SOURCE_OVERRIDE" source_sha "$(g rev-parse chaintest/conflict)"
expect "SOURCE_OVERRIDE" sync_head "$(git -C "$TMP/fork.git" rev-parse ms/sync)"
OUT="$(SOURCE_OVERRIDE=nope REPO_URL="file://$TMP/fork.git" UPSTREAM_URL="file://$TMP/upstream.git" REPO=m4ttstack/herdr PATH="$TMP/bin:$PATH" "$SCRIPT" 2>"$TMP/err")"; CODE=$?; ERR="$(cat "$TMP/err")"
if [ "$CODE" -ne 0 ] && [ -z "$(val action)" ]; then ok "an unknown SOURCE_OVERRIDE stops the run"; else bad "an unknown SOURCE_OVERRIDE stops the run (exit $CODE, out: $OUT)"; fi

# A PR from someone else's fork whose branch is also named ms/sync is not ours.
FAKE_PRS='[{"number":9,"isCrossRepository":true}]' run
expect "a fork PR named ms/sync" pr ""
FAKE_PRS='[{"number":9,"isCrossRepository":true},{"number":7,"isCrossRepository":false}]' run
expect "a fork PR beside ours" pr 7

# A source with a merge commit cannot be replayed commit by commit.
g switch -q -c side mattstack/1.0.0; printf 'm\n' > "$W/m.txt"; g add -A; g commit -qm "side work"
g switch -q -c mattstack/1.1.5 mattstack/1.0.0; g merge -q --no-ff -m "merge side" side
g push -q "$TMP/fork.git" mattstack/1.1.5
run
if [ "$CODE" -ne 0 ] && [[ "$ERR" == *"merge commit"* ]]; then ok "a source with a merge commit stops the run"; else bad "a source with a merge commit stops the run (exit $CODE: $ERR $OUT)"; fi
git -C "$TMP/fork.git" branch -q -D mattstack/1.1.5

# The newest mattstack/* sits on a side line far from upstream master.
g switch -q -c mattstack/1.2.0 "$U0"
for i in $(seq 1 16); do printf '%s\n' "$i" > "$W/side.txt"; g add -A; g commit -qm "side $i"; done
g push -q "$TMP/fork.git" mattstack/1.2.0
run
if [ "$CODE" -ne 0 ]; then ok "a side-line source exits non-zero"; else bad "a side-line source exits non-zero"; fi
case "$OUT$ERR" in *"::error::"*) ok "a side-line source reports ::error::" ;; *) bad "a side-line source reports ::error:: (got: $OUT $ERR)" ;; esac
if [ -z "$(val action)" ]; then ok "a side-line source prints no action"; else bad "a side-line source prints no action"; fi

[ "$FAILS" -eq 0 ] || { echo "sync-find.sh: $FAILS check(s) failed" >&2; exit 1; }
echo "PASS: sync-find"
