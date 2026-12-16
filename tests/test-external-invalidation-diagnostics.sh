#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
awk '/^update_target\(\) \{/{copy=1} copy{print} copy && /^}/{exit}' \
  "$ROOT_DIR/external-apt.sh" >"$WORK_DIR/update-target.sh"
cat >>"$WORK_DIR/update-target.sh" <<'HARNESS'
EXTERNAL_TARGET=external-a
EXTERNAL_SAFETY_SCRIPT=/bin/true
UU_PACKAGE_MUTATION_OPERATION_ID=uu-op-20261216T120000000000000-1-2
STATUS_MODEL_LAST_RESULT=not-written
check_target() {
  EXTERNAL_LAST_CHECK_STATUS=ok
  EXTERNAL_LAST_CHECK_UPDATES=2
  EXTERNAL_LAST_CHECK_RC=0
  return 0
}
STATUS_MODEL_NEW_OPERATION_ID() { printf '%s\n' "$UU_PACKAGE_MUTATION_OPERATION_ID"; }
STATUS_MODEL_INVALIDATE_PACKAGE_DATA() {
  printf 'STATUS_MODEL_INVALIDATE_REJECTED reason=%s\n' "$UU_TEST_INVAL_REASON" >&2
  return 1
}
STATUS_MODEL_UPDATE_RESULT() { STATUS_MODEL_LAST_RESULT="$*"; }
remote_update() { : >"$WORK_DIR/remote-mutation-started"; return 0; }
for UU_TEST_INVAL_REASON in external_status_record_missing \
  target_identity_mismatch_or_ambiguous status_unreadable_or_invalid; do
  set +e
  update_target >"$WORK_DIR/$UU_TEST_INVAL_REASON.output" 2>&1
  rc=$?
  set -e
  [[ "$rc" -eq 43 ]]
  grep -Fq "reason=$UU_TEST_INVAL_REASON" "$WORK_DIR/$UU_TEST_INVAL_REASON.output"
  case "$UU_TEST_INVAL_REASON" in
    external_status_record_missing)
      grep -Fq 'external-a has no registered status record' "$WORK_DIR/$UU_TEST_INVAL_REASON.output" ;;
    target_identity_mismatch_or_ambiguous)
      grep -Fq 'saved status identity for external-a is ambiguous or inconsistent' "$WORK_DIR/$UU_TEST_INVAL_REASON.output" ;;
    status_unreadable_or_invalid)
      grep -Fq 'saved status data for external-a could not be safely validated' "$WORK_DIR/$UU_TEST_INVAL_REASON.output" ;;
  esac
  [[ ! -e "$WORK_DIR/remote-mutation-started" ]]
done
HARNESS
UU_TEST_WORK="$WORK_DIR" bash -c 'WORK_DIR="$UU_TEST_WORK"; source "$WORK_DIR/update-target.sh"'

printf '%s\n' 'External invalidation exit-43 diagnostics: PASS'
