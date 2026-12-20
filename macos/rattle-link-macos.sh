#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: $0 [--shims FILE] [--link-arg ARG]... [--] <program.rtimg> <output-macho>"
}

SHIMS=""
LINK_ARGS=()
POSITIONAL=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --shims)
      [ "$#" -ge 2 ] || { echo "error: --shims needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --shims cannot be empty" >&2; exit 2; }
      SHIMS="$2"
      shift 2
      ;;
    --link-arg)
      [ "$#" -ge 2 ] || { echo "error: --link-arg needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --link-arg cannot be empty" >&2; exit 2; }
      LINK_ARGS+=("$2")
      shift 2
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        POSITIONAL+=("$1")
        shift
      done
      ;;
    -*)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
    *)
      POSITIONAL+=("$1")
      shift
      ;;
  esac
done

if [ "${#POSITIONAL[@]}" -ne 2 ]; then
  usage >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
IMAGE="${POSITIONAL[0]}"
if [ ! -f "$IMAGE" ]; then
  echo "error: image not found: $IMAGE" >&2
  exit 1
fi
OUTPUT="${POSITIONAL[1]}"

CLANG_ARGS=(-arch x86_64 -O2 -Wall -Wextra -Werror)
if [ -n "$SHIMS" ]; then
  if [ ! -f "$SHIMS" ]; then
    echo "error: shims file not found: $SHIMS" >&2
    exit 1
  fi
  if [[ "$SHIMS" == -* ]]; then
    SHIMS="./$SHIMS"
  fi
  CLANG_ARGS+=(-DRATTLE_DARWIN_HAS_SHIMS "$SHIMS")
fi
CLANG_ARGS+=("$SCRIPT_DIR/darwin_host.c")
if [ "${#LINK_ARGS[@]}" -gt 0 ]; then
  CLANG_ARGS+=("${LINK_ARGS[@]}")
fi
CLANG_ARGS+=(-Wl,-sectcreate,__RATTLE,__image,"$IMAGE" -o "$OUTPUT")

clang "${CLANG_ARGS[@]}"
