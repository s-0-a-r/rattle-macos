#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

BIN="$TMP_DIR/rtgrep"
bash "$SCRIPT_DIR/build_macos.sh" "$BIN"
file "$BIN"

"$BIN" --help >/dev/null

OUT="$(printf 'alpha\nfoo bar foo\nbeta foo\n' | "$BIN" foo)"
EXPECTED="$(printf '2:foo bar foo\n3:beta foo')"
test "$OUT" = "$EXPECTED"

set +e
printf 'alpha\nbeta\n' | "$BIN" missing >/dev/null
RC=$?
set -e
test "$RC" -eq 1

set +e
printf 'match\n' | "$BIN" "" >/dev/null 2>&1
RC=$?
set -e
test "$RC" -eq 2

set +e
"$BIN" -j 0 foo >/dev/null 2>&1
RC=$?
set -e
test "$RC" -eq 2

WORK="$TMP_DIR/corpus"
mkdir -p "$WORK/sub/deep" "$WORK/.git"
printf 'needle-at-start\nother\nlast-needle' > "$WORK/a.txt"
printf 'no hit here\n' > "$WORK/b.txt"
printf 'bin\0needle\n' > "$WORK/bin.dat"
printf 'needle in git\n' > "$WORK/.git/ignored.txt"
printf -- '-flag value\n' > "$WORK/flags.txt"
: > "$WORK/empty.txt"

for i in $(seq -w 1 20); do
  printf 'line1\nhit-%s needle\nline3\n' "$i" > "$WORK/sub/deep/f_${i}.txt"
done

test "$("$BIN" --no-line-number needle "$WORK/a.txt")" = "$(printf 'needle-at-start\nlast-needle')"
test "$("$BIN" -c needle "$WORK/a.txt")" = "2"
test "$("$BIN" -l needle "$WORK/a.txt")" = "$WORK/a.txt"
test "$("$BIN" -- -flag "$WORK/flags.txt")" = "1:-flag value"

set +e
"$BIN" needle "$WORK/empty.txt" >/dev/null
RC=$?
set -e
test "$RC" -eq 1

set +e
"$BIN" needle "$WORK/no-such-file.txt" >/dev/null 2>&1
RC=$?
set -e
test "$RC" -eq 2

RUN1="$("$BIN" -j 4 needle "$WORK")"
RUN2="$("$BIN" -j 1 needle "$WORK")"
test "$RUN1" = "$RUN2"

COUNT="$(printf '%s\n' "$RUN1" | wc -l | tr -d ' ')"
test "$COUNT" -eq 22
! printf '%s\n' "$RUN1" | grep -q "bin.dat"
! printf '%s\n' "$RUN1" | grep -q ".git"

echo "rtgrep macOS E2E: all checks passed"
