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
printf 'abc\ndef\n' | "$BIN" "$(printf '\nd')" >/dev/null 2>&1
RC=$?
set -e
test "$RC" -eq 2

set +e
"$BIN" -j 0 foo >/dev/null 2>&1
RC=$?
set -e
test "$RC" -eq 2

OUT_DASH="$(printf 'alpha\nfoo bar\n' | "$BIN" foo -)"
test "$OUT_DASH" = "2:foo bar"

WORK="$TMP_DIR/corpus"
mkdir -p "$WORK/sub/deep" "$WORK/.git"
printf 'needle-at-start\nother\nlast-needle' > "$WORK/a.txt"
printf 'no hit here\n' > "$WORK/b.txt"
printf 'bin\0needle\n' > "$WORK/bin.dat"
printf 'needle in git\n' > "$WORK/.git/ignored.txt"
printf -- '-flag value\n' > "$WORK/flags.txt"
ln -s "$WORK/a.txt" "$WORK/link_to_a.txt"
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

set +e
MIXED_OUT="$("$BIN" needle "$WORK/a.txt" "$WORK/no-such-file.txt" 2>/dev/null)"
RC=$?
set -e
test "$RC" -eq 2
test "$MIXED_OUT" = "$(printf '%s:1:needle-at-start\n%s:3:last-needle' "$WORK/a.txt" "$WORK/a.txt")"

MIXED_STDIN="$(printf 'stdin needle\n' | "$BIN" needle - "$WORK/a.txt")"
test "$MIXED_STDIN" = "$(printf '(standard input):1:stdin needle\n%s:1:needle-at-start\n%s:3:last-needle' "$WORK/a.txt" "$WORK/a.txt")"

RUN1="$("$BIN" -j 4 needle "$WORK")"
RUN2="$("$BIN" -j 1 needle "$WORK")"
test "$RUN1" = "$RUN2"

COUNT="$(printf '%s\n' "$RUN1" | wc -l | tr -d ' ')"
test "$COUNT" -eq 22
! printf '%s\n' "$RUN1" | grep -Fq "bin.dat"
! printf '%s\n' "$RUN1" | grep -Fq ".git"
! printf '%s\n' "$RUN1" | grep -Fq "link_to_a.txt"

echo "rtgrep macOS E2E: all checks passed"
