#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: $0 [--baseline|-O3] [--local|--use-vm] [--compiler PATH] [--std-dir PATH] [--vm NAME] [--work-dir PATH] <output-macho>"
}

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_ROOT="$(cd "$MACOS_DIR/.." && pwd)"
DEFAULT_COMPILER="$REPO_ROOT/rattle/build/macos/rattle"
DEFAULT_STD_DIR="$REPO_ROOT/rattle/build/macos/std"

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
  elif [ -f "$COMPILER" ] && [ -x "$COMPILER" ] && [ -f "$STD_DIR/manifest.tsv" ]; then
    MODE="local"
  else
    MODE="vm"
  fi
fi

if [ "${#POSITIONAL[@]}" -ne 1 ]; then
  usage >&2
  exit 2
fi

OUTPUT="${POSITIONAL[0]}"
OUTPUT_DIR="$(dirname -- "$OUTPUT")"
if [ ! -d "$OUTPUT_DIR" ]; then
  echo "error: output directory not found: $OUTPUT_DIR" >&2
  exit 1
fi
if [ "$MODE" = "vm" ] && { [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; }; then
  echo "error: --work-dir must be an absolute path without ':'" >&2
  exit 2
fi

HOST_TMP="$(mktemp -d)"

if [ "$MODE" = "local" ]; then
  trap 'rm -rf "$HOST_TMP"' EXIT
  if [ ! -f "$COMPILER" ] || [ ! -x "$COMPILER" ]; then
    echo "error: local macOS compiler not found or not executable: $COMPILER (run bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi
  if [ ! -f "$STD_DIR/manifest.tsv" ]; then
    echo "error: stdlib manifest not found: $STD_DIR/manifest.tsv (run bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi
  if [[ "$SCRIPT_DIR" == *,* ]]; then
    echo "error: example directory path cannot contain ',': $SCRIPT_DIR" >&2
    exit 2
  fi
  if [[ "$STD_DIR" == *,* ]]; then
    echo "error: --std-dir cannot contain ',': $STD_DIR" >&2
    exit 2
  fi
  BUILD_ARGS=()
  LIB_NAMES=""
  while IFS=$'\t' read -r n deps; do
    [ -n "$n" ] || continue
    for ext in rti rtc; do
      if [ ! -e "$STD_DIR/$n.$ext" ]; then
        echo "error: missing stdlib artifact: $STD_DIR/$n.$ext" >&2
        exit 1
      fi
    done
    if [ "$LEVEL_FLAG" = "-O3" ]; then
      if [ ! -e "$STD_DIR/$n.rtb" ]; then
        echo "error: missing stdlib artifact: $STD_DIR/$n.rtb (run bash macos/build_macos_compiler.sh)" >&2
        exit 1
      fi
    elif [ "$LEVEL_FLAG" = "--baseline" ]; then
      if [ ! -e "$STD_DIR/$n.rto" ]; then
        echo "error: missing stdlib artifact: $STD_DIR/$n.rto" >&2
        exit 1
      fi
    else
      if [ ! -e "$STD_DIR/$n.rts" ]; then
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
  LEVEL_ARGS=()
  if [ -n "$LEVEL_FLAG" ]; then
    LEVEL_ARGS+=("$LEVEL_FLAG")
  fi
  "$COMPILER" build --unproved --target x86-64-macos "${LEVEL_ARGS[@]}" \
    --library-crates "$LIB_NAMES" \
    --crate-name rtgrep --output "$HOST_TMP/rtgrep.rtimg" \
    "${BUILD_ARGS[@]}" \
    "rtgrep_core=$SCRIPT_DIR/core/src/lib.rt,core" \
    "rtgrep=$SCRIPT_DIR/src/main.rt,core,std,rtgrep_core"
  bash "$MACOS_DIR/rattle-link-macos.sh" "$HOST_TMP/rtgrep.rtimg" "$OUTPUT"
  exit 0
fi

VM_TMP=""
cleanup() {
  rm -rf "$HOST_TMP"
  if [[ "$VM_TMP" == /tmp/rtgrep-build.* ]]; then
    limactl shell "$VM" -- rm -rf "$VM_TMP" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

VM_TMP="$(limactl shell "$VM" -- mktemp -d /tmp/rtgrep-build.XXXXXX)"
limactl shell "$VM" -- mkdir -p "$VM_TMP/src/core" "$VM_TMP/src/src"
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$SCRIPT_DIR/core" . | limactl shell "$VM" -- tar -xf - -C "$VM_TMP/src/core"
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$SCRIPT_DIR/src" . | limactl shell "$VM" -- tar -xf - -C "$VM_TMP/src/src"

limactl shell "$VM" -- nerdctl run --rm --platform linux/amd64 \
  -v "$WORK_DIR:/work/rattle" \
  -v "$VM_TMP:/job" \
  rattle-bootstrap:latest \
  bash -lc '
    set -euo pipefail
    LEVEL_FLAG="$1"

    cd /work/rattle/rattle
    source bootstrap/steps.sh
    R="$PWD/build/stage3/rattle"
    S="$PWD/build/stage3"
    BUILT="$PWD/build/stage3-built"
    mkdir -p "$BUILT"

    link_if_needed() {
      local target="$1" link="$2"
      if [ "$(readlink "$link" 2>/dev/null || true)" != "$target" ]; then
        ln -sfn "$target" "$link"
      fi
    }

    BUILD_ARGS=()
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

    LEVEL_ARGS=()
    if [ -n "$LEVEL_FLAG" ]; then
      LEVEL_ARGS+=("$LEVEL_FLAG")
    fi

    "$R" build --unproved --target x86-64-macos "${LEVEL_ARGS[@]}" \
      --library-crates "$LIB_NAMES" \
      --crate-name rtgrep --output /job/rtgrep.rtimg \
      "${BUILD_ARGS[@]}" \
      "rtgrep_core=/job/src/core/src/lib.rt,core" \
      "rtgrep=/job/src/src/main.rt,core,std,rtgrep_core"
  ' -- "$LEVEL_FLAG"

limactl shell "$VM" -- cat "$VM_TMP/rtgrep.rtimg" > "$HOST_TMP/rtgrep.rtimg"
bash "$MACOS_DIR/rattle-link-macos.sh" "$HOST_TMP/rtgrep.rtimg" "$OUTPUT"
