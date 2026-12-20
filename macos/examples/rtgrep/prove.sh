#!/usr/bin/env bash
set -euo pipefail

usage() {
  echo "usage: $0 [--trial] [--only PREFIX] [--local|--use-vm] [--compiler PATH] [--std-dir PATH] [--vm NAME] [--work-dir PATH]"
}

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
MACOS_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"
REPO_ROOT="$(cd "$MACOS_DIR/.." && pwd)"
DEFAULT_COMPILER="$REPO_ROOT/rattle/build/macos/rattle"
DEFAULT_STD_DIR="$REPO_ROOT/rattle/build/macos/std"

TRIAL=0
ONLY_ARGS=()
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

while [ "$#" -gt 0 ]; do
  case "$1" in
    --trial)
      TRIAL=1
      shift
      ;;
    --only)
      [ "$#" -ge 2 ] || { echo "error: --only needs a prefix" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --only cannot be empty" >&2; exit 2; }
      ONLY_ARGS+=(--only "$2")
      shift 2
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
    -h|--help)
      usage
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
  elif [ -f "$COMPILER" ] && [ -x "$COMPILER" ] && [ -f "$(dirname -- "$COMPILER")/has_prover" ] && [ -f "$STD_DIR/core.rti" ]; then
    MODE="local"
  else
    MODE="vm"
  fi
fi

if [ "$MODE" = "local" ]; then
  if [ ! -f "$COMPILER" ] || [ ! -x "$COMPILER" ]; then
    echo "error: local macOS compiler not found or not executable: $COMPILER (run bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi
  if [ ! -f "$(dirname -- "$COMPILER")/has_prover" ]; then
    echo "error: local macOS compiler lacks AnTT prover: $COMPILER (rebuild with bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi
  if [ ! -f "$STD_DIR/core.rti" ]; then
    echo "error: missing core interface: $STD_DIR/core.rti (run bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi

  RATTLE_DIR="$REPO_ROOT/rattle"
  if [ ! -d "$RATTLE_DIR/build/call-table/src" ]; then
    echo "error: missing call table: $RATTLE_DIR/build/call-table/src (run bash macos/build_macos_compiler.sh)" >&2
    exit 1
  fi

  CACHE="$(dirname -- "$COMPILER")/prover-cache"
  mkdir -p "$CACHE"
  OUT="$(mktemp -d)"
  STAGE="$(mktemp -d "$CACHE/.stage.XXXXXX")"
  trap 'rm -rf "$OUT" "$STAGE"' EXIT

  LOGIC_INFO="$(python3 - "$RATTLE_DIR" "$COMPILER" "$CACHE" "$STAGE" <<'PY'
import hashlib
import os
import re
import struct
import sys

rattle_dir, compiler, cache_dir, stage_dir = sys.argv[1:5]
build_bazel = os.path.join(rattle_dir, "bazel", "BUILD.bazel")
with open(build_bazel, "r", encoding="utf-8") as f:
    text = f.read()

target_names = ("compiler_logic", "stated_logic", "logic")
entries = []
blocks = re.split(r"(?m)^logic\(", text)
for block in blocks[1:]:
    m_name = re.search(r'name\s*=\s*"([^"]+)"', block)
    if not m_name or m_name.group(1) not in target_names:
        continue
    body = block.split("\n)", 1)[0]
    for m_lib in re.finditer(r'"//([^"]+)":\s*"([^"]+)"', body):
        folder, lib = m_lib.group(1), m_lib.group(2)
        if folder == "antt:std":
            folder = "antt/lib"
        elif folder == "antt:native":
            folder = "antt/lib/native"
        elif folder == "antt:reals":
            folder = "antt/lib/reals"
        elif folder == "antt:text":
            folder = "antt/lib/native-text"
        elif folder.startswith("antt:"):
            folder = "antt/port/" + folder[len("antt:"):]
        elif folder == "logic/linux/table":
            folder = "build/call-table"
        entries.append((folder, lib))

if not entries:
    sys.stderr.write("error: parsed zero logic libraries from bazel/BUILD.bazel\n")
    sys.exit(1)

for folder, lib in entries:
    src_dir = os.path.join(rattle_dir, folder, "src")
    if not os.path.isdir(src_dir):
        sys.stderr.write(f"error: missing logic library directory for {lib}: {src_dir}\n")
        sys.exit(1)

def list_rel_files(root, suffix, match_rel=None):
    found = []
    if not os.path.isdir(root):
        return found
    for dirpath, dirnames, filenames in os.walk(root, followlinks=True):
        dirnames.sort()
        for fn in filenames:
            if not fn.endswith(suffix):
                continue
            full = os.path.join(dirpath, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            if match_rel is None or match_rel(rel):
                found.append((rel, full))
    found.sort(key=lambda pair: pair[0].encode("utf-8"))
    return found

hashes_path = os.path.join(cache_dir, "logic.hashes")
need_hashes = False
if not os.path.isfile(hashes_path):
    need_hashes = True
else:
    hm = os.path.getmtime(hashes_path)
    with open(hashes_path, "r", encoding="utf-8") as f:
        content = f.read()
    if not re.search(r"(?m)^text ", content):
        need_hashes = True
    elif os.path.getmtime(compiler) > hm or os.path.getmtime(build_bazel) > hm:
        need_hashes = True
    else:
        for folder, _ in entries:
            src_dir = os.path.join(rattle_dir, folder, "src")
            for _, full in list_rel_files(src_dir, ".antt"):
                if os.path.getmtime(full) > hm:
                    need_hashes = True
                    break
            if need_hashes:
                break

if need_hashes:
    sys.stderr.write("Generating logic.hashes...\n")
    lines = []
    for folder, lib in entries:
        src_dir = os.path.join(rattle_dir, folder, "src")
        files = list_rel_files(src_dir, ".antt")
        buf = bytearray()
        for _, full in files:
            with open(full, "rb") as f:
                buf.extend(f.read())
            buf.append(0)
        digest = hashlib.sha256(struct.pack("<Q", len(buf)) + buf).hexdigest()
        rels = [rel for rel, _ in files]
        lines.append(" ".join([lib, digest] + rels))
    tmp_hashes = os.path.join(stage_dir, "logic.hashes")
    with open(tmp_hashes, "w", encoding="utf-8") as f:
        f.write("\n".join(lines) + "\n")
    os.replace(tmp_hashes, hashes_path)

for folder, lib in entries:
    src_dir = os.path.join(rattle_dir, folder, "src")
    print(f"LOGIC\t{lib}={src_dir}")

core_contracts = os.path.join(cache_dir, "core.contracts")
core_logic = os.path.join(cache_dir, "core.logic")
need_logic = (
    not os.path.isdir(core_logic)
    or os.path.getmtime(compiler) > os.path.getmtime(core_logic)
    or os.path.getmtime(hashes_path) > os.path.getmtime(core_logic)
)
print(f"NEED_LOGIC\t{1 if need_logic else 0}")

need_contracts = (
    need_logic
    or not os.path.isfile(core_contracts)
    or not os.path.isfile(core_contracts + ".below")
    or not os.path.isfile(core_contracts + ".layouts")
    or os.path.getmtime(compiler) > os.path.getmtime(core_contracts)
    or os.path.getmtime(hashes_path) > os.path.getmtime(core_contracts)
    or os.path.getmtime(core_logic) > os.path.getmtime(core_contracts)
)
if not need_contracts:
    cm = os.path.getmtime(core_contracts)
    checks = [
        (os.path.join(rattle_dir, "library", "core", "src"), ".rt", None),
        (os.path.join(rattle_dir, "library", "core", "specs"), ".antt", None),
        (
            os.path.join(rattle_dir, "library", "core", "proofs"),
            ".antt",
            lambda r: r.startswith("Impls"),
        ),
    ]
    for root, suffix, pred in checks:
        for _, full in list_rel_files(root, suffix, pred):
            if os.path.getmtime(full) > cm:
                need_contracts = True
                break
        if need_contracts:
            break
print(f"NEED_CONTRACTS\t{1 if need_contracts else 0}")
if need_contracts:
    for rel, full in list_rel_files(os.path.join(rattle_dir, "library", "core", "specs"), ".antt"):
        print(f"CORE_SPEC\t{rel}={full}")
    for rel, full in list_rel_files(
        os.path.join(rattle_dir, "library", "core", "proofs"),
        ".antt",
        lambda r: r.startswith("Impls"),
    ):
        print(f"CORE_SPEC\t../proofs/{rel}={full}")
PY
)"

  LOGIC_ARGS=(--logic-hashes "$CACHE/logic.hashes")
  CORE_SPECS=()
  NEED_LOGIC=0
  NEED_CONTRACTS=0
  while IFS=$'\t' read -r kind val; do
    case "$kind" in
      LOGIC) LOGIC_ARGS+=(--logic "$val") ;;
      NEED_LOGIC) NEED_LOGIC="$val" ;;
      NEED_CONTRACTS) NEED_CONTRACTS="$val" ;;
      CORE_SPEC) CORE_SPECS+=(--antt "$val") ;;
    esac
  done <<< "$LOGIC_INFO"

  THREADS="$(sysctl -n hw.ncpu 2>/dev/null || echo 4)"
  if [ "$THREADS" -gt 8 ]; then
    THREADS=8
  fi

  if [ "$NEED_LOGIC" -eq 1 ]; then
    echo "Checking AnTT logic libraries (cached under rattle/build/macos/prover-cache/core.logic)..."
    "$COMPILER" logic --crate-name core --library-crates core --threads "$THREADS" \
      --output "$STAGE/core.logic" "${LOGIC_ARGS[@]}"
    if [ -d "$CACHE/core.logic" ]; then
      mv "$CACHE/core.logic" "$STAGE/core.logic.old"
    fi
    if ! mv "$STAGE/core.logic" "$CACHE/core.logic"; then
      [ -d "$STAGE/core.logic.old" ] && mv "$STAGE/core.logic.old" "$CACHE/core.logic"
      exit 1
    fi
  fi

  if [ "$NEED_CONTRACTS" -eq 1 ]; then
    echo "Checking core contracts (cached under rattle/build/macos/prover-cache/core.contracts)..."
    "$COMPILER" contracts --crate-name core --library-crates core --threads "$THREADS" \
      --output "$STAGE/core.contracts" "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
      "${CORE_SPECS[@]}" "$RATTLE_DIR/library/core/src/lib.rt"
    for sidecar in "$STAGE"/core.contracts.*; do
      if [ -f "$sidecar" ]; then
        mv -f "$sidecar" "$CACHE/$(basename -- "$sidecar")"
      fi
    done
    mv -f "$STAGE/core.contracts" "$CACHE/core.contracts"
  fi

  SPEC_ARGS=()
  while IFS= read -r spec; do
    [ -n "$spec" ] && SPEC_ARGS+=(--antt "$spec")
  done < <(python3 - "$SCRIPT_DIR/core/specs" <<'PY'
import os, sys
root = sys.argv[1]
items = []
for dp, dn, fns in os.walk(root):
    dn.sort()
    for fn in fns:
        if fn.endswith(".antt"):
            full = os.path.join(dp, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            items.append((rel, full))
for rel, full in sorted(items, key=lambda p: p[0].encode("utf-8")):
    print(f"{rel}={full}")
PY
)

  PROOF_ARGS=()
  while IFS= read -r proof; do
    [ -n "$proof" ] && PROOF_ARGS+=(--antt "$proof")
  done < <(python3 - "$SCRIPT_DIR/core/proofs" <<'PY'
import os, sys
root = sys.argv[1]
items = []
for dp, dn, fns in os.walk(root):
    dn.sort()
    for fn in fns:
        if fn.endswith(".antt"):
            full = os.path.join(dp, fn)
            rel = os.path.relpath(full, root).replace(os.sep, "/")
            items.append((rel, full))
for rel, full in sorted(items, key=lambda p: p[0].encode("utf-8")):
    print(f"{rel}={full}")
PY
)

  "$COMPILER" interface --crate-name rtgrep_core --interface "$STD_DIR/core.rti" \
    --output "$OUT/rtgrep_core.interface" "$SCRIPT_DIR/core/src/lib.rt"

  "$COMPILER" contracts --crate-name rtgrep_core --threads "$THREADS" \
    --interface "$STD_DIR/core.rti" --contracts "$CACHE/core.contracts" \
    "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
    "${SPEC_ARGS[@]}" --output "$OUT/rtgrep_core.contracts" "$SCRIPT_DIR/core/src/lib.rt"

  if [ "$TRIAL" -eq 1 ]; then
    "$COMPILER" theorem --trial --crate-name rtgrep_core --threads "$THREADS" \
      --interface "$STD_DIR/core.rti" --contracts "$CACHE/core.contracts" \
      --contracts "$OUT/rtgrep_core.contracts" \
      "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
      "${ONLY_ARGS[@]+"${ONLY_ARGS[@]}"}" "${PROOF_ARGS[@]}" \
      --output "$OUT/rtgrep_core.theorem" "$SCRIPT_DIR/core/src/lib.rt"
  else
    "$COMPILER" theorem --crate-name rtgrep_core --threads "$THREADS" \
      --interface "$STD_DIR/core.rti" --contracts "$CACHE/core.contracts" \
      --contracts "$OUT/rtgrep_core.contracts" \
      "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
      "${PROOF_ARGS[@]}" --output "$OUT/rtgrep_core.theorem" "$SCRIPT_DIR/core/src/lib.rt"

    "$COMPILER" typing --crate-name rtgrep_core --threads "$THREADS" \
      --interface "$STD_DIR/core.rti" --contracts "$CACHE/core.contracts" \
      "${LOGIC_ARGS[@]}" --checked-logic "$CACHE/core.logic" \
      --output "$OUT/rtgrep_core.typing" "$OUT/rtgrep_core.theorem"
    echo "rtgrep_core: contracts, theorem, and typing PASSED"
  fi
  exit 0
fi

if [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; then
  echo "error: --work-dir must be an absolute path without ':'" >&2
  exit 2
fi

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
      if [ -d "$CACHE/core.logic" ]; then
        mv "$CACHE/core.logic" "$STAGE/core.logic.old"
      fi
      mv "$STAGE/core.logic" "$CACHE/core.logic"
    fi

    NEED_CORE_CONTRACTS=0
    if [ ! -f "$CACHE/core.contracts" ] || [ ! -f "$CACHE/core.contracts.below" ] || [ ! -f "$CACHE/core.contracts.layouts" ] || [ "$R" -nt "$CACHE/core.contracts" ] || [ "$CACHE/logic.hashes" -nt "$CACHE/core.contracts" ] || [ "$CACHE/core.logic" -nt "$CACHE/core.contracts" ]; then
      NEED_CORE_CONTRACTS=1
    elif [ -n "$(find -L library/core/src -name "*.rt" -newer "$CACHE/core.contracts" -print -quit)" ] || [ -n "$(find -L library/core/specs -name "*.antt" -newer "$CACHE/core.contracts" -print -quit)" ] || [ -n "$(find -L library/core/proofs -path "*/proofs/Impls*.antt" -newer "$CACHE/core.contracts" -print -quit)" ]; then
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
