#!/bin/bash
# ms/sync-check.sh guard refuses a sync whose fork commits or ms tooling differ
# from the source; fmt checks only the rust files the fork commits touch.
set -uo pipefail
SCRIPT="$(cd "$(dirname "$0")/../.." && pwd)/ms/sync-check.sh"
REPO="$(mktemp -d)"
trap 'rm -rf "$REPO"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; FAILS=$((FAILS + 1)); }
g() { git -C "$REPO" -c user.name=test -c user.email=test@example.com "$@"; }

g init -q -b main
mkdir -p "$REPO/.github/workflows"
printf 'a\n' > "$REPO/a.txt"; printf 'ci\n' > "$REPO/.github/workflows/ci.yml"; printf 'up\n' > "$REPO/.github/workflows/ms-upstream.yml"
mkdir -p "$REPO/.github/actions"; printf 'run\n' > "$REPO/.github/actions/run.sh"; chmod +x "$REPO/.github/actions/run.sh"
g add -A; g commit -qm "b0"; B0="$(g rev-parse HEAD)"
printf 'b\n' > "$REPO/b.txt"; printf 'ci upstream\n' > "$REPO/.github/workflows/ci.yml"; g add -A; g commit -qm "b1"; B1="$(g rev-parse HEAD)"

g switch -q -c source "$B0"
mkdir -p "$REPO/ms"; printf 'tool\n' > "$REPO/ms/tool.sh"; g add -A; g commit -qm "feat: tool"
printf 'a fork\n' > "$REPO/a.txt"; printf 'lint\n' > "$REPO/.github/actionlint.yaml"; g add -A; g commit -qm "feat: a"

sync_branch() { # sync_branch <name>: ms/sync-like branch on b1 with the source's two commits
  g switch -q -c "$1" "$B1"; g cherry-pick "$B0..source" >/dev/null
}
guard() { (cd "$REPO" && "$SCRIPT" guard "$B0" source "$B1" "$1"); }
expect() { # expect <label> <code> <branch> [stderr substring]
  local err code
  err="$(guard "$3" 2>&1 >/dev/null)"; code=$?
  if [ "$code" -eq "$2" ]; then ok "$1"; else bad "$1 (got $code: $err)"; fi
  if [ -n "${4:-}" ]; then case "$err" in *"$4"*) ok "$1: stderr names $4" ;; *) bad "$1: stderr names $4 (got: $err)" ;; esac; fi
}

sync_branch same
expect "the same two commits pass" 0 same

sync_branch adapt; printf 'adapt\n' > "$REPO/c.txt"; g add -A; g commit -qm "ms: adapt to upstream master"
expect "an adapt commit passes" 0 adapt

sync_branch extra; printf 'other\n' > "$REPO/c.txt"; g add -A; g commit -qm "fix: other"
expect "any other extra commit fails" 1 extra "fix: other"

g switch -q -c dropped "$B1"; g cherry-pick "$(g rev-parse source)" >/dev/null
expect "a dropped commit fails" 1 dropped

g switch -q -c swapped "$B1"; g cherry-pick source >/dev/null; g cherry-pick source~1 >/dev/null
expect "swapped commits fail" 1 swapped

sync_branch tool; printf 'tool edited\n' > "$REPO/ms/tool.sh"; g commit -q --amend -a --no-edit
expect "an ms/ edit fails" 1 tool "ms/tool.sh"

sync_branch msyml; printf 'edited\n' > "$REPO/.github/workflows/ms-upstream.yml"; g commit -q --amend -a --no-edit
expect "an ms-*.yml edit fails" 1 msyml ".github/workflows/ms-upstream.yml"

expect "upstream's own workflow changes and the fork's .github file pass" 0 same

sync_branch ciyml; printf 'edited\n' > "$REPO/.github/workflows/ci.yml"; g commit -q --amend -a --no-edit
expect "an edit to an upstream workflow fails" 1 ciyml ".github/workflows/ci.yml"

sync_branch quoted; printf 'on: push\n' > "$REPO/.github/workflows/q\"uote.yml"; g add -A; g commit -q --amend --no-edit
expect "a new workflow whose name git quotes fails" 1 quoted 'q"uote.yml'

sync_branch newyml; printf 'on: push\n' > "$REPO/.github/workflows/x.yml"; g add -A; g commit -q --amend --no-edit
expect "a new workflow fails" 1 newyml ".github/workflows/x.yml"

sync_branch lint; printf 'lint edited\n' > "$REPO/.github/actionlint.yaml"; g commit -q --amend -a --no-edit
expect "an edit to the fork's .github file fails" 1 lint ".github/actionlint.yaml"

sync_branch empty; g commit -q --allow-empty --allow-empty-message -m ""
expect "an extra empty-subject commit fails" 1 empty

sync_branch adaptempty; printf 'adapt\n' > "$REPO/c.txt"; g add -A; g commit -qm "ms: adapt to upstream master"; g commit -q --allow-empty --allow-empty-message -m ""
expect "an adapt commit plus an empty-subject commit fails" 1 adaptempty

ERR="$(cd "$REPO" && "$SCRIPT" guard nope1 nope2 nope3 nope4 2>&1 >/dev/null)"; CODE=$?
if [ "$CODE" -ne 0 ]; then ok "unknown refs fail"; else bad "unknown refs fail (got 0: $ERR)"; fi
ERR="$(cd "$REPO" && "$SCRIPT" guard "$B0" source "$B1" nope 2>&1 >/dev/null)"; CODE=$?
if [ "$CODE" -ne 0 ]; then ok "an unknown sync ref fails"; else bad "an unknown sync ref fails (got 0: $ERR)"; fi

# A head that is not on the new base leaves upstream's new commits out.
g switch -q -c stale "$B0"; g cherry-pick source~1 source >/dev/null
ERR="$(cd "$REPO" && "$SCRIPT" guard "$B0" source "$B1" stale 2>&1 >/dev/null)"; CODE=$?
if [ "$CODE" -ne 0 ] && [[ "$ERR" == *"does not descend"* ]]; then ok "a head not on the new base fails"; else bad "a head not on the new base fails (got $CODE: $ERR)"; fi

# A mode-only change to a .github file is a change.
sync_branch mode; chmod -x "$REPO/.github/actions/run.sh"; g commit -q --amend -a --no-edit
ERR="$(cd "$REPO" && "$SCRIPT" guard "$B0" source "$B1" mode 2>&1 >/dev/null)"; CODE=$?
if [ "$CODE" -eq 1 ] && [[ "$ERR" == *".github/actions/run.sh"* ]]; then ok "a mode-only .github change fails"; else bad "a mode-only .github change fails (got $CODE: $ERR)"; fi

g switch -q same
OUT="$(cd "$REPO" && "$SCRIPT" fmt "$B1" 2>&1)"; CODE=$?
if [ "$CODE" -eq 0 ] && [ "$OUT" = "no fork-touched rust files" ]; then ok "fmt with no rust files passes"; else bad "fmt with no rust files passes (got $CODE: $OUT)"; fi

if command -v rustfmt >/dev/null 2>&1; then
  g switch -q -c rust same
  printf '[package]\nname = "t"\nversion = "0.1.0"\nedition = "2021"\n' > "$REPO/Cargo.toml"
  mkdir -p "$REPO/src"; printf 'mod up;\nfn main() {}\n' > "$REPO/src/main.rs"; printf 'fn  untouched( ) {}\n' > "$REPO/src/up.rs"
  g add -A; g commit -qm "upstream rust"; RB="$(g rev-parse HEAD)"
  printf 'mod up;\nfn main() { }\n' > "$REPO/src/main.rs"; printf 'fn  fork( ) {}\n' > "$REPO/src/fork.rs"; g add -A; g commit -qm "fork rust"
  (cd "$REPO" && "$SCRIPT" fmt "$RB" >/dev/null 2>&1); CODE=$?
  if [ "$CODE" -eq 1 ]; then ok "fmt fails on a badly formatted fork file"; else bad "fmt fails on a badly formatted fork file"; fi
  printf 'mod up;\nfn main() {}\n' > "$REPO/src/main.rs"; printf 'fn fork() {}\n' > "$REPO/src/fork.rs"; g commit -qam "fork rust formatted"
  OUT="$(cd "$REPO" && "$SCRIPT" fmt "$RB" 2>&1)"; CODE=$?
  if [ "$CODE" -eq 0 ]; then ok "fmt ignores upstream's unformatted files"; else bad "fmt ignores upstream's unformatted files (got $CODE: $OUT)"; fi
  printf 'fn  accent( ) {}\n' > "$REPO/src/caf"$'\xc3\xa9'".rs"; g add -A; g commit -qm "fork rust, non-ascii name"
  (cd "$REPO" && "$SCRIPT" fmt "$RB" >/dev/null 2>&1); CODE=$?
  if [ "$CODE" -eq 1 ]; then ok "fmt checks a file with a non-ascii name"; else bad "fmt checks a file with a non-ascii name (got $CODE)"; fi
  git -C "$REPO" rm -q "src/caf"$'\xc3\xa9'".rs"; printf 'fn  quote( ) {}\n' > "$REPO/src/q\"uote.rs"; g add -A; g commit -qm "fork rust, quoted name"
  (cd "$REPO" && "$SCRIPT" fmt "$RB" >/dev/null 2>&1); CODE=$?
  if [ "$CODE" -eq 1 ]; then ok "fmt checks a file whose name git quotes"; else bad "fmt checks a file whose name git quotes (got $CODE)"; fi
else
  echo "skip fmt rustfmt cases: no rustfmt"
fi

[ "$FAILS" -eq 0 ] || { echo "sync-check.sh: $FAILS check(s) failed" >&2; exit 1; }
echo "PASS: sync-check"
