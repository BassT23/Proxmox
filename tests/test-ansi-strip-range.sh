#!/usr/bin/env bash
# The ANSI-strip sed calls of the plain-text mail fallback use bracket ranges
# ([0-?], [ -/], [@-~]). GNU sed resolves ranges through the locale collation:
# in en_US.UTF-8 the first one fails with "Invalid range end" and the others
# can silently match the wrong characters. Every such call must therefore run
# with LC_ALL=C. The check is static so it fails on any platform; the shipped
# expression is also run under LC_ALL=C.
set -euo pipefail

ROOT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)

count=0
for file in "$ROOT_DIR/update.sh" "$ROOT_DIR/check-updates.sh"; do
  while IFS= read -r line; do
    count=$((count + 1))
    if [[ "$line" != *'LC_ALL=C sed -r'* ]]; then
      echo "FAIL: ANSI-strip sed without LC_ALL=C in $(basename "$file"): $line" >&2
      exit 1
    fi
  done < <(awk '/(^|[^_])sed -r/ { held=$0; getline nxt; if ((held nxt) ~ /x1B.\[\[0-\?\]/) print held }' "$file")
done
[[ "$count" -ge 4 ]] || { echo "FAIL: expected at least 4 ANSI-strip sed calls, found $count" >&2; exit 1; }

out=$(printf 'a\033[1;92mb\033[0m c\n' |
  LC_ALL=C sed -r -e 's/\x1B\[[0-?]*[ -/]*[@-~]//g' -e 's/\x1B\][^\x07]*(\x07|\x1B\\\\)//g')
[[ "$out" == 'ab c' ]] || { echo "FAIL: strip result '$out'" >&2; exit 1; }

echo 'ansi strip range tests: PASS'
