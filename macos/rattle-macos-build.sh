#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: rattle-macos-build.sh [OPTION]... <root.rt> <output-macho>

Compiles a Rattle crate inside the Lima x86-64 Linux bootstrap VM using
`rattle build --unproved --target x86-64-macos`, then wraps the resulting
standalone image into a native Mach-O x86-64 executable via
macos/rattle-link-macos.sh.

options:
  --crate-name NAME  crate name (default: root filename without .rt)
  --src-dir DIR      source directory for multi-file crates (must contain root.rt)
  --no-std           compile without prebuilt standard library crates
  --baseline         use --baseline code generation instead of dev build
  --vm NAME          Lima VM name (default: rattle-linux)
  --work-dir PATH    VM workspace path containing rattle/ (default: /var/tmp/rattle-work)
  -h, --help         show this help text
EOF
}

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CRATE_NAME=""
SRC_DIR=""
HAS_SRC_DIR=0
USE_STD=1
LEVEL_FLAG=""
VM="rattle-linux"
WORK_DIR="/var/tmp/rattle-work"
POSITIONAL=()

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --crate-name)
      [ "$#" -ge 2 ] || { echo "error: --crate-name needs a value" >&2; exit 2; }
      CRATE_NAME="$2"
      shift 2
      ;;
    --src-dir)
      [ "$#" -ge 2 ] || { echo "error: --src-dir needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --src-dir cannot be empty" >&2; exit 2; }
      SRC_DIR="$2"
      HAS_SRC_DIR=1
      shift 2
      ;;
    --no-std)
      USE_STD=0
      shift
      ;;
    --baseline)
      LEVEL_FLAG="--baseline"
      shift
      ;;
    --vm)
      [ "$#" -ge 2 ] || { echo "error: --vm needs a value" >&2; exit 2; }
      VM="$2"
      shift 2
      ;;
    --work-dir)
      [ "$#" -ge 2 ] || { echo "error: --work-dir needs a value" >&2; exit 2; }
      WORK_DIR="$2"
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

ROOT_FILE="${POSITIONAL[0]}"
OUTPUT="${POSITIONAL[1]}"

if [ ! -f "$ROOT_FILE" ]; then
  echo "error: source file not found: $ROOT_FILE" >&2
  exit 1
fi

OUTPUT_DIR="$(dirname -- "$OUTPUT")"
if [ ! -d "$OUTPUT_DIR" ]; then
  echo "error: output directory not found: $OUTPUT_DIR" >&2
  exit 1
fi

if [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; then
  echo "error: --work-dir must be an absolute path without ':'" >&2
  exit 2
fi

if [ -z "$CRATE_NAME" ]; then
  CRATE_NAME="$(basename -- "$ROOT_FILE" .rt)"
fi

if [[ ! "$CRATE_NAME" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
  echo "error: invalid crate name: $CRATE_NAME" >&2
  exit 2
fi
case "$CRATE_NAME" in
  _|crate|self|Self|super|extern)
    echo "error: reserved crate name: $CRATE_NAME" >&2
    exit 2
    ;;
esac

if [ "$HAS_SRC_DIR" -eq 1 ]; then
  if [ ! -d "$SRC_DIR" ]; then
    echo "error: source directory not found: $SRC_DIR" >&2
    exit 1
  fi
  ROOT_REL="$(python3 -c '
import os, sys
d = os.path.realpath(sys.argv[1])
f = os.path.realpath(sys.argv[2])
try:
    rel = os.path.relpath(f, d)
except ValueError:
    sys.exit(1)
if rel == ".." or rel.startswith("../") or os.path.isabs(rel):
    sys.exit(1)
print(rel)
' "$SRC_DIR" "$ROOT_FILE")" || {
    echo "error: root file $ROOT_FILE is not inside --src-dir $SRC_DIR" >&2
    exit 2
  }
else
  ROOT_REL="$(basename -- "$ROOT_FILE")"
fi

if [[ "$ROOT_REL" == *,* ]]; then
  echo "error: source path cannot contain ',': $ROOT_REL" >&2
  exit 2
fi

HOST_TMP="$(mktemp -d)"
VM_TMP=""
cleanup() {
  rm -rf "$HOST_TMP"
  if [[ "$VM_TMP" == /tmp/rattle-macos-build.* ]]; then
    limactl shell "$VM" -- rm -rf "$VM_TMP" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

VM_TMP="$(limactl shell "$VM" -- mktemp -d /tmp/rattle-macos-build.XXXXXX)"
limactl shell "$VM" -- mkdir -p "$VM_TMP/src/$(dirname -- "$ROOT_REL")"

if [ "$HAS_SRC_DIR" -eq 1 ]; then
  COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$SRC_DIR" . | limactl shell "$VM" -- tar -xf - -C "$VM_TMP/src"
else
  cat -- "$ROOT_FILE" | limactl shell "$VM" -- tee "$VM_TMP/src/$ROOT_REL" >/dev/null
fi

limactl shell "$VM" -- nerdctl run --rm --platform linux/amd64 \
  -v "$WORK_DIR:/work/rattle" \
  -v "$VM_TMP:/job" \
  rattle-bootstrap:latest \
  bash -lc '
    set -euo pipefail
    CRATE_NAME="$1"
    ROOT_REL="$2"
    USE_STD="$3"
    LEVEL_FLAG="$4"

    cd /work/rattle/rattle
    source bootstrap/steps.sh
    R="$PWD/build/stage3/rattle"
    S="$PWD/build/stage3"
    BUILT="$PWD/build/stage3-built"

    BUILD_ARGS=()
    LIB_ARGS=()
    if [ "$USE_STD" = "1" ]; then
      link_if_needed() {
        local target="$1" link="$2"
        if [ "$(readlink "$link" 2>/dev/null || true)" != "$target" ]; then
          ln -sfn "$target" "$link"
        fi
      }
      mkdir -p "$BUILT"
      LIB_NAMES=""
      for c in $(crates library/std); do
        n="$(name "$c")"
        link_if_needed "../stage3/$n.interface" "$BUILT/$n.rti"
        link_if_needed "../stage3/$n.codegen-interface" "$BUILT/$n.rtc"
        link_if_needed "../stage3/$n.object" "$BUILT/$n.rts"
        link_if_needed "../stage3/$n.object" "$BUILT/$n.rto"
        if [ "$LEVEL_FLAG" != "--baseline" ]; then
          if [ ! -f "$BUILT/$n.rtg" ] || [ "$S/$n.bodies" -nt "$BUILT/$n.rtg" ] || [ "$R" -nt "$BUILT/$n.rtg" ]; then
            tmp_rtg="$(mktemp "$BUILT/$n.rtg.tmp.XXXXXX")"
            trap '\''rm -f "$tmp_rtg"'\'' EXIT
            "$R" export --crate-name "$n" --output "$tmp_rtg" "$S/$n.bodies"
            mv -f "$tmp_rtg" "$BUILT/$n.rtg"
            trap - EXIT
          fi
        fi
        declare -A seen_dep=()
        deps=""
        for d in $(dependencies "$c"); do
          dn="$(name "$d")"
          if [ "$dn" = "$n" ] || [ -n "${seen_dep[$dn]:-}" ]; then
            continue
          fi
          seen_dep["$dn"]=1
          if [ -z "$deps" ]; then deps="$dn"; else deps="$deps,$dn"; fi
        done
        unset seen_dep
        if [ -z "$deps" ]; then
          BUILD_ARGS+=("$n=$BUILT/$n.rti")
        else
          BUILD_ARGS+=("$n=$BUILT/$n.rti,$deps")
        fi
        if [ -z "$LIB_NAMES" ]; then LIB_NAMES="$n"; else LIB_NAMES="$LIB_NAMES,$n"; fi
      done
      LIB_ARGS+=(--library-crates "$LIB_NAMES")
      BUILD_ARGS+=("$CRATE_NAME=/job/src/$ROOT_REL,core,std")
    else
      BUILD_ARGS+=("$CRATE_NAME=/job/src/$ROOT_REL")
    fi

    LEVEL_ARGS=()
    if [ -n "$LEVEL_FLAG" ]; then
      LEVEL_ARGS+=("$LEVEL_FLAG")
    fi

    "$R" build --unproved --target x86-64-macos "${LEVEL_ARGS[@]}" "${LIB_ARGS[@]}" \
      --crate-name "$CRATE_NAME" --output /job/program.rtimg "${BUILD_ARGS[@]}"
  ' -- "$CRATE_NAME" "$ROOT_REL" "$USE_STD" "$LEVEL_FLAG"

limactl shell "$VM" -- cat "$VM_TMP/program.rtimg" > "$HOST_TMP/program.rtimg"
bash "$SCRIPT_DIR/rattle-link-macos.sh" "$HOST_TMP/program.rtimg" "$OUTPUT"
