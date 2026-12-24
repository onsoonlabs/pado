# wip-mirror

`wip-mirror.sh` creates a private-remote snapshot of the current repository
contents without changing the source branch, working tree, index, HEAD, or
stash. It is an early, manually invoked proof—not an installable Pado product.

## Current scope

- One Git repository and one named remote per invocation.
- GitHub push destinations only. Every effective `pushurl` must be confirmed
  private and writable through the GitHub API and explicitly approved in the
  source repository's `pado.approvedRemote` configuration.
- Snapshots use working tree contents for modified, staged, and untracked files.
  Ignored files staged with `git add -f` are included. Ignored files removed
  from the index with `git rm --cached` are excluded.
- Restore is a manual fetch and checkout into an empty repository or disposable
  worktree.

Scheduling, repository discovery, retention, quota validation, organization
policy validation, and a restore command are not implemented.

## Safety boundary

The script stops before sending a snapshot unless all of these checks pass:

1. It resolves and validates every effective push URL, rather than trusting the
   fetch URL. Unsupported providers, public/internal repositories, missing API
   results, missing push access, URL credentials, and unapproved URLs all stop.
2. It builds the immutable Git tree first and scans the exact blobs that would
   be pushed. Sensitive filenames, common credential patterns, external Git
   filters, and Git LFS pointers stop the run.
3. It sends a harmless, empty root commit to a unique probe ref and requires
   successful probe cleanup.
4. It creates the snapshot as a synthetic root commit. Local `HEAD` and its
   history are never parents of the uploaded snapshot.

The pattern-based secret gate is a secondary defense and cannot recognize every
secret. Explicit destination approval remains required. Logs omit destination
URLs, filenames, and secret values and are written with owner-only permissions.

The mirror builds and scans the snapshot in a temporary object directory.
It reads existing objects through Git alternates. In a partial clone, Git
may fetch missing objects into the temporary directory. The mirror sends a
self-contained pack to a separate temporary repository for pushing, skips
pre-push hooks, and uses the validated URLs. It removes both temporary
stores on exit, including when the secret gate blocks a snapshot.

The successful snapshot is stored at:

```text
refs/pado-wip/<host>/<branch>
```

Each run replaces that ref only if it still has the value observed before
file collection. If an overlapping run updates it first, the stale push fails
and you can rerun the mirror. Ordinary branch listings and clones do not fetch
it automatically.

## Use

Review the effective destination first:

```sh
git remote get-url --push --all origin
```

After independently confirming that each URL is an acceptable private GitHub
destination, approve each exact URL in the source repository:

```sh
git config --local --add pado.approvedRemote '<exact-push-url>'
```

Only approvals in the source repository's local configuration count.
The mirror stops before any push if Git rewrites an approved URL again for push or fetch in the temporary repository.

Then run:

```sh
./wip-mirror.sh <repo-path> [remote-name]
```

Keep `TMPDIR` and the parent of `PADO_LOG` outside the source worktree, its
Git directory, and the common Git directory. Both directories must exist.
An existing log must be a regular file with one hard link and cannot be a
symlink. Logs use mode `600`. Without `PADO_LOG`, the mirror creates a log
in `TMPDIR` (default `/tmp`).

Exit codes are `0` for mirrored, `3` for a failed safety precondition, `4` for
the secret gate, and `1` for another error.

## Restore

Use an empty repository or disposable worktree so restoration cannot overwrite
active work:

```sh
git fetch <remote> 'refs/pado-wip/<host>/<branch>'
git checkout FETCH_HEAD
```

Git preserves file contents and executable bits. It does not preserve mtimes,
extended attributes, ACLs, or untracked ignored files.

## Offline proof

```sh
./proof.sh
```

Each invocation creates a temporary directory with a copy of `wip-mirror.sh`,
a `run/` directory for synthetic fixtures, and a sibling `run-outside.git` to
test the boundary. The proof uses its own `HOME` and `TMPDIR`, ignores global
and system Git settings, and removes the temporary directory on exit.

Git transport is restricted to local files. The GitHub refusal checks stub
both `gh` and `git push` and fail on any push attempt. The checks cover:

- unknown/public/unapproved destinations and mismatched push URLs;
- a test bypass restricted to the local harness;
- source state invariance and byte-identical content restoration;
- ignored, staged, untracked, unusual-name, and subdirectory cases;
- exact-tree secret blocking without value logging;
- external-filter and Git LFS rejection before hooks or remote writes;
- GitHub API host pinning and validation-to-push destination binding;
- local-history exclusion, repeat snapshots, and unborn repositories;
- unique probe cleanup, URL-credential redaction, and private log permissions.
