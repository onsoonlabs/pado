#!/bin/bash
# pado wip-mirror — copy a repository snapshot to an explicitly approved private remote.
#
# Usage: wip-mirror.sh <repo-path> [remote-name]   (defaults to "origin")
#
# Exit codes: 0 mirrored / 3 precondition stop / 4 secret gate / 1 other error
#             5 mirrored without nested repository contents
set -u

umask 077

# Only explicit diagnostics and the snapshot SHA may reach the caller.
exec 4>&2 5>&1 >/dev/null 2>&1
log_ready=0
SECRET_PATTERN="(^|[^A-Za-z0-9_])(sk-[A-Za-z0-9_-]{8,}|ghp_[A-Za-z0-9]{20,}|AIza[A-Za-z0-9_-]{10,}|xox[baprs]-)|PRIVATE"" KEY|(api[_-]?key|secret|token|password)[[:space:]]*[:=][[:space:]]*['\"]?[^[:space:]'\"]{12,}"
# Paths stay out of diagnostics if they carry a key anywhere, an address or a URL.
PRIVATE_NAME_PATTERN="$SECRET_PATTERN|AK""IA[0-9A-Z]{16}|ghp_[A-Za-z0-9]{20,}|sk-[A-Za-z0-9_-]{20,}|AIza[A-Za-z0-9_-]{10,}|xox[baprs]-|[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}|://|@.*:"
log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" 2>/dev/null >> "$LOG"; }
sensitive_path() {
  case "$1" in
    .env|.env/*|.env.*|*/.env|*/.env/*|*/.env.*|*.pem|*.key|id_rsa|*/id_rsa|id_ed25519|*/id_ed25519) return 0 ;;
    *) return 1 ;;
  esac
}

private_name() {
  local LC_ALL=C
  [[ "$1" =~ $PRIVATE_NAME_PATTERN ]]
}

finish() {
  local label message
  case "$1" in
    1) label="ERROR" ;;
    3) label="PRECONDITION FAIL-CLOSED" ;;
    4) label="SECRET GATE" ;;
    5) label="WARNING" ;;
  esac
  message="$label: $2. $3"
  [ "$log_ready" = 0 ] || log "$message"
  if [ -n "${4:-}" ] && ! sensitive_path "$4"; then
    # Status 2 means the check itself failed. Only a clean miss shows the path.
    private_name "$4"
    [ "$?" != 1 ] || message="$message File: $(printf '%q' "$4")"
  fi
  printf '%s\n' "$message" >&4
  exit "$1"
}

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) \
  || finish 1 "script directory unavailable" "Check installation permissions."
[ -n "${1:-}" ] || finish 1 "missing repository" "Supply a Git worktree path."
REPO_INPUT=$1
REMOTE="${2:-origin}"

# Clear repository overrides before Git runs. Keep transport and auth settings.
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH GIT_NAMESPACE \
  GIT_GRAFT_FILE GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_NO_REPLACE_OBJECTS \
  GIT_PREFIX GIT_CONFIG GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM GIT_ATTR_SOURCE
# Pushes send original objects, so the secret gate must not read replacements.
export GIT_NO_REPLACE_OBJECTS=1

# Ignore injected layout overrides during discovery, then log the refusal.
layout=$(git -C "$REPO_INPUT" config --show-scope --name-only --get-regexp \
  '^core\.(worktree|bare)$' 2>/dev/null)
case $'\n'"$layout" in
  *$'\n'command[[:space:]]*) unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS ;;
  *) layout="" ;;
esac

# Discover the real layout before opening a log or using temporary files.
IFS=$'\n' read -r -d '' REPO SOURCE_GIT COMMON_GIT extra < <(
  git -C "$REPO_INPUT" rev-parse --path-format=absolute --show-toplevel \
    --absolute-git-dir --git-common-dir 2>/dev/null && printf '\0'
) || finish 1 "repository discovery failed" "Check the worktree path and Git installation."
[ -z "$extra" ] && [ -d "$REPO" ] && [ -d "$SOURCE_GIT" ] && [ -d "$COMMON_GIT" ] \
  || finish 1 "invalid repository layout" "Check the worktree and Git directories."

canonical_directory() {
  (CDPATH= cd -P -- "$1" 2>/dev/null && pwd -P)
}

# Compare directory identities to cover aliases and case-insensitive volumes.
outside_source() {
  local dir path
  path=$(canonical_directory "$1") && [ "$path" -ef "$1" ] || return 1
  dir=$path
  while :; do
    if [ "$dir" -ef "$REPO" ] || [ "$dir" -ef "$SOURCE_GIT" ] || [ "$dir" -ef "$COMMON_GIT" ]; then
      return 1
    fi
    [ "$dir" != / ] || break
    dir=${dir%/*}
    dir=${dir:-/}
  done
  printf '%s\n' "$path"
}

log_error() { finish 1 "unsafe or inaccessible log" "Choose a fresh writable log outside the repository."; }
TMPDIR=$(outside_source "${TMPDIR:-/tmp}") \
  || finish 1 "unsafe or inaccessible temporary directory" "Set TMPDIR outside the repository."
export TMPDIR
if [ -n "${PADO_LOG:-}" ]; then
  case "$PADO_LOG" in
    */*) parent=${PADO_LOG%/*}/. ;;
    *) parent=. ;;
  esac
  log_dir=$(outside_source "$parent") || log_error
  LOG="$log_dir/${PADO_LOG##*/}"
  [ ! -L "$LOG" ] || log_error
  if [ -e "$LOG" ]; then
    [ -f "$LOG" ] || log_error
    links=$(stat -f %l "$LOG" 2>/dev/null) || links=$(stat -c %h "$LOG" 2>/dev/null) || log_error
    [ "$links" = 1 ] || log_error
  fi
  : 2>/dev/null >> "$LOG" || log_error
  chmod 600 "$LOG" 2>/dev/null || log_error
else
  LOG=$(mktemp "$TMPDIR/pado-wip-mirror.XXXXXX" 2>/dev/null) || log_error
fi
log_ready=1
[ -z "$layout" ] || finish 3 "injected Git settings override the repository layout" "Clear Git layout overrides and retry."

# A remote may have multiple push URLs, and Git writes to every configured
# pushurl. Validate the effective push destinations, never only the fetch URL.
push_urls_output=$(git -C "$REPO" remote get-url --push --all "$REMOTE" 2>/dev/null) || {
  finish 1 "push URL lookup failed" "Check the remote name and push configuration."
}
PUSH_URLS=()
while IFS= read -r url; do
  [ -n "$url" ] && PUSH_URLS+=("$url")
done <<< "$push_urls_output"

[ "${#PUSH_URLS[@]}" -gt 0 ] || {
  finish 1 "remote not found or has no push URL" "Configure a push URL."
}

contains_control_char() {
  case "$1" in
    *$'\n'*|*$'\r'*) return 0 ;;
    *) return 1 ;;
  esac
}

contains_http_userinfo() {
  case "$1" in
    http://*|https://*)
      authority=${1#*://}
      authority=${authority%%/*}
      case "$authority" in *@*) return 0 ;; esac
      ;;
  esac
  return 1
}

github_owner_repo() {
  candidate="$1"
  case "$candidate" in
    https://github.com/*) candidate=${candidate#https://github.com/} ;;
    git@github.com:*) candidate=${candidate#git@github.com:} ;;
    ssh://git@github.com/*) candidate=${candidate#ssh://git@github.com/} ;;
    *) return 1 ;;
  esac
  candidate=${candidate%.git}
  case "$candidate" in
    */*/*|/*|*/|*\?*|*\#*|*..*) return 1 ;;
  esac
  [ -n "${candidate%%/*}" ] && [ -n "${candidate#*/}" ] || return 1
  printf '%s\n' "$candidate"
}

is_harness_remote() {
  [ "${PADO_TEST_APPROVED_REMOTE:-0}" = "1" ] || return 1
  case "$1" in /*) ;; *) return 1 ;; esac

  run_root=$(canonical_directory "$SCRIPT_DIR/run") || return 1
  remote_path=$(canonical_directory "$1") || return 1
  case "$remote_path" in
    "$run_root"/*) return 0 ;;
    *) return 1 ;;
  esac
}

is_explicitly_approved() {
  local value matched=1
  local -a statuses
  # Drain all values so a late config error cannot be mistaken for approval.
  git -C "$REPO" config --local --null --get-all pado.approvedRemote 2>/dev/null | (
    while IFS= read -r -d '' value; do
      [ "$value" = "$1" ] && matched=0
    done
    exit "$matched"
  )
  statuses=("${PIPESTATUS[@]}")
  case "${statuses[0]}" in
    0) return "${statuses[1]}" ;;
    1) finish 3 "no local approval configured" "Verify and approve each private push URL locally." ;;
    *) finish 3 "local approval lookup failed" "Check local Git configuration permissions." ;;
  esac
}

for push_url in "${PUSH_URLS[@]}"; do
  contains_control_char "$push_url" \
    && finish 3 "push URL contains unsupported control characters" "Configure a single-line push URL."
  contains_http_userinfo "$push_url" \
    && finish 3 "credential-bearing HTTP push URLs are unsupported" "Remove embedded credentials and use a credential helper."

  if is_harness_remote "$push_url"; then
    log "PRECONDITION: approved local proof-harness destination"
    continue
  fi

  owner_repo=$(github_owner_repo "$push_url") \
    || finish 3 "effective push destination is not a supported GitHub URL" "Choose a private GitHub destination."
  command -v gh >/dev/null 2>&1 \
    || finish 3 "GitHub CLI unavailable" "Install GitHub CLI and sign in."

  api_result=$(gh api --hostname github.com "repos/$owner_repo" \
    --jq '[.visibility, .permissions.push] | @tsv' 2>/dev/null) \
    || finish 3 "GitHub destination lookup failed" "Check GitHub CLI login and repository access."
  IFS=$'\t' read -r visibility can_push <<< "$api_result"

  [ "$visibility" = "private" ] \
    || finish 3 "effective GitHub push destination is not confirmed private" "Choose a verified private repository."
  [ "$can_push" = "true" ] \
    || finish 3 "effective GitHub push destination is not confirmed writable" "Check the signed-in account and request push access."
  is_explicitly_approved "$push_url" \
    || finish 3 "effective push URL is not explicitly approved in pado.approvedRemote" "Verify and approve each private push URL locally."

  log "PRECONDITION: effective GitHub push destination is private, writable, and approved"
done

# All later candidate and object lists are materialized so producer failures
# cannot look like an empty, successful scan through process substitution.
storage_error() { finish 1 "$1" "Check temporary storage space and permissions."; }
TMP_WORK=$(mktemp -d "$TMPDIR/pado-wip.XXXXXX" 2>/dev/null) || storage_error "could not create temporary workspace"
TMP_INDEX="$TMP_WORK/index"
FILTER_PATHS="$TMP_WORK/filter-paths"
TREE_ENTRIES="$TMP_WORK/tree-entries"
trap 'rm -rf -- "$TMP_WORK"' EXIT

# A file avoids the path separator in GIT_ALTERNATE_OBJECT_DIRECTORIES.
mkdir -p "$TMP_WORK/objects/info" 2>/dev/null || storage_error "could not create temporary object directory"
printf '%s\n' "$COMMON_GIT/objects" 2>/dev/null > "$TMP_WORK/objects/info/alternates" || storage_error "could not configure object access"

# Keep shared indexes, filesystem monitors and hooks out of snapshot I/O.
SOURCE_CONFIG="'core.splitIndex=false' 'core.fsmonitor=false' 'core.hooksPath=/dev/null'"
SOURCE_CONFIG="$SOURCE_CONFIG 'core.autocrlf=false' 'core.safecrlf=false'"

# Override even drivers hidden by check-attr or selected after the check.
driver_error() { finish 1 "could not inspect Git filters" "Check Git configuration and temporary storage."; }
git -C "$REPO" config --null --name-only --get-regexp '^filter\..*\.(clean|smudge|process|required)$' > "$TMP_WORK/drivers"
case $? in
  0) ;;
  1) [ ! -s "$TMP_WORK/drivers" ] || driver_error ;;
  *) driver_error ;;
esac
escape_quote="'\\''"
while IFS= read -r -d '' key; do
  # Quote the key separately so '=' in the subsection stays in the key.
  driver=${key%.*}
  driver=${driver//\'/"$escape_quote"}
  SOURCE_CONFIG="$SOURCE_CONFIG '$driver.clean'='' '$driver.smudge'='' '$driver.process'='' '$driver.required'='false'"
done < "$TMP_WORK/drivers" || driver_error
[ -z "$key" ] || driver_error

source_git() {
  GIT_CONFIG_PARAMETERS="${GIT_CONFIG_PARAMETERS:+$GIT_CONFIG_PARAMETERS }$SOURCE_CONFIG" \
  GIT_OPTIONAL_LOCKS=0 GIT_OBJECT_DIRECTORY="$TMP_WORK/objects" \
    git -C "$REPO" "$@" 2>/dev/null
}

read_source_head() {
  local ref
  ref=$(source_git symbolic-ref --quiet HEAD)
  case $? in
    0) [[ "$ref" = refs/heads/* ]] || return 1
       current_branch=${ref#refs/heads/} ;;
    1) current_branch="" ;;
    *) return 1 ;;
  esac
  current_head=$(source_git rev-parse --verify -q HEAD)
  case $? in
    0) [ -n "$current_head" ]; return ;;
    1) [ -n "$current_branch" ] && source_git check-ref-format "$ref" || return 1 ;;
    *) return 1 ;;
  esac
  # Only status 2 means the branch ref is absent.
  source_git show-ref --exists "$ref"
  [ "$?" = 2 ] || return 1
  current_head=unborn
}

HOST=$(hostname -s 2>/dev/null || printf 'host')
HOST=$(printf '%s' "$HOST" | tr -c 'A-Za-z0-9._-' '-')
[ -n "$HOST" ] || HOST="host"

read_source_head || finish 1 "source HEAD lookup failed" "Check the source branch and Git refs."
HEAD_SHA=$current_head
BRANCH=$current_branch
if [ -n "$BRANCH" ]; then
  branch=$BRANCH
else
  worktree_id=$(printf %s "$SOURCE_GIT" | source_git hash-object --stdin) && [ "${#worktree_id}" -ge 12 ] \
    || finish 1 "could not identify detached worktree" "Check Git and retry."
  branch="detached-${HEAD_SHA:0:12}-${worktree_id:0:12}"
fi
WIP_REF="refs/pado-wip/$HOST/$branch"
git check-ref-format "$WIP_REF" >/dev/null 2>&1 \
  || finish 3 "derived mirror ref is invalid" "Check the host and branch names."

OUTBOUND_REPO="$TMP_WORK/outbound.git"
OUTBOUND_PACK="$TMP_WORK/outbound.pack"
git init -q --bare --template= "$OUTBOUND_REPO" 2>/dev/null || storage_error "could not initialize outbound repository"
git -C "$OUTBOUND_REPO" config --local core.hooksPath /dev/null 2>/dev/null \
  || storage_error "could not disable outbound hooks"

# Compare complete output, including trailing newlines, before contacting Git remotes.
check_resolution() {
  git -C "$OUTBOUND_REPO" "$@" > "$TMP_WORK/resolved" 2>/dev/null &&
    printf '%s\n' "$push_url" | cmp -s - "$TMP_WORK/resolved"
}

probe_remote="pado-check-$$-$RANDOM"
# Some Git versions require a local remote entry before accepting a -c URL.
git -C "$OUTBOUND_REPO" config --local "remote.$probe_remote.skipDefaultUpdate" true 2>/dev/null \
  || finish 3 "could not prepare outbound URL check" "Check temporary storage and Git configuration."
confirm_push_url() {
  local push_url=$1
  check_resolution -c "remote.$probe_remote.url=$push_url" remote get-url --push --all "$probe_remote"
}
confirm_push_urls() {
  for push_url in "${PUSH_URLS[@]}"; do
    confirm_push_url "$push_url" \
      || finish 3 "outbound push URL could not be confirmed" "Check Git URL rewrites."
  done
}
confirm_push_urls
for push_url in "${PUSH_URLS[@]}"; do
  check_resolution ls-remote --get-url "$push_url" \
    || finish 3 "outbound fetch URL could not be confirmed" "Check Git URL rewrites."
done

# ls-remote also matches suffixes. An empty lease requires an absent ref.
EXPECTED_OIDS=()
for push_url in "${PUSH_URLS[@]}"; do
  remote_refs=$(git -C "$OUTBOUND_REPO" ls-remote --refs "$push_url" "$WIP_REF" 2>/dev/null) \
    || finish 3 "snapshot ref lookup failed" "Check Git authentication and remote access."
  expected=""
  while IFS=$'\t' read -r oid ref; do
    if [ "$ref" = "$WIP_REF" ]; then
      expected=$oid
      break
    fi
  done <<< "$remote_refs"
  EXPECTED_OIDS+=("$expected")
done

snapshot_git() {
  GIT_INDEX_FILE="$TMP_INDEX" source_git "$@"
}

read_source_index() {
  local copy="$TMP_WORK/source.git"
  # Even read-only ls-files refreshes the shared index's mtime.
  set -- "$SOURCE_GIT"/sharedindex.*
  if [ -f "$1" ]; then
    mkdir "$copy" && cp "$SOURCE_GIT/HEAD" "$@" "$copy/" || return 1
    GIT_DIR="$copy" GIT_COMMON_DIR="$COMMON_GIT" GIT_WORK_TREE="$REPO" \
      GIT_INDEX_FILE="$SOURCE_GIT/index" source_git ls-files -s -z
  else
    source_git ls-files -s -z
  fi
}

# Keep all index stages but drop flags that hide worktree edits.
if ! read_source_index > "$TMP_WORK/index-entries" 2>/dev/null; then
  finish 1 "could not enumerate source index" "Check the source index and read permissions."
fi
if ! snapshot_git update-index -z --index-info < "$TMP_WORK/index-entries" 2>/dev/null; then
  finish 1 "could not build snapshot index" "Check the source index and temporary storage."
fi

# Reject external clean filters before `git add` can invoke them. Supporting an
# external object store requires separately validating its payload and endpoint.
if ! snapshot_git ls-files --cached --others --exclude-standard -z > "$FILTER_PATHS" 2>/dev/null; then
  finish 1 "could not enumerate snapshot candidates" "Check worktree permissions."
fi
filter_error() {
  finish 1 "could not inspect Git filter attributes" "Check Git attributes and temporary storage."
}

FILTER_RESULTS="$TMP_WORK/filter-results"
attributes=(filter text eol crlf ident working-tree-encoding)
snapshot_git check-attr --stdin -z "${attributes[@]}" < "$FILTER_PATHS" > "$FILTER_RESULTS" || filter_error

# Validate the entire response before reporting a blocked filter.
blocked_path=""
nested_count=0
add_args=(add -A --)
{
  while IFS= read -r -d '' path; do
    raw=0
    for expected in "${attributes[@]}"; do
      IFS= read -r -d '' filter_path <&3 || filter_error
      IFS= read -r -d '' attribute <&3 || filter_error
      IFS= read -r -d '' value <&3 || filter_error
      [ "$filter_path" = "$path" ] && [ "$attribute" = "$expected" ] || filter_error
      case "$value" in
        ""|unspecified|unset) ;;
        *)
          if [ "$attribute" = filter ]; then
            [ -n "$blocked_path" ] || blocked_path=$path
          else
            raw=1
          fi ;;
      esac
    done
    if [ "$raw" = 1 ] && [ -f "$REPO/$path" ] && [ ! -L "$REPO/$path" ]; then
      printf '%s\0' "$path" >> "$TMP_WORK/raw" || filter_error
    fi
    # Untracked repositories end in /. Git cannot stage an unborn HEAD.
    if [[ "$path" = */ ]] && ! git -C "$REPO/$path" rev-parse --verify -q HEAD >/dev/null \
        && git -C "$REPO/$path" symbolic-ref -q HEAD >/dev/null; then
      add_args+=(":(top,exclude,literal)${path%/}")
      nested_count=$((nested_count + 1))
    fi
  done
  # A failed read can still leave an unterminated field.
  [ -z "$path" ] || filter_error
  if IFS= read -r -d '' extra <&3 || [ -n "$extra" ]; then
    filter_error
  fi
} < "$FILTER_PATHS" 3< "$FILTER_RESULTS" || filter_error
if [ -n "$blocked_path" ]; then
  finish 4 "snapshot blocked; reason=external-filter (path and value not recorded)" "Review Git filters before retrying." "$blocked_path"
fi

raw_error() {
  finish 1 "could not capture original file bytes" "Check file access and temporary storage, then retry with a stable worktree." "${1:-}"
}

check_raw_file() {
  [ -f "$REPO/$1" ] && [ ! -L "$REPO/$1" ] && [ -r "$REPO/$1" ] || raw_error "$1"
}

# Match the index order and keep the modes chosen by Git.
replace_converted_blobs() {
  local LC_ALL=C path entry quoted oid
  LC_ALL=C sort -zu "$TMP_WORK/raw" > "$TMP_WORK/paths" &&
    snapshot_git ls-files -s -z > "$TMP_WORK/staged" || raw_error
  while IFS= read -r -d '' path; do
    while :; do
      IFS= read -r -d '' entry <&3 || raw_error "$path"
      [ "${entry#*$'\t'}" != "$path" ] || break
    done
    case "$entry" in 100644\ *|100755\ *) ;; *) raw_error "$path" ;; esac
    check_raw_file "$path"
    printf '%s %s\0' "${entry%% *}" "$path" >> "$TMP_WORK/modes" || raw_error
    # --stdin-paths accepts one C-quoted pathname per line.
    quoted=${path//\\/\\\\}
    quoted=${quoted//\"/\\\"}
    printf '"%s"\n' "${quoted//$'\n'/\\n}" || raw_error
  done < "$TMP_WORK/paths" 3< "$TMP_WORK/staged" > "$TMP_WORK/quoted" || raw_error
  snapshot_git hash-object -w --no-filters --stdin-paths < "$TMP_WORK/quoted" > "$TMP_WORK/oids"
  local status=$?
  while IFS= read -r -d '' entry; do
    IFS= read -r oid <&3 || raw_error "${entry#* }"
    printf '%s %s\t%s\0' "${entry%% *}" "$oid" "${entry#* }" || raw_error
  done < "$TMP_WORK/modes" 3< "$TMP_WORK/oids" > "$TMP_WORK/updates" || raw_error
  [ "$status" = 0 ] && snapshot_git update-index -z --index-info < "$TMP_WORK/updates" || raw_error
}

# A partially edited encoded file can fail conversion before we replace its blob.
EMPTY_TREE=$(snapshot_git mktree </dev/null) || storage_error "could not build probe tree"
if ! GIT_ATTR_SOURCE="$EMPTY_TREE" snapshot_git "${add_args[@]}"; then
  if [ -s "$TMP_WORK/raw" ]; then
    while IFS= read -r -d '' path; do check_raw_file "$path"; done < "$TMP_WORK/raw"
  fi
  finish 1 "could not build snapshot tree" "Check file access and nested repository HEADs."
fi
[ ! -s "$TMP_WORK/raw" ] || replace_converted_blobs
# Scan only the final immutable tree.
if ! TREE=$(snapshot_git write-tree); then
  finish 1 "could not build snapshot tree" "Check file access and nested repository HEADs."
fi

block_snapshot() {
  finish 4 "snapshot blocked; reason=$1 (path and value not recorded)" "Review and exclude blocked data before retrying."
}
LFS_POINTER_HEADER="version https://git-lfs.github.com/spec/v1"
BLOB_FILE="$TMP_WORK/blob"
if ! snapshot_git ls-tree -r -z "$TREE" > "$TREE_ENTRIES"; then
  finish 1 "could not enumerate snapshot tree" "Check Git objects and temporary storage."
fi
while IFS= read -r -d '' entry; do
  metadata=${entry%%$'\t'*}
  path=${entry#*$'\t'}
  set -- $metadata
  if [ "$1" = 160000 ]; then
    nested_count=$((nested_count + 1))
    continue
  fi
  [ "$2" = "blob" ] || continue

  sensitive_path "$path" && block_snapshot sensitive-filename
  printf '%s\n' "$3" || storage_error "could not list snapshot blobs"
done < "$TREE_ENTRIES" > "$TMP_WORK/blob-ids" || storage_error "could not list snapshot blobs"

LC_ALL=C awk '!seen[$0]++' "$TMP_WORK/blob-ids" > "$TMP_WORK/unique-blobs" \
  || storage_error "could not deduplicate snapshot blobs"
while IFS= read -r object_id; do
  snapshot_git cat-file blob "$object_id" > "$BLOB_FILE" \
    || finish 1 "could not read snapshot blob" "Check Git objects and temporary storage."

  # Without its NUL bytes, UTF-16 or UTF-32 text matches the same patterns.
  LC_ALL=C tr -d '\000' < "$BLOB_FILE" > "$TMP_WORK/text" \
    || finish 1 "secret scanner failed" "Check temporary storage and file access."
  LC_ALL=C grep -a -qE "$SECRET_PATTERN" "$BLOB_FILE" "$TMP_WORK/text"
  grep_rc=$?
  case "$grep_rc" in
    0) block_snapshot content-pattern ;;
    1) ;;
    *) finish 1 "secret scanner failed" "Check grep and temporary storage." ;;
  esac

  # Mark byte zero so a header after an initial LF cannot match.
  if ! { printf ':' && LC_ALL=C head -c "$((${#LFS_POINTER_HEADER} + 2))" "$BLOB_FILE"; } > "$TMP_WORK/first-line"; then
    finish 1 "LFS header read failed" "Check temporary storage and file access."
  fi
  LC_ALL=C grep -aFx -e ":$LFS_POINTER_HEADER" -e ":$LFS_POINTER_HEADER"$'\r' "$TMP_WORK/first-line" > /dev/null
  case "$?" in
    0) block_snapshot git-lfs-pointer ;;
    1) ;;
    *) finish 1 "LFS header search failed" "Check grep and temporary storage." ;;
  esac
done < "$TMP_WORK/unique-blobs" || storage_error "could not open snapshot blob list"

synthetic_commit() {
  commit_tree="$1"
  commit_message="$2"
  GIT_AUTHOR_NAME="Pado WIP Mirror" \
  GIT_AUTHOR_EMAIL="pado-wip@invalid" \
  GIT_COMMITTER_NAME="Pado WIP Mirror" \
  GIT_COMMITTER_EMAIL="pado-wip@invalid" \
    snapshot_git commit-tree "$commit_tree" -m "$commit_message"
}

# Probe with a harmless root commit. Never upload local HEAD or its history.
PROBE_COMMIT=$(synthetic_commit "$EMPTY_TREE" "pado-wip write probe") || storage_error "could not create probe commit"
PROBE="refs/pado-wip/_probe/$HOST/$$-$(date +%s)-${RANDOM:-0}"

SNAPSHOT_COMMIT=$(synthetic_commit "$TREE" "pado-wip snapshot") || storage_error "could not create snapshot commit"

# Transfer only the two synthetic roots into a clean temporary repository. All
# outbound writes use the exact URLs already validated above, with local hooks
# disabled, so repository config cannot change the destination or upload LFS.
if ! printf '%s\n%s\n' "$PROBE_COMMIT" "$SNAPSHOT_COMMIT" \
    | snapshot_git pack-objects --stdout --revs > "$OUTBOUND_PACK"; then
  finish 1 "could not isolate outbound snapshot objects" "Check Git objects and temporary storage."
fi
git -C "$OUTBOUND_REPO" index-pack --stdin < "$OUTBOUND_PACK" >/dev/null 2>&1 || storage_error "could not import snapshot pack"
# A pattern refspec maps this sole ref literally. An explicit destination
# can resolve to refs/heads/<full-ref> when the target is absent.
git -C "$OUTBOUND_REPO" update-ref "$WIP_REF" "$SNAPSHOT_COMMIT" 2>/dev/null || {
  finish 1 "could not prepare outbound snapshot ref" "Check temporary storage and ref permissions."
}

# Git settings may change while files are collected. Every write must follow a
# fresh check that Git still resolves the approved URL to itself.
push_exact() {
  destination=$1
  refspec=$2
  confirm_push_url "$destination" || return 1
  git -C "$OUTBOUND_REPO" push --no-verify -q "$destination" "$refspec" 2>/dev/null
}

confirm_push_urls
PROBED_URLS=()
for push_url in "${PUSH_URLS[@]}"; do
  if ! push_exact "$push_url" "$PROBE_COMMIT:$PROBE"; then
    # Bash 3.2 treats an empty array as unset under nounset.
    if [ "${#PROBED_URLS[@]}" -gt 0 ]; then
      for cleanup_url in "${PROBED_URLS[@]}"; do
        push_exact "$cleanup_url" ":$PROBE" >/dev/null 2>&1 || log "ERROR: probe cleanup failed"
      done
    fi
    finish 3 "custom-ref write probe failed" "Check custom ref permissions."
  fi
  PROBED_URLS+=("$push_url")
done

cleanup_failed=0
for push_url in "${PROBED_URLS[@]}"; do
  push_exact "$push_url" ":$PROBE" || cleanup_failed=1
done
if [ "$cleanup_failed" != 0 ]; then
  finish 3 "probe cleanup failed" "Check ref deletion permissions and remove any leftover probe."
fi
log "PRECONDITION: unique write probe succeeded and was removed"

push_error() {
  finish 1 "$1 at destination $((i + 1)) ($i/${#PUSH_URLS[@]} updated)" "$2"
}

for i in "${!PUSH_URLS[@]}"; do
  read_source_head || push_error "source HEAD lookup failed" "Check the source branch and Git refs."
  if [ "$current_head" != "$HEAD_SHA" ] || [ "$current_branch" != "$BRANCH" ]; then
    push_error "source HEAD or branch changed before snapshot push" "Retry with a stable worktree."
  fi
  confirm_push_url "${PUSH_URLS[$i]}" \
    || push_error "outbound push URL changed before snapshot push" "Check Git URL rewrites."
  if ! git -C "$OUTBOUND_REPO" push --no-verify -q \
      "--force-with-lease=$WIP_REF:${EXPECTED_OIDS[$i]}" \
      "${PUSH_URLS[$i]}" "$WIP_REF*:$WIP_REF*" 2>/dev/null; then
    push_error "snapshot push failed" "Check remote refs and write access before retrying."
  fi
done

log "MIRROR OK: snapshot ref updated"
printf '%s\n' "$SNAPSHOT_COMMIT" >&5
if [ "$nested_count" -gt 0 ]; then
  noun=repositories
  [ "$nested_count" -ne 1 ] || noun=repository
  finish 5 "contents of $nested_count nested Git $noun omitted" "Mirror each repository separately."
fi
exit 0
