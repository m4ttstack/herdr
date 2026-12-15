#!/bin/bash
# Checks a sync branch before it is published.
#   guard <source_base> <source> <new_base> <sync>
#     The fork commits on sync are the source's, same subjects in the same order,
#     plus at most one "ms: adapt to upstream master"; nothing under ms/ or
#     .github/workflows/ms-*.yml differs from the source; and every .github
#     path that differs from new_base is the source's version.
#   fmt <base>
#     rustfmt over the rust files changed in <base>..HEAD, one file at a time,
#     since upstream's own formatting is not the fork's to fix. cargo fmt and
#     rustfmt on a path both follow `mod` lines into upstream files; rustfmt on
#     stdin does not, and its --check exit code ignores the diff it prints, so
#     the output is compared with the file.
# Exit 0 when the check passes, 1 when it fails (one line per failure on stderr),
# 2 on bad input or when git cannot answer.
set -euo pipefail

ADAPT="ms: adapt to upstream master"
say() { echo "ms/sync-check.sh: $*" >&2; }

# Every git call is checked by hand: a function called from `||` runs without
# set -e, and a check that cannot read the repo must never pass.
subjects() { # subjects <range>: one "> <subject>" line per commit, oldest first
  git log --reverse --format='> %s' "$1" --
}

guard() {
  local source_base="$1" source="$2" new_base="$3" sync="$4" failed="" want got changed path ref list
  for ref in "$source_base" "$source" "$new_base" "$sync"; do
    git rev-parse -q --verify "$ref^{commit}" >/dev/null || { say "no commit $ref"; return 2; }
  done
  # A two-dot range does not prove ancestry: a head left on an older base
  # would list the same commits while leaving upstream's new ones out.
  git merge-base --is-ancestor "$new_base" "$sync" || { say "$sync does not descend from $new_base"; return 1; }
  want="$(subjects "$source_base..$source")" || { say "cannot list $source_base..$source"; return 2; }
  got="$(subjects "$new_base..$sync")" || { say "cannot list $new_base..$sync"; return 2; }
  if [ "$got" != "$want" ] && [ "$got" != "$want"$'\n'"> $ADAPT" ]; then
    failed=yes
    say "the fork commits on $sync are not the source's"
    say "  source: $(printf '%s' "$want" | sed 's/^> //' | paste -sd '|' -)"
    say "  sync:   $(printf '%s' "$got" | sed 's/^> //' | paste -sd '|' -)"
  fi
  changed="$(git -c core.quotePath=false diff --name-only "$source" "$sync" -- ms ':(glob).github/workflows/ms-*.yml')" \
    || { say "cannot diff $source against $sync"; return 2; }
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    failed=yes
    say "$path differs from the source; the fork's own tooling may not change in a sync"
  done <<<"$changed"
  # Workflow files run on the push of ms/sync with whatever scopes they ask
  # for, so every .github path the sync changes from upstream must be the
  # source's own version: upstream's changes pass, the fork's carry over.
  # NUL-delimited: git quotes a name holding a double quote even with
  # core.quotePath=false, and a quoted name would match no tree entry.
  list="$(mktemp)"
  git diff -z --name-only "$new_base" "$sync" -- .github > "$list" \
    || { rm -f "$list"; say "cannot diff $new_base against $sync"; return 2; }
  while IFS= read -r -d '' path; do
    if [ "$(git ls-tree "$sync" -- "$path")" != "$(git ls-tree "$source" -- "$path")" ]; then
      failed=yes
      say "$path is not upstream's or the source's version; a sync may not change .github"
    fi
  done < "$list"
  rm -f "$list"
  [ -z "$failed" ] || return 1
}

fmt() {
  local base="$1" path edition list failed="" files=()
  list="$(mktemp)"
  git diff -z --name-only --diff-filter=d "$base..HEAD" -- '*.rs' > "$list" \
    || { rm -f "$list"; say "cannot diff $base..HEAD"; return 2; }
  while IFS= read -r -d '' path; do
    [ -f "$path" ] && files+=("$path")
  done < "$list"
  rm -f "$list"
  if [ "${#files[@]}" -eq 0 ]; then echo "no fork-touched rust files"; return 0; fi
  edition="$(sed -n 's/^edition = "\(.*\)"$/\1/p' Cargo.toml 2>/dev/null | head -1)"
  for path in "${files[@]}"; do
    if ! rustfmt --edition "${edition:-2021}" --emit stdout < "$path" | diff -u --label "$path" --label "$path (rustfmt)" "$path" -; then
      failed=yes
      say "$path is not formatted"
    fi
  done
  [ -z "$failed" ] || return 1
}

case "${1:-}" in
  guard) [ $# -eq 5 ] || { say "usage: guard <source_base> <source> <new_base> <sync>"; exit 2; }; shift; guard "$@" || exit $? ;;
  fmt) [ $# -eq 2 ] || { say "usage: fmt <base>"; exit 2; }; shift; fmt "$@" || exit $? ;;
  *) say "usage: ms/sync-check.sh guard|fmt ..."; exit 2 ;;
esac
