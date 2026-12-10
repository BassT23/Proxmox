#!/usr/bin/env bash
# Verify the generated remote APT check preserves refresh/count failure phases,
# original command exit codes, and useful diagnostics without contacting APT.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir -p "$WORK_DIR/bin" "$WORK_DIR/local"

cat > "$WORK_DIR/bin/id" <<'MOCK'
#!/usr/bin/env sh
printf '0\n'
MOCK
cat > "$WORK_DIR/bin/apt-get" <<'MOCK'
#!/usr/bin/env sh
printf 'mock apt index diagnostic\n' >&2
exit "${APT_MOCK_RC:-0}"
MOCK
cat > "$WORK_DIR/local/apt-count.sh" <<'MOCK'
#!/usr/bin/env sh
if [ "${COUNT_MOCK_RC:-0}" -ne 0 ]; then
  printf 'mock package count diagnostic\n' >&2
  exit "$COUNT_MOCK_RC"
fi
printf 'UU_APT_COUNTS|ok|1|0|1|true|null|[]\n'
MOCK
chmod 750 "$WORK_DIR/bin/id" "$WORK_DIR/bin/apt-get" "$WORK_DIR/local/apt-count.sh"

awk '
  /^  APT_COUNT_REMOTE_COMMAND\(\) \{/ { copy=1; print "APT_COUNT_REMOTE_COMMAND() {"; next }
  copy && /^  }$/ { print "}"; exit }
  copy { sub(/^  /, ""); print }
' "$ROOT_DIR/check-updates.sh" > "$WORK_DIR/fallback-apt-command.sh"

for builder in target-runtime fallback; do
  if [[ "$builder" == target-runtime ]]; then
    command_text=$(LOCAL_FILES="$WORK_DIR/local" \
      APT_COUNT_SHELL_SCRIPT="$WORK_DIR/local/apt-count.sh" \
      APT_COUNT_SCRIPT="$ROOT_DIR/apt-count.py" \
      bash -c 'source "$1/target-runtime.sh"; APT_COUNT_REMOTE_COMMAND' _ "$ROOT_DIR")
  else
    command_text=$(LOCAL_FILES="$WORK_DIR/local" \
      APT_COUNT_SHELL_SCRIPT="$WORK_DIR/local/apt-count.sh" \
      APT_COUNT_SCRIPT="$ROOT_DIR/apt-count.py" \
      bash -c 'source "$1"; APT_COUNT_REMOTE_COMMAND' _ "$WORK_DIR/fallback-apt-command.sh")
  fi

  set +e
  PATH="$WORK_DIR/bin:$PATH" APT_MOCK_RC=42 COUNT_MOCK_RC=0 \
    bash -c "$command_text" >"$WORK_DIR/refresh.$builder.out" 2>"$WORK_DIR/refresh.$builder.err"
  refresh_rc=$?
  PATH="$WORK_DIR/bin:$PATH" APT_MOCK_RC=0 COUNT_MOCK_RC=37 \
    bash -c "$command_text" >"$WORK_DIR/count.$builder.out" 2>"$WORK_DIR/count.$builder.err"
  count_rc=$?
  PATH="$WORK_DIR/bin:$PATH" APT_MOCK_RC=0 COUNT_MOCK_RC=0 \
    bash -c "$command_text" >"$WORK_DIR/success.$builder.out" 2>"$WORK_DIR/success.$builder.err"
  success_rc=$?
  set -e

  [[ "$refresh_rc" -eq 42 ]]
  grep -Fq 'UU_PACKAGE_CHECK_FAILURE phase=apt-index-refresh rc=42' "$WORK_DIR/refresh.$builder.err"
  grep -Fq 'mock apt index diagnostic' "$WORK_DIR/refresh.$builder.err"
  [[ ! -s "$WORK_DIR/refresh.$builder.out" ]]

  [[ "$count_rc" -eq 37 ]]
  grep -Fq 'UU_PACKAGE_CHECK_FAILURE phase=package-count rc=37' "$WORK_DIR/count.$builder.err"
  grep -Fq 'mock package count diagnostic' "$WORK_DIR/count.$builder.err"

  [[ "$success_rc" -eq 0 ]]
  grep -Fq 'UU_APT_COUNTS|ok|1|0|1|true|null|[]' "$WORK_DIR/success.$builder.out"
  [[ ! -s "$WORK_DIR/success.$builder.err" ]]
done

echo 'package-manager error diagnostics: PASS (both APT builders preserve phases, output, and exit codes)'
