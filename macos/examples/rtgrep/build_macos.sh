#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: $0 [--baseline] [--vm NAME] [--work-dir PATH] <output-macho>"
}

BASELINE_FLAG=""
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
      BASELINE_FLAG="--baseline"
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
if [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; then
  echo "error: --work-dir must be an absolute path without ':'" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
HOST_TMP="$(mktemp -d)"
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
    BASELINE_FLAG="$1"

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
      link_if_needed "../stage3/$n.object" "$BUILT/$n.rts"
      link_if_needed "../stage3/$n.object" "$BUILT/$n.rto"
      if [ "$BASELINE_FLAG" != "--baseline" ]; then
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
    if [ -n "$BASELINE_FLAG" ]; then
      LEVEL_ARGS+=("$BASELINE_FLAG")
    fi

    "$R" build --unproved --target x86-64-macos "${LEVEL_ARGS[@]}" \
      --library-crates "$LIB_NAMES" \
      --crate-name rtgrep --output /job/rtgrep.rtimg \
      "${BUILD_ARGS[@]}" \
      "rtgrep_core=/job/src/core/src/lib.rt,core" \
      "rtgrep=/job/src/src/main.rt,core,std,rtgrep_core"
  ' -- "$BASELINE_FLAG"

limactl shell "$VM" -- cat "$VM_TMP/rtgrep.rtimg" > "$HOST_TMP/rtgrep.rtimg"
bash "$MACOS_DIR/rattle-link-macos.sh" "$HOST_TMP/rtgrep.rtimg" "$OUTPUT"
