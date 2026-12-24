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
- Restore is a manual fetch and checkout into an empty repository.

Scheduling, repository discovery, retention, quota validation, organization
policy validation, and a restore command are not implemented.

## Safety boundary

The script stops before sending a snapshot unless all of these checks pass:

1. It resolves and validates every effective push URL, rather than trusting the
   fetch URL. Unsupported providers, public/internal repositories, missing API
   results, missing push access, URL credentials, and unapproved URLs all stop.
2. It builds the immutable Git tree first and scans the exact blobs that would
   be pushed. Sensitive filenames, common credential patterns, external Git
   filter attributes detected during preflight, and Git LFS pointers stop
   the run. The mirror also disables configured filter drivers while
   building the snapshot. This covers driver names that Git reports like
   attribute states (`unset` and `unspecified`) and changes to attributes
   after preflight.
3. It sends a harmless, empty root commit to a unique probe ref and requires
   successful probe cleanup.
4. It creates the snapshot as a synthetic root commit. Local `HEAD` and its
   history are never parents of the uploaded snapshot.

The pattern-based secret gate is a secondary defense and cannot recognize every
secret. Each file is scanned as stored and again without its NUL bytes, which
covers the usual patterns in UTF-16 and UTF-32 text. That pass can miss a key
that directly follows a non-Latin character. It can also miss a short
non-Latin password, such as four Korean characters, in a UTF-16 file.
Compressed, encrypted or otherwise encoded data is not decoded. Files with text, line ending, ident or
encoding attributes are read a second time by path. Keep the worktree still
while the mirror runs: if a parent directory is replaced with a symlink in
between, the snapshot can contain the file the link leads to. Explicit destination approval remains required. Logs omit destination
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

There is one latest snapshot per destination, host name and branch name. Two
clones on the same computer, or on computers with the same host name,
replace each other's snapshot if they use the same destination and branch
name, even when they run one after the other. To keep both, give them
different branch names or approved destinations.

Anyone who can read the destination can see the host and branch names in the
ref. When reporting a problem in public, remove URLs, ref names and any file
path shown on stderr.

Before the first commit the ref still uses the branch name. Detached
worktrees at the same commit get separate refs. From the original worktree
at that commit, compute the last component with:

```sh
head=$(git rev-parse --verify HEAD) &&
git_dir=$(git rev-parse --absolute-git-dir) &&
id=$(printf %s "$git_dir" | git hash-object --stdin) &&
printf 'detached-%.12s-%.12s\n' "$head" "$id"
```

Moving the worktree to a different absolute Git directory creates a new
ref. A linked worktree can keep its Git directory when only the checkout
moves. Older `detached-<12-digit-HEAD>` refs stay in place. See
[Older backups](#older-backups) for restoring them.

## Use

Mirroring requires Git and GitHub CLI (`gh`) signed in to GitHub. Check
`gh auth status` and make sure Git can authenticate to the destination.
Run every command in this section from the root of your Pado clone. Set the
repository to back up once, then review its effective destination:

```sh
repo='<path-to-the-repository-to-back-up>'
remote=origin
git -C "$repo" remote get-url --push --all "$remote"
```

If a URL contains a password or token, remove it from the remote first.
After independently confirming that each URL is an acceptable private GitHub
destination, approve each exact URL in the same repository:

```sh
git -C "$repo" config --local --add pado.approvedRemote '<exact-push-url>'
```

Only approvals in the source repository's local configuration count.
The mirror stops before any push if Git rewrites an approved URL again for push or fetch in the temporary repository.

Then run:

```sh
bash tools/wip-mirror/wip-mirror.sh "$repo" "$remote"
```

Keep `TMPDIR` and the parent of `PADO_LOG` outside the source worktree, its
Git directory, and the common Git directory. Both directories must exist.
An existing log must be a regular file with one hard link and cannot be a
symlink. Logs use mode `600`. Without `PADO_LOG`, the mirror creates a log
in `TMPDIR` (default `/tmp`).

## Results and troubleshooting

Exit `0` means the snapshot was mirrored. Exit `5` means it was mirrored
with nested repository contents omitted. Both print the snapshot SHA on
stdout. All failures leave stdout empty. A warning or failure sends one
line to stderr and, once the log is safe to open, to the log.
Only stderr can include a shell-quoted relative path for a blocked filter
or a file whose original bytes could not be read. The mirror omits this
hint for sensitive names, credential patterns, email addresses and URLs.

| Exit | Reason | Next step |
| --- | --- | --- |
| 1 | Repository or remote unavailable | Check the worktree path, remote name and push URLs. |
| 1 | Log, temporary storage or snapshot build error | Check permissions, free space, the source index and nested repository HEADs. |
| 1 | HEAD or worktree identity unavailable | Check the branch, refs and Git installation. Before the first commit, Git must support `show-ref --exists`. |
| 1 | Original file bytes unavailable | Check file access and free space. Retry with a stable worktree. |
| 1 | Filter configuration lookup failed | Check Git configuration and temporary storage. |
| 1 | Source changed or snapshot push failed | Compare remote refs, check write access and retry with the source stable. |
| 3 | Missing approval or URL mismatch | Verify every effective push URL, check Git URL rewrites and approve each exact URL locally. |
| 3 | GitHub access or privacy check failed | Check the signed-in account, private visibility and push permission. Remove credentials from URLs. |
| 3 | Ref lookup, write probe or cleanup failed | Check Git authentication and permission to read, create and delete custom refs. Inspect leftover probes before removing them. |
| 4 | Secret gate blocked a filename, content pattern, filter or LFS pointer | Review candidates locally and exclude blocked data. Back up external payloads separately. |
| 5 | Nested repository contents omitted | Locate the repositories below and mirror each separately. |

### Repositories with `.env` files

One `.env` file, `.env.*` file or file inside an `.env/` folder stops the
whole mirror, at any depth. This includes harmless examples such as
`.env.example`. It applies to tracked files and to untracked files that are
not ignored. Nothing is sent, the exit code is `4`, and stderr shows:

```text
SECRET GATE: snapshot blocked; reason=sensitive-filename (path and value not recorded). Review and exclude blocked data before retrying.
```

Other sensitive names, such as `*.pem`, give the same message. List the
`.env` matches from the repository root:

```sh
git -c core.quotePath=false ls-files --cached --others --exclude-standard |
  grep -E '(^|/)\.env(\.|/|$)'
```

Untracked files that Git ignores are left out and do not stop the mirror.
There is no exception for example files. A tracked `.env.example` keeps
stopping the mirror until it is renamed, for example to `env.example`, or
removed from the index and ignored.

### Partial pushes

Snapshot pushes stop at the first failure. For example, `destination 2
(1/2 updated)` means the first push stands and the second failed. A push
failure takes precedence over the nested repository warning.

### Find omitted repositories

Even a clean submodule contributes only a commit ID (mode `160000`).
After restoring, list these entries locally with
`git ls-tree -r HEAD | grep '^160000 '`. The parent snapshot cannot
restore their files or uncommitted edits.

An untracked nested repository without a commit has no ID to record.
Its whole directory is skipped. From the original worktree root, use Bash
to list those directories locally while the source is still available:

```bash
git ls-files --others --exclude-standard -z |
  while IFS= read -r -d '' path; do
    if [[ "$path" = */ ]] && ! git -C "$path" rev-parse --verify -q HEAD >/dev/null; then
      printf '%q\n' "$path"
    fi
  done
```

## Restore

Confirm the approved **push URL** used for the backup. The remote's fetch
URL may point elsewhere. If the source is available, compare these lists
there (replace `origin` with the remote used):

```sh
git remote get-url --push --all origin
git config --local --get-all pado.approvedRemote
```

Otherwise use the approved URL from your records. Any updated destination
works. After a partial failure, compare the listed SHAs across destinations
to find the copy you need.

```sh
push_url='<approved-push-url>'
git ls-remote --refs "$push_url" 'refs/pado-wip/*'
```

Copy the full ref from the second column. Skip everything under
`refs/pado-wip/_probe/`. From a safe location, create a new directory
for the empty repository and fetch just that ref:

```sh
ref='refs/pado-wip/<host>/<branch>'
mkdir recovered &&
  git init -q recovered &&
  git -C recovered fetch "$push_url" "$ref" &&
  mkdir -p recovered/.git/info &&
  printf '%s\n' '* -text -ident -filter !working-tree-encoding' > recovered/.git/info/attributes &&
  git -C recovered -c core.autocrlf=false checkout --detach FETCH_HEAD &&
  git -C recovered rev-parse HEAD
```

The commands stop at the first failure and never reuse an existing
`recovered` directory. After a failed fetch, delete the new directory
before trying again.

Compare HEAD with the SHA printed by the mirror if you have it.
Keep the override in the new repository through checkout. Its
`info/attributes` takes precedence over the snapshot's `.gitattributes`.
Together with the checkout setting, it prevents line ending, ident,
encoding and filter conversions. Review the override before using this
repository for further development.

For included regular files, the snapshot preserves working file bytes and
Git's executable bit. Symlinks store the link target. Restore on a filesystem
that supports those features. Git does not preserve other permission bits,
mtimes, extended attributes, ACLs or untracked ignored files.

### Older backups

Earlier versions of the mirror let Git convert files before storing them, so
their snapshots can hold LF or UTF-8 where the original had CRLF or UTF-16.
The ref does not show which version made it. If files come back with the
wrong line endings or encoding, fetch the same ref into another new
repository and let Git convert them back. Keep external filters off:

```sh
mkdir recovered-old &&
  git init -q recovered-old &&
  git -C recovered-old fetch "$push_url" "$ref" &&
  mkdir -p recovered-old/.git/info &&
  printf '%s\n' '* -filter' > recovered-old/.git/info/attributes &&
  git -C recovered-old checkout --detach FETCH_HEAD
```

This follows the snapshot's `.gitattributes` and your own `core.autocrlf`.
Bytes that the earlier conversion dropped, such as mixed line endings,
cannot be recovered.

## Offline proof

From the root of your Pado clone:

```sh
bash tools/wip-mirror/proof.sh
```

It needs Bash and a Git that supports `git show-ref --exists`, but no GitHub
sign-in.

Each invocation creates a temporary directory with a copy of `wip-mirror.sh`,
a `run/` directory for synthetic fixtures, and a sibling `run-outside.git` to
test the boundary. The proof uses its own `HOME` and `TMPDIR`, ignores global
and system Git settings, and removes the temporary directory on exit.

Git transport is restricted to local files. The GitHub refusal checks stub
both `gh` and `git push` and fail on any push attempt. The checks cover:

- unknown/public/unapproved destinations and mismatched push URLs;
- a test bypass restricted to the local harness;
- source state invariance and byte-identical content restoration;
- detached worktree isolation, legacy refs and failed HEAD lookups;
- raw line endings, encodings and ident expansions through checkout;
- restore from a separate push URL, partial push failures and redacted diagnostics;
- clean and dirty submodules and untracked repositories with and without commits;
- ignored, staged, untracked, unusual-name, and subdirectory cases;
- exact-tree secret blocking without value logging;
- filter driver isolation, external-filter and Git LFS rejection before remote writes;
- GitHub API host pinning and validation-to-push destination binding;
- local-history exclusion, repeat snapshots, and unborn repositories;
- unique probe cleanup, URL-credential redaction, and private log permissions.
