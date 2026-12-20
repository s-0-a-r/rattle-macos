#!/usr/bin/env bash
set -euo pipefail

if [ "$#" -ne 2 ]; then
  echo "usage: $0 <program.rtimg> <output-macho>" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
IMAGE="$1"
if [ ! -f "$IMAGE" ]; then
  echo "error: image not found: $IMAGE" >&2
  exit 1
fi
OUTPUT="$2"

clang -arch x86_64 -O2 -Wall -Wextra -Werror \
  "$SCRIPT_DIR/darwin_host.c" \
  -Wl,-sectcreate,__RATTLE,__image,"$IMAGE" \
  -o "$OUTPUT"
