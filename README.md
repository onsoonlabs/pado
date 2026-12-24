# Pado

**Git only has what you committed.**

Pado is being built to keep a copy of the work your coding agents haven't committed yet. The mirror is designed to leave your branch, working tree, and index unchanged.

Your coding agent writes for hours. Until that work is committed or copied elsewhere, it may live only on that machine — and can disappear with it. The current prototype handles one repository at a time and targets an explicitly approved private GitHub remote.

Pado is also testing whether an AI coding setup — settings, MCP servers, skills — can be captured and restored on another machine. One macOS-to-Windows restore completed successfully; cleanup and repeatability remain untested.

## Status

Early development. There is no package to install.

**You can run today:** the [WIP mirror](tools/wip-mirror/README.md), a shell script you start by hand for one repository at a time. Sending a snapshot requires Git and GitHub CLI (`gh`) signed in to GitHub, and your approval of each destination.

**You can test offline:** from the root of a clone, run

```sh
bash tools/wip-mirror/proof.sh
```

This needs no GitHub sign-in, only Bash and Git 2.43 or later (for `git show-ref --exists`). It mirrors and restores disposable local repositories with simulated GitHub checks. Pushing to a real GitHub remote is not covered by the test.

**Experiment only:** moving an AI coding setup from macOS to Windows. One restore run has a result, reported in [Phase 1 — Configuration portability, macOS to Windows](docs/phase-1-configuration-portability.md). Cleanup and a strict non-administrator-account test remain open.

**Not built:** Capture, Restore and Cleanup below have no tool yet.

## What Pado does (planned MVP)

- **Mirror** (prototype available) — copy the work you have not committed yet, one repository at a time, to an explicitly approved private GitHub remote without creating a commit on your current branch, switching branches, or changing your working tree.
- **Capture** — read the configuration of your AI coding tools on one machine and turn it into a small, portable specification.
- **Restore** — recreate that setup on another machine, after you sign in to your tools there yourself.
- **Cleanup** — remove what Pado placed, and report item by item: what was removed, what could not be verified, and what needs your manual review.

## What Pado does not do

- Pado does not store your work. The planned mirror sends it to an explicitly approved private GitHub remote; Pado runs no storage of its own, and there is no account to create.
- The design requires explicit approval and a positive GitHub privacy and write-permission check before a work snapshot is pushed. The current prototype has only exercised that policy through a disposable local repository and simulated GitHub responses.
- The planned MVP excludes credentials, tokens, and secrets. You sign in to each tool on the destination machine.
- Pado does not host your repositories or large files, and does not run your code remotely. They remain with the providers you already use.
- Pado is not a remote desktop or an OS migration tool.

## License

[Apache-2.0](LICENSE)
