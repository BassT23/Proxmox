#!/usr/bin/env bash
set -eo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

export UU_TARGET_SELECTION_SCRIPT="$WORK_DIR/no-target-selection.sh"

UU_M_RESPONSE_MODE=small
export UU_M_RESPONSE_MODE
curl() {
  local body=
  while (($#)); do
    case $1 in
      -o) body=$2; shift 2 ;;
      *) shift ;;
    esac
  done
  [[ -n "$body" ]] || return 2
  case "$UU_M_RESPONSE_MODE" in
    small)
      builtin printf 'VERSION="5.2"\n# small fixture\n' > "$body"
      ;;
    large)
      awk 'BEGIN { print "VERSION=\"5.2\""; for (i = 0; i < 200000; i++) print "# large fixture payload" }' > "$body"
      ;;
    malformed)
      builtin printf 'VERSION="not-a-version"\n' > "$body"
      ;;
    empty)
      : > "$body"
      ;;
    *) return 2 ;;
  esac
  builtin printf '200'
}

assert_eq() {
  local expected=$1 actual=$2 label=$3
  if [[ "$actual" != "$expected" ]]; then
    printf 'FAIL: %s: expected <%s>, got <%s>\n' "$label" "$expected" "$actual" >&2
    exit 1
  fi
}

# Exercise real tag parsing against an isolated copy whose only substitution
# redirects the production /etc/pve lookup to temporary Proxmox config files.
mkdir -p "$WORK_DIR/pve/qemu-server"
sed "s|/etc/pve|$WORK_DIR/pve|g" "$ROOT_DIR/tag-filter.sh" > "$WORK_DIR/tag-filter-fixture.sh"
cat > "$WORK_DIR/pve/qemu-server/101.conf" <<'CONFIG'
tags: alpha;shared
CONFIG
cat > "$WORK_DIR/pve/qemu-server/102.conf" <<'CONFIG'
tags: beta
CONFIG
cat > "$WORK_DIR/pve/qemu-server/103.conf" <<'CONFIG'
tags: shared
CONFIG

source "$WORK_DIR/tag-filter-fixture.sh"
export USE_INTERNAL_TARGET_SELECTION=false
export UU_FILTER_ELIGIBLE_IDS='101 102 103'
ONLY=alpha EXCLUDE=beta
apply_only_exclude_tags ONLY EXCLUDE
assert_eq '101' "$ONLY" 'single matching tag selects one target'
assert_eq '102' "$EXCLUDE" 'nonmatching target tag remains excluded independently'

ONLY='alpha shared' EXCLUDE='missing'
apply_only_exclude_tags ONLY EXCLUDE
assert_eq '101 103' "$ONLY" 'multiple matching tags are deduplicated in config order'
assert_eq '' "$EXCLUDE" 'nonmatching exclusion produces an empty exclusion set'

ONLY=absent EXCLUDE=''
export UU_FILTER_ELIGIBLE_IDS=''
apply_only_exclude_tags ONLY EXCLUDE
assert_eq '' "$ONLY" 'empty eligible result remains empty'

for id in $(seq 1000 1249); do
  builtin printf 'tags: bulk\n' > "$WORK_DIR/pve/qemu-server/$id.conf"
done
UU_FILTER_ELIGIBLE_IDS="$(seq -s ' ' 1000 1249)"
export UU_FILTER_ELIGIBLE_IDS
ONLY=bulk EXCLUDE=''
apply_only_exclude_tags ONLY EXCLUDE
assert_eq 250 "$(wc -w <<<"$ONLY" | tr -d ' ')" 'large tag result count'

# The old producer pipeline reproduces the failure: awk exits after the first
# line while printf is still emitting a multi-megabyte payload.
awk 'BEGIN { print "VERSION=\"5.2\""; for (i = 0; i < 200000; i++) print "# legacy pipeline payload" }' > "$WORK_DIR/large-update.sh"
legacy_content=$(<"$WORK_DIR/large-update.sh")
set -o pipefail
if legacy_version=$(printf '%s\n' "$legacy_content" | awk -F'"' '/^VERSION=/ {print $2; exit}'); then
  legacy_pipeline_rc=0
else
  legacy_pipeline_rc=$?
fi
assert_eq '5.2' "$legacy_version" 'legacy parser still reads the version before producer failure'
assert_eq 141 "$legacy_pipeline_rc" 'legacy producer failure is SIGPIPE under pipefail'

# Test both the local controller copy and a staged remote-worker copy.  The
# large response must be parsed without a producer-side broken pipe.
mkdir -p "$WORK_DIR/local" "$WORK_DIR/remote" "$WORK_DIR/local-tmp" "$WORK_DIR/remote-tmp"
cp "$ROOT_DIR/tag-filter.sh" "$WORK_DIR/local/tag-filter.sh"
cp "$ROOT_DIR/tag-filter.sh" "$WORK_DIR/remote/tag-filter.sh"
export -f curl
for context in local remote; do
  context_tmp="$WORK_DIR/$context-tmp"
  source_file="$WORK_DIR/$context/tag-filter.sh"
  export TMPDIR="$context_tmp"
  if fetched=$(bash -c '
    set -euo pipefail
    shopt -s inherit_errexit
    source "$1"
    value=$(FETCH_REMOTE_VERSION develop update.sh 5)
    [[ "$value" == 5.2 ]]
    printf "%s" "$value"
  ' _ "$source_file" 2>"$WORK_DIR/$context.stderr"); then
    assert_eq '5.2' "$fetched" "$context large response version"
  else
    printf 'FAIL: %s large response fetch failed under pipefail/errexit\n' "$context" >&2
    cat "$WORK_DIR/$context.stderr" >&2
    exit 1
  fi
  [[ ! -s "$WORK_DIR/$context.stderr" ]] || { cat "$WORK_DIR/$context.stderr" >&2; exit 1; }
done

UU_M_RESPONSE_MODE=malformed
if FETCH_REMOTE_VERSION develop update.sh 5 >/dev/null 2>&1; then
  printf 'FAIL: malformed version was accepted\n' >&2
  exit 1
fi

UU_M_RESPONSE_MODE=empty
if FETCH_REMOTE_VERSION develop update.sh 5 >/dev/null 2>"$WORK_DIR/empty.stderr"; then
  printf 'FAIL: empty response was accepted\n' >&2
  exit 1
fi

# A genuine output write failure remains visible and propagates through a
# pipefail pipeline; this is deliberately not suppressed by the fix.
UU_M_RESPONSE_MODE=small
if FETCH_REMOTE_VERSION develop update.sh 5 1>&- 2>"$WORK_DIR/write-error.stderr"; then
  printf 'FAIL: closed output descriptor was accepted\n' >&2
  exit 1
else
  write_rc=$?
fi
[[ "$write_rc" -ne 0 ]] || { printf 'FAIL: write error returned success\n' >&2; exit 1; }
grep -Eq 'write error|Bad file descriptor' "$WORK_DIR/write-error.stderr" || {
  printf 'FAIL: actual output write failure lacked a diagnostic\n' >&2
  exit 1
}

if FETCH_REMOTE_VERSION develop update.sh 5 1>&- 2>"$WORK_DIR/pipefail.stderr" | cat; then
  printf 'FAIL: pipefail hid the actual producer write failure\n' >&2
  exit 1
else
  pipeline_rc=$?
fi
[[ "$pipeline_rc" -ne 0 ]] || { printf 'FAIL: failed producer exit code was not propagated\n' >&2; exit 1; }

printf 'tag-filter version fetch tests: PASS\n'
