#!/bin/bash
# Offline regression proof for public-repo-audit.sh.
set -eu -o pipefail

# Report only the failing setup step, never Git arguments or fixture paths.
exec 3>&2 2>/dev/null
stage="temporary directory"
finish() {
  if [ "$1" != 0 ] && [ -n "$stage" ]; then
    printf 'FAIL: proof setup (%s, line %s)\n' "$stage" "$2" >&3
  fi
  if [ -n "${ROOT:-}" ]; then rm -rf -- "$ROOT"; fi
}
ROOT=
trap 'finish "$?" "$LINENO"' EXIT

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
AUDIT="$SCRIPT_DIR/public-repo-audit.sh"
TMP_BASE=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P)
ROOT=$(mktemp -d "$TMP_BASE/pado-public-audit.XXXXXX")
export TMPDIR="$ROOT"
unset GITHUB_HEAD_REF GITHUB_REF_NAME PADO_GITHUB_PR_MERGE_SHA PADO_GITHUB_TRUSTED_HISTORY_SHA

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
  git clone -q "$BASE_REPO" "$repo" || return 1
  git -C "$repo" config user.name "pado-test" || return 1
  git -C "$repo" config user.email "pado-test@invalid" || return 1
  printf '%s\n' "$repo"
}

expect_pass() {
  local output
  if output=$(bash "$AUDIT" "$2" 2>&1) && [[ "$output" = *"PUBLIC-AUDIT PASS"* ]] \
      && [[ "$output" != *"PUBLIC-AUDIT FAIL"* ]]; then
    ok "$1"
  else
    bad "$1"
  fi
}

expect_block() {
  expect_failure "$1" "$2" "violates $3"
}

TOKEN="ghp_$(printf 'a%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20)"
PUBLIC_AUTHOR_EMAIL="synthetic-public@""example.test"

expect_failure() {
  local output rc=0
  output=$(bash "$AUDIT" "$2" 2>&1) || rc=$?
  if [ "$rc" = 1 ] && [[ "$output" = *"PUBLIC-AUDIT FAIL"* ]] && [[ "$output" = *"$3"* ]] \
      && [[ "$output" != *"PUBLIC-AUDIT PASS"* ]] \
      && [[ "$output" != *"$PUBLIC_AUTHOR_EMAIL"* && "$output" != *"$TOKEN"* ]] \
      && { [ "$#" = 3 ] || [ "$(grep -Fc "$3" <<< "$output")" = "$4" ]; } \
      && [[ "$output" != *"private-marker"* && "$output" != *"$ROOT"* ]]; then
    ok "$1"
  else
    bad "$1"
  fi
}

# A wrong status or unrelated failure must not satisfy a proof.
check_helpers() {
  local AUDIT="$ROOT/audit-double" mode
  cat > "$AUDIT" <<'STUB'
case "$mode" in
  silent) exit 0 ;;
  wrong) echo 'PUBLIC-AUDIT FAIL: violates personal-path'; exit 1 ;;
  *) echo 'PUBLIC-AUDIT FAIL: violates credential-pattern'; exit "$mode" ;;
esac
STUB
  export mode
  for mode in 2 127 silent wrong; do
    if (
      FAIL=0
      if [ "$mode" = silent ]; then
        expect_pass stub "$ROOT"
      else
        expect_block stub "$ROOT" credential-pattern
      fi
      [ "$FAIL" = 1 ]
    ) >/dev/null; then
      ok "helper rejects $mode result"
    else
      bad "helper rejects $mode result"
    fi
  done
}
check_helpers

# A conventional root test suite is publishable source, not local scratch.
stage="baseline and names"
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
    email) rule=non-noreply-email; filename="private-marker $PUBLIC_AUTHOR_EMAIL" ;;
    token) rule=credential-pattern; filename="private-marker $TOKEN" ;;
    newline) rule=non-noreply-email; filename=$'private-marker\n'"$PUBLIC_AUTHOR_EMAIL" ;;
    windows) rule=personal-path; filename='C:\''Users\private-marker' ;;
  esac
  : 2>/dev/null > "$NAME_REPO/$filename" || exit 1
  git -C "$NAME_REPO" add -A 2>/dev/null || exit 1
  git -C "$NAME_REPO" commit -qm add-name 2>/dev/null || exit 1
  expect_failure "empty file with $kind in name blocked and redacted" "$NAME_REPO" "violates $rule"
  if [ "$kind" = email ] || [ "$kind" = token ]; then
    rm -- "$NAME_REPO/$filename" 2>/dev/null || exit 1
    git -C "$NAME_REPO" commit -qam delete-name 2>/dev/null || exit 1
    expect_failure "deleted $kind name blocked and redacted" "$NAME_REPO" "violates $rule"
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

stage="branch and tag names"
for kind in heads remotes tags annotated token head-env ref-env; do
  ref_repo=$(clone_fixture "ref-$kind")
  ref_name="private-marker/$PUBLIC_AUTHOR_EMAIL"
  rule=non-noreply-email
  case "$kind" in
    heads|remotes|tags) git -C "$ref_repo" update-ref "refs/$kind/$ref_name" HEAD ;;
    annotated) git -C "$ref_repo" tag -a "$ref_name" -m annotated ;;
    token)
      git -C "$ref_repo" branch "private-marker/$TOKEN"
      rule=credential-pattern ;;
    head-env) export GITHUB_HEAD_REF="$ref_name" ;;
    ref-env) export GITHUB_REF_NAME="$ref_name" ;;
  esac
  expect_failure "unsafe $kind name blocked and redacted" "$ref_repo" \
    "branch or tag name violates $rule (name omitted)"
  unset GITHUB_HEAD_REF GITHUB_REF_NAME
done

icon="AppIcon@""2x.png"
logo="logo@""3x.jpg"
disk="dis""k-configuration-backup.sh"
task="tas""k-1234567890-abcdefghijklmnop.txt"
git -C "$SAFE_REPO" branch "한글/$disk"
git -C "$SAFE_REPO" tag "release/$icon"
GITHUB_HEAD_REF="ordinary/한글" GITHUB_REF_NAME="test@""users.noreply.github.com" \
  expect_pass "ordinary, Korean, asset and noreply refs accepted" "$SAFE_REPO"

# Use one synthetic tree tag per row so no other name can mask a miss.
stage="name table"
table_repo=$(clone_fixture table)
table_blob=$(git -C "$table_repo" rev-parse HEAD:README.md)
table_tree=$(git -C "$table_repo" rev-parse HEAD^{tree})
check_name() {
  local entry="100644 blob $table_blob" tree
  if [ "$1" = folder ]; then entry="040000 tree $table_tree"; fi
  tree=$(printf '%s\t%s\0' "$entry" "$2" | git -C "$table_repo" mktree -z)
  git -C "$table_repo" update-ref refs/tags/row "$tree"
  if [ "$3" = safe ]; then
    expect_pass "$4" "$table_repo"
  else
    expect_block "$4" "$table_repo" "$3"
  fi
}
suffix=Abcdefghijklmnopqrst
lower=abcdefghijklmnopqrst
for family in aws github openai google slack-b slack-a slack-p slack-r slack-s private; do
  case "$family" in
    aws) key="AK""IA1234567890123456" ;;
    github) key=$TOKEN ;;
    openai) key="sk-$suffix" ;;
    google) key="AIza$suffix" ;;
    slack-*) key="xox${family#slack-}-$suffix" ;;
    private) key="BEGIN TEST PRIVATE"" KEY" ;;
  esac
  for position in start underscore dash dot space letter folder; do
    case "$position" in
      start|folder) prefix= ;;
      underscore) prefix=_ ;;
      dash) prefix=- ;;
      dot) prefix=. ;;
      space) prefix="a " ;;
      letter) prefix=a ;;
    esac
    check_name "$position" "$prefix$key" credential-pattern "$family at $position blocked"
  done
done
for position in start middle end extension subdomain plus numeric repeated mixed boundary case partial; do
  case "$position" in
    start) item="$PUBLIC_AUTHOR_EMAIL copy" ;;
    middle) item="a $PUBLIC_AUTHOR_EMAIL b" ;;
    end) item="a $PUBLIC_AUTHOR_EMAIL" ;;
    extension) item="$PUBLIC_AUTHOR_EMAIL.txt" ;;
    subdomain) item="test@""sub.example.test" ;;
    plus) item="test+alias@""example.test" ;;
    numeric) item="test@""2x.test" ;;
    repeated) item="$icon@""example.test" ;;
    mixed) item="$icon $PUBLIC_AUTHOR_EMAIL" ;;
    boundary) item="${icon}_copy" ;;
    case) item="test@""Users.noreply.github.com" ;;
    partial) item="test@""users.noreply.github.com.test" ;;
  esac
  check_name file "$item" non-noreply-email "email $position blocked"
done
for item in "sk-$lower" "_sk-$lower" "a-sk-$lower" "a.sk-$lower" "a sk-$lower" \
    "ask-${lower}123456789012" "ask-or-v1-${lower}123456789012" "2sk-$suffix" "$disk sk-$lower" "${disk%.sh}-sk-$lower"; do
  check_name file "$item" credential-pattern "independent or mixed-case key blocked"
done
for item in "$icon" "$logo" "$disk" "$task" "2sk-$lower" "$icon $logo" \
    "a@""4x.JpEg" "a@""1x.gif" "a@""2x.webp" "a@""3x.heic" "a@""9x.SVG"; do
  check_name file "$item" safe "ordinary asset or compound word accepted"
done
for item in "$icon" "$disk"; do
  blob=$(printf '%s\n' "$item" | git -C "$table_repo" hash-object -w --stdin)
  git -C "$table_repo" update-ref refs/tags/row "$blob"
  rule=credential-pattern
  if [ "$item" = "$icon" ]; then rule=non-noreply-email; fi
  expect_block "name exception denied in blob" "$table_repo" "$rule"
done

stage="email allowlist and counts"
allowed_repo=$(clone_fixture allowed-mail)
printf '%s\n' "git@""github.com" "bot@""users.noreply.github.com" "noreply@""github.com" \
  "noreply@""anthropic.com" "noreply@""openai.com" > "$allowed_repo/mail"
git -C "$allowed_repo" add mail
git -C "$allowed_repo" commit -qm allowed
expect_pass "exact email allowlist accepted" "$allowed_repo"
mail_repo=$(clone_fixture email-counts)
for kind in many two trailing; do
  case "$kind" in
    many) awk -v mail="$PUBLIC_AUTHOR_EMAIL" 'BEGIN {for(i=0;i<1000;i++) print i mail}' > "$mail_repo/first" ;;
    two) printf '%s\n' "$PUBLIC_AUTHOR_EMAIL" > "$mail_repo/second" ;;
    trailing)
      mail_repo=$(clone_fixture trailing-email)
      awk 'BEGIN {for(i=0;i<1000;i++) print i "@users.noreply.github.com"}' > "$mail_repo/first"
      printf '%s\n' "$PUBLIC_AUTHOR_EMAIL" >> "$mail_repo/first" ;;
  esac
  git -C "$mail_repo" add -A
  git -C "$mail_repo" commit -qm "$kind"
  count=1
  if [ "$kind" = two ]; then count=2; fi
  expect_failure "$kind emails reported once per object" "$mail_repo" "violates non-noreply-email" "$count"
done

stage="enumeration errors"
# Enumeration errors must fail closed instead of producing an empty scan set.
ENUM_BIN="$ROOT/enum-bin"
ENUM_MARKER="$ROOT/object-enumeration-failed"
REAL_GIT=$(command -v git)
mkdir -p "$ENUM_BIN"
cat > "$ENUM_BIN/git" <<'STUB'
#!/bin/bash
case "$PADO_ENUM_COMMAND:$1 $2" in
  'rev-list:rev-list --objects'|for-each-ref:for-each-ref\ *)
    : > "$PADO_ENUM_MARKER"
    exit 9 ;;
esac
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$ENUM_BIN/git"
for command in rev-list for-each-ref; do
  reason="could not enumerate reachable objects"
  if [ "$command" = for-each-ref ]; then reason="could not enumerate branch or tag names"; fi
  PADO_REAL_GIT="$REAL_GIT" PADO_ENUM_MARKER="$ENUM_MARKER-$command" PADO_ENUM_COMMAND="$command" \
    PATH="$ENUM_BIN:$PATH" expect_failure "$command error failed closed" "$BASE_REPO" "$reason"
  [ -e "$ENUM_MARKER-$command" ] || bad "$command failure fixture did not execute"
done

# Only inject after reading the intended fixture, even for partial output.
stage="email extraction errors"
EMAIL_BIN="$ROOT/email-bin"
mkdir -p "$EMAIL_BIN"
cat > "$EMAIL_BIN/grep" <<'STUB'
#!/bin/bash
input=${!#}
case "$PADO_EMAIL_TYPE:$input" in
  tree:*/names) expected=README.md ;;
  blob:*/object) expected=baseline ;;
  *) exec "$PADO_REAL_GREP" "$@" ;;
esac
for arg in "$@"; do
  if [ "$arg" = "-Eo" ] && [ "$(head -n 1 "$input")" = "$expected" ]; then
    : > "$PADO_EMAIL_MARKER"
    printf '%s\n' 'test@users.noreply.github.com'
    exit 2
  fi
done
exec "$PADO_REAL_GREP" "$@"
STUB
chmod +x "$EMAIL_BIN/grep"
for type in tree blob; do
  marker="$ROOT/email-grep-$type"
  PADO_REAL_GREP="$(command -v grep)" PADO_EMAIL_MARKER="$marker" PADO_EMAIL_TYPE="$type" \
    PATH="$EMAIL_BIN:$PATH" expect_failure "$type email extraction error failed closed" \
      "$BASE_REPO" "could not inspect reachable $type"
  [ -e "$marker" ] || bad "$type email extraction failure fixture did not execute"
done

# A result file that cannot be opened must not read as "no matches".
stage="unwritable result files"
OPEN_BIN="$ROOT/open-bin"
mkdir -p "$OPEN_BIN"
cat > "$OPEN_BIN/git" <<'STUB'
#!/bin/bash
mkdir -p "${GIT_GRAFT_FILE%/*}/$PADO_BLOCKED_RESULT"
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$OPEN_BIN/git"
for result in emails keys; do
  PADO_REAL_GIT="$REAL_GIT" PADO_BLOCKED_RESULT="$result" PATH="$OPEN_BIN:$PATH" \
    expect_failure "unwritable $result file failed closed" "$BASE_REPO" "could not inspect reachable tree"
done

stage="GitHub merge metadata"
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
expect_block "unapproved public commit email blocked" "$MERGE_REPO" non-noreply-email
PADO_GITHUB_PR_MERGE_SHA="$merge_sha" \
  expect_pass "exact GitHub PR merge author email accepted" "$MERGE_REPO"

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
PADO_GITHUB_TRUSTED_HISTORY_SHA="$historical_merge_sha" \
  expect_pass "trusted historical GitHub PR merge author email accepted" "$HISTORICAL_MERGE_REPO"
expect_block "untrusted signed merge-shaped public email blocked" \
  "$HISTORICAL_MERGE_REPO" non-noreply-email

# A replacement can forge ancestry without changing the trusted commit ID.
boundary=$(git -C "$HISTORICAL_MERGE_REPO" commit-tree "$historical_tree" -p "$historical_base" -m boundary)
git -C "$HISTORICAL_MERGE_REPO" replace --graft "$boundary" "$historical_merge_sha"
PADO_GITHUB_TRUSTED_HISTORY_SHA="$boundary" \
  expect_block "forged trusted ancestry blocked" "$HISTORICAL_MERGE_REPO" non-noreply-email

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
  expect_block "squash outside trusted history blocked" "$SQUASH_REPO" non-noreply-email
for scenario in unsigned body-signature missing-number body-email; do
  case "$scenario" in
    unsigned) fake=$(squash_commit unsigned 'Update (#42)' '') ;;
    body-signature) fake=$(squash_commit unsigned 'Update (#42)' 'gpgsig -----BEGIN PGP SIGNATURE-----') ;;
    missing-number) fake=$(squash_commit signed 'Update' '') ;;
    body-email) fake=$(squash_commit signed 'Update (#42)' "author $PUBLIC_AUTHOR_EMAIL") ;;
  esac
  git -C "$SQUASH_REPO" update-ref refs/heads/main "$fake"
  PADO_GITHUB_TRUSTED_HISTORY_SHA="$fake" \
    expect_block "squash $scenario blocked" "$SQUASH_REPO" non-noreply-email
done

stage="blob contents"
# A leading-dash filename must never become a grep option.
OPTION_REPO=$(clone_fixture option-name)
OPTION_NAME='--exclude=*'
printf '%s\n' "$TOKEN" > "$OPTION_REPO/$OPTION_NAME"
git -C "$OPTION_REPO" add -- "$OPTION_NAME"
git -C "$OPTION_REPO" commit -qm option-name
expect_block "option-like filename credential blocked" "$OPTION_REPO" credential-pattern

# Scan the symlink target stored in Git, never the checkout target it names.
SYMLINK_REPO=$(clone_fixture symlink)
SYMLINK_TARGET="/$(printf '%s' Users)/synthetic-person/private"
ln -s "$SYMLINK_TARGET" "$SYMLINK_REPO/private-link"
git -C "$SYMLINK_REPO" add private-link
git -C "$SYMLINK_REPO" commit -qm symlink
expect_block "symlink blob local path blocked" "$SYMLINK_REPO" personal-path

# NUL bytes must not cause a credential-bearing blob to be skipped.
BINARY_REPO=$(clone_fixture binary)
printf '\0%s\n' "$TOKEN" > "$BINARY_REPO/data.bin"
git -C "$BINARY_REPO" add data.bin
git -C "$BINARY_REPO" commit -qm binary
expect_block "binary blob credential blocked" "$BINARY_REPO" credential-pattern

# Production safety scripts are content, not whole-file exemptions.
EXEMPT_REPO=$(clone_fixture formerly-exempt)
mkdir -p "$EXEMPT_REPO/tools/wip-mirror"
printf '#!/bin/sh\n%s\n' "$TOKEN" > "$EXEMPT_REPO/tools/public-repo-audit.sh"
printf '#!/bin/sh\n%s\n' "$TOKEN" > "$EXEMPT_REPO/tools/wip-mirror/wip-mirror.sh"
git -C "$EXEMPT_REPO" add tools
git -C "$EXEMPT_REPO" commit -qm safety-scripts
expect_block "formerly exempt safety-script credential blocked" "$EXEMPT_REPO" credential-pattern

# Deleting a blob does not remove it from reachable public history.
HISTORY_REPO=$(clone_fixture deleted-history)
printf '%s\n' "$TOKEN" > "$HISTORY_REPO/old-secret.txt"
git -C "$HISTORY_REPO" add old-secret.txt
git -C "$HISTORY_REPO" commit -qm add-old-secret
git -C "$HISTORY_REPO" rm -q old-secret.txt
git -C "$HISTORY_REPO" commit -qm delete-old-secret
expect_block "deleted reachable credential blob blocked" "$HISTORY_REPO" credential-pattern

stage="local history overrides"
git -C "$HISTORY_REPO" replace --graft HEAD
GIT_NO_REPLACE_OBJECTS=0 expect_block "replacement graft ignored" "$HISTORY_REPO" credential-pattern
git -C "$HISTORY_REPO" replace -d HEAD >/dev/null
git -C "$HISTORY_REPO" rev-parse HEAD > "$HISTORY_REPO/.git/info/grafts"
expect_block "local graft file ignored" "$HISTORY_REPO" credential-pattern
git -C "$BINARY_REPO" replace HEAD:data.bin HEAD:README.md
expect_block "blob replacement ignored" "$BINARY_REPO" credential-pattern
replacement=$(printf '%s\n' "$TOKEN" | git -C "$BASE_REPO" hash-object -w --stdin)
git -C "$BASE_REPO" replace HEAD:README.md "$replacement"
expect_block "replacement ref itself scanned" "$BASE_REPO" credential-pattern
git -C "$BASE_REPO" replace -d HEAD:README.md >/dev/null

stage="local paths"
# Historical sensitive filenames remain public even when their contents are benign.
PATH_HISTORY_REPO=$(clone_fixture deleted-path)
printf 'synthetic fixture\n' > "$PATH_HISTORY_REPO/.env"
git -C "$PATH_HISTORY_REPO" add -f .env
git -C "$PATH_HISTORY_REPO" commit -qm add-sensitive-path
git -C "$PATH_HISTORY_REPO" rm -q .env
git -C "$PATH_HISTORY_REPO" commit -qm delete-sensitive-path
expect_failure "deleted reachable sensitive path blocked" "$PATH_HISTORY_REPO" "local-only path"

for env_dir in .env.d .env sub/.env sub/.envoy; do
  ENV_DIR_REPO=$(clone_fixture "env-directory-${env_dir//\//-}")
  mkdir -p "$ENV_DIR_REPO/$env_dir" || exit 1
  printf 'value\n' > "$ENV_DIR_REPO/$env_dir/item"
  git -C "$ENV_DIR_REPO" add -f "$env_dir" || exit 1
  git -C "$ENV_DIR_REPO" commit -qm env-directory || exit 1
  if [ "$env_dir" = sub/.envoy ]; then
    expect_pass "directory with a similar name accepted" "$ENV_DIR_REPO"
  else
    expect_failure "environment directory $env_dir blocked" "$ENV_DIR_REPO" "local-only path"
  fi
done

for history in unsafe safe; do
  source_repo=$PATH_HISTORY_REPO
  [ "$history" != safe ] || source_repo=$SAFE_REPO
  shallow_repo="$ROOT/shallow-$history"
  stage="shallow clone"
  git clone -q --no-local --depth=1 "$source_repo" "$shallow_repo" 2>/dev/null || exit 1
  expect_failure "$history shallow history blocked with recovery command" "$shallow_repo" "git fetch --unshallow"
  stage="unshallow"
  git -C "$shallow_repo" fetch -q --unshallow 2>/dev/null || exit 1
  if [ "$history" = safe ]; then
    expect_pass "safe full history accepted after unshallow" "$shallow_repo"
  else
    expect_failure "forbidden history detected after unshallow" "$shallow_repo" "local-only path"
  fi
done

check_inherited_paths() {
  local caller=$1
  shift
  GIT_DIR="$caller/.git" GIT_WORK_TREE="$caller" GIT_INDEX_FILE="$caller/.git/index" \
    GIT_OBJECT_DIRECTORY="$caller/.git/objects" "$@"
}
stage="inherited repository paths"
check_inherited_paths "$SAFE_REPO" expect_failure "clean caller cannot hide forbidden history" \
  "$PATH_HISTORY_REPO" "local-only path"
check_inherited_paths "$PATH_HISTORY_REPO" expect_pass "forbidden caller history ignored" "$SAFE_REPO"

stage="tree tags and bundles"
# A tag can make a tree public without making that tree part of any commit.
TREE_TAG_REPO=$(clone_fixture tree-tag)
tree_blob=$(printf 'synthetic fixture\n' | git -C "$TREE_TAG_REPO" hash-object -w --stdin)
tree_oid=$(printf '100644 blob %s\t.env\0' "$tree_blob" | git -C "$TREE_TAG_REPO" mktree -z)
git -C "$TREE_TAG_REPO" tag tree-only "$tree_oid"
expect_failure "tree-only tag sensitive path blocked" "$TREE_TAG_REPO" "local-only path"

RESULT_REPO=$(clone_fixture xcresult)
mkdir -p "$RESULT_REPO/A.xcresult"
printf 'fixture\n' > "$RESULT_REPO/A.xcresult/Info.plist"
git -C "$RESULT_REPO" add -f A.xcresult
git -C "$RESULT_REPO" commit -qm add-bundle
expect_failure "root xcresult bundle blocked" "$RESULT_REPO" "local-only path"
git -C "$RESULT_REPO" rm -qr A.xcresult
git -C "$RESULT_REPO" commit -qm delete-bundle
expect_failure "deleted xcresult bundle blocked" "$RESULT_REPO" "local-only path"

NESTED_REPO=$(clone_fixture nested-result)
mkdir -p "$NESTED_REPO/nested/A.xcresult/Data"
printf 'fixture\n' > "$NESTED_REPO/nested/A.xcresult/Data/item"
git -C "$NESTED_REPO" add -f nested
git -C "$NESTED_REPO" commit -qm nested-bundle
expect_failure "nested xcresult bundle blocked" "$NESTED_REPO" "local-only path"

EXAMPLE_REPO=$(clone_fixture example-result)
mkdir -p "$EXAMPLE_REPO/A.xcresult-example"
printf 'fixture\n' > "$EXAMPLE_REPO/A.xcresult-example/file"
git -C "$EXAMPLE_REPO" add -f A.xcresult-example
git -C "$EXAMPLE_REPO" commit -qm example
expect_pass "xcresult-example directory allowed" "$EXAMPLE_REPO"

stage="Git queries"
# Corrupt only the type lookup. Count invocations separately from its output.
BATCH_BIN="$ROOT/batch-bin"
mkdir "$BATCH_BIN" || exit 1
cat > "$BATCH_BIN/git" <<'STUB'
#!/bin/bash
if [ "$PADO_MODE" = count ]; then
  if [ "$GIT_NO_REPLACE_OBJECTS" != 1 ] || [ -e "$GIT_GRAFT_FILE" ] \
      || [[ "$GIT_GRAFT_FILE" != "$TMPDIR"/pado-public-audit.*/* ]]; then
    : > "$PADO_TRACE/override"
  fi
  if [ "$1" = for-each-ref ]; then echo refs >> "$PADO_TRACE/refs"; fi
fi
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
    PADO_MODE="$mode" expect_failure "batch $mode failed closed" "$BASE_REPO" "could not verify reachable object types"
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
  GIT_NO_REPLACE_OBJECTS=0 GIT_GRAFT_FILE="$BATCH_BIN/rows" PADO_MODE=count \
    PADO_GITHUB_TRUSTED_HISTORY_SHA=refs/heads/large expect_pass "large history accepted" "$LARGE_REPO"
  [ ! -e "$BATCH_BIN/override" ] || bad "Git queried with local history overrides"
  [ "$(cat "$BATCH_BIN/refs")" = refs ] || bad "branch and tag enumeration count"
  if [ "$(cat "$BATCH_BIN/calls")" = batch ] && [ "$(wc -l < "$BATCH_BIN/rows")" -ge 500 ]; then
    ok "500+ objects used one batch and no single type queries"
  else
    bad "500+ objects used one batch and no single type queries"
  fi
}
check_git_queries

stage=
printf '\nRESULT: PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
