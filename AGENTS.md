# Iconiq: rules for coding agents

Read `docs/ARCHITECTURE.md` first. It overrides `docs/research/`.

- This project is developed on Windows, so there is no local Swift or Xcode. GitHub Actions is the compiler:
  push your branch, then read the result with `gh run list --branch <branch>` and
  `gh run view <id> --log-failed`.
- Edit only the folders your task names. `IconiqCore/Contracts` is frozen.
- Write small, plain Swift. No new dependencies. No placeholder code that pretends to work.
- Handle errors, cancellation and interruptions. Never use `try!`, `as!` or force unwraps outside tests.
- Never put keys, personal details or local computer paths in code, logs, commits or docs. This repository
  is public.
- Test real behaviour. Never weaken or skip a test to get a green build.
- Report honestly. Say what you could not check, such as anything that needs a real iPhone.
- Do not copy the Hex name, logo, character or assets. If you adapt Hex code, list the file and the MIT
  notice in `THIRD_PARTY_NOTICES.md`.
- Never force-push, and never push to `main` unless your task says so.
- Work on your own branch in your own worktree. In `Package.swift` change only your module's targets. In
  `THIRD_PARTY_NOTICES.md` only add your own entry.
- Feature branches run package tests only. To get an app build, run `gh workflow run build.yml --ref <branch>`.
  The macOS queue is shared, so read all compiler errors in a log and fix them together before you push again.
