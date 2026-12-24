#!/bin/bash
# Offline proof harness. Each invocation owns its fixtures and mirror copy.
set -u

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P) || exit 1
TMP_BASE=$(CDPATH= cd -- "${TMPDIR:-/tmp}" && pwd -P) || exit 1
WORK=$(mktemp -d "$TMP_BASE/pado-wip-proof.XXXXXX") || exit 1
trap 'rm -rf -- "$WORK"' EXIT

ROOT="$WORK/run"
OUTSIDE_REMOTE="$WORK/run-outside.git"
MIRROR="$WORK/wip-mirror.sh"
export HOME="$WORK/home" TMPDIR="$WORK/tmp"
mkdir "$ROOT" "$HOME" "$TMPDIR" || exit 1
cp "$SCRIPT_DIR/wip-mirror.sh" "$MIRROR" || exit 1

# Discard inherited repository paths, identities and config overrides.
for name in "${!GIT_@}"; do
  unset "$name"
done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_ALLOW_PROTOCOL=file

PASS=0
FAIL=0

ok() { printf 'PASS: %s\n' "$1"; PASS=$((PASS + 1)); }
bad() {
  printf 'FAIL: %s\n' "$1"
  # Expected refusals write to this file, so show it only when a case fails.
  [ ! -s "$ERR" ] || sed 's/^/  last captured stderr: /' "$ERR"
  FAIL=$((FAIL + 1))
}

OUT="$WORK/stdout"
ERR="$WORK/stderr"
one_reason() {
  [ ! -s "$OUT" ] && [ "$(wc -l < "$ERR")" -eq 1 ] && grep -qF "$1" "$ERR"
}

export PADO_LOG="$ROOT/mirror.log"
: > "$PADO_LOG"

file_sha() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | cut -d' ' -f1
  else
    sha256sum "$1" | cut -d' ' -f1
  fi
}

file_mtime() {
  if stat -f %m "$1" >/dev/null 2>&1; then
    stat -f %m "$1"
  else
    stat -c %Y "$1"
  fi
}

file_mode() {
  if stat -f %Lp "$1" >/dev/null 2>&1; then
    stat -f %Lp "$1"
  else
    stat -c %a "$1"
  fi
}

manifest() (
  cd "$1" || exit 1
  set -o pipefail
  if command -v shasum >/dev/null 2>&1; then
    find . -type f -exec shasum -a 256 {} + | LC_ALL=C sort
  else
    find . -type f -exec sha256sum {} + | LC_ALL=C sort
  fi
)

capture() {
  repo="$1"
  output="$2"
  {
    printf 'INDEX_SHA=%s\n' "$(file_sha "$repo/.git/index")"
    printf 'INDEX_MTIME=%s\n' "$(file_mtime "$repo/.git/index")"
    git --no-optional-locks -C "$repo" status --porcelain=v1
    printf 'HEAD=%s\n' "$(git -C "$repo" rev-parse HEAD)"
    git -C "$repo" stash list
  } > "$output"
}

snapshot_ref() {
  git -C "$1" for-each-ref --format='%(refname)' refs/pado-wip \
    | grep -v '^refs/pado-wip/_probe/' \
    | head -1
}

probe_ref_count() {
  git -C "$1" for-each-ref --format='%(refname)' refs/pado-wip/_probe \
    | wc -l \
    | tr -d ' '
}

init_committed_repo() {
  repo="$1"
  git init -q "$repo"
  git -C "$repo" config user.name "pado-test"
  git -C "$repo" config user.email "pado-test@invalid"
  printf 'baseline\n' > "$repo/tracked.txt"
  git -C "$repo" add tracked.txt
  git -C "$repo" commit -qm baseline
}

# Run the restore commands exactly as the README prints them.
RESTORE_COMMANDS=$(awk '/^```/ {if (block ~ /core\.autocrlf=false checkout/) printf "%s", block; block=""; next}
  !/^ref=/ {block = block $0 "\n"}' "$SCRIPT_DIR/README.md")
[ -n "$RESTORE_COMMANDS" ] || exit 1
run_restore() (
  cd "$3" && push_url=$1 ref=$2 bash -c "$RESTORE_COMMANDS" >/dev/null 2>&1
)
restore_ref() {
  local dir
  dir=$(mktemp -d "$ROOT/restore.XXXXXX") && run_restore "$1" "$2" "$dir" && mv "$dir/recovered" "$3"
}

# A failed step must stop the documented commands before they touch other files.
restore_failure() (
  caller="$ROOT/restore-$1"
  remote="$ROOT/restore-remote-$1"
  init_committed_repo "$remote" && git -C "$remote" update-ref refs/pado-wip/host/main HEAD || exit 1
  ref=refs/pado-wip/host/main
  init_committed_repo "$caller"
  mkdir -p "$caller/.git/info" && printf 'mine\n' > "$caller/.git/info/attributes" || exit 1
  case "$1" in
    folder)
      init_committed_repo "$caller/recovered"
      printf 'edited\n' > "$caller/recovered/tracked.txt" ;;
    file) printf 'mine\n' > "$caller/recovered" ;;
    fetch) ref=refs/pado-wip/host/missing ;;
    template)
      mkdir "$WORK/empty-template" || exit 1
      export GIT_TEMPLATE_DIR="$WORK/empty-template" ;;
  esac
  manifest "$caller" > "$WORK/restore-before" || exit 1
  run_restore "$remote" "$ref" "$caller"
  rc=$?
  if [ "$1" = template ]; then
    [ "$rc" = 0 ] && cmp -s "$remote/tracked.txt" "$caller/recovered/tracked.txt"
    exit
  fi
  # A failed fetch can leave only the empty new repository.
  if [ "$1" = fetch ]; then
    [ ! -e "$caller/recovered/tracked.txt" ] && rm -rf -- "$caller/recovered" || exit 1
  fi
  manifest "$caller" > "$WORK/restore-after" || exit 1
  [ "$rc" != 0 ] && cmp -s "$WORK/restore-before" "$WORK/restore-after"
)
for failure in folder file fetch template; do
  if restore_failure "$failure"; then
    ok "documented restore handled $failure case safely"
  else
    bad "documented restore mishandled $failure case"
  fi
done

# Count blob reads and observe the binary prefix before cleanup.
SCAN_SRC="$ROOT/scan-src"
SCAN_BIN="$WORK/scan-bin"
git init -q "$SCAN_SRC" && mkdir "$SCAN_BIN" || exit 1
cat > "$SCAN_BIN/git" <<'STUB'
#!/bin/bash
case " $* " in
  *" cat-file blob "*) echo call >> "$SCAN_CALLS" ;;
  *" ls-tree "*) if [ "$SCAN_CASE" = list ]; then mkdir "${GIT_INDEX_FILE%/*}/blob-ids"; fi ;;
esac
exec "$SCAN_GIT" "$@"
STUB
cat > "$SCAN_BIN/grep" <<'STUB'
#!/bin/bash
case "${!#}" in */first-line) wc -c < "${!#}" >> "$SCAN_SIZES" ;; esac
exec /usr/bin/grep "$@"
STUB
cat > "$SCAN_BIN/awk" <<'STUB'
#!/bin/bash
/usr/bin/awk "$@" || exit 1
[ "$SCAN_CASE" != dedup ]
STUB
chmod +x "$SCAN_BIN"/* || exit 1

scan_case() {
  local dest="$ROOT/scan-$1.git" rc
  git init -q --bare "$dest" && git -C "$SCAN_SRC" config remote.origin.url "$dest" || exit 1
  : > "$WORK/calls"
  : > "$WORK/sizes"
  SCAN_GIT=$(command -v git) SCAN_CALLS="$WORK/calls" SCAN_SIZES="$WORK/sizes" SCAN_CASE="$1" \
    PATH="$SCAN_BIN:$PATH" PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SCAN_SRC" origin > "$OUT" 2> "$ERR"
  rc=$?
  if [ "$rc" = "$2" ] && { [ "$2" = 0 ] || { one_reason "$3" &&
      refs=$(git -C "$dest" for-each-ref) && [ -z "$refs" ]; }; }; then
    ok "snapshot scan $1"
  else
    bad "snapshot scan $1 (exit $rc)"
  fi
}

for ((i=0; i<500; i++)); do : > "$SCAN_SRC/copy-$i" || exit 1; done
scan_case repeated 0
if [ "$(wc -l < "$WORK/calls")" -eq 1 ]; then
  ok "500 identical files read once"
else
  bad "unexpected blob read count"
fi
rm "$SCAN_SRC"/copy-*
: > "$SCAN_SRC/plain"
scan_case list 1 ERROR
scan_case dedup 1 ERROR
: > "$SCAN_SRC/z.key"
scan_case duplicate-name 4 sensitive-filename
rm "$SCAN_SRC/z.key"
printf '%s' "PRIVATE"" KEY" > "$SCAN_SRC/copy-0"
cp "$SCAN_SRC/copy-0" "$SCAN_SRC/copy-1"
scan_case duplicate-secret 4 content-pattern
rm "$SCAN_SRC"/copy-* "$SCAN_SRC/plain"

# UTF-16LE text without any attributes.
secret="pass""word=$(printf '%016d' 7)"
{ printf '\377\376'; for ((i=0; i<${#secret}; i++)); do printf '%s\0' "${secret:i:1}"; done; } > "$SCAN_SRC/wide"
scan_case wide-secret 4 content-pattern
rm "$SCAN_SRC/wide"

header='version https://git-lfs.github.com/spec/v1'
printf '%s' "$header" > "$SCAN_SRC/data"
scan_case eof 4 git-lfs-pointer
printf '%s\n' "$header" > "$SCAN_SRC/data"
scan_case lf 4 git-lfs-pointer
printf '%s\r\noid sha256:%064d\r\nsize 42\r\n' "$header" 0 > "$SCAN_SRC/data"
scan_case crlf 4 git-lfs-pointer
printf '%sx' "$header" > "$SCAN_SRC/data"
printf '%s\0' "$header" > "$SCAN_SRC/binary"
printf '\n%s\n' "$header" > "$SCAN_SRC/second"
dd if=/dev/zero bs=1048576 count=8 > "$SCAN_SRC/large" 2>/dev/null || exit 1
scan_case nonpointers 0
if awk '($1 > 64) {exit 1} END {if (NR != 4) exit 1}' "$WORK/sizes"; then
  ok "bounded LFS reads including 8 MiB without newline"
else
  bad "unexpected LFS prefix sizes"
fi

# Detached worktrees share a commit and a remote, but retain separate snapshots.
detached_proof() (
  src="$ROOT/branches"
  dest="$ROOT/branches.git"
  init_committed_repo "$src"
  git init -q --bare "$dest" && git -C "$src" remote add origin "$dest" || exit 1
  export PADO_TEST_APPROVED_REMOTE=1
  original=$(bash "$MIRROR" "$src") || exit 1
  host=$(hostname -s | tr -d '\n' | tr -c 'A-Za-z0-9._-' '-')
  prefix="refs/pado-wip/$host"
  [ "$(snapshot_ref "$dest")" = "$prefix/$(git -C "$src" symbolic-ref --short HEAD)" ] || exit 1
  head=$(git -C "$src" rev-parse HEAD) || exit 1
  legacy="$prefix/detached-${head:0:12}"
  git -C "$dest" update-ref "$legacy" "$original" || exit 1
  for id in one two; do
    dir="$ROOT/tree-$id"
    git -C "$src" worktree add -q --detach "$dir" || exit 1
    git_dir=$(git -C "$dir" rev-parse --absolute-git-dir) || exit 1
    digest=$(printf %s "$git_dir" | git -C "$dir" hash-object --stdin) || exit 1
    ref="$legacy-${digest:0:12}"
    printf '%s\n' "$id" > "$dir/tracked.txt"
    bash "$MIRROR" "$dir" >/dev/null || exit 1
    if [ "$id" = one ]; then first=$ref; else second=$ref; fi
  done
  [ "$first" != "$second" ] && [ "$(git -C "$dest" for-each-ref refs/pado-wip | wc -l)" -eq 4 ] &&
    restore_ref "$dest" "$first" "$ROOT/first" && restore_ref "$dest" "$second" "$ROOT/second" &&
    cmp -s "$ROOT/tree-one/tracked.txt" "$ROOT/first/tracked.txt" &&
    cmp -s "$ROOT/tree-two/tracked.txt" "$ROOT/second/tracked.txt" || exit 1
  printf 'edited\n' > "$dir/tracked.txt"
  updated=$(bash "$MIRROR" "$dir") && [ "$(git -C "$dest" rev-parse "$second")" = "$updated" ] &&
    [ "$(git -C "$dest" show "$second:tracked.txt")" = edited ] &&
    [ "$(git -C "$dest" rev-parse "$legacy")" = "$original" ] &&
    restore_ref "$dest" "$legacy" "$ROOT/legacy" &&
    cmp -s "$src/tracked.txt" "$ROOT/legacy/tracked.txt" &&
    ! grep -qF "$git_dir" "$PADO_LOG" "$ERR"
)
if detached_proof 2> "$ERR"; then
  ok "detached worktrees restore independently and preserve branch and legacy refs"
else
  bad "detached snapshot isolation or restore failed"
fi

# Fail HEAD commands independently, including the final pre-push read.
mkdir "$WORK/head-bin" || exit 1
cat > "$WORK/head-bin/git" <<'STUB'
#!/bin/bash
case "$3" in
  rev-parse) [ "$4" = --verify ] || exec "$REAL" "$@" ;;
  symbolic-ref) ;;
  hash-object) [ "$4" = --stdin ] || exec "$REAL" "$@" ;;
  show-ref) [ "$4" = --exists ] || exec "$REAL" "$@" ;;
  *) exec "$REAL" "$@" ;;
esac
case "$FAIL_AT:$3" in
  late:rev-parse|detached-late:symbolic-ref) [ -e "$MARK" ] && exit 128; : > "$MARK" ;;
  both:symbolic-ref|both:rev-parse|"$3:$3") exit 128 ;;
esac
exec "$REAL" "$@"
STUB
chmod +x "$WORK/head-bin/git"
head_failure() (
  src="$ROOT/branches"
  dest="$ROOT/branches.git"
  case "$1" in
    hash-object|detached-late) src="$ROOT/tree-one" ;;
    show-ref) git -C "$src" symbolic-ref HEAD refs/heads/missing || exit 1 ;;
    broken) printf 'invalid\n' > "$src/.git/refs/heads/missing" ;;
  esac
  printf 'new edit\n' > "$src/tracked.txt"
  before=$(git -C "$dest" for-each-ref) || exit 1
  REAL=$(command -v git) MARK="$WORK/head-read-$1" FAIL_AT="$1" PATH="$WORK/head-bin:$PATH" \
    PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$src" > "$OUT" 2> "$ERR"
  [ "$?" = 1 ] && one_reason ERROR &&
    { [[ "$1" != *late ]] || grep -qF 'destination 1 (0/1 updated)' "$ERR"; } &&
    [ "$(git -C "$dest" for-each-ref)" = "$before" ]
)
for failure in symbolic-ref rev-parse both late detached-late hash-object show-ref broken; do
  if head_failure "$failure"; then
    ok "source lookup failure stopped safely ($failure)"
  else
    bad "source lookup failure mishandled ($failure)"
  fi
done

# Compare both the stored blobs and a checkout with conversions disabled.
bytes_proof() (
  src="$ROOT/bytes-$1"
  dest="$src.git"
  recovered="$src-out"
  init_committed_repo "$src"
  git init -q --bare "$dest" && git -C "$src" remote add origin "$dest" || exit 1
  printf 'first\r\nlast' > "$src/tracked.txt"
  printf 'first\nlast\n' > "$src/lf"
  printf 'first\r\nlast\n' > "$src/mixed"
  printf 'binary\0\r\n' > "$src/binary"
  if [ "$1" = input ] || [ "$1" = true ]; then
    git -C "$src" config core.autocrlf "$1"
    git -C "$src" config core.safecrlf true
  fi
  if [ "$1" = attrs ]; then
    git -C "$src" config core.autocrlf input
    cat > "$src/.gitattributes" <<'ATTR'
[attr]normalize text eol=lf
tracked.txt text
mixed text=auto
lf eol=crlf
*.odd normalize
legacy crlf
expanded ident
wide working-tree-encoding=UTF-16
unfinished working-tree-encoding=UTF-16
link text
ATTR
    odd=$'-한글 "\\\npath.odd'
    printf 'run\r\n' > "$src/$odd"
    chmod +x "$src/$odd"
    ln -s tracked.txt "$src/link" || exit 1
    printf 'legacy\r\n' > "$src/legacy"
    printf '%s\n' '$Id: example $' > "$src/expanded"
    printf '\377\376a\0\r\0\n\0' > "$src/wide"
    printf 'unfinished' > "$src/unfinished"
  fi
  sha=$(PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$src") || exit 1
  restore_ref "$dest" "$(snapshot_ref "$dest")" "$recovered" || exit 1
  for file in "$src"/* "$src"/.gitattributes; do
    [ -f "$file" ] && [ ! -L "$file" ] || continue
    git -C "$dest" cat-file blob "$sha:${file##*/}" > "$WORK/stored" &&
      cmp -s "$file" "$WORK/stored" && cmp -s "$file" "$recovered/${file##*/}" || exit 1
  done
  [ "$1" != attrs ] || { [ -x "$recovered/$odd" ] && [ "$(readlink "$recovered/link")" = tracked.txt ]; }
)
for setting in plain input true attrs; do
  if bytes_proof "$setting" 2> "$ERR"; then
    ok "snapshot and restore preserve bytes ($setting)"
  else
    bad "snapshot or restore changed bytes ($setting)"
  fi
done

# ident would remove the marker before scanning a normalized blob.
bytes_src="$ROOT/bytes-attrs"
before_bytes=$(git -C "$bytes_src.git" for-each-ref) || exit 1
marker="s""k-$(printf '%016d' 1)"
printf '$Id: %s $\n' "$marker" > "$bytes_src/expanded"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$bytes_src" > "$OUT" 2> "$ERR"
if [ "$?" = 4 ] && one_reason content-pattern && ! grep -qF "$marker" "$ERR" "$PADO_LOG" &&
    [ "$(git -C "$bytes_src.git" for-each-ref)" = "$before_bytes" ]; then
  ok "raw ident blob scanned without leaking the value"
else
  bad "raw ident secret gate failed"
fi
printf 'ordinary\n' > "$bytes_src/expanded"

# Git sends the original object even if a local replacement looks harmless.
REPLACED_SRC="$ROOT/replaced"
init_committed_repo "$REPLACED_SRC"
git init -q --bare "$REPLACED_SRC.git" || exit 1
git -C "$REPLACED_SRC" remote add origin "$REPLACED_SRC.git" || exit 1
printf '%s\n' "$marker" > "$REPLACED_SRC/note"
marker_oid=$(git -C "$REPLACED_SRC" hash-object -w note) || exit 1
git -C "$REPLACED_SRC" replace "$marker_oid" "$(git -C "$REPLACED_SRC" rev-parse HEAD:tracked.txt)" || exit 1
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$REPLACED_SRC" > "$OUT" 2> "$ERR"
if [ "$?" = 4 ] && one_reason content-pattern && [ -z "$(git -C "$REPLACED_SRC.git" for-each-ref)" ]; then
  ok "secret behind a replacement object blocked"
else
  bad "secret gate read a replacement object"
fi

mkdir "$WORK/raw-bin" || exit 1
cat > "$WORK/raw-bin/git" <<'STUB'
#!/bin/bash
if [ "$3" = add ]; then
  "$REAL" "$@" && rm "$2/legacy"
  exit $?
fi
exec "$REAL" "$@"
STUB
chmod +x "$WORK/raw-bin/git"
REAL=$(command -v git) PATH="$WORK/raw-bin:$PATH" PADO_TEST_APPROVED_REMOTE=1 PADO_LOG="$WORK/raw.log" \
  bash "$MIRROR" "$bytes_src" > "$OUT" 2> "$ERR"
if [ "$?" = 1 ] && one_reason legacy && ! grep -qF legacy "$WORK/raw.log" &&
    [ "$(git -C "$bytes_src.git" for-each-ref)" = "$before_bytes" ]; then
  ok "missing raw input reported only on stderr before sending"
else
  bad "missing raw input mishandled"
fi

# A driver can look like an attribute state or become active after check-attr.
mkdir "$WORK/driver-bin" || exit 1
cat > "$WORK/driver-bin/git" <<'STUB'
#!/bin/bash
case "$3" in
  config)
    if [[ "$*" = *filter* ]]; then
      echo call >> "$TEST_DIR/config-calls"
      [ "$CASE" != enum ] || exit 128
    fi ;;
  check-attr)
    if [ "$CASE" = changed ]; then
      "$REAL" "$@" || exit 1
      printf 'payload filter=MiX=ed\047"driver\n' > "$2/.gitattributes"
      exit 0
    fi ;;
  add)
    [ "$("$REAL" -C "$2" config test.count)" = keep ] &&
      [ "$("$REAL" -C "$2" config test.param)" = keep ] || exit 1
    for key in "filter.MiX=ed'\"driver.clean" "filter.space ' = driver.smudge" filter.unset.clean filter.unspecified.process; do
      value=$("$REAL" -C "$2" config "$key") && [ -z "$value" ] || exit 1
    done
    ;;
esac
exec "$REAL" "$@"
STUB
chmod +x "$WORK/driver-bin/git"
driver_proof() (
  export CASE="$1" TEST_DIR="$ROOT/driver-$1" REAL=$(command -v git)
  src="$TEST_DIR/src"
  dest="$TEST_DIR/dest.git"
  init_committed_repo "$src"
  git init -q --bare "$dest" && git -C "$src" remote add origin "$dest" || exit 1
  export PADO_LOG="$TEST_DIR/log" PADO_TEST_APPROVED_REMOTE=1
  command='touch "$TEST_DIR/called"; exit 1'
  git -C "$src" config "filter.MiX=ed'\"driver.clean" "$command" || exit 1
  git -C "$src" config "filter.space ' = driver.smudge" "$command" || exit 1
  export GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=test.count GIT_CONFIG_VALUE_0=keep
  export GIT_CONFIG_KEY_1=filter.unset.clean GIT_CONFIG_VALUE_1="$command"
  export GIT_CONFIG_PARAMETERS="'test.param=keep' 'filter.unspecified.process=$command'"
  git -C "$src" config filter.unset.required true
  git -C "$src" config filter.unspecified.required true
  file=payload
  case "$1" in
    unset|unspecified) printf 'payload filter=%s\n' "$1" > "$src/.git/info/attributes" ;;
    disabled) printf 'payload -filter\n' > "$src/.gitattributes" ;;
    blocked|sensitive|token|email)
      file=$'odd name\nline.filtered'
      case "$1" in
        sensitive) file="hidden-$marker.filtered" ;;
        token) file="hidden_gh""p_$(printf '%024d' 0).filtered" ;;
        email) file="hidden.person""@example.test.filtered" ;;
      esac
      printf '*.filtered filter=ordinary\n' > "$src/.gitattributes" ;;
  esac
  printf 'original\r\n' > "$src/$file"
  PATH="$WORK/driver-bin:$PATH" bash "$MIRROR" "$src" > "$OUT" 2> "$ERR"
  rc=$?
  [ ! -e "$TEST_DIR/called" ] || exit 1
  case "$1" in
    enum) [ "$rc" = 1 ] && [ -s "$TEST_DIR/config-calls" ] && one_reason ERROR &&
            [ -z "$(snapshot_ref "$dest")" ] ;;
    blocked|sensitive|token|email)
      [ "$rc" = 4 ] && one_reason external-filter && [ -z "$(snapshot_ref "$dest")" ] &&
        grep -qF 'reason=external-filter (path and value not recorded)' "$PADO_LOG" &&
        ! grep -qE 'odd|hidden|filtered' "$PADO_LOG" || exit 1
      if [ "$1" = blocked ]; then grep -qF "$(printf '%q' "$file")" "$ERR"
      else ! grep -qF hidden "$ERR"; fi ;;
    *) [ "$rc" = 0 ] && git -C "$dest" cat-file blob "$(cat "$OUT"):payload" > "$TEST_DIR/stored" &&
         cmp -s "$src/payload" "$TEST_DIR/stored" && [ "$(wc -l < "$TEST_DIR/config-calls")" -eq 1 ] ;;
  esac
)
for driver_case in unset unspecified changed disabled unused blocked sensitive token email enum; do
  if driver_proof "$driver_case" 2> "$WORK/driver-errors"; then
    ok "filter isolation ($driver_case)"
  else
    bad "filter isolation failed ($driver_case)"
  fi
done

# Primary repository: dirty + staged + untracked + ignored + stash.
SRC="$ROOT/src"
BARE="$ROOT/remote.git"
init_committed_repo "$SRC"
printf 'stable\n' > "$SRC/stable.txt"
printf 'node_modules/\nignored.log\n' > "$SRC/.gitignore"
git -C "$SRC" add stable.txt .gitignore
git -C "$SRC" commit -qm fixtures
printf 'stash me\n' >> "$SRC/stable.txt"
git -C "$SRC" stash -q
printf 'dirty\n' >> "$SRC/tracked.txt"
printf 'staged\n' > "$SRC/staged.txt"
git -C "$SRC" add staged.txt
printf 'agent output\n' > "$SRC/untracked.txt"
mkdir -p "$SRC/node_modules/pkg"
printf 'ignored\n' > "$SRC/node_modules/pkg/file.txt"
printf 'ignored\n' > "$SRC/ignored.log"
git init -q --bare "$BARE"
git -C "$SRC" remote add origin "$BARE"

git --no-optional-locks -C "$SRC" status --porcelain=v1 >/dev/null
capture "$SRC" "$ROOT/before.txt"

# 1. Unknown local destination fails closed without any remote write.
unset PADO_TEST_APPROVED_REMOTE 2>/dev/null || true
bash "$MIRROR" "$SRC" origin >/dev/null 2> "$ERR"
rc=$?
ref_count=$(git -C "$BARE" for-each-ref | wc -l | tr -d ' ')
if [ "$rc" = 3 ] && [ "$ref_count" = 0 ]; then
  ok "unknown destination stopped with zero refs"
else
  bad "unknown destination was not fail-closed"
fi

# 2. Test bypass is limited to the bundled run/ directory.
git init -q --bare "$OUTSIDE_REMOTE"
OUTSIDE_SRC="$ROOT/outside-src"
init_committed_repo "$OUTSIDE_SRC"
git -C "$OUTSIDE_SRC" remote add origin "$OUTSIDE_REMOTE"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$OUTSIDE_SRC" origin >/dev/null 2> "$ERR"
rc=$?
outside_refs=$(git -C "$OUTSIDE_REMOTE" for-each-ref | wc -l | tr -d ' ')
if [ "$rc" = 3 ] && [ "$outside_refs" = 0 ]; then
  ok "test bypass rejected a destination outside the harness"
else
  bad "test bypass escaped the harness boundary"
fi

# 3. Successful mirror under the exact local harness boundary.
new_oid=$(git -C "$SRC" hash-object untracked.txt) || exit 1
manifest "$SRC" > "$WORK/git-before" || exit 1
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SRC" origin >/dev/null
rc=$?
manifest "$SRC" > "$WORK/git-after" || exit 1
WIP_REF=$(snapshot_ref "$BARE")
if [ "$rc" = 0 ] && [ -n "$WIP_REF" ]; then
  ok "approved harness destination mirrored"
else
  bad "approved harness mirror failed"
fi
MIRROR_SHA=$(git -C "$BARE" rev-parse "$WIP_REF" 2>/dev/null)
if cmp -s "$WORK/git-before" "$WORK/git-after" \
    && ! git -C "$SRC" cat-file -e "$new_oid" 2>/dev/null \
    && ! git -C "$SRC" cat-file -e "$MIRROR_SHA" 2>/dev/null \
    && [ "$(git -C "$BARE" rev-parse "$MIRROR_SHA:untracked.txt")" = "$new_oid" ] \
    && git -C "$BARE" fsck --full >/dev/null 2>&1; then
  ok "source files unchanged and remote snapshot self-contained"
else
  bad "source files changed or remote snapshot incomplete"
fi

# 4. Probe is unique per invocation and removed before snapshot upload.
if [ "$(probe_ref_count "$BARE")" = 0 ]; then
  ok "write probe left no remote ref"
else
  bad "write probe ref remained"
fi

# 5. Snapshot is a root commit, so local HEAD/history was not transferred as a parent.
if ! git -C "$BARE" cat-file -p "$MIRROR_SHA" | grep -q '^parent '; then
  ok "snapshot is a root commit"
else
  bad "snapshot retained local history"
fi

# 6. Original branch, status, stash, and index remain identical.
capture "$SRC" "$ROOT/after.txt"
if diff -u "$ROOT/before.txt" "$ROOT/after.txt" > "$ROOT/invasive.diff"; then
  ok "working tree, HEAD, stash, and index stayed unchanged"
else
  bad "source Git state changed"
fi

# 7. Ignored files stay out while staged and untracked files are included.
TREE_FILES=$(git -C "$BARE" ls-tree -r --name-only "$MIRROR_SHA")
if ! printf '%s\n' "$TREE_FILES" | grep -qE 'node_modules|ignored\.log' \
    && printf '%s\n' "$TREE_FILES" | grep -q 'staged.txt' \
    && printf '%s\n' "$TREE_FILES" | grep -q 'untracked.txt'; then
  ok "gitignore respected and staged/untracked files included"
else
  bad "snapshot file selection was incorrect"
fi

# 8. Restore into an empty repository is byte-identical for mirrored contents.
RESTORE="$ROOT/restore"
git init -q "$RESTORE"
git -C "$RESTORE" fetch -q "$BARE" "$WIP_REF"
git -C "$RESTORE" -c advice.detachedHead=false checkout -qf FETCH_HEAD
if diff -r -x .git -x node_modules -x ignored.log "$SRC" "$RESTORE" > "$ROOT/restore.diff"; then
  ok "restore matched mirrored file contents"
else
  bad "restore content differed"
fi

# 9. Secret scanning reads exact tree blobs and handles unusual filenames.
SECRET_VALUE="s""k-proof-$(printf 'a%.0s' 1 2 3 4 5 6 7 8 9 10 11 12)"
WEIRD_FILE="$SRC/odd-$SECRET_VALUE
name-파일.py"
printf 'token = "%s"\n' "$SECRET_VALUE" > "$WEIRD_FILE"
capture "$SRC" "$ROOT/before-secret.txt"
secret_oid=$(git -C "$SRC" hash-object -- "$WEIRD_FILE") || exit 1
manifest "$SRC" > "$WORK/git-before" || exit 1
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SRC" origin > "$OUT" 2> "$ERR"
rc=$?
if one_reason "content-pattern" && ! grep -qE "odd-|name-파일|$SECRET_VALUE" "$ERR" "$PADO_LOG"; then
  ok "secret refusal explains the block without leaking the name or value"
else
  bad "missing or unsafe secret diagnostic"
fi
manifest "$SRC" > "$WORK/git-after" || exit 1
if [ "$rc" = 4 ] && ! git -C "$SRC" cat-file -e "$secret_oid" 2>/dev/null \
    && cmp -s "$WORK/git-before" "$WORK/git-after"; then
  ok "blocked untracked blob absent and source files unchanged"
else
  bad "blocked snapshot left objects or changed source files"
fi
after_secret_sha=$(git -C "$BARE" rev-parse "$WIP_REF")
capture "$SRC" "$ROOT/after-secret.txt"
if [ "$rc" = 4 ] && [ "$after_secret_sha" = "$MIRROR_SHA" ]; then
  ok "unusual-filename secret blocked before remote write"
else
  bad "unusual-filename secret was not blocked"
fi
if ! grep -qF "$SECRET_VALUE" "$PADO_LOG" \
    && diff -q "$ROOT/before-secret.txt" "$ROOT/after-secret.txt" >/dev/null; then
  ok "blocked value stayed out of logs and source state stayed unchanged"
else
  bad "blocked path leaked or changed source state"
fi
rm -f -- "$WEIRD_FILE"

# 10. Invoking from a subdirectory still scans the repository top level.
mkdir -p "$SRC/nested/deeper"
printf 'secret = "%s"\n' "$SECRET_VALUE" > "$SRC/root-secret.py"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SRC/nested/deeper" origin >/dev/null 2> "$ERR"
rc=$?
if [ "$rc" = 4 ] && [ "$(git -C "$BARE" rev-parse "$WIP_REF")" = "$MIRROR_SHA" ]; then
  ok "subdirectory invocation scanned the repository root"
else
  bad "subdirectory invocation skipped a root file"
fi
rm -f -- "$SRC/root-secret.py"

# 11. Benign task identifiers do not false-positive, and repeat mirrors work.
printf 'queue.enqueue("task-1234567890-abcdef")\n' > "$SRC/scheduler.txt"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SRC" origin >/dev/null
rc=$?
SECOND_SHA=$(git -C "$BARE" rev-parse "$WIP_REF")
if [ "$rc" = 0 ] && [ "$SECOND_SHA" != "$MIRROR_SHA" ] \
    && [ "$(probe_ref_count "$BARE")" = 0 ]; then
  ok "repeat mirror replaced the snapshot without a false positive"
else
  bad "repeat mirror or benign identifier handling failed"
fi
rm -f -- "$SRC/scheduler.txt"

# Scan the original sources at their repository paths.
SELF_SRC="$ROOT/self-src"
SELF_BARE="$ROOT/self.git"
init_committed_repo "$SELF_SRC"
git init -q --bare "$SELF_BARE"
git -C "$SELF_SRC" remote add origin "$SELF_BARE"
mkdir -p "$SELF_SRC/tools/wip-mirror" || exit 1
cp "$SCRIPT_DIR/wip-mirror.sh" "$SCRIPT_DIR/proof.sh" "$SELF_SRC/tools/wip-mirror/" || exit 1
cp "$SCRIPT_DIR/../public-repo-audit.sh" "$SCRIPT_DIR/../public-repo-audit-proof.sh" "$SELF_SRC/tools/" || exit 1
if PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SELF_SRC" origin >/dev/null \
    && [ -n "$(snapshot_ref "$SELF_BARE")" ]; then
  ok "mirror and audit sources mirrored"
else
  bad "mirror or audit sources blocked"
fi
printf '%s\n' "PRIVATE"" KEY" >> "$SELF_SRC/tools/wip-mirror/wip-mirror.sh"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SELF_SRC" origin >/dev/null 2> "$ERR"
if [ "$?" = 4 ]; then
  ok "synthetic key marker in mirror source blocked"
else
  bad "synthetic key marker in mirror source missed"
fi

GATE_SRC="$ROOT/gate-src"
init_committed_repo "$GATE_SRC"
mkdir "$GATE_SRC/sub"
touch "$GATE_SRC/empty"
printf 'ordinary\n' > "$GATE_SRC/large"
dd if=/dev/zero bs=65536 count=16 >> "$GATE_SRC/large" 2>/dev/null || exit 1
printf 'binary\0data\n' > "$GATE_SRC/binary"
git -C "$GATE_SRC" remote add origin "$SELF_BARE"
if PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$GATE_SRC" origin >/dev/null; then
  ok "empty, large and binary blobs mirrored"
else
  bad "empty, large or binary blob blocked"
fi

for key_path in id_rsa id_ed25519 sub/id_rsa sub/id_ed25519 .env/item sub/.env/item sub/.envoy/item; do
  gate_bare=$(mktemp -d "$ROOT/key.XXXXXX") || exit 1
  git init -q --bare "$gate_bare" || exit 1
  git -C "$GATE_SRC" config remote.origin.url "$gate_bare" || exit 1
  case "$key_path" in */*) mkdir -p "$GATE_SRC/${key_path%/*}" || exit 1 ;; esac
  printf 'harmless\n' > "$GATE_SRC/$key_path"
  PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$GATE_SRC" origin >/dev/null 2> "$ERR"
  rc=$?
  if [ "$key_path" = sub/.envoy/item ]; then
    if [ "$rc" = 0 ]; then ok "directory with a similar name mirrored"
    else bad "directory with a similar name blocked (exit $rc)"; fi
  elif [ "$rc" = 4 ] && refs=$(git -C "$gate_bare" for-each-ref) && [ -z "$refs" ]; then
    ok "sensitive path $key_path blocked with zero refs"
  else
    bad "sensitive path $key_path check failed (exit $rc)"
  fi
  rm -f -- "$GATE_SRC/$key_path"
done

# Fail only the LFS read or header search.
mkdir "$WORK/fail-head" "$WORK/fail-grep"
printf '#!/bin/sh\nexit 1\n' > "$WORK/fail-head/head"
cat > "$WORK/fail-grep/grep" <<'STUB'
#!/bin/sh
case "$*" in *git-lfs.github.com/spec/v1*) exit 2 ;; esac
exec /usr/bin/grep "$@"
STUB
chmod +x "$WORK/fail-head/head" "$WORK/fail-grep/grep"
for stage in head grep; do
  gate_bare="$ROOT/$stage.git"
  git init -q --bare "$gate_bare" || exit 1
  git -C "$GATE_SRC" config remote.origin.url "$gate_bare" || exit 1
  PATH="$WORK/fail-$stage:$PATH" PADO_LOG="$WORK/$stage.log" PADO_TEST_APPROVED_REMOTE=1 \
    bash "$MIRROR" "$GATE_SRC" origin >/dev/null 2> "$ERR"
  rc=$?
  if [ "$rc" = 1 ] && refs=$(git -C "$gate_bare" for-each-ref) && [ -z "$refs" ] \
      && grep -q 'ERROR: LFS' "$WORK/$stage.log"; then
    ok "LFS $stage failure logged with zero refs"
  else
    bad "LFS $stage failure mishandled (exit $rc)"
  fi
done

# 12. A deleted secret in local commit history never reaches the remote.
HISTORY_SRC="$ROOT/history-src"
HISTORY_BARE="$ROOT/history-remote.git"
init_committed_repo "$HISTORY_SRC"
printf '%s\n' "$SECRET_VALUE" > "$HISTORY_SRC/old-secret.txt"
git -C "$HISTORY_SRC" add old-secret.txt
git -C "$HISTORY_SRC" commit -qm add-old-file
SECRET_HISTORY_COMMIT=$(git -C "$HISTORY_SRC" rev-parse HEAD)
git -C "$HISTORY_SRC" rm -q old-secret.txt
git -C "$HISTORY_SRC" commit -qm remove-old-file
git init -q --bare "$HISTORY_BARE"
git -C "$HISTORY_SRC" remote add origin "$HISTORY_BARE"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$HISTORY_SRC" origin >/dev/null
rc=$?
if [ "$rc" = 0 ] \
    && ! git -C "$HISTORY_BARE" cat-file -e "$SECRET_HISTORY_COMMIT^{commit}" 2>/dev/null; then
  ok "local commit history was not transferred"
else
  bad "local commit history reached the destination"
fi

# 13. An unborn repository works without user identity configuration.
UNBORN_SRC="$ROOT/unborn-src"
UNBORN_BARE="$ROOT/unborn-remote.git"
git init -q "$UNBORN_SRC"
git -C "$UNBORN_SRC" config user.useConfigOnly true
printf 'first file\n' > "$UNBORN_SRC/first.txt"
git init -q --bare "$UNBORN_BARE"
git -C "$UNBORN_SRC" remote add origin "$UNBORN_BARE"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$UNBORN_SRC" origin >/dev/null
rc=$?
UNBORN_REF=$(snapshot_ref "$UNBORN_BARE")
if [ "$rc" = 0 ] && [ -n "$UNBORN_REF" ] && \
    [ "${UNBORN_REF#refs/pado-wip/*/}" = "$(git -C "$UNBORN_SRC" symbolic-ref --short HEAD)" ]; then
  ok "unborn repository mirrored with synthetic identity"
else
  bad "unborn repository or synthetic identity failed"
fi

# 13a. Ignored paths follow the current index, with worktree contents.
INDEX_SRC="$ROOT/index-src"
INDEX_BARE="$ROOT/index.git"
init_committed_repo "$INDEX_SRC"
git init -q --bare "$INDEX_BARE" || exit 1
git -C "$INDEX_SRC" remote add origin "$INDEX_BARE" || exit 1
printf 'tracked.txt\n*.ignored\n' > "$INDEX_SRC/.gitignore"
git -C "$INDEX_SRC" rm -q --cached tracked.txt || exit 1
printf 'staged\n' > "$INDEX_SRC/forced.ignored"
git -C "$INDEX_SRC" add -f forced.ignored || exit 1
printf 'edited\n' > "$INDEX_SRC/forced.ignored"
capture "$INDEX_SRC" "$ROOT/index-before"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$INDEX_SRC" origin >/dev/null
rc=$?
capture "$INDEX_SRC" "$ROOT/index-after"
INDEX_REF=$(snapshot_ref "$INDEX_BARE")
if [ "$rc" = 0 ] && [ -n "$INDEX_REF" ] \
    && [ "$(git -C "$INDEX_BARE" show "$INDEX_REF:forced.ignored" 2>/dev/null)" = edited ]; then
  ok "force-added ignored file mirrored with worktree edits"
else
  bad "force-added ignored file missing or stale"
fi
if [ "$rc" = 0 ] && removed=$(git -C "$INDEX_BARE" ls-tree "$INDEX_REF" -- tracked.txt) \
    && [ -z "$removed" ]; then
  ok "ignored file removed from the index stayed out"
else
  bad "ignored file removed from the index reappeared"
fi
if cmp -s "$ROOT/index-before" "$ROOT/index-after"; then
  ok "ignored path staging and source state stayed unchanged"
else
  bad "source state changed while mirroring ignored paths"
fi

# 13b. An ignored path removed from the index must never run its filter.
printf 'tracked.txt filter=removed\n' > "$INDEX_SRC/.gitattributes"
git -C "$INDEX_SRC" config filter.removed.clean ': > "$PADO_FILTER_MARKER"; cat' || exit 1
if PADO_FILTER_MARKER="$ROOT/removed-filter" PADO_TEST_APPROVED_REMOTE=1 \
    bash "$MIRROR" "$INDEX_SRC" origin >/dev/null && [ ! -e "$ROOT/removed-filter" ]; then
  ok "ignored path removed from the index did not run its filter"
else
  bad "removed path triggered its filter or blocked the mirror"
fi

# 13c. Index flags must not hide edits.
FLAGS_SRC="$ROOT/flags-src"
FLAGS_BARE="$ROOT/flags.git"
init_committed_repo "$FLAGS_SRC"
git init -q --bare "$FLAGS_BARE" || exit 1
git -C "$FLAGS_SRC" remote add origin "$FLAGS_BARE" || exit 1
git -C "$FLAGS_SRC" update-index --assume-unchanged tracked.txt || exit 1
printf 'changed\n' > "$FLAGS_SRC/tracked.txt"
printf 'staged\n' > "$FLAGS_SRC/skipped.txt"
git -C "$FLAGS_SRC" add skipped.txt || exit 1
git -C "$FLAGS_SRC" update-index --skip-worktree skipped.txt || exit 1
printf 'updated\n' > "$FLAGS_SRC/skipped.txt"
printf 'pending\n' > "$FLAGS_SRC/pending.txt"
git -C "$FLAGS_SRC" add -N pending.txt || exit 1
if PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$FLAGS_SRC" origin >/dev/null \
    && flags_ref=$(snapshot_ref "$FLAGS_BARE") && [ -n "$flags_ref" ] \
    && [ "$(git -C "$FLAGS_BARE" show "$flags_ref:tracked.txt")" = changed ] \
    && [ "$(git -C "$FLAGS_BARE" show "$flags_ref:skipped.txt")" = updated ] \
    && [ "$(git -C "$FLAGS_BARE" show "$flags_ref:pending.txt")" = pending ]; then
  ok "assume-unchanged, skip-worktree and intent-to-add contents mirrored"
else
  bad "index flags hid worktree contents"
fi

# 13d. Mirror the unresolved file, including the conflict markers.
CONFLICT_SRC="$ROOT/conflict-src"
CONFLICT_BARE="$ROOT/conflict.git"
init_committed_repo "$CONFLICT_SRC"
git init -q --bare "$CONFLICT_BARE" || exit 1
git -C "$CONFLICT_SRC" remote add origin "$CONFLICT_BARE" || exit 1
git -C "$CONFLICT_SRC" checkout -qb side || exit 1
printf 'side\n' > "$CONFLICT_SRC/tracked.txt"
git -C "$CONFLICT_SRC" commit -qam side || exit 1
git -C "$CONFLICT_SRC" checkout -q - || exit 1
printf 'local\n' > "$CONFLICT_SRC/tracked.txt"
git -C "$CONFLICT_SRC" commit -qam local || exit 1
git -C "$CONFLICT_SRC" merge side >/dev/null
[ "$?" = 1 ] && grep -q '^<<<<<<< ' "$CONFLICT_SRC/tracked.txt" || exit 1
cp "$CONFLICT_SRC/tracked.txt" "$ROOT/conflicted" || exit 1
if PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$CONFLICT_SRC" origin >/dev/null \
    && conflict_ref=$(snapshot_ref "$CONFLICT_BARE") && [ -n "$conflict_ref" ] \
    && git -C "$CONFLICT_BARE" show "$conflict_ref:tracked.txt" > "$ROOT/mirrored-conflict" \
    && cmp -s "$ROOT/conflicted" "$ROOT/mirrored-conflict"; then
  ok "unresolved merge mirrored with conflict markers"
else
  bad "unresolved merge contents differed"
fi

# 13e. The linked worktree has its own forced addition and still tracks the baseline.
LINKED="$ROOT/linked"
git -C "$INDEX_SRC" worktree add -q --detach "$LINKED" || exit 1
cp "$INDEX_SRC/.gitignore" "$LINKED/.gitignore" || exit 1
printf 'linked\n' > "$LINKED/linked.ignored"
git -C "$LINKED" add -f linked.ignored || exit 1
if linked_sha=$(PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$LINKED" origin) \
    && [ -n "$linked_sha" ] \
    && [ "$(git -C "$INDEX_BARE" show "$linked_sha:linked.ignored" 2>/dev/null)" = linked ] \
    && git -C "$INDEX_BARE" cat-file -e "$linked_sha:tracked.txt"; then
  ok "linked worktree mirrored from its own index"
else
  bad "linked worktree index was ignored"
fi

# Read through both forms of objects/info/alternates.
SHARED="$ROOT/shared : \"source\""
git clone -q --shared "$SRC" "$SHARED" || exit 1
git -C "$SHARED" remote set-url origin "$BARE" || exit 1
git -C "$SHARED" config core.splitIndex true || exit 1
git -C "$SHARED" update-index --split-index || exit 1
touch -t 200101010101 "$SHARED"/.git/sharedindex.* || exit 1
shared_mtime=$(file_mtime "$SHARED"/.git/sharedindex.*) || exit 1
printf '#!/bin/sh\necho ran >> .git/monitor-log\nexit 1\n' > "$WORK/monitor"
chmod +x "$WORK/monitor" || exit 1
git -C "$SHARED" config core.fsmonitor "$WORK/monitor" || exit 1
for kind in absolute relative; do
  if [ "$kind" = relative ]; then
    printf '%s\n' '../../../src/.git/objects' > "$SHARED/.git/objects/info/alternates"
  fi
  printf '%s\n' "$kind" > "$SHARED/new"
  manifest "$SHARED/.git" > "$WORK/git-before" || exit 1
  if shared_sha=$(PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SHARED") \
      && [ "$(git -C "$BARE" show "$shared_sha:stable.txt")" = stable ] \
      && [ "$(git -C "$BARE" show "$shared_sha:new")" = "$kind" ] \
      && [ "$(file_mtime "$SHARED"/.git/sharedindex.*)" = "$shared_mtime" ] \
      && manifest "$SHARED/.git" > "$WORK/git-after" \
      && cmp -s "$WORK/git-before" "$WORK/git-after"; then
    ok "shared clone with $kind alternate and unusual path mirrored unchanged"
  else
    bad "shared clone with $kind alternate failed or changed"
  fi
done

check_location() {
  local label=$1 log_path=$2 temp=$3 watched=$4 rc mode expected
  case "$label" in
    *temp) expected="ERROR: unsafe or inaccessible temporary directory. Set TMPDIR outside the repository." ;;
    *) expected="ERROR: unsafe or inaccessible log. Choose a fresh writable log outside the repository." ;;
  esac
  mode=$(file_mode "$watched") || exit 1
  manifest "$GUARD" > "$WORK/location-before" || exit 1
  PADO_LOG="$log_path" TMPDIR="$temp" PADO_TEST_APPROVED_REMOTE=1 \
    bash "$MIRROR" "$GUARD_TREE" > "$OUT" 2> "$ERR"
  rc=$?
  manifest "$GUARD" > "$WORK/location-after" || exit 1
  if [ "$rc" = 1 ] && [ ! -s "$OUT" ] && printf '%s\n' "$expected" | cmp -s - "$ERR" \
      && cmp -s "$WORK/location-before" "$WORK/location-after" \
      && [ "$(file_mode "$watched")" = "$mode" ] \
      && refs=$(git -C "$GUARD_BARE" for-each-ref) && [ -z "$refs" ]; then
    ok "$label refused without source changes or remote writes"
  else
    bad "$label not safely refused (exit $rc)"
  fi
}

for location in tracked index hardlink symlink symlink-parent linked-git common-git temp default-temp; do
  GUARD=$(mktemp -d "$ROOT/guard.XXXXXX") || exit 1
  GUARD_TREE="$GUARD/main"
  GUARD_BARE="$GUARD.git"
  init_committed_repo "$GUARD_TREE"
  git init -q --bare "$GUARD_BARE" || exit 1
  git -C "$GUARD_TREE" remote add origin "$GUARD_BARE" || exit 1
  watched="$GUARD_TREE/tracked.txt"
  temp=$TMPDIR
  case "$location" in
    tracked) log_path=$watched ;;
    index) watched="$GUARD_TREE/.git/index"; log_path=$watched ;;
    hardlink) log_path="$GUARD-link"; ln "$watched" "$log_path" || exit 1 ;;
    symlink) log_path="$GUARD-link"; ln -s "$watched" "$log_path" || exit 1 ;;
    symlink-parent)
      ln -s "$GUARD_TREE" "$GUARD-link" || exit 1
      log_path="$GUARD-link/new.log" ;;
    linked-git|common-git)
      git -C "$GUARD_TREE" worktree add -q --detach "$GUARD/linked" || exit 1
      GUARD_TREE="$GUARD/linked"
      watched="$GUARD/main/.git/config"
      if [ "$location" = linked-git ]; then
        watched="$(git -C "$GUARD_TREE" rev-parse --absolute-git-dir)/HEAD"
      fi
      log_path=$watched ;;
    temp) temp=$GUARD_TREE; log_path=$PADO_LOG ;;
    default-temp) temp=$GUARD_TREE; log_path="" ;;
  esac
  chmod 644 "$watched" || exit 1
  check_location "$location" "$log_path" "$temp" "$watched"
done

# GitHub API behavior is simulated by a local gh stub. No network is used.
mkdir -p "$ROOT/bin" || exit 1
GH_STUB="$ROOT/bin/gh"
cat > "$GH_STUB" <<'STUB'
#!/bin/bash
host="${GH_HOST:-github.com}"
repo=""
selector=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    api) shift ;;
    --hostname) host="${2:-}"; shift 2 ;;
    --jq) selector="${2:-}"; shift 2 ;;
    repos/*) repo=$1; shift ;;
    *) shift ;;
  esac
done
case "$repo" in
  repos/example/public) visibility=public; writable=true ;;
  repos/example/private) visibility=private; writable=true ;;
  repos/example/readonly) visibility=private; writable=false ;;
  repos/example/host-confusion)
    if [ "$host" = "github.com" ]; then
      visibility=public
    else
      visibility=private
    fi
    writable=true
    ;;
  *) exit 1 ;;
esac
case "$selector" in
  .visibility) printf '%s\n' "$visibility" ;;
  .permissions.push) printf '%s\n' "$writable" ;;
  *visibility*permissions.push*) printf '%s\t%s\n' "$visibility" "$writable" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$GH_STUB" || exit 1

# A successful fake push exposes a missed refusal even if a real push would fail.
REAL_GIT=$(command -v git) || exit 1
cat > "$ROOT/bin/git" <<'STUB'
#!/bin/bash
# Simulate an empty GitHub remote, keeping real URL resolution.
if [ "$3" = ls-remote ] && [ "$4" != --get-url ]; then
  exit 0
fi
for arg in "$@"; do
  if [ "$arg" = "push" ]; then
    : > "$PADO_PUSH_MARKER"
    exit 0
  fi
done
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$ROOT/bin/git" || exit 1

github_refused() {
  local marker="$ROOT/push-attempted-$1"
  PADO_REAL_GIT="$REAL_GIT" \
  PADO_PUSH_MARKER="$marker" \
  PATH="$ROOT/bin:$PATH" \
    bash "$MIRROR" "$2" origin > "$OUT" 2> "$ERR"
  [ "$?" = 3 ] && [ ! -e "$marker" ]
}

GITHUB_SRC="$ROOT/github-src"
init_committed_repo "$GITHUB_SRC"
git -C "$GITHUB_SRC" remote add origin "https://github.com/example/public.git"

# 14. Confirmed-public effective push URL is refused.
git -C "$GITHUB_SRC" config pado.approvedRemote "https://github.com/example/public.git"
if github_refused 14 "$GITHUB_SRC"; then
  ok "confirmed-public GitHub destination refused"
else
  bad "public GitHub destination was not refused"
fi

# 15. Private but unapproved URL is refused.
git -C "$GITHUB_SRC" config --unset pado.approvedRemote
git -C "$GITHUB_SRC" remote set-url origin "https://github.com/example/private.git"
if github_refused 15 "$GITHUB_SRC" && one_reason "no local approval"; then
  ok "private but unapproved GitHub destination refused"
else
  bad "missing approval was not refused and explained"
fi

git -C "$GITHUB_SRC" remote set-url origin "https://github.com/example/readonly.git"
if github_refused readonly "$GITHUB_SRC" && one_reason "not confirmed writable" \
    && ! grep -qF 'example/readonly' "$ERR" "$PADO_LOG"; then
  ok "missing push permission explained without a URL"
else
  bad "missing or unsafe write permission diagnostic"
fi

# 16. Effective pushurl, not fetch URL, controls the safety decision.
git -C "$GITHUB_SRC" remote set-url origin "https://github.com/example/private.git"
git -C "$GITHUB_SRC" remote set-url --push origin "https://github.com/example/public.git"
git -C "$GITHUB_SRC" config --add pado.approvedRemote "https://github.com/example/private.git"
if github_refused 16 "$GITHUB_SRC"; then
  ok "unsafe pushurl could not hide behind a private fetch URL"
else
  bad "fetch URL was validated instead of pushurl"
fi

# 17. Credential-bearing URL is rejected without writing the credential to logs.
CREDENTIAL="tok""en-proof-private"
GITHUB_HOST="github.com"
git -C "$GITHUB_SRC" remote set-url --delete --push origin "https://github.com/example/public.git" 2>/dev/null || true
git -C "$GITHUB_SRC" remote set-url --push origin "https://user:$CREDENTIAL@$GITHUB_HOST/example/private.git"
if github_refused 17 "$GITHUB_SRC" && one_reason "credential-bearing" \
    && ! grep -qE "$CREDENTIAL|example/private" "$ERR" "$PADO_LOG"; then
  ok "URL credentials were rejected and redacted"
else
  bad "URL credential handling was unsafe"
fi

# 18. Probe cleanup failure stops before a snapshot is written.
CLEANUP_SRC="$ROOT/cleanup-src"
CLEANUP_BARE="$ROOT/cleanup-remote.git"
init_committed_repo "$CLEANUP_SRC"
git init -q --bare "$CLEANUP_BARE"
cat > "$CLEANUP_BARE/hooks/update" <<'HOOK'
#!/bin/sh
case "$1:$3" in
  refs/pado-wip/_probe/*:0000000000000000000000000000000000000000) exit 1 ;;
  *) exit 0 ;;
esac
HOOK
chmod +x "$CLEANUP_BARE/hooks/update"
git -C "$CLEANUP_SRC" remote add origin "$CLEANUP_BARE"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$CLEANUP_SRC" origin >/dev/null 2> "$ERR"
rc=$?
if [ "$rc" = 3 ] && [ -z "$(snapshot_ref "$CLEANUP_BARE")" ]; then
  ok "probe cleanup failure stopped before snapshot upload"
else
  bad "snapshot continued after probe cleanup failure"
fi

REJECT_SRC="$ROOT/reject-src"
REJECT_BARE="$ROOT/reject.git"
FIRST_BARE="$ROOT/first.git"
REJECT_LOG="$ROOT/reject.log"
init_committed_repo "$REJECT_SRC"
git init -q --bare "$REJECT_BARE"
git init -q --bare "$FIRST_BARE"
git -C "$REJECT_BARE" config receive.hideRefs refs/pado-wip/_probe/
git -C "$REJECT_SRC" remote add origin "$REJECT_BARE"

probe_rejected() {
  : > "$REJECT_LOG"
  PADO_LOG="$REJECT_LOG" PADO_TEST_APPROVED_REMOTE=1 \
    "$1" "$MIRROR" "$REJECT_SRC" origin >/dev/null 2>"$ROOT/reject.err"
  [ "$?" = 3 ] && ! grep -q 'unbound variable' "$ROOT/reject.err" \
    && grep -q 'write probe failed' "$REJECT_LOG" \
    && [ -z "$(snapshot_ref "$REJECT_BARE")" ] \
    && [ -z "$(snapshot_ref "$FIRST_BARE")" ]
}

for shell in bash /bin/bash; do
  command -v "$shell" >/dev/null || continue
  if probe_rejected "$shell"; then
    ok "first probe rejection stopped safely ($shell)"
  else
    bad "first probe rejection mishandled ($shell)"
  fi
done

git -C "$REJECT_SRC" remote set-url --add --push origin "$FIRST_BARE"
git -C "$REJECT_SRC" remote set-url --add --push origin "$REJECT_BARE"
if probe_rejected bash && [ "$(probe_ref_count "$FIRST_BARE")" = 0 ] \
    && ! grep -q 'probe cleanup failed' "$REJECT_LOG"; then
  ok "second probe rejection removed the first probe"
else
  bad "second probe rejection mishandled"
fi

cp "$CLEANUP_BARE/hooks/update" "$FIRST_BARE/hooks/update" || exit 1
if probe_rejected bash && [ "$(probe_ref_count "$FIRST_BARE")" = 1 ] \
    && grep -q 'probe cleanup failed' "$REJECT_LOG"; then
  ok "second probe rejection logged failed cleanup"
else
  bad "second probe rejection missed failed cleanup"
fi

# Return one valid destination before failing the lookup.
LOOKUP_BIN="$ROOT/lookup-bin"
mkdir "$LOOKUP_BIN" || exit 1
cat > "$LOOKUP_BIN/git" <<'STUB'
#!/bin/bash
if [ "$3" = remote ] && [ "$4" = get-url ]; then
  printf '%s\n' "$PADO_FIRST_URL"
  exit 9
fi
exec "$PADO_PUSH_STUB" "$@"
STUB
chmod +x "$LOOKUP_BIN/git" || exit 1
PADO_REAL_GIT="$REAL_GIT" PADO_PUSH_STUB="$ROOT/bin/git" \
PADO_PUSH_MARKER="$ROOT/lookup-push" PADO_FIRST_URL="$FIRST_BARE" \
PADO_LOG="$ROOT/lookup.log" PADO_TEST_APPROVED_REMOTE=1 PATH="$LOOKUP_BIN:$PATH" \
  bash "$MIRROR" "$REJECT_SRC" origin >/dev/null 2> "$ERR"
if [ "$?" = 1 ] && [ ! -e "$ROOT/lookup-push" ] \
    && grep -q 'ERROR:' "$ROOT/lookup.log"; then
  ok "partial push URL lookup failed before any push"
else
  bad "partial push URL lookup mishandled"
fi

# 19. GH_HOST cannot redirect the safety lookup away from github.com.
HOST_SRC="$ROOT/host-src"
init_committed_repo "$HOST_SRC"
HOST_URL="https://github.com/example/host-confusion.git"
git -C "$HOST_SRC" remote add origin "$HOST_URL"
git -C "$HOST_SRC" config --add pado.approvedRemote "$HOST_URL"
if GH_HOST="enterprise.invalid" github_refused 19 "$HOST_SRC"; then
  ok "GitHub safety lookup stayed pinned to github.com"
else
  bad "GH_HOST redirected or bypassed the GitHub safety lookup"
fi

# Exercise repository approvals and outbound URL resolution offline.
APP_SRC="$ROOT/approval-src"
APP_TREE="$ROOT/approval-tree"
APP_GLOBAL="$ROOT/approval-global"
APP_URL="https://github.com/example/private.git"
APP_SSH_BASE="git@github.com:"
APP_SSH="${APP_SSH_BASE}example/private.git"
init_committed_repo "$APP_SRC"
git -C "$APP_SRC" remote add origin "$APP_URL" || exit 1
git -C "$APP_SRC" worktree add -q --detach "$APP_TREE" || exit 1

check_approval() {
  local marker="$ROOT/approval-push" log="$ROOT/approval-log" rc
  rm -f "$marker" "$log"
  PADO_REAL_GIT="$REAL_GIT" PADO_PUSH_MARKER="$marker" PADO_LOG="$log" \
  GIT_CONFIG_GLOBAL="$APP_GLOBAL" PATH="${APP_BIN:+$APP_BIN:}$ROOT/bin:$PATH" \
    bash "$MIRROR" "$APP_TREE" origin >/dev/null 2> "$ERR"
  rc=$?
  if [ "$rc" = "$1" ] && {
    [ "$rc" = 0 ] && [ -e "$marker" ] ||
    { [ "$rc" = 3 ] && [ ! -e "$marker" ] && grep -qF "${3:-PRECONDITION FAIL-CLOSED}" "$log"; }
  }; then
    ok "$2"
  else
    bad "$2"
  fi
}

git config --file "$APP_GLOBAL" pado.approvedRemote "$APP_URL" || exit 1
check_approval 3 "global approval ignored" "no local approval"
: > "$APP_GLOBAL"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=pado.approvedRemote GIT_CONFIG_VALUE_0="$APP_URL" \
  check_approval 3 "environment approval ignored" "no local approval"
git -C "$APP_SRC" config pado.approvedRemote $'other\n'"$APP_URL" || exit 1
check_approval 3 "partial multiline approval refused"
git -C "$APP_SRC" config --add pado.approvedRemote "$APP_URL" || exit 1
check_approval 0 "linked worktree uses exact repository approval"
GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.worktree GIT_CONFIG_VALUE_0="$APP_SRC" \
  check_approval 3 "injected worktree refused"
GIT_CONFIG_PARAMETERS="'core.bare=false'" check_approval 3 "injected bare setting refused"

# Fail after producing valid approval data.
mkdir "$ROOT/approval-bin" || exit 1
cat > "$ROOT/approval-bin/git" <<'STUB'
#!/bin/bash
case " $* " in
  *" config "*" pado.approvedRemote "*) "$PADO_REAL_GIT" "$@"; exit 9 ;;
esac
exec "$PADO_PUSH_STUB" "$@"
STUB
chmod +x "$ROOT/approval-bin/git" || exit 1
APP_BIN="$ROOT/approval-bin" PADO_PUSH_STUB="$ROOT/bin/git" \
  check_approval 3 "approval query error refused" "approval lookup failed"

git -C "$APP_SRC" config --replace-all pado.approvedRemote "$APP_SSH" || exit 1
for rewrite in insteadOf pushInsteadOf; do
  : > "$APP_GLOBAL"
  git config --file "$APP_GLOBAL" "url.$APP_SSH_BASE.$rewrite" https://github.com/ || exit 1
  check_approval 0 "stable $rewrite destination accepted"
  git config --file "$APP_GLOBAL" "url.ssh://git@github.com/.$rewrite" git@github.com: || exit 1
  check_approval 3 "chained $rewrite refused before push"
done

# Rewrites added while the snapshot is built must still block the first write.
mkdir "$ROOT/late-bin" || exit 1
cat > "$ROOT/late-bin/git" <<'STUB'
#!/bin/bash
"$PADO_PUSH_STUB" "$@"
rc=$?
case " $* " in
  *" index-pack "*)
    "$PADO_REAL_GIT" config --file "$GIT_CONFIG_GLOBAL" "url.https://other.invalid/.$PADO_REWRITE" "$PADO_PREFIX" ;;
esac
exit "$rc"
STUB
chmod +x "$ROOT/late-bin/git" || exit 1
git -C "$APP_SRC" remote set-url origin "$APP_URL" || exit 1
git -C "$APP_SRC" config --replace-all pado.approvedRemote "$APP_URL" || exit 1
for rewrite in insteadOf pushInsteadOf; do
  : > "$APP_GLOBAL"
  APP_BIN="$ROOT/late-bin" PADO_PUSH_STUB="$ROOT/bin/git" PADO_REWRITE="$rewrite" PADO_PREFIX=https://github.com/ \
    check_approval 3 "$rewrite added during collection refused before push" "push URL could not be confirmed"
done

# A rewrite between writes must not redirect the remaining ones. The global
# hook would also delete the temporary snapshot ref if outbound hooks ran.
LATE_SRC="$ROOT/late-src"
LATE_BARE="$ROOT/late.git"
LATE_OTHER="$ROOT/late-other.git"
LATE_GLOBAL="$ROOT/late-global"
init_committed_repo "$LATE_SRC"
git init -q --bare "$LATE_BARE" || exit 1
git init -q --bare "$LATE_OTHER" || exit 1
git -C "$LATE_SRC" remote add origin "$LATE_BARE" || exit 1
mkdir "$ROOT/late-push-bin" "$ROOT/late-hooks" || exit 1
cat > "$ROOT/late-hooks/reference-transaction" <<'HOOK'
#!/bin/sh
case "$1 $(git rev-parse --absolute-git-dir)" in
  "committed "*/outbound.git)
    git for-each-ref --format='delete %(refname)' refs/pado-wip | git -c core.hooksPath=/dev/null update-ref --stdin ;;
esac
HOOK
cat > "$ROOT/late-push-bin/git" <<'STUB'
#!/bin/bash
"$PADO_REAL_GIT" "$@"
rc=$?
if [ "$3" = push ]; then
  echo push >> "$PADO_PUSHES"
  if [ "$(wc -l < "$PADO_PUSHES")" -eq "$PADO_AFTER" ]; then
    "$PADO_REAL_GIT" config --file "$GIT_CONFIG_GLOBAL" "url.$PADO_OTHER.pushInsteadOf" "$PADO_TARGET"
  fi
fi
exit "$rc"
STUB
chmod +x "$ROOT/late-push-bin/git" "$ROOT/late-hooks/reference-transaction" || exit 1
late_mirror() {
  : > "$ROOT/late-pushes"
  printf '[core]\n\thooksPath = "%s"\n' "$ROOT/late-hooks" > "$LATE_GLOBAL"
  PADO_REAL_GIT="$REAL_GIT" PADO_PUSHES="$ROOT/late-pushes" PADO_AFTER="$1" PADO_OTHER="$LATE_OTHER" \
  PADO_TARGET="$LATE_BARE" GIT_CONFIG_GLOBAL="$LATE_GLOBAL" PADO_TEST_APPROVED_REMOTE=1 \
    PATH="$ROOT/late-push-bin:$PATH" bash "$MIRROR" "$LATE_SRC" > "$OUT" 2> "$ERR"
}
late_mirror 1
if [ "$?" = 3 ] && one_reason "probe cleanup failed" && [ -z "$(git -C "$LATE_OTHER" for-each-ref)" ] \
    && [ -z "$(snapshot_ref "$LATE_BARE")" ]; then
  ok "rewrite after the probe stopped the snapshot"
else
  bad "rewrite after the probe redirected or sent a snapshot"
fi
late_mirror 2
if [ "$?" = 1 ] && one_reason "0/1 updated" && [ -z "$(git -C "$LATE_OTHER" for-each-ref)" ] \
    && [ -z "$(snapshot_ref "$LATE_BARE")" ]; then
  ok "rewrite before the snapshot push refused"
else
  bad "rewrite before the snapshot push was followed"
fi
late_mirror 0
rc=$?
late_ref=$(snapshot_ref "$LATE_BARE")
if [ "$rc" = 0 ] && [ -n "$late_ref" ] \
    && [ "$(git -C "$LATE_BARE" rev-parse "$late_ref")" = "$(cat "$OUT")" ]; then
  ok "global reference hook cannot drop the outbound snapshot"
else
  bad "success reported without the snapshot (exit $rc)"
fi

# 20. Index and candidate enumeration errors stop before any remote write.
ENUM_BIN="$ROOT/enum-bin"
mkdir -p "$ENUM_BIN"
cat > "$ENUM_BIN/git" <<'STUB'
#!/bin/bash
for arg in "$@"; do
  if [ "$arg" = push ] && [ -n "${PADO_PUSH_MARKER:-}" ]; then
    : > "$PADO_PUSH_MARKER"
    exit 0
  fi
  if [ "$arg" = "$PADO_FAIL_GIT_SUBCOMMAND" ]; then
    if [ "$arg" = -s ]; then "$PADO_REAL_GIT" "$@"; fi
    exit 9
  fi
done
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$ENUM_BIN/git"

FILES_SRC="$ROOT/files-enum-src"
FILES_BARE="$ROOT/files-enum-remote.git"
init_committed_repo "$FILES_SRC"
git init -q --bare "$FILES_BARE"
git -C "$FILES_SRC" remote add origin "$FILES_BARE"
for stage in -s update-index --cached; do
  PADO_FAIL_GIT_SUBCOMMAND="$stage" PADO_REAL_GIT="$REAL_GIT" PATH="$ENUM_BIN:$PATH" \
  PADO_LOG="$ROOT/enum-$stage.log" PADO_PUSH_MARKER="$ROOT/push-$stage" PADO_TEST_APPROVED_REMOTE=1 \
    bash "$MIRROR" "$FILES_SRC" origin >/dev/null 2> "$ERR"
  rc=$?
  files_enum_refs=$(git -C "$FILES_BARE" for-each-ref | wc -l | tr -d ' ')
  if [ "$rc" = 1 ] && [ "$files_enum_refs" = 0 ] && [ ! -e "$ROOT/push-$stage" ] \
      && grep -q 'ERROR:' "$ROOT/enum-$stage.log"; then
    ok "index or candidate failure ($stage) logged before remote writes"
  else
    bad "index or candidate failure ($stage) mishandled"
  fi
done

# 21. Snapshot-tree enumeration errors stop before any remote write.
TREE_SRC="$ROOT/tree-enum-src"
TREE_BARE="$ROOT/tree-enum-remote.git"
init_committed_repo "$TREE_SRC"
git init -q --bare "$TREE_BARE"
git -C "$TREE_SRC" remote add origin "$TREE_BARE"
PADO_FAIL_GIT_SUBCOMMAND="ls-tree" \
PADO_REAL_GIT="$REAL_GIT" \
PATH="$ENUM_BIN:$PATH" \
PADO_TEST_APPROVED_REMOTE=1 \
  bash "$MIRROR" "$TREE_SRC" origin >/dev/null 2> "$ERR"
rc=$?
tree_enum_refs=$(git -C "$TREE_BARE" for-each-ref | wc -l | tr -d ' ')
if [ "$rc" = 1 ] && [ "$tree_enum_refs" = 0 ]; then
  ok "snapshot-tree enumeration error stopped before remote writes"
else
  bad "snapshot-tree enumeration error failed open"
fi

# 22. External clean filters stop before the filter process or any push.
FILTER_SRC="$ROOT/filter-src"
FILTER_BARE="$ROOT/filter-remote.git"
FILTER_SCRIPT="$ROOT/filter-clean.sh"
FILTER_MARKER="$ROOT/filter-called"
init_committed_repo "$FILTER_SRC"
printf '*.filtered filter=fixture\n' > "$FILTER_SRC/.gitattributes"
git -C "$FILTER_SRC" add .gitattributes
git -C "$FILTER_SRC" commit -qm attributes
cat > "$FILTER_SCRIPT" <<'FILTER'
#!/bin/sh
: > "$PADO_FILTER_MARKER"
cat
FILTER
chmod +x "$FILTER_SCRIPT"
git -C "$FILTER_SRC" config filter.fixture.clean "$FILTER_SCRIPT"
printf 'ordinary content\n' > "$FILTER_SRC/payload.filtered"
git init -q --bare "$FILTER_BARE"
git -C "$FILTER_SRC" remote add origin "$FILTER_BARE"
PADO_FILTER_MARKER="$FILTER_MARKER" \
PADO_TEST_APPROVED_REMOTE=1 \
  bash "$MIRROR" "$FILTER_SRC" origin >/dev/null 2> "$ERR"
rc=$?
filter_refs=$(git -C "$FILTER_BARE" for-each-ref | wc -l | tr -d ' ')
if [ "$rc" = 4 ] && [ "$filter_refs" = 0 ] && [ ! -e "$FILTER_MARKER" ]; then
  ok "external filter stopped before filter execution and remote writes"
else
  bad "external filter executed or reached the outbound snapshot"
fi

# Check batch integrity before any remote write.
ATTR_BIN="$ROOT/attr-bin"
ATTR_SRC="$ROOT/attr-src"
ATTR_CALLS="$ROOT/attr-calls"
mkdir "$ATTR_BIN" || exit 1
cat > "$ATTR_BIN/git" <<'GIT'
#!/bin/bash
if [ "$1" = -C ] && [ "$3" = check-attr ]; then
  echo call >> "$PADO_ATTR_CALLS"
  case "$PADO_ATTR_MODE" in
    fail) "$PADO_REAL_GIT" "$@"; exit 1 ;;
    truncated) printf 'tracked.txt\0filter\0unspecified'; exit 0 ;;
    trailing) "$PADO_REAL_GIT" "$@" && printf 'partial'; exit $? ;;
  esac
fi
exec "$PADO_REAL_GIT" "$@"
GIT
chmod +x "$ATTR_BIN/git"
run_attr_mirror() {
  ATTR_BARE="$ROOT/attr-$1.git"
  git init -q --bare "$ATTR_BARE" || exit 1
  git -C "$ATTR_SRC" config remote.origin.url "$ATTR_BARE" || exit 1
  : > "$ATTR_CALLS"
  PADO_ATTR_MODE="$1" PADO_ATTR_CALLS="$ATTR_CALLS" PADO_REAL_GIT="$REAL_GIT" \
  PATH="$ATTR_BIN:$PATH" PADO_TEST_APPROVED_REMOTE=1 PADO_FILTER_MARKER="$FILTER_MARKER" \
    bash "$MIRROR" "$ATTR_SRC" origin >/dev/null 2> "$ERR"
  rc=$?
  attr_refs=$(git -C "$ATTR_BARE" for-each-ref) || exit 1
}

git init -q "$ATTR_SRC" || exit 1
run_attr_mirror empty
if [ "$rc" = 0 ] && [ -n "$(snapshot_ref "$ATTR_BARE")" ]; then
  ok "empty candidate list mirrored"
else
  bad "empty candidate list failed"
fi

init_committed_repo "$ATTR_SRC"
for mode in fail truncated trailing; do
  run_attr_mirror "$mode"
  if [ "$rc" = 1 ] && [ -z "$attr_refs" ]; then
    ok "check-attr $mode stopped before remote writes"
  else
    bad "check-attr $mode failed open"
  fi
done

# One tracked file, one unusual name and 548 ordinary files.
printf 'ordinary\n' > "$ATTR_SRC/"$'-한글 space\nline.filtered' || exit 1
for ((i=0; i<548; i++)); do
  : > "$ATTR_SRC/item-$i" || exit 1
done
run_attr_mirror batch
if [ "$rc" = 0 ] && [ -n "$(snapshot_ref "$ATTR_BARE")" ] && [ "$(wc -l < "$ATTR_CALLS")" -eq 1 ]; then
  ok "550 candidates including an unusual path mirrored with one check-attr call"
else
  bad "candidate batch did not mirror with one check-attr call"
fi

printf '*.filtered filter=fixture\n' > "$ATTR_SRC/.gitattributes"
git -C "$ATTR_SRC" config filter.fixture.clean "$FILTER_SCRIPT" || exit 1
run_attr_mirror blocked
if [ "$rc" = 4 ] && [ -z "$attr_refs" ] && [ ! -e "$FILTER_MARKER" ]; then
  ok "unusual path blocked before filter execution and remote writes"
else
  bad "unusual path filter gate failed"
fi

# 23. Canonical LFS pointers stop before any hook or remote write.
LFS_SRC="$ROOT/lfs-src"
LFS_BARE="$ROOT/lfs-remote.git"
LFS_HOOK_MARKER="$ROOT/lfs-hook-called"
init_committed_repo "$LFS_SRC"
printf 'version https://git-lfs.github.com/spec/v1\noid sha256:%s\nsize 42\n' \
  "$(printf 'a%.0s' 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32 33 34 35 36 37 38 39 40 41 42 43 44 45 46 47 48 49 50 51 52 53 54 55 56 57 58 59 60 61 62 63 64)" \
  > "$LFS_SRC/large.dat"
git -C "$LFS_SRC" add large.dat
git -C "$LFS_SRC" commit -qm lfs-pointer
git init -q --bare "$LFS_BARE"
git -C "$LFS_SRC" remote add origin "$LFS_BARE"
cat > "$LFS_SRC/.git/hooks/pre-push" <<'HOOK'
#!/bin/sh
: > "$PADO_HOOK_MARKER"
HOOK
chmod +x "$LFS_SRC/.git/hooks/pre-push"
PADO_HOOK_MARKER="$LFS_HOOK_MARKER" \
PADO_TEST_APPROVED_REMOTE=1 \
  bash "$MIRROR" "$LFS_SRC" origin >/dev/null 2> "$ERR"
rc=$?
lfs_refs=$(git -C "$LFS_BARE" for-each-ref | wc -l | tr -d ' ')
if [ "$rc" = 4 ] && [ "$lfs_refs" = 0 ] && [ ! -e "$LFS_HOOK_MARKER" ]; then
  ok "LFS pointer stopped before hooks and remote writes"
else
  bad "LFS pointer or pre-push upload channel was accepted"
fi

# 24. A repository hook cannot change the destination between validation and use.
MUTATE_SRC="$ROOT/mutate-src"
MUTATE_SAFE="$ROOT/mutate-safe.git"
MUTATE_UNSAFE="$ROOT/mutate-unsafe.git"
MUTATE_COUNT="$ROOT/mutate-hook-count"
init_committed_repo "$MUTATE_SRC"
git init -q --bare "$MUTATE_SAFE"
git init -q --bare "$MUTATE_UNSAFE"
git -C "$MUTATE_SRC" remote add origin "$MUTATE_SAFE"
cat > "$MUTATE_SRC/.git/hooks/pre-push" <<'HOOK'
#!/bin/sh
count=0
[ ! -f "$PADO_HOOK_COUNT" ] || read -r count < "$PADO_HOOK_COUNT"
count=$((count + 1))
printf '%s\n' "$count" > "$PADO_HOOK_COUNT"
if [ "$count" = 2 ]; then
  "$PADO_REAL_GIT" -C "$PADO_MUTATION_REPO" remote set-url origin "$PADO_UNSAFE_REMOTE"
fi
HOOK
chmod +x "$MUTATE_SRC/.git/hooks/pre-push"
PADO_HOOK_COUNT="$MUTATE_COUNT" \
PADO_REAL_GIT="$REAL_GIT" \
PADO_MUTATION_REPO="$MUTATE_SRC" \
PADO_UNSAFE_REMOTE="$MUTATE_UNSAFE" \
PADO_TEST_APPROVED_REMOTE=1 \
  bash "$MIRROR" "$MUTATE_SRC" origin >/dev/null
rc=$?
mutate_safe_ref=$(snapshot_ref "$MUTATE_SAFE")
mutate_unsafe_refs=$(git -C "$MUTATE_UNSAFE" for-each-ref | wc -l | tr -d ' ')
if [ "$rc" = 0 ] && [ -n "$mutate_safe_ref" ] \
    && [ "$mutate_unsafe_refs" = 0 ] && [ ! -e "$MUTATE_COUNT" ]; then
  ok "validated destination stayed bound through every push"
else
  bad "repository hook changed or observed the outbound push sequence"
fi

# 25. Every validated push URL receives the same synthetic snapshot.
MULTI_SRC="$ROOT/multi-src"
MULTI_ONE="$ROOT/multi-one.git"
MULTI_TWO="$ROOT/multi-two.git"
init_committed_repo "$MULTI_SRC"
git init -q --bare "$MULTI_ONE"
git init -q --bare "$MULTI_TWO"
git -C "$MULTI_SRC" remote add origin "$MULTI_ONE"
git -C "$MULTI_SRC" remote set-url --add --push origin "$MULTI_ONE"
git -C "$MULTI_SRC" remote set-url --add --push origin "$MULTI_TWO"
PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$MULTI_SRC" origin >/dev/null
rc=$?
multi_one_ref=$(snapshot_ref "$MULTI_ONE")
multi_two_ref=$(snapshot_ref "$MULTI_TWO")
if [ "$rc" = 0 ] && [ -n "$multi_one_ref" ] && [ -n "$multi_two_ref" ]; then
  multi_one_sha=$(git -C "$MULTI_ONE" rev-parse "$multi_one_ref")
  multi_two_sha=$(git -C "$MULTI_TWO" rev-parse "$multi_two_ref")
  if [ "$multi_one_sha" = "$multi_two_sha" ]; then
    ok "all validated push URLs received the same snapshot"
  else
    bad "validated push URLs received different snapshots"
  fi
else
  bad "multiple validated push URLs were not preserved"
fi

# 25a. Pause the older run after probe cleanup, just before its snapshot push.
LEASE_BIN="$WORK/lease-bin"
LEASE_SRC="$ROOT/lease-src"
LEASE_BARE="$ROOT/lease.git"
init_committed_repo "$LEASE_SRC"
git init -q --bare "$LEASE_BARE" || exit 1
git -C "$LEASE_SRC" remote add origin "$LEASE_BARE" || exit 1
mkdir "$LEASE_BIN" || exit 1
cat > "$LEASE_BIN/git" <<'STUB'
#!/bin/bash
case "$3" in
  push)
    : > "$PADO_SYNC/push"
    case "${!#}" in
      *:refs/pado-wip/_probe/*) ;;
      *:refs/pado-wip/*)
        : > "$PADO_SYNC/snapshot"
        if [ "$PADO_MODE" = pause ]; then
          while [ ! -e "$PADO_SYNC/resume" ]; do
            [ "$SECONDS" -lt 60 ] || exit 9
            sleep 0.05
          done
          : > "$PADO_SYNC/resumed"
        fi
        ;;
    esac
    ;;
  ls-files)
    if [ "$4" = -s ]; then
      case "$PADO_MODE" in
        branch) "$PADO_REAL_GIT" -C "$2" checkout -qb other || exit 9 ;;
        head) "$PADO_REAL_GIT" -C "$2" commit -qm advance --allow-empty || exit 9 ;;
      esac
    fi
    ;;
  ls-remote)
    if [ "$4" != --get-url ] && [ "$PADO_MODE" = lookup ] && [ "${2##*/}" = outbound.git ]; then
      for arg in "$@"; do
        if [ "$arg" = "$PADO_FAIL_URL" ]; then
          "$PADO_REAL_GIT" "$@"
          : > "$PADO_SYNC/failed"
          exit 9
        fi
      done
    fi
    ;;
esac
exec "$PADO_REAL_GIT" "$@"
STUB
chmod +x "$LEASE_BIN/git" || exit 1

lease_mirror() {
  PADO_MODE="$1" PADO_SYNC="$sync_dir" PADO_LOG="$sync_dir/log" PADO_FAIL_URL="$MULTI_TWO" \
  PADO_REAL_GIT="$REAL_GIT" PATH="$LEASE_BIN:$PATH" PADO_TEST_APPROVED_REMOTE=1 \
    bash "$MIRROR" "$2" origin 2> "$sync_dir/stderr"
}

overlap() (
  sync_dir="$WORK/$1"
  mkdir "$sync_dir" || exit 1
  printf 'older %s\n' "$1" > "$LEASE_SRC/tracked.txt"
  lease_mirror pause "$LEASE_SRC" > "$sync_dir/older" &
  older_pid=$!
  trap ': > "$sync_dir/resume"; wait "$older_pid"' EXIT
  deadline=$((SECONDS + 60))
  while [ ! -e "$sync_dir/snapshot" ]; do
    [ "$SECONDS" -lt "$deadline" ] && kill -0 "$older_pid" 2>/dev/null || exit 1
    sleep 0.05
  done
  printf 'newer %s\n' "$1" > "$LEASE_SRC/tracked.txt"
  newer=$(PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$LEASE_SRC" origin) || exit 1
  : > "$sync_dir/resume"
  wait "$older_pid"
  older_rc=$?
  trap - EXIT
  [ "$older_rc" = 1 ] && [ -e "$sync_dir/resumed" ] && [ ! -s "$sync_dir/older" ] \
    && [ "$(git -C "$LEASE_BARE" rev-parse "$WIP_REF")" = "$newer" ] \
    && [ "$(git -C "$LEASE_BARE" show "$newer:tracked.txt")" = "newer $1" ] \
    && [ "$(probe_ref_count "$LEASE_BARE")" = 0 ]
)

for state in missing existing; do
  if overlap "$state"; then
    ok "older run could not overwrite the newer snapshot ($state ref)"
  else
    bad "overlapping snapshots mishandled ($state ref)"
  fi
done

# 25b. Change only the branch, then only its commit, during collection.
for mode in branch head; do
  sync_dir="$WORK/$mode"
  mkdir "$sync_dir" || exit 1
  before_refs=$(git -C "$LEASE_BARE" for-each-ref) || exit 1
  before_head=$(git -C "$LEASE_SRC" rev-parse HEAD) || exit 1
  lease_mirror "$mode" "$LEASE_SRC" >/dev/null
  rc=$?
  after_head=$(git -C "$LEASE_SRC" rev-parse HEAD) || exit 1
  if [ "$rc" = 1 ] && [ ! -e "$sync_dir/snapshot" ] && grep -q 'ERROR:' "$sync_dir/log" \
      && [ "$(git -C "$LEASE_SRC" symbolic-ref --short HEAD)" = other ] \
      && { [ "$mode" != branch ] || [ "$before_head" = "$after_head" ]; } \
      && { [ "$mode" != head ] || [ "$before_head" != "$after_head" ]; } \
      && [ "$(git -C "$LEASE_BARE" for-each-ref)" = "$before_refs" ] \
      && [ "$(probe_ref_count "$LEASE_BARE")" = 0 ]; then
    ok "source $mode change stopped before snapshot push"
  else
    bad "source $mode change mishandled (exit $rc)"
  fi
done

# 25c. Fail the second lookup even after returning valid output.
sync_dir="$WORK/lookup"
mkdir "$sync_dir" || exit 1
lease_mirror lookup "$MULTI_SRC" >/dev/null
rc=$?
if [ "$rc" = 3 ] && [ -e "$sync_dir/failed" ] && [ ! -e "$sync_dir/push" ] \
    && grep -q 'PRECONDITION FAIL-CLOSED' "$sync_dir/log"; then
  ok "failed snapshot lookup stopped before any push"
else
  bad "failed snapshot lookup mishandled (exit $rc)"
fi

# 25d. Only the first destination has an exact match.
suffix_ref="refs/heads/$multi_two_ref"
git -C "$MULTI_TWO" update-ref "$suffix_ref" "$multi_two_sha" || exit 1
git -C "$MULTI_TWO" update-ref -d "$multi_two_ref" || exit 1
printf 'next\n' > "$MULTI_SRC/tracked.txt"
if next_sha=$(PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$MULTI_SRC" origin) \
    && [ "$next_sha" != "$multi_two_sha" ] \
    && [ "$(git -C "$MULTI_ONE" show-ref --verify --hash "$multi_one_ref")" = "$next_sha" ] \
    && [ "$(git -C "$MULTI_TWO" show-ref --verify --hash "$multi_two_ref")" = "$next_sha" ] \
    && [ "$(git -C "$MULTI_TWO" show-ref --verify --hash "$suffix_ref")" = "$multi_two_sha" ] \
    && [ "$(probe_ref_count "$MULTI_ONE")" = 0 ] && [ "$(probe_ref_count "$MULTI_TWO")" = 0 ]; then
  ok "suffix-only match ignored when creating the second snapshot ref"
else
  bad "per-destination snapshot ref matching failed"
fi

# Reject only the second snapshot, after both probes have been removed.
cat > "$MULTI_TWO/hooks/update" <<'HOOK'
#!/bin/sh
case "$1" in
  refs/pado-wip/_probe/*) exit 0 ;;
  refs/pado-wip/*) echo hidden-hook-detail >&2; exit 1 ;;
esac
HOOK
chmod +x "$MULTI_TWO/hooks/update" || exit 1
init_committed_repo "$MULTI_SRC/hidden-nested"
printf 'partial\n' > "$MULTI_SRC/tracked.txt"
PADO_LOG="$WORK/partial.log" PADO_TEST_APPROVED_REMOTE=1 \
  bash "$MIRROR" "$MULTI_SRC" > "$OUT" 2> "$ERR"
if [ "$?" = 1 ] && one_reason "1/2" && grep -qF 'destination 2' "$ERR" \
    && grep -qF "$(cat "$ERR")" "$WORK/partial.log" \
    && ! grep -qE 'multi-|hidden-' "$ERR" "$WORK/partial.log" \
    && [ "$(git -C "$MULTI_ONE" show "$multi_one_ref:tracked.txt")" = partial ] \
    && [ "$(git -C "$MULTI_TWO" show-ref --verify --hash "$multi_two_ref")" = "$next_sha" ] \
    && [ "$(probe_ref_count "$MULTI_ONE")" = 0 ] && [ "$(probe_ref_count "$MULTI_TWO")" = 0 ]; then
  ok "second snapshot rejection reported partial success despite a nested repository"
else
  bad "partial snapshot failure mishandled"
fi

# Restore from the approved push URL when the fetch URL points elsewhere.
SPLIT_SRC="$ROOT/split-src"
FETCH_BARE="$ROOT/fetch.git"
PUSH_BARE="$ROOT/push.git"
init_committed_repo "$SPLIT_SRC"
git init -q --bare "$FETCH_BARE" || exit 1
git init -q --bare "$PUSH_BARE" || exit 1
git -C "$SPLIT_SRC" remote add origin "$FETCH_BARE" || exit 1
git -C "$SPLIT_SRC" remote set-url --push origin "$PUSH_BARE" || exit 1
git -C "$SPLIT_SRC" config pado.approvedRemote "$PUSH_BARE" || exit 1
printf 'pending\n' > "$SPLIT_SRC/extra"
restore_snapshot() (
  cd "$SPLIT_SRC" || exit 1
  push_url=$(git remote get-url --push --all origin) || exit 1
  [ "$push_url" = "$(git config --local --get-all pado.approvedRemote)" ] || exit 1
  refs=$(git ls-remote --refs "$push_url" 'refs/pado-wip/*') || exit 1
  ref=$(printf '%s\n' "$refs" | awk '$2 !~ /^refs\/pado-wip\/_probe\// {print $2; exit}')
  [ -n "$ref" ] && restore_ref "$push_url" "$ref" "$ROOT/recovered" && cd "$ROOT/recovered" \
    && [ "$(git rev-parse HEAD)" = "$split_sha" ] && diff -r -x .git "$SPLIT_SRC" . >/dev/null
)
if split_sha=$(PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$SPLIT_SRC" 2> "$ERR") \
    && [ ! -s "$ERR" ] && [ -z "$(snapshot_ref "$FETCH_BARE")" ] && restore_snapshot; then
  ok "documented restore found the snapshot only at the push URL"
else
  bad "restore with separate fetch and push URLs failed"
fi

check_nested() {
  local ref before sha rc
  ref=$(snapshot_ref "$PUSH_BARE")
  before=$(git -C "$PUSH_BARE" rev-parse "$ref") || exit 1
  printf '%s\n' "$1" > "$SPLIT_SRC/tracked.txt"
  : > "$WORK/nested.log"
  PADO_LOG="$WORK/nested.log" PADO_TEST_APPROVED_REMOTE=1 \
    bash "$MIRROR" "$SPLIT_SRC" > "$OUT" 2> "$ERR"
  rc=$?
  sha=$(git -C "$PUSH_BARE" rev-parse "$ref") || exit 1
  if [ "$rc" = 5 ] && [ "$sha" != "$before" ] && [ "$(cat "$OUT")" = "$sha" ] \
      && [ "$(git -C "$PUSH_BARE" show "$sha:tracked.txt")" = "$1" ] \
      && [ "$(git -C "$PUSH_BARE" show "$sha:extra")" = pending ] \
      && [ "$(git -C "$PUSH_BARE" ls-tree -r "$sha" | grep -c '^160000 ')" -eq "$3" ] \
      && [ -z "$(git -C "$PUSH_BARE" ls-tree "$sha" -- ':(literal)hidden-[u]')" ] \
      && grep -qF "$2 nested" "$ERR" && grep -qF "separately" "$ERR" \
      && grep -qF "$(cat "$ERR")" "$WORK/nested.log" && ! grep -qF hidden- "$ERR" "$WORK/nested.log"; then
    ok "nested contents omitted and reported ($1)"
  else
    bad "nested snapshot or warning incorrect ($1, exit $rc)"
  fi
}

git init -q "$SPLIT_SRC/hidden-[u]" || exit 1
printf 'private\n' > "$SPLIT_SRC/hidden-[u]/note"
check_nested unborn 1 0
mv "$SPLIT_SRC/hidden-[u]" "$ROOT/unborn-nested" || exit 1
init_committed_repo "$SPLIT_SRC/hidden-u"
check_nested untracked 1 1
mv "$SPLIT_SRC/hidden-u" "$ROOT/committed-nested" || exit 1
git -C "$SPLIT_SRC" submodule add -q "$SRC" hidden-module || exit 1
git -C "$SPLIT_SRC" commit -qm submodule -- .gitmodules hidden-module || exit 1
check_nested clean 1 1
printf 'changed\n' >> "$SPLIT_SRC/hidden-module/tracked.txt"
check_nested dirty 1 1
mv "$ROOT/unborn-nested" "$SPLIT_SRC/hidden-[u]" || exit 1
mv "$ROOT/committed-nested" "$SPLIT_SRC/hidden-u" || exit 1
check_nested combined 3 2

# A hook's repository must not replace the requested source or outbound repo.
CALLER="$ROOT/caller"
TARGET="$ROOT/target"
DEST="$ROOT/target.git"
init_committed_repo "$CALLER"
printf 'caller\n' > "$CALLER/caller-only"
init_committed_repo "$TARGET"
git init -q --bare "$DEST"
git -C "$TARGET" remote add origin "$DEST"
printf 'target\n' > "$TARGET/tracked.txt"

caller_state() {
  git -C "$CALLER" rev-parse HEAD &&
    git -C "$CALLER" show-ref &&
    file_sha "$CALLER/.git/config" &&
    file_sha "$CALLER/.git/index"
}

before_caller=$(caller_state) || exit 1
if mirrored=$(GIT_DIR="$CALLER/.git" GIT_WORK_TREE="$CALLER" \
    GIT_QUARANTINE_PATH="$CALLER/.git/objects" \
    GIT_INDEX_FILE="$CALLER/.git/index" GIT_OBJECT_DIRECTORY="$CALLER/.git/objects" \
    PADO_TEST_APPROVED_REMOTE=1 bash "$MIRROR" "$TARGET" 2>/dev/null) \
    && [ "$(git -C "$DEST" rev-parse --verify "$(snapshot_ref "$DEST")" 2>/dev/null)" = "$mirrored" ] \
    && [ "$(git -C "$DEST" ls-tree -r --name-only "$mirrored")" = tracked.txt ] \
    && [ "$(git -C "$DEST" show "$mirrored:tracked.txt")" = target ] \
    && [ "$(caller_state)" = "$before_caller" ]; then
  ok "inherited Git paths ignored and caller unchanged"
else
  bad "inherited Git paths changed mirror behavior"
fi

PADO_LOG="$TARGET/missing.log" PADO_TEST_APPROVED_REMOTE=1 \
  bash "$MIRROR" "$ROOT/no-such-repository" origin > "$OUT" 2> "$ERR"
if [ "$?" = 1 ] && [ ! -e "$TARGET/missing.log" ] && one_reason "repository" \
    && ! grep -qF no-such-repository "$ERR"; then
  ok "missing repository keeps exit code 1"
else
  bad "missing repository refusal or diagnostic incorrect"
fi

# 26. Log is private even when the caller supplies its path.
if [ "$(file_mode "$PADO_LOG")" = 600 ]; then
  ok "log permissions are owner-only"
else
  bad "log permissions are not owner-only"
fi

if leftovers=$(find "$TMPDIR" -name 'pado-wip.*') && [ -z "$leftovers" ]; then
  ok "successful, blocked and failed runs removed temporary work directories"
else
  bad "temporary mirror data remained"
fi

printf '\nRESULT: PASS=%s FAIL=%s\n' "$PASS" "$FAIL"
[ "$FAIL" = 0 ]
