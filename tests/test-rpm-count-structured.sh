#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
WORK_DIR=$(mktemp -d)
trap 'rm -rf -- "$WORK_DIR"' EXIT
mkdir "$WORK_DIR/bin"

cat > "$WORK_DIR/bin/dnf" <<'SH'
#!/bin/sh
printf '%s\n' "$*" >> "${RPM_COMMAND_LOG:?}"
for arg in "$@"; do
  if [ "$arg" = --available ]; then
    echo 'Error: argument --available: not allowed with argument --upgrades' >&2
    exit 1
  fi
done
if [ "$#" -ne 5 ] || [ "$1" != --cacheonly ] || [ "$2" != repoquery ] ||
  [ "$3" != --upgrades ] || [ "$4" != --qf ] ||
  [ "$5" != "$(printf '%%{name}\t%%{arch}\t%%{repoid}')" ]; then
  echo "unexpected RPM query arguments: $*" >&2
  exit 9
fi
case "${RPM_FIXTURE:-mixed}" in
  zero) exit 0 ;;
  mixed)
    printf 'bash\tx86_64\tfedora\nbash\tx86_64\tfedora\nopenssl\tx86_64\tupdates\n'
    exit 0
    ;;
  malformed) printf 'not-a-structured-record\n'; exit 0 ;;
  error) exit 7 ;;
esac
SH
chmod 755 "$WORK_DIR/bin/dnf"

# The fake emits the helper's requested tabular format; no human-readable DNF
# output is involved in the count contract.
expected='UU_RPM_COUNTS|ok|2|null|null|false'
export RPM_COMMAND_LOG="$WORK_DIR/commands.log"
[[ "$(PATH="$WORK_DIR/bin:/usr/bin:/bin" RPM_FIXTURE=mixed python3 "$ROOT_DIR/rpm-count.py")" == "$expected" ]]
[[ "$(PATH="$WORK_DIR/bin:/usr/bin:/bin" RPM_FIXTURE=zero python3 "$ROOT_DIR/rpm-count.py")" == 'UU_RPM_COUNTS|ok|0|null|null|false' ]]
if PATH="$WORK_DIR/bin:/usr/bin:/bin" RPM_FIXTURE=malformed python3 "$ROOT_DIR/rpm-count.py" >/dev/null; then
  echo 'malformed RPM metadata was accepted' >&2
  exit 1
fi
if PATH="$WORK_DIR/bin:/usr/bin:/bin" RPM_FIXTURE=error python3 "$ROOT_DIR/rpm-count.py" >/dev/null; then
  echo 'RPM query failure was accepted' >&2
  exit 1
fi
for locale in C en_US.UTF-8 de_DE.UTF-8 fr_FR.UTF-8 es_ES.UTF-8; do
  [[ "$(env -u LC_ALL LANG="$locale" LC_MESSAGES="$locale" PATH="$WORK_DIR/bin:/usr/bin:/bin" RPM_FIXTURE=mixed python3 "$ROOT_DIR/rpm-count.py")" == "$expected" ]]
done

if grep -Fq -- '--available' "$RPM_COMMAND_LOG"; then
  echo 'RPM repoquery uses an option incompatible with DNF --upgrades' >&2
  exit 1
fi
[[ $(wc -l < "$RPM_COMMAND_LOG") -eq 9 ]]

echo 'structured RPM count tests: PASS'
