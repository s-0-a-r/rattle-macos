#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

bash -n \
  "$SCRIPT_DIR/rattle-link-macos.sh" \
  "$SCRIPT_DIR/rattle-macos-build.sh" \
  "$SCRIPT_DIR/rebuild_compiler_incremental.sh" \
  "$SCRIPT_DIR/test_macos.sh"

bash "$SCRIPT_DIR/rattle-macos-build.sh" --help >/dev/null

if bash "$SCRIPT_DIR/rattle-link-macos.sh" "$TMP_DIR/missing.rtimg" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-link-macos.sh to fail on missing image" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-macos-build.sh" "$TMP_DIR/missing.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to fail on missing source" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-macos-build.sh" --bogus "$TMP_DIR/missing.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to fail on unknown option" >&2
  exit 1
fi

touch "$TMP_DIR/valid.rt"
for bad_name in 123bad crate; do
  if bash "$SCRIPT_DIR/rattle-macos-build.sh" --crate-name "$bad_name" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
    echo "error: expected rattle-macos-build.sh to reject crate name $bad_name" >&2
    exit 1
  fi
done

clang -arch x86_64 -O2 -Wall -Wextra -Werror \
  -I"$SCRIPT_DIR" \
  "$SCRIPT_DIR/test_darwin_host.c" \
  -o "$TMP_DIR/test_darwin_host"

"$TMP_DIR/test_darwin_host"
