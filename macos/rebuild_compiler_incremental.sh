#!/usr/bin/env bash
set -euo pipefail

# Incrementally rebuilds modified compiler crates and their transitive reverse
# dependents inside rattle-bootstrap:latest against cached build/stage3/.
# Usage: bash /work/rattle/macos/rebuild_compiler_incremental.sh [crate...]

cd /work/rattle/rattle
source bootstrap/steps.sh

R=$PWD/build/stage3/rattle.prev
if [ ! -e "$R" ]; then
  cp -f "$PWD/build/stage3/rattle" "$R"
fi
IMAGE=$PWD/build/cargo/x86_64-unknown-linux-musl/release/image
OUT=$PWD/build/stage3

if [ "$#" -gt 0 ]; then
  ROOTS=("$@")
else
  ROOTS=(
    compiler/backend/runtime
    compiler/backend/codegen
    compiler/cli
    compiler/cli/rattle
  )
fi

declare -A dirty=()
for c in "${ROOTS[@]}"; do
  dirty["$c"]=1
done

ordered=()
for crate in $(crates compiler/cli/rattle); do
  if [ -z "${dirty[$crate]:-}" ]; then
    for dep in $(dependencies "$crate"); do
      if [ -n "${dirty[$dep]:-}" ]; then
        dirty["$crate"]=1
        break
      fi
    done
  fi
  if [ -n "${dirty[$crate]:-}" ]; then
    ordered+=("$crate")
  fi
done

echo "Rebuilding ${#ordered[@]} crates in topological order"
for crate in "${ordered[@]}"; do
  echo "  $crate"
  source_step "$R" "$OUT" "$crate" interface
  source_step "$R" "$OUT" "$crate" codegen-interface
  source_step "$R" "$OUT" "$crate" bodies
done

# Compile objects in parallel batches bounded by nproc.
jobs=()
for crate in "${ordered[@]}"; do
  if [ "${#jobs[@]}" -ge "$(nproc)" ]; then
    wait "${jobs[0]}"
    jobs=("${jobs[@]:1}")
  fi
  optimize_crate "$R" "$OUT" "$crate" &
  jobs+=($!)
done
for job in "${jobs[@]}"; do
  wait "$job"
done

echo "Relinking build/stage3/rattle"
link "$R" "$OUT" rattle --image "$IMAGE"
rm -f "$R"
cp -f "$OUT/rattle" /host-build/stage3-rattle
cp -f "$OUT/rattle" /host-build/rattle
sha256sum "$OUT/rattle"
