#!/bin/bash
# pado wip-mirror — copy a repository snapshot to an explicitly approved private remote.
#
# Usage: wip-mirror.sh <repo-path> [remote-name]   (defaults to "origin")
#
# Exit codes: 0 mirrored / 3 precondition stop / 4 secret gate / 1 other error
set -u

umask 077

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
REPO_INPUT="${1:?repo path}"
REMOTE="${2:-origin}"

if [ -n "${PADO_LOG:-}" ]; then
  LOG="$PADO_LOG"
  if [ -L "$LOG" ]; then
    printf '%s\n' "pado-wip: refusing symlink log path" >&2
    exit 1
  fi
  : >> "$LOG" || exit 1
  chmod 600 "$LOG" || exit 1
else
  LOG=$(mktemp "${TMPDIR:-/tmp}/pado-wip-mirror.XXXXXX") || exit 1
fi

log() { printf '%s %s\n' "$(date +%H:%M:%S)" "$*" >> "$LOG"; }
stop() { log "PRECONDITION FAIL-CLOSED: $1"; exit 3; }

# Clear repository overrides before Git runs. Keep transport and auth settings.
unset GIT_DIR GIT_COMMON_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE \
  GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_QUARANTINE_PATH GIT_NAMESPACE \
  GIT_GRAFT_FILE GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_NO_REPLACE_OBJECTS \
  GIT_PREFIX GIT_CONFIG GIT_CEILING_DIRECTORIES GIT_DISCOVERY_ACROSS_FILESYSTEM

# Injected settings can also redirect the repository. File-based settings are
# the repository's own business, and a missing path is reported below.
layout=$(git -C "$REPO_INPUT" config --show-scope --name-only --get-regexp \
  '^core\.(worktree|bare)$' 2>/dev/null)
while IFS= read -r setting; do
  case "$setting" in
    command[[:space:]]*) stop "injected Git settings override the repository layout" ;;
  esac
done <<< "$layout"

REPO=$(git -C "$REPO_INPUT" rev-parse --show-toplevel 2>/dev/null) || {
  log "ERROR: repository not found"
  exit 1
}

# A remote may have multiple push URLs, and Git writes to every configured
# pushurl. Validate the effective push destinations, never only the fetch URL.
push_urls_output=$(git -C "$REPO" remote get-url --push --all "$REMOTE" 2>/dev/null) || {
  log "ERROR: push URL lookup failed"
  exit 1
}
PUSH_URLS=()
while IFS= read -r url; do
  [ -n "$url" ] && PUSH_URLS+=("$url")
done <<< "$push_urls_output"

[ "${#PUSH_URLS[@]}" -gt 0 ] || {
  log "ERROR: remote '$REMOTE' not found or has no push URL"
  exit 1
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

canonical_directory() {
  [ -d "$1" ] || return 1
  (CDPATH= cd -- "$1" 2>/dev/null && pwd -P)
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
    1) stop "no local approval configured; no snapshot push" ;;
    *) stop "local approval lookup failed; no snapshot push" ;;
  esac
}

for push_url in "${PUSH_URLS[@]}"; do
  contains_control_char "$push_url" \
    && stop "push URL contains unsupported control characters; no snapshot push"
  contains_http_userinfo "$push_url" \
    && stop "credential-bearing HTTP push URLs are unsupported; no snapshot push"

  if is_harness_remote "$push_url"; then
    log "PRECONDITION: approved local proof-harness destination"
    continue
  fi

  owner_repo=$(github_owner_repo "$push_url") \
    || stop "effective push destination is not a supported GitHub URL; no snapshot push"
  command -v gh >/dev/null 2>&1 \
    || stop "GitHub CLI unavailable; destination safety is undetermined; no snapshot push"

  api_result=$(gh api --hostname github.com "repos/$owner_repo" \
    --jq '[.visibility, .permissions.push] | @tsv' 2>/dev/null) \
    || stop "GitHub destination lookup failed; no snapshot push"
  IFS=$'\t' read -r visibility can_push <<< "$api_result"

  [ "$visibility" = "private" ] \
    || stop "effective GitHub push destination is not confirmed private; no snapshot push"
  [ "$can_push" = "true" ] \
    || stop "effective GitHub push destination is not confirmed writable; no snapshot push"
  is_explicitly_approved "$push_url" \
    || stop "effective push URL is not explicitly approved in pado.approvedRemote; no snapshot push"

  log "PRECONDITION: effective GitHub push destination is private, writable, and approved"
done

# All later candidate and object lists are materialized so producer failures
# cannot look like an empty, successful scan through process substitution.
TMP_WORK=$(mktemp -d "${TMPDIR:-/tmp}/pado-wip.XXXXXX") || exit 1
TMP_INDEX="$TMP_WORK/index"
FILTER_PATHS="$TMP_WORK/filter-paths"
TREE_ENTRIES="$TMP_WORK/tree-entries"
trap 'rm -rf -- "$TMP_WORK"' EXIT

read_source_head() {
  current_head=$(git -C "$REPO" rev-parse --verify HEAD 2>/dev/null) || current_head="unborn"
  current_branch=$(git -C "$REPO" symbolic-ref --quiet --short HEAD 2>/dev/null) || current_branch=""
}

HOST=$(hostname -s 2>/dev/null || printf 'host')
HOST=$(printf '%s' "$HOST" | tr -c 'A-Za-z0-9._-' '-')
[ -n "$HOST" ] || HOST="host"

read_source_head
HEAD_SHA=$current_head
BRANCH=$current_branch
if [ -n "$BRANCH" ]; then
  branch=$BRANCH
elif [ "$HEAD_SHA" = unborn ]; then
  branch="unborn"
else
  branch="detached-${HEAD_SHA:0:12}"
fi
WIP_REF="refs/pado-wip/$HOST/$branch"
git check-ref-format "$WIP_REF" >/dev/null 2>&1 \
  || stop "derived mirror ref is invalid; snapshot was not pushed"

OUTBOUND_REPO="$TMP_WORK/outbound.git"
OUTBOUND_PACK="$TMP_WORK/outbound.pack"
git init -q --bare --template= "$OUTBOUND_REPO" || exit 1

# Compare complete output, including trailing newlines, before contacting Git remotes.
check_resolution() {
  git -C "$OUTBOUND_REPO" "$@" > "$TMP_WORK/resolved" 2>/dev/null &&
    printf '%s\n' "$push_url" | cmp -s - "$TMP_WORK/resolved"
}

probe_remote="pado-check-$$-$RANDOM"
# Some Git versions require a local remote entry before accepting a -c URL.
git -C "$OUTBOUND_REPO" config --local "remote.$probe_remote.skipDefaultUpdate" true 2>/dev/null \
  || stop "could not prepare outbound URL check; no snapshot push"
for push_url in "${PUSH_URLS[@]}"; do
  check_resolution -c "remote.$probe_remote.url=$push_url" remote get-url --push --all "$probe_remote" \
    || stop "outbound push URL could not be confirmed; no snapshot push"
  check_resolution ls-remote --get-url "$push_url" \
    || stop "outbound fetch URL could not be confirmed; no snapshot push"
done

# ls-remote also matches suffixes. An empty lease requires an absent ref.
EXPECTED_OIDS=()
for push_url in "${PUSH_URLS[@]}"; do
  remote_refs=$(git -C "$OUTBOUND_REPO" ls-remote --refs "$push_url" "$WIP_REF" 2>/dev/null) \
    || stop "snapshot ref lookup failed; no push"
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
  GIT_INDEX_FILE="$TMP_INDEX" git -C "$REPO" "$@"
}

# Keep all index stages but drop flags that hide worktree edits.
if ! git -C "$REPO" ls-files -s -z > "$TMP_WORK/index-entries" 2>/dev/null; then
  log "ERROR: could not enumerate source index"
  exit 1
fi
if ! snapshot_git update-index -z --index-info < "$TMP_WORK/index-entries" 2>/dev/null; then
  log "ERROR: could not build snapshot index"
  exit 1
fi

# Reject external clean filters before `git add` can invoke them. Supporting an
# external object store requires separately validating its payload and endpoint.
if ! snapshot_git ls-files --cached --others --exclude-standard -z > "$FILTER_PATHS" 2>/dev/null; then
  log "ERROR: could not enumerate snapshot candidates"
  exit 1
fi
filter_error() {
  log "ERROR: could not inspect Git filter attributes"
  exit 1
}

FILTER_RESULTS="$TMP_WORK/filter-results"
snapshot_git check-attr --stdin -z filter < "$FILTER_PATHS" > "$FILTER_RESULTS" || filter_error

# Validate the entire response before reporting a blocked filter.
filter_blocked=0
{
  while IFS= read -r -d '' path; do
    IFS= read -r -d '' filter_path <&3 || filter_error
    IFS= read -r -d '' attribute <&3 || filter_error
    IFS= read -r -d '' filter_value <&3 || filter_error
    [ "$filter_path" = "$path" ] && [ "$attribute" = filter ] || filter_error
    case "$filter_value" in
      ""|unspecified|unset) ;;
      *) filter_blocked=1 ;;
    esac
  done
  # A failed read can still leave an unterminated field.
  [ -z "$path" ] || filter_error
  if IFS= read -r -d '' extra <&3 || [ -n "$extra" ]; then
    filter_error
  fi
} < "$FILTER_PATHS" 3< "$FILTER_RESULTS" || filter_error
if [ "$filter_blocked" = 1 ]; then
  log "SECRET GATE: snapshot blocked; reason=external-filter (path and value not recorded)"
  exit 4
fi

# Build the exact tree first. The secret gate scans these immutable blobs, so a
# concurrent edit can only wait for the next mirror; it cannot enter unscanned.
if ! snapshot_git add -A || ! TREE=$(snapshot_git write-tree); then
  log "ERROR: could not build snapshot tree"
  exit 1
fi

BLOCKED_REASON=""
SECRET_PATTERN="(^|[^A-Za-z0-9_])(sk-[A-Za-z0-9_-]{8,}|ghp_[A-Za-z0-9]{20,}|AIza[A-Za-z0-9_-]{10,}|xox[baprs]-)|PRIVATE"" KEY|(api[_-]?key|secret|token|password)[[:space:]]*[:=][[:space:]]*['\"]?[^[:space:]'\"]{12,}"
LFS_POINTER_HEADER="version https://git-lfs.github.com/spec/v1"
BLOB_FILE="$TMP_WORK/blob"
if ! git -C "$REPO" ls-tree -r -z "$TREE" > "$TREE_ENTRIES"; then
  log "ERROR: could not enumerate snapshot tree"
  exit 1
fi
while IFS= read -r -d '' entry; do
  metadata=${entry%%$'\t'*}
  path=${entry#*$'\t'}
  set -- $metadata
  object_type=$2
  object_id=$3
  [ "$object_type" = "blob" ] || continue

  case "$path" in
    .env|.env.*|*/.env|*/.env.*|*.pem|*.key|id_rsa|*/id_rsa|id_ed25519|*/id_ed25519)
      BLOCKED_REASON="sensitive-filename"
      break
      ;;
  esac

  git -C "$REPO" cat-file blob "$object_id" > "$BLOB_FILE" || exit 1

  LC_ALL=C grep -a -qE "$SECRET_PATTERN" "$BLOB_FILE"
  grep_rc=$?
  case "$grep_rc" in
    0) BLOCKED_REASON="content-pattern"; break ;;
    1) ;;
    *) log "ERROR: secret scanner failed"; exit 1 ;;
  esac

  # Keep the first line binary-safe and check both commands independently.
  if ! LC_ALL=C head -n 1 "$BLOB_FILE" > "$TMP_WORK/first-line"; then
    log "ERROR: LFS header read failed"
    exit 1
  fi
  LC_ALL=C grep -aFx "$LFS_POINTER_HEADER" "$TMP_WORK/first-line" > /dev/null
  case "$?" in
    0) BLOCKED_REASON="git-lfs-pointer"; break ;;
    1) ;;
    *) log "ERROR: LFS header search failed"; exit 1 ;;
  esac
done < "$TREE_ENTRIES"

if [ -n "$BLOCKED_REASON" ]; then
  log "SECRET GATE: snapshot blocked; reason=$BLOCKED_REASON (path and value not recorded)"
  exit 4
fi

synthetic_commit() {
  commit_tree="$1"
  commit_message="$2"
  GIT_AUTHOR_NAME="Pado WIP Mirror" \
  GIT_AUTHOR_EMAIL="pado-wip@invalid" \
  GIT_COMMITTER_NAME="Pado WIP Mirror" \
  GIT_COMMITTER_EMAIL="pado-wip@invalid" \
    git -C "$REPO" commit-tree "$commit_tree" -m "$commit_message"
}

# Probe with a harmless root commit. Never upload local HEAD or its history.
EMPTY_TREE=$(git -C "$REPO" mktree </dev/null) || exit 1
PROBE_COMMIT=$(synthetic_commit "$EMPTY_TREE" "pado-wip write probe") || exit 1
PROBE="refs/pado-wip/_probe/$HOST/$$-$(date +%s)-${RANDOM:-0}"

SNAPSHOT_COMMIT=$(synthetic_commit "$TREE" "pado-wip snapshot") || exit 1

# Transfer only the two synthetic roots into a clean temporary repository. All
# outbound writes use the exact URLs already validated above, with local hooks
# disabled, so repository config cannot change the destination or upload LFS.
if ! printf '%s\n%s\n' "$PROBE_COMMIT" "$SNAPSHOT_COMMIT" \
    | git -C "$REPO" pack-objects --stdout --revs > "$OUTBOUND_PACK"; then
  log "ERROR: could not isolate outbound snapshot objects"
  exit 1
fi
git -C "$OUTBOUND_REPO" index-pack --stdin < "$OUTBOUND_PACK" >/dev/null || exit 1
# A pattern refspec maps this sole ref literally. An explicit destination
# can resolve to refs/heads/<full-ref> when the target is absent.
git -C "$OUTBOUND_REPO" update-ref "$WIP_REF" "$SNAPSHOT_COMMIT" 2>/dev/null || {
  log "ERROR: could not prepare outbound snapshot ref"
  exit 1
}

push_exact() {
  destination=$1
  refspec=$2
  git -C "$OUTBOUND_REPO" push --no-verify -q "$destination" "$refspec" 2>/dev/null
}

PROBED_URLS=()
for push_url in "${PUSH_URLS[@]}"; do
  if ! push_exact "$push_url" "$PROBE_COMMIT:$PROBE"; then
    # Bash 3.2 treats an empty array as unset under nounset.
    if [ "${#PROBED_URLS[@]}" -gt 0 ]; then
      for cleanup_url in "${PROBED_URLS[@]}"; do
        push_exact "$cleanup_url" ":$PROBE" >/dev/null 2>&1 || log "ERROR: probe cleanup failed"
      done
    fi
    stop "custom-ref write probe failed; no snapshot push"
  fi
  PROBED_URLS+=("$push_url")
done

cleanup_failed=0
for push_url in "${PROBED_URLS[@]}"; do
  push_exact "$push_url" ":$PROBE" || cleanup_failed=1
done
if [ "$cleanup_failed" != 0 ]; then
  log "PRECONDITION FAIL-CLOSED: probe cleanup failed; snapshot was not pushed"
  exit 3
fi
log "PRECONDITION: unique write probe succeeded and was removed"

for i in "${!PUSH_URLS[@]}"; do
  read_source_head
  if [ "$current_head" != "$HEAD_SHA" ] || [ "$current_branch" != "$BRANCH" ]; then
    log "ERROR: source HEAD or branch changed before snapshot push"
    exit 1
  fi
  if ! git -C "$OUTBOUND_REPO" push --no-verify -q \
      "--force-with-lease=$WIP_REF:${EXPECTED_OIDS[$i]}" \
      "${PUSH_URLS[$i]}" "$WIP_REF*:$WIP_REF*" 2>/dev/null; then
    log "ERROR: snapshot push failed"
    exit 1
  fi
done

log "MIRROR OK: snapshot ref updated"
printf '%s\n' "$SNAPSHOT_COMMIT"
exit 0
