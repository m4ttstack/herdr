#!/bin/bash
# ms/sync-agent.sh conflict|failure
# Runs one fix round of the weekly sync. The agent (the Claude CLI) gets file
# tools only: it reads, and edits inside the repo, but has no shell, no network
# and no git. This script does every git step itself:
#   conflict  the rebase is stopped: per stop, the agent resolves the conflicted
#             files, then this script adds them and continues, until it is done.
#   failure   ms/sync failed its tests: the agent edits files and lists, in
#             .ms-fixups, which fork commit each changed path belongs to
#             ("<sha> <path>", or "adapt <path>"); this script commits each group
#             as a fixup and autosquashes onto NEW_BASE.
# Env: NEW_BASE OLD_BASE SOURCE_SHA, PROMPT (the rules), ERRORS (failure mode),
# MS_CLAUDE_TOKEN (handed to the CLI alone, never to git), CLAUDE (the CLI,
# default claude). The repo is the cwd; git identity, editors
# and the config that turns hooks off come from the caller.
set -euo pipefail

MODE="${1:-}"
case "$MODE" in conflict|failure) ;; *) echo "usage: ms/sync-agent.sh conflict|failure" >&2; exit 2 ;; esac
: "${NEW_BASE:?}" "${OLD_BASE:?}" "${SOURCE_SHA:?}" "${PROMPT:?}" "${MS_CLAUDE_TOKEN:?}"
TOKEN="$MS_CLAUDE_TOKEN"
unset MS_CLAUDE_TOKEN CLAUDE_CODE_OAUTH_TOKEN
CLAUDE="${CLAUDE:-claude}"
ADAPT="ms: adapt to upstream master"
MAX_STOPS=10
fail() { echo "ms/sync-agent.sh: $*" >&2; exit 1; }

# The agent may read and edit only inside the repo, never .git; /proc (another
# process's environment holds the token) and its own config are denied outright.
CLAUDE_ARGS=(
  -p
  --permission-mode default
  --setting-sources user
  --strict-mcp-config
  --allowedTools "Read(./**),Glob(./**),Grep(./**),Edit(./**),Write(./**)"
  --disallowedTools "Bash,WebFetch,WebSearch,Agent,Task,NotebookEdit,Skill,SlashCommand,Read(//proc/**),Read(//sys/**),Read(~/.claude/**),Read(~/.claude.json),Edit(.git/**),Write(.git/**),Edit(**/.git/**),Write(**/.git/**)"
)

GIT_DIR_PATH="$(git rev-parse --git-dir)"
printf '%s\n' .ms-notes.md .ms-fixups .ms-context/ >> "$GIT_DIR_PATH/info/exclude"
in_rebase() { [ -d "$GIT_DIR_PATH/rebase-merge" ] || [ -d "$GIT_DIR_PATH/rebase-apply" ]; }

CTX=.ms-context
rm -rf "$CTX"; mkdir -p "$CTX"
git log --reverse --format='%H %s' "$OLD_BASE..$SOURCE_SHA" > "$CTX/fork-commits.txt"
git log --reverse -p --format='commit %H%n%s%n' "$OLD_BASE..$SOURCE_SHA" > "$CTX/fork-patches.diff"
git log --format='%h %s' "$OLD_BASE..$NEW_BASE" > "$CTX/upstream-log.txt"
git diff "$OLD_BASE" "$NEW_BASE" > "$CTX/upstream.diff"

run_agent() { # run_agent <this run's text>
  { cat "$PROMPT"; echo; echo "## This run"; echo; printf '%s\n' "$1"; } > "$CTX/prompt.md"
  CLAUDE_CODE_OAUTH_TOKEN="$TOKEN" "$CLAUDE" "${CLAUDE_ARGS[@]}" < "$CTX/prompt.md" || fail "the agent exited with an error"
  check_paths
}

# A nested repo or a link the agent made could steer a later git call, so
# neither may appear in its changes.
check_paths() {
  local path nested
  # git status hides a directory holding a .git file, so look on disk.
  nested="$(find . -path ./.git -prune -o -name .git -print | head -1)"
  [ -z "$nested" ] || fail "the agent made a nested repo: $nested"
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    case "/$path/" in */.git/*) fail "the agent made a path named .git: $path" ;; esac
    if [ -L "$path" ] && [ "$(git ls-files -s -- "$path" | cut -d' ' -f1)" != 120000 ]; then
      fail "the agent made a symlink: $path"
    fi
  done < <(git -c core.quotePath=false status --porcelain=v1 --untracked-files=all | cut -c4-)
}

context_lines() {
  cat <<TXT
- New base, upstream master: $NEW_BASE
- Old base: $OLD_BASE
- Source (the fork commits before this sync): $SOURCE_SHA
- Read these in .ms-context/: fork-commits.txt (the fork commits, oldest first),
  fork-patches.diff (what each fork commit changed), upstream-log.txt and
  upstream.diff (what upstream changed between the old and new base).
TXT
}

if [ "$MODE" = conflict ]; then
  in_rebase || fail "no rebase is stopped"
  stops=0
  while in_rebase; do
    stops=$((stops + 1))
    [ "$stops" -le "$MAX_STOPS" ] || fail "more than $MAX_STOPS conflict stops"
    conflicted="$(git -c core.quotePath=false diff --name-only --diff-filter=U)"
    [ -n "$conflicted" ] || fail "the rebase stopped without a conflict"
    git show REBASE_HEAD > "$CTX/stopped-at.patch"
    run_agent "Job: **conflict**. The rebase stopped while applying the fork commit
$(git log -1 --format='%h %s' REBASE_HEAD) (its patch: .ms-context/stopped-at.patch).
Resolve every conflict in these files so the result keeps upstream's change and
the fork commit's intent, and leave no conflict markers:

$(printf '%s\n' "$conflicted" | sed 's/^/- /')

$(context_lines)"
    while IFS= read -r path; do
      [ -n "$path" ] || continue
      if [ -f "$path" ] && grep -qE '^(<<<<<<<|>>>>>>>)( |$)' "$path"; then fail "$path still has conflict markers"; fi
    done <<<"$conflicted"
    git add -A
    if ! git rebase --continue >/dev/null 2>"$CTX/continue.err"; then
      in_rebase || fail "git rebase --continue failed: $(cat "$CTX/continue.err")"
    fi
  done
  [ "$(git symbolic-ref --short HEAD)" = ms/sync ] || fail "the rebase did not end on ms/sync"
  exit 0
fi

# failure mode
[ -f "$ERRORS" ] || fail "no errors file"
in_rebase && fail "a rebase is in progress"
cp "$ERRORS" "$CTX/errors.txt"
git log --reverse --format='%H %s' "$NEW_BASE..HEAD" > "$CTX/sync-commits.txt"
rm -f .ms-fixups
run_agent "Job: **failure**. ms/sync failed its tests; the errors are in .ms-context/errors.txt:

\`\`\`\`
$(head -c 60000 "$ERRORS")
\`\`\`\`

Fix them by editing files. Then write .ms-fixups: one line per file you changed,
\`<sha> <path>\`, where <sha> is the ms/sync commit the change belongs in, taken
from .ms-context/sync-commits.txt. Use \`adapt <path>\` only for a change no fork
commit fits; those go into one commit, \`$ADAPT\`.

$(context_lines)"

changed="$(git -c core.quotePath=false status --porcelain=v1 --untracked-files=all | cut -c4-)"
[ -n "$changed" ] || fail "the agent changed nothing"
[ -f .ms-fixups ] && [ ! -L .ms-fixups ] || fail "the agent wrote no .ms-fixups"

declare -a targets=() paths=()
while read -r target path || [ -n "${target:-}" ]; do
  [ -n "${target:-}" ] || continue
  [ -n "${path:-}" ] || fail ".ms-fixups line without a path: $target"
  printf '%s\n' "$changed" | grep -qxF -- "$path" || fail ".ms-fixups names $path, which the agent did not change"
  if [ "$target" != adapt ]; then
    [[ "$target" =~ ^[0-9a-f]{7,40}$ ]] || fail ".ms-fixups target $target is not a sha"
    full="$(git rev-parse -q --verify "$target^{commit}" || true)"
    grep -q "^$full " "$CTX/sync-commits.txt" 2>/dev/null && [ -n "$full" ] || fail ".ms-fixups target $target is not a commit on ms/sync"
    target="$full"
  fi
  targets+=("$target"); paths+=("$path")
done < .ms-fixups
while IFS= read -r path; do
  n=0
  for p in "${paths[@]}"; do [ "$p" != "$path" ] || n=$((n + 1)); done
  [ "$n" -eq 1 ] || fail "$path is changed but listed $n times in .ms-fixups"
done <<<"$changed"

commit_group() { # commit_group <target>: commits the paths listed for it
  local t="$1" i group=()
  for i in "${!targets[@]}"; do [ "${targets[$i]}" != "$t" ] || group+=("${paths[$i]}"); done
  git add -A -- "${group[@]}"
  if [ "$t" = adapt ]; then
    existing="$(git log --format='%H %s' "$NEW_BASE..HEAD" | sed -n "s/^\([0-9a-f]*\) $ADAPT\$/\1/p" | head -1)"
    if [ -n "$existing" ]; then git commit -q --fixup="$existing"; else git commit -q -m "$ADAPT"; fi
  else
    git commit -q --fixup="$t"
  fi
}
done_targets=" "
for t in "${targets[@]}"; do
  [ "$t" != adapt ] || continue
  case "$done_targets" in *" $t "*) continue ;; esac
  commit_group "$t"; done_targets="$done_targets$t "
done
for t in "${targets[@]}"; do [ "$t" != adapt ] || { commit_group adapt; break; }; done
[ -z "$(git status --porcelain --untracked-files=all)" ] || fail "changes are left after committing the fixups"
if ! git rebase -q -i --autosquash "$NEW_BASE" >/dev/null 2>"$CTX/autosquash.err"; then
  git rebase --abort >/dev/null 2>&1 || true
  fail "the fixups do not fold into their commits cleanly: $(cat "$CTX/autosquash.err")"
fi
