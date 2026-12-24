#!/bin/bash
# Fail when any reachable public Git object contains local-only artifacts or identity leaks.
set -u

if [ "$#" -gt 1 ]; then
  printf 'usage: %s [repository-directory]\n' "$0" >&2
  exit 2
fi

if [ "$#" -eq 1 ]; then
  START_DIR=$1
else
  SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
  START_DIR=$SCRIPT_DIR
fi

# Clear repository overrides before Git runs. Keep transport and auth settings.
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH GIT_NAMESPACE \
  GIT_GRAFT_FILE GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_NO_REPLACE_OBJECTS \
  GIT_PREFIX GIT_CONFIG GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM

# Injected settings can also redirect the repository. File-based settings are
# the repository's own business, and a missing path is reported below.
layout=$(git -C "$START_DIR" config --show-scope --name-only --get-regexp \
  '^core\.(worktree|bare)$' 2>/dev/null)
while IFS= read -r setting; do
  case "$setting" in
    command[[:space:]]*)
      printf 'PUBLIC-AUDIT FAIL: injected Git settings override the repository layout\n' >&2
      exit 1
      ;;
  esac
done <<< "$layout"

ROOT=$(git -C "$START_DIR" rev-parse --show-toplevel 2>/dev/null) || exit 1
cd "$ROOT" || exit 1

if ! shallow=$(git rev-parse --is-shallow-repository 2>/dev/null) || [ "$shallow" != false ]; then
  printf 'PUBLIC-AUDIT FAIL: cannot audit shallow or unverified history. Fetch full history with git fetch --unshallow.\n' >&2
  exit 1
fi

TMP_WORK=$(mktemp -d "${TMPDIR:-/tmp}/pado-public-audit.XXXXXX") || exit 1
trap 'rm -rf -- "$TMP_WORK"' EXIT

FAIL=0
PATH_FAILURE_REPORTED=0
TRUSTED_HISTORY_SHA=

if [ -n "${PADO_GITHUB_TRUSTED_HISTORY_SHA:-}" ]; then
  if ! TRUSTED_HISTORY_SHA=$(git rev-parse --verify \
      "${PADO_GITHUB_TRUSTED_HISTORY_SHA}^{commit}" 2>/dev/null); then
    printf 'PUBLIC-AUDIT FAIL: trusted history boundary is not a commit\n' >&2
    exit 1
  fi
else
  if DEFAULT_REMOTE_REF=$(git symbolic-ref --quiet \
      refs/remotes/origin/HEAD 2>/dev/null); then
    TRUSTED_HISTORY_SHA=$(git rev-parse --verify \
      "${DEFAULT_REMOTE_REF}^{commit}" 2>/dev/null) || TRUSTED_HISTORY_SHA=
  elif git rev-parse --verify refs/heads/main^{commit} >/dev/null 2>&1; then
    TRUSTED_HISTORY_SHA=$(git rev-parse --verify refs/heads/main^{commit}) \
      || TRUSTED_HISTORY_SHA=
  fi
fi

short_oid() {
  printf '%s\n' "${1%${1#????????????}}"
}

fail_object() {
  object_id=$1
  object_type=$2
  rule=$3
  printf 'PUBLIC-AUDIT FAIL: reachable %s %s violates %s (matched value omitted)\n' \
    "$object_type" "$(short_oid "$object_id")" "$rule" >&2
  FAIL=1
}

fail_scan() {
  object_id=$1
  object_type=$2
  printf 'PUBLIC-AUDIT FAIL: could not inspect reachable %s %s\n' \
    "$object_type" "$(short_oid "$object_id")" >&2
  FAIL=1
}

fail_path_once() {
  tree=$1
  if [ "$PATH_FAILURE_REPORTED" = 0 ]; then
    printf 'PUBLIC-AUDIT FAIL: reachable tree %s contains a local-only path (path omitted)\n' \
      "$(short_oid "$tree")" >&2
    PATH_FAILURE_REPORTED=1
  fi
  FAIL=1
}

is_current_github_pr_merge() {
  object_id=$1
  [ -n "${PADO_GITHUB_PR_MERGE_SHA:-}" ] || return 1
  [ "$object_id" = "$PADO_GITHUB_PR_MERGE_SHA" ] || return 1
  [ "$(git show -s --format='%ce' "$object_id" 2>/dev/null)" = "noreply@github.com" ] \
    || return 1
  subject=$(git show -s --format='%s' "$object_id" 2>/dev/null) || return 1
  printf '%s\n' "$subject" \
    | LC_ALL=C grep -qE '^Merge [0-9a-f]{40} into [0-9a-f]{40}$'
}

is_historical_github_pr_merge() {
  object_id=$1
  [ -n "$TRUSTED_HISTORY_SHA" ] || return 1
  git merge-base --is-ancestor "$object_id" "$TRUSTED_HISTORY_SHA" \
    >/dev/null 2>&1 || return 1
  [ "$(git show -s --format='%cn' "$object_id" 2>/dev/null)" = "GitHub" ] \
    || return 1
  [ "$(git show -s --format='%ce' "$object_id" 2>/dev/null)" = "noreply@github.com" ] \
    || return 1
  parents=$(git show -s --format='%P' "$object_id" 2>/dev/null) || return 1
  set -- $parents
  subject=$(git show -s --format='%s' "$object_id" 2>/dev/null) || return 1
  case "$#" in
    1) pattern='^.+ \(#[1-9][0-9]*\)$' ;;
    2) pattern='^Merge pull request #[1-9][0-9]* from [^[:space:]]+/[^[:space:]]+$' ;;
    *) return 1 ;;
  esac
  printf '%s\n' "$subject" | LC_ALL=C grep -qE "$pattern" || return 1
  # Only the commit header counts. The trusted boundary supplies provenance.
  LC_ALL=C sed '/^$/q' "$OBJECT_FILE" \
    | LC_ALL=C grep -a -q '^gpgsig -----BEGIN PGP SIGNATURE-----$'
}

is_allowed_github_pr_merge_author() {
  object_id=$1
  is_current_github_pr_merge "$object_id" \
    || is_historical_github_pr_merge "$object_id"
}

# Split scanner literals so this script remains subject to its own rules.
MAC_HOME="/""Users/"
LINUX_HOME="/""home/"
WINDOWS_HOME='[A-Za-z]:\\'"Users"'\\'
WINDOWS_PATH_PATTERN="${WINDOWS_HOME}[^\\[:space:][][^\\[:space:]]*"
PERSONAL_PATH_PATTERN="(${MAC_HOME}[^/[:space:][][^/[:space:]]*|${LINUX_HOME}[^/[:space:][][^/[:space:]]*|$WINDOWS_PATH_PATTERN)"

AWS_PREFIX="AK""IA"
GH_PREFIX="gh""p_"
OPENAI_PREFIX="s""k-"
GOOGLE_PREFIX="AI""za"
SLACK_PREFIX="xo""x"
PRIVATE_KEY_WORDS="PRIVATE"" KEY"
CREDENTIAL_PATTERN="(${AWS_PREFIX}[0-9A-Z]{16}|${GH_PREFIX}[A-Za-z0-9]{20,}|${OPENAI_PREFIX}[A-Za-z0-9_-]{20,}|${GOOGLE_PREFIX}[A-Za-z0-9_-]{10,}|${SLACK_PREFIX}[baprs]-[A-Za-z0-9-]{10,}|BEGIN [A-Z ]*${PRIVATE_KEY_WORDS})"
EMAIL_PATTERN='[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}'

scan_pattern() {
  LC_ALL=C grep -a -qE "$1" "$2" 2>/dev/null
  case "$?" in
    0) fail_object "$object_id" "$object_type" "$3" ;;
    1) ;;
    *) fail_scan "$object_id" "$object_type" ;;
  esac
}

scan_emails() {
  local emails email
  emails=$(LC_ALL=C grep -a -Eo "$EMAIL_PATTERN" "$1" 2>/dev/null)
  case "$?" in
    0|1) ;;
    *) fail_scan "$object_id" "$object_type" ;;
  esac
  for email in $emails; do
    case "$email" in
      git@github.com|*@users.noreply.github.com|noreply@github.com|noreply@anthropic.com|noreply@openai.com) ;;
      *) fail_object "$object_id" "$object_type" "non-noreply-email" ;;
    esac
  done
}

scan_tree() {
  local LC_ALL=C entry path names="$TMP_WORK/names"
  # Each subtree is itself a reachable object. Read its direct entries once.
  if ! git ls-tree -z --full-tree "$object_id" > "$TMP_WORK/tree" 2>/dev/null; then
    fail_scan "$object_id" tree
    return
  fi
  while IFS= read -r -d '' entry; do
    path=${entry#*$'\t'}
    printf '%s\n' "$path" || { fail_scan "$object_id" tree; return; }
    case "$entry" in '040000 tree '*) path="$path/" ;; esac
    case "$path" in
      PLANS/|RESEARCH/|.pado-local/|*.xcresult/|.env.*/) fail_path_once "$object_id" ;;
      tools/)
        # Only this rule spans multiple directory components.
        if ! git ls-tree -d -z --full-tree "$object_id" -- tools/wip-mirror/run \
            > "$TMP_WORK/run-tree" 2>/dev/null; then
          fail_scan "$object_id" tree
        elif [ -s "$TMP_WORK/run-tree" ]; then
          fail_path_once "$object_id"
        fi ;;
      */) ;;
      *.log|*.pem|*.key|*.p12|*.mobileprovision|*.xcresult|.DS_Store|.env|.env.*)
        fail_path_once "$object_id" ;;
    esac
  done < "$TMP_WORK/tree" > "$names" || { fail_scan "$object_id" tree; return; }

  # Only a Windows absolute path can appear inside a single Git name.
  scan_pattern "$WINDOWS_PATH_PATTERN" "$names" personal-path
  scan_pattern "$CREDENTIAL_PATTERN" "$names" credential-pattern
  scan_emails "$names"
}

validate_types() {
  local oid row
  while IFS= read -r oid; do
    IFS= read -r row <&3 || return 1
    case "$row" in
      "$oid tree"|"$oid blob"|"$oid commit"|"$oid tag") ;;
      *) return 1 ;;
    esac
  done < "$OBJECTS"
  # Reject extra rows, including an unterminated tail.
  if IFS= read -r row <&3 || [ -n "$row" ]; then
    return 1
  fi
}

OBJECTS="$TMP_WORK/objects"
TYPES="$TMP_WORK/types"
OBJECTS_UNSORTED="$TMP_WORK/objects-unsorted"
if ! git rev-list --objects --all --no-object-names > "$OBJECTS_UNSORTED" 2>/dev/null; then
  printf 'PUBLIC-AUDIT FAIL: could not enumerate reachable objects\n' >&2
  exit 1
fi
if ! sort -u "$OBJECTS_UNSORTED" > "$OBJECTS"; then
  printf 'PUBLIC-AUDIT FAIL: could not prepare reachable object list\n' >&2
  exit 1
fi
if ! git cat-file --batch-check='%(objectname) %(objecttype)' < "$OBJECTS" > "$TYPES" 2>/dev/null \
    || ! validate_types 3< "$TYPES"; then
  printf 'PUBLIC-AUDIT FAIL: could not verify reachable object types\n' >&2
  exit 1
fi

# Object policy: inspect paths from every reachable tree, including tree-only
# tags, and raw bytes from blobs, commits, and annotated tags.
while read -r object_id object_type; do
  if [ "$object_type" = tree ]; then
    scan_tree
    continue
  fi

  OBJECT_FILE="$TMP_WORK/object"
  if ! git cat-file "$object_type" "$object_id" > "$OBJECT_FILE" 2>/dev/null; then
    fail_scan "$object_id" "$object_type"
    continue
  fi

  scan_pattern "$PERSONAL_PATH_PATTERN" "$OBJECT_FILE" personal-path
  scan_pattern "$CREDENTIAL_PATTERN" "$OBJECT_FILE" credential-pattern

  EMAIL_FILE="$OBJECT_FILE"
  if [ "$object_type" = "commit" ] \
      && is_allowed_github_pr_merge_author "$object_id"; then
    EMAIL_FILE="$TMP_WORK/email-object"
    if ! LC_ALL=C sed '1,/^$/s/^author .*$/author GitHub PR merge <noreply@github.com>/' \
        "$OBJECT_FILE" > "$EMAIL_FILE"; then
      fail_scan "$object_id" "$object_type"
      continue
    fi
  fi

  scan_emails "$EMAIL_FILE"
done < "$TYPES"

if [ "$FAIL" = 0 ]; then
  printf 'PUBLIC-AUDIT PASS: all reachable Git paths, objects, and metadata are public-safe\n'
fi

exit "$FAIL"
