#!/bin/bash
# Offline regression proof for public-repo-audit.sh.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
AUDIT="$SCRIPT_DIR/public-repo-audit.sh"
ROOT=$(mktemp -d "${TMPDIR:-/tmp}/pado-public-audit.XXXXXX") || exit 1
trap 'rm -rf -- "$ROOT"' EXIT

for name in "${!GIT_@}"; do
  unset "$name"
done
export HOME="$ROOT/home"
mkdir "$HOME" || exit 1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file

PASS=0
FAIL=0

ok() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
bad() { printf 'FAIL: %s\n' "$1"; FAIL=$((FAIL + 1)); }

init_repo() {
  repo=$1
  git init -q "$repo"
  git -C "$repo" config user.name "pado-test"
  git -C "$repo" config user.email "pado-test@invalid"
  printf 'baseline\n' > "$repo/README.md"
  git -C "$repo" add README.md
  git -C "$repo" commit -qm baseline
}

clone_fixture() {
  name=$1
  repo="$ROOT/$name"
  git clone -q "$BASE_REPO" "$repo"
  git -C "$repo" config user.name "pado-test"
  git -C "$repo" config user.email "pado-test@invalid"
  printf '%s\n' "$repo"
}

expect_pass() {
  label=$1
  repo=$2
  if bash "$AUDIT" "$repo" > "$ROOT/result.log" 2>&1; then
    ok "$label"
  else
    bad "$label"
  fi
}

expect_block() {
  label=$1
  repo=$2
  if bash "$AUDIT" "$repo" > "$ROOT/result.log" 2>&1; then
    bad "$label"
  else
    ok "$label"
  fi
}

TOKEN="ghp_$(printf 'a%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20)"
PUBLIC_AUTHOR_EMAIL="synthetic-public@""example.test"

expect_failure() {
  local output rc
  output=$(bash "$AUDIT" "$2" 2>&1)
  rc=$?
  if [ "$rc" = 1 ] && [[ "$output" = *"$3"* ]] \
      && [[ "$output" != *"PUBLIC-AUDIT PASS"* ]] \
      && [[ "$output" != *"$PUBLIC_AUTHOR_EMAIL"* && "$output" != *"$TOKEN"* ]] \
      && [[ "$output" != *"private-marker"* && "$output" != *"$ROOT"* ]]; then
    ok "$1"
  else
    bad "$1"
  fi
}

# A conventional root test suite is publishable source, not local scratch.
BASE_REPO="$ROOT/base"
init_repo "$BASE_REPO"
SAFE_REPO=$(clone_fixture safe)
mkdir -p "$SAFE_REPO/test"
printf '#!/bin/sh\nexit 0\n' > "$SAFE_REPO/test/future-test.sh"
LEGACY_SCANNER_LITERAL="(/""Users/[^/[:space:]]+|/""home/[^/[:space:]]+)"
printf '%s\n' "$LEGACY_SCANNER_LITERAL" > "$SAFE_REPO/test/scanner-pattern.txt"
git -C "$SAFE_REPO" add test/future-test.sh test/scanner-pattern.txt
git -C "$SAFE_REPO" commit -qm add-test
expect_pass "safe history, scanner literals, and conventional tests accepted" "$SAFE_REPO"

# Keep the blob empty so only the tree can trigger a finding.
for kind in email token newline windows; do
  NAME_REPO=$(clone_fixture "name-$kind")
  case "$kind" in
    email) filename="private-marker $PUBLIC_AUTHOR_EMAIL" ;;
    token) filename="private-marker $TOKEN" ;;
    newline) filename=$'private-marker\n'"$PUBLIC_AUTHOR_EMAIL" ;;
    windows) filename='C:\''Users\private-marker' ;;
  esac
  : 2>/dev/null > "$NAME_REPO/$filename" || exit 1
  git -C "$NAME_REPO" add -A 2>/dev/null || exit 1
  git -C "$NAME_REPO" commit -qm add-name 2>/dev/null || exit 1
  expect_failure "empty file with $kind in name blocked and redacted" "$NAME_REPO" "violates"
  if [ "$kind" = email ] || [ "$kind" = token ]; then
    rm -- "$NAME_REPO/$filename" 2>/dev/null || exit 1
    git -C "$NAME_REPO" commit -qam delete-name 2>/dev/null || exit 1
    expect_failure "deleted $kind name blocked and redacted" "$NAME_REPO" "violates"
  fi
done

NAMES_REPO=$(clone_fixture safe-names)
mkdir -p "$NAMES_REPO/docs/""home/guide" "$NAMES_REPO/home" || exit 1
: > "$NAMES_REPO/docs/""home/guide/-한 글"
: > "$NAMES_REPO/""home/"$'line\nbreak'
: > "$NAMES_REPO/-safe@""users.noreply.github.com"
git -C "$NAMES_REPO" add -A || exit 1
git -C "$NAMES_REPO" commit -qm safe-names || exit 1
expect_pass "relative folders, unusual names and noreply address accepted" "$NAMES_REPO"
mkdir -p "$NAMES_REPO/nested/tools/wip-mirror/run"
: > "$NAMES_REPO/nested/tools/wip-mirror/run/item"
git -C "$NAMES_REPO" add -f nested || exit 1
git -C "$NAMES_REPO" commit -qm nested-local || exit 1
expect_failure "nested local mirror directory blocked" "$NAMES_REPO" "local-only path"

# Enumeration errors must fail closed instead of producing an empty scan set.
ENUM_BIN="$ROOT/enum-bin"
ENUM_MARKER="$ROOT/object-enumeration-failed"
REAL_GIT=$(command -v git)
mkdir -p "$ENUM_BIN"
cat > "$ENUM_BIN/git" <<'STUB'
#!/bin/bash
is_rev_list=0
is_objects=0
for arg in "$@"; do
  [ "$arg" != "rev-list" ] || is_rev_list=1
  [ "$arg" != "--objects" ] || is_objects=1
done
if [ "$is_rev_list" = 1 ] && [ "$is_objects" = 1 ]; then
  : > "$PADO_ENUM_MARKER"
  exit 9
fi
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$ENUM_BIN/git"
if PADO_REAL_GIT="$REAL_GIT" PADO_ENUM_MARKER="$ENUM_MARKER" \
    PATH="$ENUM_BIN:$PATH" bash "$AUDIT" "$BASE_REPO" \
      > "$ROOT/result.log" 2>&1; then
  bad "reachable-object enumeration error failed closed"
elif [ -e "$ENUM_MARKER" ]; then
  ok "reachable-object enumeration error failed closed"
else
  bad "reachable-object enumeration failure fixture did not execute"
fi

# Email extraction errors must fail closed even after partial output.
EMAIL_BIN="$ROOT/email-bin"
EMAIL_MARKER="$ROOT/email-grep-failed"
mkdir -p "$EMAIL_BIN"
cat > "$EMAIL_BIN/grep" <<'STUB'
#!/bin/bash
for arg in "$@"; do
  if [ "$arg" = "-Eo" ]; then
    : > "$PADO_EMAIL_MARKER"
    printf '%s\n' 'test@users.noreply.github.com'
    exit 2
  fi
done
exec "$PADO_REAL_GREP" "$@"
STUB
chmod +x "$EMAIL_BIN/grep"
PADO_REAL_GREP="$(command -v grep)" PADO_EMAIL_MARKER="$EMAIL_MARKER" \
  PATH="$EMAIL_BIN:$PATH" bash "$AUDIT" "$BASE_REPO" > "$ROOT/result.log" 2>&1
audit_rc=$?
grep -Fq 'PUBLIC-AUDIT PASS' "$ROOT/result.log"
pass_rc=$?
if [ -e "$EMAIL_MARKER" ] && [ "$audit_rc" = 1 ] && [ "$pass_rc" = 1 ] \
    && grep -Fq 'could not inspect reachable tree' "$ROOT/result.log"; then
  ok "email extraction error failed closed"
else
  bad "email extraction error did not fail closed"
fi

# GitHub's current PR merge commit may carry the intentionally public account
# email as author. Only the exact event SHA may receive that narrow allowance.
MERGE_REPO=$(clone_fixture pr-merge)
merge_base=$(git -C "$MERGE_REPO" rev-parse HEAD)
printf 'head content\n' > "$MERGE_REPO/head.txt"
git -C "$MERGE_REPO" add head.txt
git -C "$MERGE_REPO" commit -qm head
merge_head=$(git -C "$MERGE_REPO" rev-parse HEAD)
merge_tree=$(git -C "$MERGE_REPO" rev-parse HEAD^{tree})
merge_sha=$(GIT_AUTHOR_NAME="public-account" \
  GIT_AUTHOR_EMAIL="$PUBLIC_AUTHOR_EMAIL" \
  GIT_COMMITTER_NAME="GitHub" \
  GIT_COMMITTER_EMAIL="noreply@github.com" \
  git -C "$MERGE_REPO" commit-tree "$merge_tree" \
    -p "$merge_head" -p "$merge_base" \
    -m "Merge $merge_head into $merge_base")
git -C "$MERGE_REPO" update-ref refs/pull/1/merge "$merge_sha"
expect_block "unapproved public commit email blocked" "$MERGE_REPO"
if PADO_GITHUB_PR_MERGE_SHA="$merge_sha" bash "$AUDIT" "$MERGE_REPO" \
    > "$ROOT/result.log" 2>&1; then
  ok "exact GitHub PR merge author email accepted"
else
  bad "exact GitHub PR merge author email was not narrowly accepted"
fi

# After a PR is merged, its GitHub-created merge commit remains in public
# history. Accept its author email only when the signed merge shape is inside
# an explicitly trusted history boundary.
HISTORICAL_MERGE_REPO=$(clone_fixture historical-pr-merge)
historical_base=$(git -C "$HISTORICAL_MERGE_REPO" rev-parse HEAD)
printf 'historical head\n' > "$HISTORICAL_MERGE_REPO/head.txt"
git -C "$HISTORICAL_MERGE_REPO" add head.txt
git -C "$HISTORICAL_MERGE_REPO" commit -qm head
historical_head=$(git -C "$HISTORICAL_MERGE_REPO" rev-parse HEAD)
historical_tree=$(git -C "$HISTORICAL_MERGE_REPO" rev-parse HEAD^{tree})
HISTORICAL_COMMIT_INPUT="$ROOT/historical-commit"
{
  printf 'tree %s\n' "$historical_tree"
  printf 'parent %s\n' "$historical_base"
  printf 'parent %s\n' "$historical_head"
  printf 'author public-account <%s> 1700000000 +0000\n' "$PUBLIC_AUTHOR_EMAIL"
  printf 'committer GitHub <noreply@github.com> 1700000000 +0000\n'
  printf 'gpgsig -----BEGIN PGP SIGNATURE-----\n'
  printf ' synthetic-test-signature\n'
  printf ' -----END PGP SIGNATURE-----\n'
  printf '\nMerge pull request #1 from synthetic-account/historical-branch\n\n'
  printf 'Synthetic merge\n'
} > "$HISTORICAL_COMMIT_INPUT"
historical_merge_sha=$(git -C "$HISTORICAL_MERGE_REPO" \
  hash-object -t commit -w --stdin < "$HISTORICAL_COMMIT_INPUT")
git -C "$HISTORICAL_MERGE_REPO" update-ref refs/heads/main \
  "$historical_merge_sha"
if PADO_GITHUB_TRUSTED_HISTORY_SHA="$historical_merge_sha" \
    bash "$AUDIT" "$HISTORICAL_MERGE_REPO" > "$ROOT/result.log" 2>&1; then
  ok "trusted historical GitHub PR merge author email accepted"
else
  bad "trusted historical GitHub PR merge author email was not accepted"
fi
expect_block "untrusted signed merge-shaped public email blocked" \
  "$HISTORICAL_MERGE_REPO"

# Reuse the synthetic GitHub metadata with one parent and a PR suffix.
SQUASH_REPO=$(clone_fixture historical-squash)
squash_commit() {
  {
    printf 'tree %s\n' "$(git -C "$SQUASH_REPO" rev-parse HEAD^{tree})"
    printf 'parent %s\n' "$historical_base"
    printf 'author public-account <%s> 1700000000 +0000\n' "$PUBLIC_AUTHOR_EMAIL"
    printf 'committer GitHub <noreply@github.com> 1700000000 +0000\n'
    if [ "$1" = signed ]; then
      sed -n '/^gpgsig /,/^ -----END PGP SIGNATURE-----$/p' "$HISTORICAL_COMMIT_INPUT"
    fi
    printf '\n%s\n\n%s\n' "$2" "$3"
  } | git -C "$SQUASH_REPO" hash-object -t commit -w --stdin
}
squash=$(squash_commit signed 'Update the guide (#42)' '')
git -C "$SQUASH_REPO" update-ref refs/heads/main "$squash"
PADO_GITHUB_TRUSTED_HISTORY_SHA="$squash" \
  expect_pass "trusted GitHub squash author email accepted" "$SQUASH_REPO"
PADO_GITHUB_TRUSTED_HISTORY_SHA="$historical_base" \
  expect_block "squash outside trusted history blocked" "$SQUASH_REPO"
for scenario in unsigned body-signature missing-number body-email; do
  case "$scenario" in
    unsigned) fake=$(squash_commit unsigned 'Update (#42)' '') ;;
    body-signature) fake=$(squash_commit unsigned 'Update (#42)' 'gpgsig -----BEGIN PGP SIGNATURE-----') ;;
    missing-number) fake=$(squash_commit signed 'Update' '') ;;
    body-email) fake=$(squash_commit signed 'Update (#42)' "author $PUBLIC_AUTHOR_EMAIL") ;;
  esac
  git -C "$SQUASH_REPO" update-ref refs/heads/main "$fake"
  PADO_GITHUB_TRUSTED_HISTORY_SHA="$fake" \
    expect_block "squash $scenario blocked" "$SQUASH_REPO"
done

# A leading-dash filename must never become a grep option.
OPTION_REPO=$(clone_fixture option-name)
OPTION_NAME='--exclude=*'
printf '%s\n' "$TOKEN" > "$OPTION_REPO/$OPTION_NAME"
git -C "$OPTION_REPO" add -- "$OPTION_NAME"
git -C "$OPTION_REPO" commit -qm option-name
expect_block "option-like filename credential blocked" "$OPTION_REPO"

# Scan the symlink target stored in Git, never the checkout target it names.
SYMLINK_REPO=$(clone_fixture symlink)
SYMLINK_TARGET="/$(printf '%s' Users)/synthetic-person/private"
ln -s "$SYMLINK_TARGET" "$SYMLINK_REPO/private-link"
git -C "$SYMLINK_REPO" add private-link
git -C "$SYMLINK_REPO" commit -qm symlink
expect_block "symlink blob local path blocked" "$SYMLINK_REPO"

# NUL bytes must not cause a credential-bearing blob to be skipped.
BINARY_REPO=$(clone_fixture binary)
printf '\0%s\n' "$TOKEN" > "$BINARY_REPO/data.bin"
git -C "$BINARY_REPO" add data.bin
git -C "$BINARY_REPO" commit -qm binary
expect_block "binary blob credential blocked" "$BINARY_REPO"

# Production safety scripts are content, not whole-file exemptions.
EXEMPT_REPO=$(clone_fixture formerly-exempt)
mkdir -p "$EXEMPT_REPO/tools/wip-mirror"
printf '#!/bin/sh\n%s\n' "$TOKEN" > "$EXEMPT_REPO/tools/public-repo-audit.sh"
printf '#!/bin/sh\n%s\n' "$TOKEN" > "$EXEMPT_REPO/tools/wip-mirror/wip-mirror.sh"
git -C "$EXEMPT_REPO" add tools
git -C "$EXEMPT_REPO" commit -qm safety-scripts
expect_block "formerly exempt safety-script credential blocked" "$EXEMPT_REPO"

# Deleting a blob does not remove it from reachable public history.
HISTORY_REPO=$(clone_fixture deleted-history)
printf '%s\n' "$TOKEN" > "$HISTORY_REPO/old-secret.txt"
git -C "$HISTORY_REPO" add old-secret.txt
git -C "$HISTORY_REPO" commit -qm add-old-secret
git -C "$HISTORY_REPO" rm -q old-secret.txt
git -C "$HISTORY_REPO" commit -qm delete-old-secret
expect_block "deleted reachable credential blob blocked" "$HISTORY_REPO"

# Historical sensitive filenames remain public even when their contents are benign.
PATH_HISTORY_REPO=$(clone_fixture deleted-path)
printf 'synthetic fixture\n' > "$PATH_HISTORY_REPO/.env"
git -C "$PATH_HISTORY_REPO" add -f .env
git -C "$PATH_HISTORY_REPO" commit -qm add-sensitive-path
git -C "$PATH_HISTORY_REPO" rm -q .env
git -C "$PATH_HISTORY_REPO" commit -qm delete-sensitive-path
expect_block "deleted reachable sensitive path blocked" "$PATH_HISTORY_REPO"

ENV_DIR_REPO=$(clone_fixture env-directory)
mkdir "$ENV_DIR_REPO/.env.d" || exit 1
printf 'value\n' > "$ENV_DIR_REPO/.env.d/item"
git -C "$ENV_DIR_REPO" add -f .env.d || exit 1
git -C "$ENV_DIR_REPO" commit -qm env-directory || exit 1
expect_block "environment directory blocked" "$ENV_DIR_REPO"

for history in unsafe safe; do
  source_repo=$PATH_HISTORY_REPO
  [ "$history" != safe ] || source_repo=$SAFE_REPO
  shallow_repo="$ROOT/shallow-$history"
  git clone -q --depth=1 "file://$source_repo" "$shallow_repo" 2>/dev/null || exit 1
  expect_failure "$history shallow history blocked with recovery command" "$shallow_repo" "git fetch --unshallow"
  git -C "$shallow_repo" fetch -q --unshallow 2>/dev/null || exit 1
  if [ "$history" = safe ]; then
    expect_pass "safe full history accepted after unshallow" "$shallow_repo"
  else
    expect_failure "forbidden history detected after unshallow" "$shallow_repo" "local-only path"
  fi
done

check_inherited_paths() {
  GIT_DIR="$1/.git" GIT_WORK_TREE="$1" GIT_INDEX_FILE="$1/.git/index" \
    GIT_OBJECT_DIRECTORY="$1/.git/objects" bash "$AUDIT" "$2" > "$ROOT/result.log" 2>&1
  if [ "$?" = "$3" ]; then
    ok "$4"
  else
    bad "$4"
  fi
}
check_inherited_paths "$SAFE_REPO" "$PATH_HISTORY_REPO" 1 "clean caller cannot hide forbidden history"
check_inherited_paths "$PATH_HISTORY_REPO" "$SAFE_REPO" 0 "forbidden caller history ignored"

# A tag can make a tree public without making that tree part of any commit.
TREE_TAG_REPO=$(clone_fixture tree-tag)
tree_blob=$(printf 'synthetic fixture\n' | git -C "$TREE_TAG_REPO" hash-object -w --stdin)
tree_oid=$(printf '100644 blob %s\t.env\0' "$tree_blob" | git -C "$TREE_TAG_REPO" mktree -z)
git -C "$TREE_TAG_REPO" tag tree-only "$tree_oid"
expect_block "tree-only tag sensitive path blocked" "$TREE_TAG_REPO"

RESULT_REPO=$(clone_fixture xcresult)
mkdir -p "$RESULT_REPO/A.xcresult"
printf 'fixture\n' > "$RESULT_REPO/A.xcresult/Info.plist"
git -C "$RESULT_REPO" add -f A.xcresult
git -C "$RESULT_REPO" commit -qm add-bundle
expect_block "root xcresult bundle blocked" "$RESULT_REPO"
git -C "$RESULT_REPO" rm -qr A.xcresult
git -C "$RESULT_REPO" commit -qm delete-bundle
expect_block "deleted xcresult bundle blocked" "$RESULT_REPO"

NESTED_REPO=$(clone_fixture nested-result)
mkdir -p "$NESTED_REPO/nested/A.xcresult/Data"
printf 'fixture\n' > "$NESTED_REPO/nested/A.xcresult/Data/item"
git -C "$NESTED_REPO" add -f nested
git -C "$NESTED_REPO" commit -qm nested-bundle
expect_block "nested xcresult bundle blocked" "$NESTED_REPO"

EXAMPLE_REPO=$(clone_fixture example-result)
mkdir -p "$EXAMPLE_REPO/A.xcresult-example"
printf 'fixture\n' > "$EXAMPLE_REPO/A.xcresult-example/file"
git -C "$EXAMPLE_REPO" add -f A.xcresult-example
git -C "$EXAMPLE_REPO" commit -qm example
expect_pass "xcresult-example directory allowed" "$EXAMPLE_REPO"

# Corrupt only the type lookup. Count invocations separately from its output.
BATCH_BIN="$ROOT/batch-bin"
mkdir "$BATCH_BIN" || exit 1
cat > "$BATCH_BIN/git" <<'STUB'
#!/bin/bash
case "$1 $2" in
  'rev-parse --is-shallow-repository')
    if [ "$PADO_MODE" = shallow-error ]; then
      printf 'false\n'
      exit 9
    fi ;;
  'rev-list --objects') : > "$PADO_TRACE/enumerated" ;;
  'cat-file -t') echo single >> "$PADO_TRACE/calls" ;;
  'cat-file --batch-check=%(objectname) %(objecttype)')
    echo batch >> "$PADO_TRACE/calls"
    rows="$PADO_TRACE/rows"
    "$PADO_REAL_GIT" "$@" > "$rows" || exit 1
    case "$PADO_MODE" in
      partial) head -n 1 "$rows"; exit 9 ;;
      omitted) sed '$d' "$rows" ;;
      missing) sed '1s/ .*/ missing/' "$rows" ;;
      order) awk 'NR == 1 { first = $0; next } { print } NR == 2 { print first }' "$rows" ;;
      extra) cat "$rows"; head -n 1 "$rows" ;;
      truncated) printf '%s' "$(cat "$rows")" ;;
      *) cat "$rows" ;;
    esac
    exit $? ;;
esac
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$BATCH_BIN/git"
check_git_queries() {
  local PATH="$BATCH_BIN:$PATH"
  export PADO_REAL_GIT="$REAL_GIT" PADO_TRACE="$BATCH_BIN" PATH
  PADO_MODE=shallow-error expect_failure "failed shallow query blocked" "$BASE_REPO" "git fetch --unshallow"
  [ ! -e "$BATCH_BIN/enumerated" ] || bad "enumerated before verifying full history"
  for mode in partial omitted missing order extra truncated; do
    PADO_MODE="$mode" expect_failure "batch $mode failed closed" "$BASE_REPO" "PUBLIC-AUDIT FAIL"
  done

  LARGE_REPO="$ROOT/large"
  git init -q "$LARGE_REPO" || exit 1
  {
    printf 'commit refs/heads/large\ncommitter test <test@invalid> 1700000000 +0000\ndata 4\nbulk\n'
    for ((i = 1; i <= 500; i++)); do
      printf 'M 100644 inline files/%d\ndata 4\n%04d\n' "$i" "$i"
    done
    printf '\ndone\n'
  } | git -C "$LARGE_REPO" fast-import --quiet 2>/dev/null || exit 1
  : > "$BATCH_BIN/calls"
  if PADO_MODE=count bash "$AUDIT" "$LARGE_REPO" > "$ROOT/result.log" 2>&1 \
      && [ "$(cat "$BATCH_BIN/calls")" = batch ] && [ "$(wc -l < "$BATCH_BIN/rows")" -ge 500 ]; then
    ok "500+ objects used one batch and no single type queries"
  else
    bad "500+ objects used one batch and no single type queries"
  fi
}
check_git_queries

printf '\nRESULT: PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
