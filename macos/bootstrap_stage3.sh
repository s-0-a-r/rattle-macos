#!/usr/bin/env bash
set -euo pipefail

# Run inside rattle-bootstrap:latest (--platform linux/amd64) with:
#   -v /var/tmp/rattle-work:/work/rattle
#   -v <host-repo>/rattle/build:/host-build

cargo fetch --locked --manifest-path /work/rattle/antt/Cargo.toml

cd /work/rattle/rattle
source bootstrap/steps.sh

mkdir -p build/stage{1..3}
export ANTT_CACHE_DIR=$PWD/build/stage1/antt-cache

if [ ! -e build/cargo/release/antt ]; then
  time build_antt
fi
chmod a+rx build/cargo/release/antt

if [ ! -e build/compiler/backend/abi/tables/listings/src/lib.rt ] || \
   [ ! -e build/compiler/proving/logic-hashes/src/lib.rt ] || \
   [ ! -e build/compiler/cli/source-hash/src/lib.rt ]; then
  time generate_sources
fi

if [ ! -d build/mounts ]; then
  time bootstrap/mounts/generate.sh
fi

echo "Stage 1: compile_with_antt"
time compile_with_antt build/stage1/bootstrap

echo "Stage 2: compile_with_prover"
time compile_with_prover build/stage1/bootstrap build/stage2

echo "Stage 2: build_image"
time build_image

echo "Stage 2: link"
time link build/stage1/bootstrap build/stage2 rattle --image "$image"
cp -f build/stage2/rattle /host-build/stage2-rattle

echo "Stage 3: optimize"
time optimize build/stage2/rattle build/stage3

echo "Stage 3: link"
time link build/stage2/rattle build/stage3 rattle --image "$image"

cp -f build/stage3/rattle /host-build/stage3-rattle
cp -f build/stage3/rattle /host-build/rattle
file build/stage3/rattle
sha256sum build/stage3/rattle

R=$PWD/build/stage3/rattle
T=/tmp/rattle-smoke
rm -rf "$T"
mkdir -p "$T"
for crate in library/core library/os library/access library/global library/alloc library/heap library/std; do
  name=${crate##*/}
  deps=()
  case "$name" in
    core) ;;
    os) deps=(--interface "$T/core.rti" --codegen-interface "$T/core.rtc") ;;
    access) deps=(--interface "$T/core.rti" --codegen-interface "$T/core.rtc" --interface "$T/os.rti" --codegen-interface "$T/os.rtc") ;;
    global) deps=(--interface "$T/core.rti" --codegen-interface "$T/core.rtc" --interface "$T/os.rti" --codegen-interface "$T/os.rtc" --interface "$T/access.rti" --codegen-interface "$T/access.rtc") ;;
    alloc) deps=(--interface "$T/core.rti" --codegen-interface "$T/core.rtc" --interface "$T/global.rti" --codegen-interface "$T/global.rtc") ;;
    heap) deps=(--interface "$T/core.rti" --codegen-interface "$T/core.rtc" --interface "$T/os.rti" --codegen-interface "$T/os.rtc" --interface "$T/access.rti" --codegen-interface "$T/access.rtc" --interface "$T/global.rti" --codegen-interface "$T/global.rtc") ;;
    std) deps=(--interface "$T/core.rti" --codegen-interface "$T/core.rtc" --interface "$T/os.rti" --codegen-interface "$T/os.rtc" --interface "$T/access.rti" --codegen-interface "$T/access.rtc" --interface "$T/global.rti" --codegen-interface "$T/global.rtc" --interface "$T/alloc.rti" --codegen-interface "$T/alloc.rtc" --interface "$T/heap.rti" --codegen-interface "$T/heap.rtc") ;;
  esac
  "$R" interface --library-crates core,os,access,heap,global,alloc,std --crate-name "$name" --output "$T/$name.rti" "${deps[@]}" "$crate/src/lib.rt"
  "$R" codegen-interface --library-crates core,os,access,heap,global,alloc,std --crate-name "$name" --output "$T/$name.rtc" "${deps[@]}" "$crate/src/lib.rt"
  "$R" object --baseline --library-crates core,os,access,heap,global,alloc,std --crate-name "$name" --output "$T/$name.rto" "${deps[@]}" "$crate/src/lib.rt"
done
"$R" object --baseline --library-crates core,os,access,heap,global,alloc,std --crate-name hello --output "$T/hello.rto" \
  --interface "$T/core.rti" --codegen-interface "$T/core.rtc" \
  --interface "$T/std.rti" --codegen-interface "$T/std.rtc" \
  tests/programs/hello/src/main.rt
"$R" link --unproved --library-crates core,os,access,heap,global,alloc,std --crate-name hello --output "$T/hello" "$T"/*.rto
chmod +x "$T/hello"
out=$("$T/hello")
if [ "$out" != "hello" ]; then
  echo "error: expected hello, got $out" >&2
  exit 1
fi
echo "Smoke test passed: $out"
