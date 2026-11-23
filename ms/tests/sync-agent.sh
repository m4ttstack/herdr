#!/bin/bash
# ms/sync-agent.sh runs the fix agent with file tools only and does every git
# step itself: finishing a stopped rebase, or folding the agent's edits into
# the fork commits its .ms-fixups manifest names.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/ms/sync-agent.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILS=0
ok() { echo "ok   $1"; }
bad() { echo "FAIL $1" >&2; FAILS=$((FAILS + 1)); }
BOT='41898283+github-actions[bot]@users.noreply.github.com'

# The fake claude records its argv and prompt, then runs the test's step script
# in the repo, standing in for the agent's file edits.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/claude" <<'FAKE'
#!/bin/bash
n=$(( $(cat "$FAKE_DIR/calls" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$FAKE_DIR/calls"
printf '%s\n' "$@" > "$FAKE_DIR/argv"
echo "${CLAUDE_CODE_OAUTH_TOKEN:-none}" > "$FAKE_DIR/claude-token"
cat > "$FAKE_DIR/prompt-$n"
env -u CLAUDE_CODE_OAUTH_TOKEN bash "$FAKE_STEP"
FAKE
chmod +x "$TMP/bin/claude"
REAL_GIT="$(command -v git)"
mkdir -p "$TMP/gitbin"
cat > "$TMP/gitbin/git" <<GIT
#!/bin/bash
[ -z "\${CLAUDE_CODE_OAUTH_TOKEN:-}\${MS_CLAUDE_TOKEN:-}" ] || echo "git saw the token: \$*" >> "$TMP/git-token"
exec "$REAL_GIT" "\$@"
GIT
chmod +x "$TMP/gitbin/git"
printf '# rules\n' > "$TMP/prompt.md"

fixture() { # fixture <dir>: upstream u0->u1, source with fork commits on u0
  R="$1"; rm -rf "$R"; git init -q -b master "$R"
  g() { git -C "$R" -c user.name=test -c user.email=test@example.com "$@"; }
  printf 'version = "1.0.0"\n' > "$R/Cargo.toml"
  printf 'x\n' > "$R/x.txt"; printf 'y\n' > "$R/y.txt"; printf 'z\n' > "$R/z.txt"
  g add -A; g commit -qm u0; U0="$(g rev-parse HEAD)"
  g switch -q -c source
  printf 'y fork\n' > "$R/y.txt"; g commit -qam "fork: y"
  printf 'z fork\n' > "$R/z.txt"; g commit -qam "fork: z"
  SOURCE_SHA="$(g rev-parse HEAD)"
  g switch -q master
}
rebase_to() { # rebase_to <upstream edits>: commits them on master as u1, rebases source onto it; RC
  bash -c "$1"
  g commit -qam u1; U1="$(g rev-parse HEAD)"
  g switch -q source
  (cd "$R" && GIT_AUTHOR_NAME=bot GIT_AUTHOR_EMAIL="$BOT" GIT_COMMITTER_NAME=bot GIT_COMMITTER_EMAIL="$BOT" \
    "$ROOT/ms/rebase-onto.sh" --branch ms/sync --keep-stopped "$U1" >/dev/null 2>"$TMP/rebase.err")
  RC=$?
}
run() { # run <mode> <step script>: CODE, ERR
  rm -f "$TMP/calls"; printf '%s\n' "$2" > "$TMP/step.sh"
  ERR="$(cd "$R" && env GIT_EDITOR=true GIT_SEQUENCE_EDITOR=true GIT_AUTHOR_NAME=bot GIT_AUTHOR_EMAIL="$BOT" \
    GIT_COMMITTER_NAME=bot GIT_COMMITTER_EMAIL="$BOT" FAKE_DIR="$TMP" FAKE_STEP="$TMP/step.sh" CLAUDE="$TMP/bin/claude" \
    PROMPT="$TMP/prompt.md" ERRORS="$TMP/errors.txt" OLD_BASE="$U0" NEW_BASE="$U1" SOURCE_SHA="$SOURCE_SHA" \
    MS_CLAUDE_TOKEN=sekrit PATH="$TMP/gitbin:$PATH" "$SCRIPT" "$1" 2>&1 >/dev/null)"; CODE=$?
}
subjects() { git -C "$R" log --reverse --format=%s "$U1..ms/sync" | paste -sd '|' -; }
resolve_all='for f in $(git diff --name-only --diff-filter=U); do echo "resolved $f" > "$f"; done; echo "- resolved conflicts" >> .ms-notes.md'

# One conflict: the agent resolves it and the script finishes the rebase.
fixture "$TMP/one"
rebase_to "printf 'y up\n' > '$R/y.txt'"; [ "$RC" = 3 ] || bad "fixture: the rebase stops on a conflict (got $RC: $(cat "$TMP/rebase.err"))"
run conflict "$resolve_all"
if [ "$CODE" -eq 0 ]; then ok "conflict: exits 0"; else bad "conflict: exits 0 (got $CODE: $ERR)"; fi
if [ ! -d "$R/.git/rebase-merge" ] && [ "$(git -C "$R" symbolic-ref --short HEAD)" = ms/sync ]; then ok "conflict: the rebase is finished on ms/sync"; else bad "conflict: the rebase is finished on ms/sync"; fi
if [ "$(subjects)" = "fork: y|fork: z" ]; then ok "conflict: the fork commits are kept"; else bad "conflict: the fork commits are kept (got $(subjects))"; fi
if [ "$(git -C "$R" show ms/sync:y.txt)" = "resolved y.txt" ]; then ok "conflict: the resolution is in the commit"; else bad "conflict: the resolution is in the commit"; fi
if [ -z "$(git -C "$R" status --porcelain --untracked-files=no)" ] && ! git -C "$R" ls-files --error-unmatch .ms-notes.md >/dev/null 2>&1; then ok "conflict: a clean tree, notes not committed"; else bad "conflict: a clean tree, notes not committed"; fi
for a in -p "--permission-mode" default "--setting-sources" user "--strict-mcp-config"; do
  grep -qxF -- "$a" "$TMP/argv" || bad "conflict: claude gets $a"
done
grep -q -- 'Read(//proc/\*\*)' "$TMP/argv" && grep -q 'Bash' "$TMP/argv" && ok "conflict: claude is denied Bash and /proc" || bad "conflict: claude is denied Bash and /proc"
if grep -A1 -- '--allowedTools' "$TMP/argv" | tail -1 | grep -qE 'Bash|WebFetch'; then bad "conflict: no shell or network in the allowed tools"; else ok "conflict: no shell or network in the allowed tools"; fi
[ "$(cat "$TMP/claude-token")" = sekrit ] && ok "conflict: claude gets the token" || bad "conflict: claude gets the token"
[ ! -s "$TMP/git-token" ] && ok "conflict: no git process sees the token" || bad "conflict: no git process sees the token ($(head -2 "$TMP/git-token"))"
for a in 'Read(./**)' 'Skill'; do grep -qF -- "$a" "$TMP/argv" || bad "conflict: claude args name $a"; done
if grep -A1 -- '--allowedTools' "$TMP/argv" | tail -1 | tr ',' '\n' | grep -qxE 'Read|Glob|Grep'; then bad "conflict: reads are scoped to the repo"; else ok "conflict: reads are scoped to the repo"; fi
grep -q 'y.txt' "$TMP/prompt-1" && ok "conflict: the prompt names the conflicted file" || bad "conflict: the prompt names the conflicted file"
[ -f "$R/.ms-context/fork-patches.diff" ] && [ -f "$R/.ms-context/upstream.diff" ] && ok "conflict: the agent gets the fork patches and the upstream diff" || bad "conflict: the agent gets the fork patches and the upstream diff"

# Two stops: the agent runs once per stop.
fixture "$TMP/two"
rebase_to "printf 'y up\n' > '$R/y.txt'; printf 'z up\n' > '$R/z.txt'"; [ "$RC" = 3 ] || bad "fixture: two conflicts"
run conflict "$resolve_all"
if [ "$CODE" -eq 0 ] && [ "$(cat "$TMP/calls")" = 2 ] && [ "$(subjects)" = "fork: y|fork: z" ]; then ok "two stops: the agent runs twice and the rebase finishes"; else bad "two stops (got $CODE, calls $(cat "$TMP/calls" 2>/dev/null): $ERR)"; fi

# Conflict markers left behind fail.
fixture "$TMP/markers"
rebase_to "printf 'y up\n' > '$R/y.txt'"
run conflict 'echo notes > .ms-notes.md'
if [ "$CODE" -ne 0 ]; then ok "markers left: fails -- ${ERR##*sync-agent.sh: }"; else bad "markers left: fails"; fi

# Failure mode: an edit folds into the fork commit the manifest names.
fixture "$TMP/fail"
rebase_to "printf 'x up\n' > '$R/x.txt'"; [ "$RC" = 0 ] || bad "fixture: a clean rebase"
Z="$(git -C "$R" log --format=%H --grep='^fork: z$' ms/sync)"
printf 'error: z is wrong\n' > "$TMP/errors.txt"
run failure "printf 'z fixed\n' > z.txt; echo '${Z:0:10} z.txt' > .ms-fixups; echo '- fixed z' > .ms-notes.md"
if [ "$CODE" -eq 0 ]; then ok "failure: exits 0"; else bad "failure: exits 0 (got $CODE: $ERR)"; fi
if [ "$(subjects)" = "fork: y|fork: z" ] && [ "$(git -C "$R" show ms/sync:z.txt)" = "z fixed" ]; then ok "failure: the fix folds into fork: z"; else bad "failure: the fix folds into fork: z (got $(subjects))"; fi
if [ "$(git -C "$R" log -1 --format=%ce ms/sync)" = "$BOT" ]; then ok "failure: committed as the bot"; else bad "failure: committed as the bot"; fi
grep -q 'z is wrong' "$TMP/prompt-1" && ok "failure: the prompt carries the errors" || bad "failure: the prompt carries the errors"
[ -z "$(git -C "$R" status --porcelain --untracked-files=no)" ] && ok "failure: a clean tree" || bad "failure: a clean tree"

# A manifest whose last line has no newline still counts.
Z="$(git -C "$R" log --format=%H --grep='^fork: z$' ms/sync)"
run failure "printf 'z again\n' > z.txt; printf '%s z.txt' '${Z:0:10}' > .ms-fixups"
if [ "$CODE" -eq 0 ] && [ "$(git -C "$R" show ms/sync:z.txt)" = "z again" ]; then ok "a manifest without a trailing newline"; else bad "a manifest without a trailing newline (got $CODE: $ERR)"; fi

# A new file nothing in the fork owns goes into the one adapt commit.
run failure "printf 'new\n' > n.txt; echo 'adapt n.txt' > .ms-fixups"
if [ "$CODE" -eq 0 ] && [ "$(subjects)" = "fork: y|fork: z|ms: adapt to upstream master" ]; then ok "adapt: one trailing adapt commit"; else bad "adapt: one trailing adapt commit (got $CODE $(subjects): $ERR)"; fi
run failure "printf 'new 2\n' > n.txt; echo 'adapt n.txt' > .ms-fixups"
if [ "$CODE" -eq 0 ] && [ "$(subjects)" = "fork: y|fork: z|ms: adapt to upstream master" ]; then ok "adapt again: folds into the existing adapt commit"; else bad "adapt again: folds into the existing adapt commit (got $CODE $(subjects): $ERR)"; fi

BEFORE="$(git -C "$R" rev-parse ms/sync)"
Z="$(git -C "$R" log --format=%H --grep='^fork: z$' ms/sync)"
run failure "printf 'x2\n' > x.txt; printf 'y2\n' > y.txt; echo '${Z:0:10} x.txt' > .ms-fixups"
if [ "$CODE" -ne 0 ]; then ok "an edit the manifest leaves out fails -- ${ERR##*sync-agent.sh: }"; else bad "an edit the manifest leaves out fails"; fi
git -C "$R" checkout -q -- . ; git -C "$R" reset -q --hard "$BEFORE"
run failure "printf 'x3\n' > x.txt; echo '$U1 x.txt' > .ms-fixups"
if [ "$CODE" -ne 0 ]; then ok "a fixup target outside the fork commits fails -- ${ERR##*sync-agent.sh: }"; else bad "a fixup target outside the fork commits fails"; fi
git -C "$R" checkout -q -- . ; git -C "$R" reset -q --hard "$BEFORE"
run failure "true"
if [ "$CODE" -ne 0 ]; then ok "an agent that changes nothing fails -- ${ERR##*sync-agent.sh: }"; else bad "an agent that changes nothing fails"; fi

git -C "$R" checkout -q -- . ; git -C "$R" reset -q --hard "$BEFORE"
run failure "mkdir -p sub; printf 'gitdir: x\n' > sub/.git; printf 'x4\n' > x.txt; printf '%s\n' '${Z:0:10} x.txt' '${Z:0:10} sub/.git' > .ms-fixups"
if [ "$CODE" -ne 0 ] && [[ "$ERR" == *".git"* ]]; then ok "a path named .git fails -- ${ERR##*sync-agent.sh: }"; else bad "a path named .git fails (got $CODE: $ERR)"; fi
git -C "$R" clean -qfdx -e .ms-context; git -C "$R" checkout -q -- . ; git -C "$R" reset -q --hard "$BEFORE"
run failure "ln -s /etc/hosts link.txt; printf '%s\n' '${Z:0:10} link.txt' > .ms-fixups"
if [ "$CODE" -ne 0 ] && [[ "$ERR" == *link* ]]; then ok "a new symlink fails -- ${ERR##*sync-agent.sh: }"; else bad "a new symlink fails (got $CODE: $ERR)"; fi
git -C "$R" clean -qfdx -e .ms-context; git -C "$R" reset -q --hard "$BEFORE"

[ "$FAILS" -eq 0 ] || { echo "sync-agent.sh: $FAILS check(s) failed" >&2; exit 1; }
echo "PASS: sync-agent"
