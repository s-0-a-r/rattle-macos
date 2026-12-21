#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: rattle-macos-build.sh [OPTION]... <root.rt> <output-macho>

Compiles a Rattle crate using `rattle build --unproved --target x86-64-macos`,
then wraps the resulting standalone ELF image into an x86-64 Mach-O executable
via macos/rattle-link-macos.sh.

By default (auto mode), runs the VM-free local macOS compiler at
`rattle/build/macos/rattle` when present, and falls back to the Lima Linux VM.

options:
  --crate-name NAME  crate name (default: root filename without .rt)
  --src-dir DIR      source directory for multi-file crates (must contain root.rt)
  --no-std           compile without prebuilt standard library crates
  --baseline         use --baseline code generation instead of dev build
  -O3                use -O3 whole-program optimizing code generation
  --local            require the VM-free local macOS compiler
  --use-vm           force building inside the Lima Linux VM
  --compiler PATH    path to local macOS rattle compiler (implies --local)
  --std-dir PATH     path to prebuilt stdlib directory (default: <compiler-dir>/std)
  --vm NAME          Lima VM name (default: rattle-linux, implies --use-vm in auto mode)
  --work-dir PATH    VM workspace path containing rattle/ (default: /var/tmp/rattle-work)
  -h, --help         show this help text
EOF
}

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEFAULT_COMPILER="$REPO_ROOT/rattle/build/macos/rattle"
DEFAULT_STD_DIR="$REPO_ROOT/rattle/build/macos/std"

CRATE_NAME=""
SRC_DIR=""
HAS_SRC_DIR=0
USE_STD=1
LEVEL_FLAG=""
EXPLICIT_BASELINE=0
EXPLICIT_O3=0
MODE="auto"
EXPLICIT_LOCAL=0
EXPLICIT_VM=0
EXPLICIT_VM_OPTS=0
COMPILER="$DEFAULT_COMPILER"
HAS_COMPILER=0
STD_DIR="$DEFAULT_STD_DIR"
HAS_STD_DIR=0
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
      EXPLICIT_BASELINE=1
      LEVEL_FLAG="--baseline"
      shift
      ;;
    -O3)
      EXPLICIT_O3=1
      LEVEL_FLAG="-O3"
      shift
      ;;
    --local)
      EXPLICIT_LOCAL=1
      MODE="local"
      shift
      ;;
    --use-vm)
      EXPLICIT_VM=1
      MODE="vm"
      shift
      ;;
    --compiler)
      [ "$#" -ge 2 ] || { echo "error: --compiler needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --compiler cannot be empty" >&2; exit 2; }
      COMPILER="$2"
      HAS_COMPILER=1
      shift 2
      ;;
    --std-dir)
      [ "$#" -ge 2 ] || { echo "error: --std-dir needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --std-dir cannot be empty" >&2; exit 2; }
      STD_DIR="$2"
      HAS_STD_DIR=1
      shift 2
      ;;
    --vm)
      [ "$#" -ge 2 ] || { echo "error: --vm needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --vm cannot be empty" >&2; exit 2; }
      VM="$2"
      EXPLICIT_VM_OPTS=1
      shift 2
      ;;
    --work-dir)
      [ "$#" -ge 2 ] || { echo "error: --work-dir needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --work-dir cannot be empty" >&2; exit 2; }
      WORK_DIR="$2"
      EXPLICIT_VM_OPTS=1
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

if [ "$EXPLICIT_BASELINE" -eq 1 ] && [ "$EXPLICIT_O3" -eq 1 ]; then
  echo "error: --baseline and -O3 cannot be used together" >&2
  exit 2
fi
if [ "$EXPLICIT_LOCAL" -eq 1 ] && [ "$EXPLICIT_VM" -eq 1 ]; then
  echo "error: --local and --use-vm cannot be used together" >&2
  exit 2
fi
if [ "$EXPLICIT_VM" -eq 1 ] && { [ "$HAS_COMPILER" -eq 1 ] || [ "$HAS_STD_DIR" -eq 1 ]; }; then
  echo "error: --compiler and --std-dir cannot be used with --use-vm" >&2
  exit 2
fi
if { [ "$EXPLICIT_LOCAL" -eq 1 ] || [ "$HAS_COMPILER" -eq 1 ] || [ "$HAS_STD_DIR" -eq 1 ]; } && [ "$EXPLICIT_VM_OPTS" -eq 1 ]; then
  echo "error: --vm and --work-dir cannot be used with --local, --compiler, or --std-dir" >&2
  exit 2
fi
if [ "$HAS_COMPILER" -eq 1 ] && [[ "$COMPILER" != */* ]]; then
  COMPILER="./$COMPILER"
fi
if [ "$HAS_COMPILER" -eq 1 ] && [ "$HAS_STD_DIR" -eq 0 ]; then
  STD_DIR="$(dirname -- "$COMPILER")/std"
fi
if [ "$MODE" = "auto" ]; then
  if [ "$HAS_COMPILER" -eq 1 ] || [ "$HAS_STD_DIR" -eq 1 ]; then
    MODE="local"
  elif [ "$EXPLICIT_VM_OPTS" -eq 1 ]; then
    MODE="vm"
  elif [ -f "$COMPILER" ] && [ -x "$COMPILER" ] && { [ "$USE_STD" -eq 0 ] || [ -f "$STD_DIR/manifest.tsv" ]; }; then
    MODE="local"
  else
    MODE="vm"
  fi
fi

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

if [ "$MODE" = "vm" ] && { [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; }; then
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

if [ "$MODE" = "local" ]; then
  if [ ! -f "$COMPILER" ] || [ ! -x "$COMPILER" ]; then
    echo "error: local macOS compiler not found or not executable: $COMPILER (run bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi
  ROOT_ABS="$(python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$ROOT_FILE")"
  if [[ "$ROOT_ABS" == *,* ]]; then
    echo "error: source path cannot contain ',': $ROOT_ABS" >&2
    exit 2
  fi
  BUILD_ARGS=()
  LIB_ARGS=()
  if [ "$USE_STD" -eq 1 ]; then
    if [ ! -f "$STD_DIR/manifest.tsv" ]; then
      echo "error: stdlib manifest not found: $STD_DIR/manifest.tsv (run bash macos/build_macos_compiler.sh)" >&2
      exit 1
    fi
    if [[ "$STD_DIR" == *,* ]]; then
      echo "error: --std-dir cannot contain ',': $STD_DIR" >&2
      exit 2
    fi
    LIB_NAMES=""
    while IFS=$'\t' read -r n deps; do
      [ -n "$n" ] || continue
      for ext in rti rtc; do
        if [ ! -f "$STD_DIR/$n.$ext" ]; then
          echo "error: missing stdlib artifact: $STD_DIR/$n.$ext" >&2
          exit 1
        fi
      done
      if [ "$LEVEL_FLAG" = "-O3" ]; then
        if [ ! -f "$STD_DIR/$n.rtb" ]; then
          echo "error: missing stdlib artifact: $STD_DIR/$n.rtb (run bash macos/build_macos_compiler.sh)" >&2
          exit 1
        fi
      elif [ "$LEVEL_FLAG" = "--baseline" ]; then
        if [ ! -f "$STD_DIR/$n.rto" ]; then
          echo "error: missing stdlib artifact: $STD_DIR/$n.rto" >&2
          exit 1
        fi
      else
        if [ ! -f "$STD_DIR/$n.rts" ]; then
          echo "error: missing stdlib artifact: $STD_DIR/$n.rts" >&2
          exit 1
        fi
        if [ ! -f "$STD_DIR/$n.rtg" ]; then
          echo "error: missing stdlib artifact: $STD_DIR/$n.rtg" >&2
          exit 1
        fi
      fi
      if [ -z "$deps" ]; then
        BUILD_ARGS+=("$n=$STD_DIR/$n.rti")
      else
        BUILD_ARGS+=("$n=$STD_DIR/$n.rti,$deps")
      fi
      if [ -z "$LIB_NAMES" ]; then LIB_NAMES="$n"; else LIB_NAMES="$LIB_NAMES,$n"; fi
    done < "$STD_DIR/manifest.tsv"
    if [ -z "$LIB_NAMES" ]; then
      echo "error: stdlib manifest is empty: $STD_DIR/manifest.tsv" >&2
      exit 1
    fi
    LIB_ARGS+=(--library-crates "$LIB_NAMES")
    BUILD_ARGS+=("$CRATE_NAME=$ROOT_ABS,core,std")
  else
    BUILD_ARGS+=("$CRATE_NAME=$ROOT_ABS")
  fi
  LEVEL_ARGS=()
  if [ -n "$LEVEL_FLAG" ]; then
    LEVEL_ARGS+=("$LEVEL_FLAG")
  fi
  HOST_TMP="$(mktemp -d)"
  trap 'rm -rf "$HOST_TMP"' EXIT
  "$COMPILER" build --unproved --target x86-64-macos "${LEVEL_ARGS[@]}" "${LIB_ARGS[@]}" \
    --crate-name "$CRATE_NAME" --output "$HOST_TMP/program.rtimg" "${BUILD_ARGS[@]}"
  bash "$SCRIPT_DIR/rattle-link-macos.sh" "$HOST_TMP/program.rtimg" "$OUTPUT"
  exit 0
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
        if [ "$LEVEL_FLAG" = "-O3" ]; then
          link_if_needed "../stage3/$n.bodies" "$BUILT/$n.rtb"
        elif [ "$LEVEL_FLAG" = "--baseline" ]; then
          link_if_needed "../stage3/$n.object" "$BUILT/$n.rto"
        else
          link_if_needed "../stage3/$n.object" "$BUILT/$n.rts"
          link_if_needed "../stage3/$n.object" "$BUILT/$n.rto"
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
