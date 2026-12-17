#!/bin/bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir "$WORK_DIR/fake-bin"
cat > "$WORK_DIR/fake-bin/apt-get" <<'SH'
#!/usr/bin/env bash
phase=unknown
for argument in "$@"; do
  case "$argument" in
    update) phase=update ;;
    dist-upgrade|upgrade) phase=upgrade ;;
    autoremove) phase=autoremove ;;
    autoclean) phase=autoclean ;;
  esac
done
printf '%s\n' "$phase" >> "${APT_PHASE_LOG:?}"
if [[ "${APT_FAIL_PHASE:-}" == "$phase" ]]; then
  printf 'mock %s failure\n' "$phase" >&2
  exit "${APT_FAIL_RC:-73}"
fi
exit 0
SH
cat > "$WORK_DIR/fake-bin/id" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == -u ]] && printf '0\n' || /usr/bin/id "$@"
SH
chmod 755 "$WORK_DIR/fake-bin/apt-get"
chmod 755 "$WORK_DIR/fake-bin/id"
cat > "$WORK_DIR/os-release" <<'OS'
ID=debian
ID_LIKE=debian
OS

# Keep the privileged helper's production apt-get path fixed.  The fixture
# copy redirects only that absolute executable path to a harmless mock.
sed -e "s#/usr/bin/apt-get#$WORK_DIR/fake-bin/apt-get#g" \
  -e "s#/etc/os-release#$WORK_DIR/os-release#g" \
  "$ROOT_DIR/external-helper.sh" > "$WORK_DIR/external-helper.sh"
chmod 755 "$WORK_DIR/external-helper.sh"

bash -n "$ROOT_DIR/external-helper.sh" "$ROOT_DIR/external-bootstrap.sh"
shellcheck "$ROOT_DIR/external-helper.sh" "$ROOT_DIR/external-bootstrap.sh"

version=$("$WORK_DIR/external-helper.sh" version)
[[ "$version" == 'ultimate-updater-external 1' ]]

printf '%s\n' '#!/usr/bin/env python3' 'print("APT_COUNTS|7|5|2|true")' > "$WORK_DIR/apt-count.py"
chmod 755 "$WORK_DIR/apt-count.py"
[[ "$(PATH="$WORK_DIR/fake-bin:$PATH" APT_PHASE_LOG="$WORK_DIR/apt-phases" UU_APT_COUNT_SCRIPT="$WORK_DIR/apt-count.py" "$WORK_DIR/external-helper.sh" status)" == 'APT_COUNTS|7|5|2|true' ]]
PATH="$WORK_DIR/fake-bin:$PATH" APT_PHASE_LOG="$WORK_DIR/apt-phases" \
  "$WORK_DIR/external-helper.sh" apt-refresh >/dev/null

: > "$WORK_DIR/apt-phases"
PATH="$WORK_DIR/fake-bin:$PATH" APT_PHASE_LOG="$WORK_DIR/apt-phases" \
  "$WORK_DIR/external-helper.sh" update
[[ "$(cat "$WORK_DIR/apt-phases")" == $'update\nupgrade\nautoremove\nautoclean' ]]

for failed_phase in autoremove autoclean; do
  : > "$WORK_DIR/apt-phases"
  set +e
  PATH="$WORK_DIR/fake-bin:$PATH" APT_PHASE_LOG="$WORK_DIR/apt-phases" \
    APT_FAIL_PHASE="$failed_phase" APT_FAIL_RC=73 \
    "$WORK_DIR/external-helper.sh" update >"$WORK_DIR/$failed_phase.out" 2>&1
  helper_rc=$?
  set -e
  [[ "$helper_rc" -eq 73 ]]
  grep -Fq "UU_APT_FAILURE phase=$failed_phase exit_code=73" "$WORK_DIR/$failed_phase.out"
  grep -Fq "mock $failed_phase failure" "$WORK_DIR/$failed_phase.out"
  if [[ "$failed_phase" == autoremove ]]; then
    ! grep -Fxq autoclean "$WORK_DIR/apt-phases"
  else
    grep -Fxq autoremove "$WORK_DIR/apt-phases"
  fi
done

if [ "$(id -u)" -ne 0 ]; then
  if "$WORK_DIR/external-helper.sh" update >/dev/null 2>&1; then
    echo 'external helper unexpectedly allowed non-root update' >&2
    exit 1
  fi
fi
if "$WORK_DIR/external-helper.sh" update extra >/dev/null 2>&1; then
  echo 'external helper unexpectedly accepted extra arguments' >&2
  exit 1
fi
if "$WORK_DIR/external-helper.sh" shell >/dev/null 2>&1; then
  echo 'external helper unexpectedly accepted arbitrary action' >&2
  exit 1
fi
grep -Fq 'apt-refresh' "$ROOT_DIR/external-bootstrap.sh"

if grep -Eq '(^|[[:space:]])(eval|source)([[:space:]]|$)' "$ROOT_DIR/external-helper.sh"; then
  echo 'external helper contains unsafe source/eval' >&2
  exit 1
fi
# apt_run intentionally forwards its own fixed, internally supplied APT
# arguments. Public action handlers still reject extra caller arguments above.
if ! grep -Fq '[ "$#" -eq 1 ]' "$ROOT_DIR/external-helper.sh" ||
  ! grep -Fq 'apt_run apt-upgrade' "$ROOT_DIR/external-helper.sh"; then
  echo 'external helper action argument validation or fixed APT dispatch is missing' >&2
  exit 1
fi
echo 'external helper validation tests: PASS'
