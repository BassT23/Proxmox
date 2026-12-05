#!/usr/bin/env bash
# shellcheck disable=SC2034 # Production functions sourced below consume these fixture globals.
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
UPDATE_SOURCE="${UU_TEST_UPDATE_SOURCE:-$ROOT_DIR/update.sh}"
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT

LOCAL_FILES="$WORK_DIR/local"
mkdir -p -- "$LOCAL_FILES"
printf 'VERSION="5.2"\n' > "$LOCAL_FILES/update.sh"
FETCH_CALLS="$WORK_DIR/fetch.calls"
DOWNLOAD_CALLS="$WORK_DIR/download.calls"
HOST_UPDATE_CALLS="$WORK_DIR/host-update.calls"
TEST_INSTALLER_MARKER="$WORK_DIR/installer.marker"
BUILD_METADATA_FILE="$WORK_DIR/build-metadata"
export FETCH_CALLS DOWNLOAD_CALLS TEST_INSTALLER_MARKER

python3 - "$UPDATE_SOURCE" "$WORK_DIR/functions.sh" <<'PY'
import re
import sys
from pathlib import Path

source = Path(sys.argv[1]).read_text(encoding="utf-8")
functions = []
for name in (
    "UPDATER_SELF_UPDATE_DISABLED",
    "RUN_DOWNLOADED_INSTALLER",
    "HEADER_INFO",
    "RUN_BRANCH_UPDATE",
    "VERSION_CHECK",
    "SAME_INSTALLED_TARGET_IDENTITY",
    "UPDATE",
    "ARGUMENTS",
):
    match = re.search(
        r"(?m)^" + re.escape(name) + r"\s*\(\)\s*\{.*?^\}",
        source,
        re.DOTALL,
    )
    assert match, f"missing production function {name}"
    functions.append(match.group(0))
Path(sys.argv[2]).write_text("\n\n".join(functions) + "\n", encoding="utf-8")
PY

# shellcheck disable=SC1091 # Functions are extracted from the production script.
source "$WORK_DIR/functions.sh"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
CHECK_ROOT() { :; }
CHECK_INTERNET() { :; }
CLEAR_UPDATE_HEADER() { :; }
EFFECTIVE_HEADLESS() { return 1; }
API_UPDATE_TARGET_IDENTITY_GUARD() { return 0; }
UPDATE_HOST_ITSELF() { printf 'host-package-update\n' >> "$HOST_UPDATE_CALLS"; }
CHECK_EXTERNAL_RELEASE_PIN() { return 0; }
version_is_less() { [[ "$1" != "$2" && "$1" < "$2" ]]; }
FETCH_REMOTE_VERSION() {
  printf 'version:%s:%s\n' "$1" "${2:-}" >> "$FETCH_CALLS"
  printf '5.2\n'
}
FETCH_REMOTE_COMMIT() {
  printf 'commit:%s\n' "$1" >> "$FETCH_CALLS"
  printf '0123456789abcdef0123456789abcdef01234567\n'
}
FETCH_REMOTE_BETA() {
  printf 'beta:%s\n' "$1" >> "$FETCH_CALLS"
  printf '4\n'
}
DOWNLOAD_SHELL_FILE() {
  printf 'download:%s\n' "$1" >> "$DOWNLOAD_CALLS"
  cat > "$WORK_DIR/fake-installer.sh" <<'EOF'
#!/usr/bin/env bash
printf 'installer-ran\n' >> "$TEST_INSTALLER_MARKER"
EOF
  chmod 700 "$WORK_DIR/fake-installer.sh"
  printf '%s\n' "$WORK_DIR/fake-installer.sh"
}

HOSTNAME=controller
IP=192.0.2.10
MODE='  Host  '
INFO=true
CHECK_VERSION=true
RICM=false
WITH_HOST=true
WITH_LXC=false
WITH_VM=false
EXIT_ON_ERROR=true
UU_UPDATE_SCOPE=host
INSTALLED_VERSION=5.2
INSTALLED_BUILD_IDENTITY='5.2 beta'
INSTALLED_BRANCH=master
INSTALLED_COMMIT=''
BRANCH=master
EXPLICIT_BRANCH=false
UU_NONINTERACTIVE=true
UU_REMOTE_NODE_HANDOFF=true
UU_TEMPORARY_WORKER=false

# The staged worker has no permanent CLI installation. Its VERSION_CHECK config
# is enabled, but the normal host update must still run without fetching an
# updater version, prompting, or attempting an installer download.
[[ ! -e "$LOCAL_FILES/ultimate-updater" ]] || fail 'fixture unexpectedly has a persistent CLI'
ARGUMENTS host > "$WORK_DIR/remote-host.output" 2>&1
[[ -s "$HOST_UPDATE_CALLS" ]] || fail 'remote handoff skipped the host package-update path'
[[ ! -s "$FETCH_CALLS" ]] || fail 'remote handoff fetched updater version metadata'
[[ ! -s "$DOWNLOAD_CALLS" ]] || fail 'remote handoff downloaded an installer'
[[ ! -e "$TEST_INSTALLER_MARKER" ]] || fail 'remote handoff executed an installer'
if grep -Fq 'Want to update The Ultimate Updater first?' "$WORK_DIR/remote-host.output"; then
  fail 'remote handoff displayed the self-update prompt'
fi
[[ "${SELF_UPDATE_RUN:-false}" != true ]] || fail 'host update was marked as a self-update'

# Explicit entry points are guarded too, not only the normal header path.
: > "$FETCH_CALLS"
VERSION_CHECK > /dev/null
[[ ! -s "$FETCH_CALLS" ]] || fail 'direct remote VERSION_CHECK performed a fetch'
if UPDATE > /dev/null 2>&1; then
  fail 'remote self-update was not rejected'
else
  [[ "$?" -eq 2 ]] || fail 'remote self-update returned an unexpected status'
fi
if RUN_BRANCH_UPDATE master > /dev/null 2>&1; then
  fail 'remote branch installer was not rejected'
else
  [[ "$?" -eq 2 ]] || fail 'remote branch installer returned an unexpected status'
fi
if RUN_DOWNLOADED_INSTALLER https://example.invalid/install.sh update > /dev/null 2>&1; then
  fail 'remote downloaded installer was not rejected'
else
  [[ "$?" -eq 2 ]] || fail 'remote downloaded installer returned an unexpected status'
fi
[[ ! -s "$FETCH_CALLS" ]] || fail 'remote self-update entry point fetched metadata'
[[ ! -s "$DOWNLOAD_CALLS" ]] || fail 'remote self-update entry point downloaded an installer'

# Controller/local invocations keep their configured version check and
# installer path; both are exercised with mocks and no network access.
UU_REMOTE_NODE_HANDOFF=false
UU_TEMPORARY_WORKER=false
: > "$FETCH_CALLS"
VERSION_CHECK > /dev/null
grep -Fq 'version:master:update.sh' "$FETCH_CALLS" || fail 'local version check was suppressed'

: > "$FETCH_CALLS"
: > "$DOWNLOAD_CALLS"
UPDATE > /dev/null
[[ -s "$DOWNLOAD_CALLS" ]] || fail 'local self-update no longer reaches the installer'
[[ -s "$TEST_INSTALLER_MARKER" ]] || fail 'mock local installer did not execute'

# The separately staged UI/API worker uses its own marker so it does not
# inherit unrelated remote-handoff notification/status semantics.
UU_TEMPORARY_WORKER=true
SELF_UPDATE_RUN=false
: > "$FETCH_CALLS"
: > "$DOWNLOAD_CALLS"
HOST_UPDATE_CALLS="$WORK_DIR/temporary-host-update.calls"
ARGUMENTS host > "$WORK_DIR/temporary-worker.output" 2>&1
[[ -s "$HOST_UPDATE_CALLS" ]] || fail 'temporary worker skipped the host package-update path'
[[ ! -s "$FETCH_CALLS" ]] || fail 'temporary worker fetched updater version metadata'
[[ ! -s "$DOWNLOAD_CALLS" ]] || fail 'temporary worker downloaded an installer'
if grep -Fq 'A newer version is available' "$WORK_DIR/temporary-worker.output" ||
   grep -Fq 'Want to update The Ultimate Updater first?' "$WORK_DIR/temporary-worker.output"; then
  fail 'temporary worker displayed the self-update notice'
fi
[[ "${SELF_UPDATE_RUN:-false}" != true ]] || fail 'temporary host update was marked as updater self-update'
if UPDATE > /dev/null 2>&1; then
  fail 'temporary worker self-update entry point was not rejected'
else
  [[ "$?" -eq 2 ]] || fail 'temporary worker self-update returned an unexpected status'
fi
if RUN_BRANCH_UPDATE master > /dev/null 2>&1; then
  fail 'temporary worker branch installer was not rejected'
else
  [[ "$?" -eq 2 ]] || fail 'temporary worker branch installer returned an unexpected status'
fi
if RUN_DOWNLOADED_INSTALLER https://example.invalid/install.sh update > /dev/null 2>&1; then
  fail 'temporary worker downloaded installer was not rejected'
else
  [[ "$?" -eq 2 ]] || fail 'temporary worker downloaded installer returned an unexpected status'
fi
[[ ! -s "$FETCH_CALLS" && ! -s "$DOWNLOAD_CALLS" ]] ||
  fail 'temporary worker self-update entry point reached a fetch or download'

echo 'remote handoff self-update suppression tests: PASS'
