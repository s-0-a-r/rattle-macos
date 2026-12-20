#!/usr/bin/env bash
set -euo pipefail

TRIAL=0
ONLY_ARGS=()
VM="rattle-linux"
WORK_DIR="/var/tmp/rattle-work"

while [ "$#" -gt 0 ]; do
  case "$1" in
    --trial)
      TRIAL=1
      shift
      ;;
    --only)
      [ "$#" -ge 2 ] || { echo "error: --only needs a prefix" >&2; exit 2; }
      ONLY_ARGS+=(--only "$2")
      shift 2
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
    -h|--help)
      echo "usage: $0 [--trial] [--only PREFIX] [--vm NAME] [--work-dir PATH]"
      exit 0
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [ "${#ONLY_ARGS[@]}" -gt 0 ] && [ "$TRIAL" -ne 1 ]; then
  echo "error: --only requires --trial" >&2
  exit 2
fi

if [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; then
  echo "error: --work-dir must be an absolute path without ':'" >&2
  exit 2
fi

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
VM_TMP=""
cleanup() {
  if [[ "$VM_TMP" == /tmp/rtgrep-prove.* ]]; then
    limactl shell "$VM" -- rm -rf "$VM_TMP" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

VM_TMP="$(limactl shell "$VM" -- mktemp -d /tmp/rtgrep-prove.XXXXXX)"
limactl shell "$VM" -- mkdir -p "$VM_TMP/core" "$VM_TMP/out"
COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$SCRIPT_DIR/core" . | limactl shell "$VM" -- tar -xf - -C "$VM_TMP/core"

limactl shell "$VM" -- nerdctl run --rm --platform linux/amd64 \
  -v "$WORK_DIR:/work/rattle" \
  -v "$VM_TMP:/job" \
  rattle-bootstrap:latest \
  bash -lc '
    set -euo pipefail
    TRIAL="$1"
    shift
    ONLY_ARGS=("$@")

    cd /work/rattle/rattle
    source bootstrap/steps.sh
    R="$PWD/build/stage3/rattle"
    S="$PWD/build/stage3"
    CACHE="$PWD/build/prover-cache"
    OUT="/job/out"
    CORE_DIR="/job/core"
    mkdir -p "$CACHE" "$OUT"

    LOGIC_ENTRIES=()
    LOGIC_FLAGS=()
    while read -r folder library; do
      LOGIC_ENTRIES+=("$folder $library")
      LOGIC_FLAGS+=(--logic "$library=$PWD/$folder/src")
    done < <(
      sed -En "/name = \"(compiler|stated)_logic\"/,/^\)/ s|.*\"//(.*)\": \"(.*)\",|\1 \2|p; /name = \"logic\"/,/^\)/ s|.*\"//(.*)\": \"(.*)\",|\1 \2|p" bazel/BUILD.bazel |
        grep . |
        sed "s|^antt:std|antt/lib|; s|^antt:native|antt/lib/native|; s|^antt:reals|antt/lib/reals|; s|^antt:text|antt/lib/native-text|; s|^antt:|antt/port/|; s|^logic/linux/table|build/call-table|"
    )

    STAGE="$(mktemp -d "$CACHE/.stage.XXXXXX")"
    trap '\''rm -rf "$STAGE"'\'' EXIT

    NEED_LOGIC_HASHES=0
    if [ ! -f "$CACHE/logic.hashes" ] || ! grep -q "^text " "$CACHE/logic.hashes" || [ "$R" -nt "$CACHE/logic.hashes" ] || [ bazel/BUILD.bazel -nt "$CACHE/logic.hashes" ]; then
      NEED_LOGIC_HASHES=1
    else
      for entry in "${LOGIC_ENTRIES[@]}"; do
        read -r folder _ <<< "$entry"
        if [ -n "$(find -L "$folder/src" -name "*.antt" -newer "$CACHE/logic.hashes" -print -quit)" ]; then
          NEED_LOGIC_HASHES=1
          break
        fi
      done
    fi

    if [ "$NEED_LOGIC_HASHES" -eq 1 ]; then
      echo "Generating logic.hashes..."
      for entry in "${LOGIC_ENTRIES[@]}"; do
        read -r folder library <<< "$entry"
        files=$(find -L "$folder/src" -name "*.antt" -printf "%P\n" | sort)
        bash bazel/hash_library.sh "$library" "$folder/src" $files >> "$STAGE/logic.hashes"
      done
      mv -f "$STAGE/logic.hashes" "$CACHE/logic.hashes"
    fi

    LOGIC_ARGS=(--logic-hashes "$CACHE/logic.hashes" "${LOGIC_FLAGS[@]}")

    if [ ! -d "$CACHE/core.logic" ] || [ "$R" -nt "$CACHE/core.logic" ] || [ "$CACHE/logic.hashes" -nt "$CACHE/core.logic" ]; then
      echo "Checking AnTT logic libraries (cached under build/prover-cache/core.logic)..."
      "$R" logic --crate-name core --library-crates core --threads 8 --output "$STAGE/core.logic" "${LOGIC_ARGS[@]}"
      rm -rf "$CACHE/core.logic.old"
      if [ -d "$CACHE/core.logic" ]; then
        mv "$CACHE/core.logic" "$CACHE/core.logic.old"
      fi
      mv "$STAGE/core.logic" "$CACHE/core.logic"
      rm -rf "$CACHE/core.logic.old"
    fi

    NEED_CORE_CONTRACTS=0
    if [ ! -f "$CACHE/core.contracts" ] || [ ! -f "$CACHE/core.contracts.below" ] || [ ! -f "$CACHE/core.contracts.layouts" ] || [ "$R" -nt "$CACHE/core.contracts" ] || [ "$CACHE/logic.hashes" -nt "$CACHE/core.contracts" ] || [ "$CACHE/core.logic" -nt "$CACHE/core.contracts" ] || [ library/core/src/lib.rt -nt "$CACHE/core.contracts" ]; then
      NEED_CORE_CONTRACTS=1
    elif [ -n "$(find -L library/core/specs -name "*.antt" -newer "$CACHE/core.contracts" -print -quit)" ] || [ -n "$(find -L library/core/proofs -path "*/proofs/Impls*.antt" -newer "$CACHE/core.contracts" -print -quit)" ]; then
      NEED_CORE_CONTRACTS=1
    fi

    if [ "$NEED_CORE_CONTRACTS" -eq 1 ]; then
      echo "Checking core contracts (cached under build/prover-cache/core.contracts)..."
      CORE_SPECS=()
      while read -r spec; do
        CORE_SPECS+=(--antt "$spec")
      done < <(
        find -L library/core/specs -name "*.antt" -printf "%P=%p\n" | sort
        find -L library/core/proofs -path "*/proofs/Impls*.antt" -printf "../proofs/%P=%p\n" | sort
      )
      "$R" contracts --crate-name core --library-crates core --threads 8 \
        --output "$STAGE/core.contracts" "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
        "${CORE_SPECS[@]}" library/core/src/lib.rt
      for sidecar in "$STAGE"/core.contracts.*; do
        if [ -f "$sidecar" ]; then
          mv -f "$sidecar" "$CACHE/$(basename "$sidecar")"
        fi
      done
      mv -f "$STAGE/core.contracts" "$CACHE/core.contracts"
    fi

    SPEC_ARGS=()
    while read -r spec; do
      SPEC_ARGS+=(--antt "$spec")
    done < <(
      find "$CORE_DIR/specs" -name "*.antt" -printf "%P=%p\n" | sort
    )
    PROOF_ARGS=()
    while read -r proof; do
      PROOF_ARGS+=(--antt "$proof")
    done < <(
      find "$CORE_DIR/proofs" -name "*.antt" -printf "%P=%p\n" | sort
    )

    "$R" interface --crate-name rtgrep_core --interface "$S/core.interface" \
      --output "$OUT/rtgrep_core.interface" "$CORE_DIR/src/lib.rt"

    "$R" contracts --crate-name rtgrep_core --threads 8 \
      --interface "$S/core.interface" --contracts "$CACHE/core.contracts" \
      "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
      "${SPEC_ARGS[@]}" --output "$OUT/rtgrep_core.contracts" "$CORE_DIR/src/lib.rt"

    if [ "$TRIAL" = "1" ]; then
      "$R" theorem --trial --crate-name rtgrep_core --threads 8 \
        --interface "$S/core.interface" --contracts "$CACHE/core.contracts" \
        --contracts "$OUT/rtgrep_core.contracts" \
        "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
        "${ONLY_ARGS[@]+"${ONLY_ARGS[@]}"}" "${PROOF_ARGS[@]}" --output "$OUT/rtgrep_core.theorem" "$CORE_DIR/src/lib.rt"
    else
      "$R" theorem --crate-name rtgrep_core --threads 8 \
        --interface "$S/core.interface" --contracts "$CACHE/core.contracts" \
        --contracts "$OUT/rtgrep_core.contracts" \
        "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
        "${PROOF_ARGS[@]}" --output "$OUT/rtgrep_core.theorem" "$CORE_DIR/src/lib.rt"

      "$R" typing --crate-name rtgrep_core --threads 8 \
        --interface "$S/core.interface" --contracts "$CACHE/core.contracts" \
        "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
        --output "$OUT/rtgrep_core.typing" "$OUT/rtgrep_core.theorem"
      echo "rtgrep_core: contracts, theorem, and typing PASSED"
    fi
  ' -- "$TRIAL" ${ONLY_ARGS[@]+"${ONLY_ARGS[@]}"}
