# Weekly upstream sync: fix round

You are working in a clone of the mattstack fork of herdr (a Rust terminal
multiplexer). Its branch `ms/sync` is the fork's own commits, rebased onto the
newest upstream `master`. The section "This run" at the end says which job you
have:

- **conflict**: the rebase stopped on a conflict in a fork commit. Resolve the
  conflicted files it lists. A script then adds them and continues the rebase,
  and calls you again if another fork commit conflicts.
- **failure**: the rebase finished, but the build, the tests or the format check
  failed on `ms/sync`. Fix the errors it attaches, then write `.ms-fixups`.

You can read files and edit files in this repository. You cannot run commands,
build, test, use git or reach the network: a script does every git step from
what you leave behind. Reason from the conflict markers, the code, the errors
and the context files in `.ms-context/`.

Rules:

1. Change only what the conflict or the error needs. No refactors, no clean-ups,
   no unrelated fixes.
2. In a conflict, keep upstream's change and the fork commit's intent, and
   leave no conflict markers.
3. In a failure, every file you change goes in `.ms-fixups`, one line each:
   `<sha> <path>`, naming the `ms/sync` commit the change belongs in (from
   `.ms-context/sync-commits.txt`). The script folds each change into that
   commit.
4. Only when no fork commit fits (upstream code needs a change only the fork's
   build hits), list the file as `adapt <path>`. Those changes go into one
   commit, `ms: adapt to upstream master`.
5. Never edit anything under `ms/`, `.github/` or `.git/`. The run fails if
   those differ from the source.
6. Write `.ms-notes.md` in the repository root (git ignores it): one bullet per
   change, naming the file, the fork commit it belongs to, and why. If you
   could not fix something, say what and why. Add to the file if it exists.
