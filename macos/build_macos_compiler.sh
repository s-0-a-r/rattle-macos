#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
usage: build_macos_compiler.sh [OPTION]...

Cross-compiles the macOS Rattle compiler inside the Lima x86-64 Linux bootstrap VM,
wraps it into an x86-64 Mach-O executable via macos/rattle-link-macos.sh, and exports
the prebuilt stdlib artifacts alongside it.

By default (--with-prover), links the full `rattle` compiler with in-process
`x86_64-apple-darwin` AnTT (`libantt_facade` staticlib via --darwin-shims) so
builds and proof checking both run locally on macOS with zero Lima VM calls.

options:
  --with-prover    build full compiler with in-process AnTT prover (default)
  --no-prover      build prover-free `unproved.rt` compiler only
  --baseline       with --no-prover, compile unproved.rt with --baseline
  --out-dir DIR    output directory (default: rattle/build/macos)
  --vm NAME        Lima VM name (default: rattle-linux)
  --work-dir PATH  VM workspace path containing rattle/ (default: /var/tmp/rattle-work)
  -h, --help       show this help text
EOF
}

SCRIPT_DIR="$(cd "$(dirname -- "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_DIR="$REPO_ROOT/rattle/build/macos"
WITH_PROVER=1
EXPLICIT_WITH_PROVER=0
EXPLICIT_NO_PROVER=0
BASELINE=0
VM="rattle-linux"
WORK_DIR="/var/tmp/rattle-work"

while [ "$#" -gt 0 ]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    --with-prover)
      EXPLICIT_WITH_PROVER=1
      WITH_PROVER=1
      shift
      ;;
    --no-prover)
      EXPLICIT_NO_PROVER=1
      WITH_PROVER=0
      shift
      ;;
    --out-dir)
      [ "$#" -ge 2 ] || { echo "error: --out-dir needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --out-dir cannot be empty" >&2; exit 2; }
      OUT_DIR="$2"
      shift 2
      ;;
    --baseline)
      BASELINE=1
      shift
      ;;
    --vm)
      [ "$#" -ge 2 ] || { echo "error: --vm needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --vm cannot be empty" >&2; exit 2; }
      VM="$2"
      shift 2
      ;;
    --work-dir)
      [ "$#" -ge 2 ] || { echo "error: --work-dir needs a value" >&2; exit 2; }
      [ -n "$2" ] || { echo "error: --work-dir cannot be empty" >&2; exit 2; }
      WORK_DIR="$2"
      shift 2
      ;;
    *)
      echo "error: unknown option: $1" >&2
      exit 2
      ;;
  esac
done

if [ "$EXPLICIT_WITH_PROVER" -eq 1 ] && [ "$EXPLICIT_NO_PROVER" -eq 1 ]; then
  echo "error: --with-prover and --no-prover cannot be used together" >&2
  exit 2
fi
if [ "$WITH_PROVER" -eq 1 ] && [ "$BASELINE" -eq 1 ]; then
  echo "error: --baseline is only supported with --no-prover" >&2
  exit 2
fi
if [[ "$WORK_DIR" != /* || "$WORK_DIR" == *:* ]]; then
  echo "error: --work-dir must be an absolute path without ':'" >&2
  exit 2
fi

SRC_DIR="$REPO_ROOT/rattle/compiler/cli/rattle/src"
if [ "$WITH_PROVER" -eq 0 ] && [ ! -f "$SRC_DIR/unproved.rt" ]; then
  echo "error: missing entrypoint: $SRC_DIR/unproved.rt" >&2
  exit 1
fi

NEED_CALL_TABLE=0
if [ "$WITH_PROVER" -eq 1 ] && [ ! -d "$REPO_ROOT/rattle/build/call-table/src" ]; then
  NEED_CALL_TABLE=1
fi

HOST_TMP="$(mktemp -d)"
STAGE_DIR=""
VM_TMP=""
cleanup() {
  rm -rf "$HOST_TMP"
  if [ -n "$STAGE_DIR" ]; then
    rm -rf "$STAGE_DIR"
  fi
  if [[ "$VM_TMP" == /tmp/rattle-macos-compiler.* ]]; then
    limactl shell "$VM" -- rm -rf "$VM_TMP" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

VM_TMP="$(limactl shell "$VM" -- mktemp -d /tmp/rattle-macos-compiler.XXXXXX)"
limactl shell "$VM" -- mkdir -p "$VM_TMP/src" "$VM_TMP/out"
if [ "$WITH_PROVER" -eq 0 ]; then
  COPYFILE_DISABLE=1 tar --no-xattrs -cf - -C "$SRC_DIR" . | limactl shell "$VM" -- tar -xf - -C "$VM_TMP/src"
fi

limactl shell "$VM" -- nerdctl run --rm --platform linux/amd64 \
  -v "$WORK_DIR:/work/rattle" \
  -v "$VM_TMP:/job" \
  rattle-bootstrap:latest \
  bash -lc '
    set -euo pipefail
    WITH_PROVER="$1"
    BASELINE="$2"
    NEED_CALL_TABLE="$3"

    cd /work/rattle/rattle
    source bootstrap/steps.sh
    R="$PWD/build/stage3/rattle"
    S="$PWD/build/stage3"
    BUILT="$PWD/build/stage3-built"
    OUT="/job/out"
    mkdir -p "$OUT/std" "$BUILT"

    LIB_NAMES=""
    for c in $(crates library/std); do
      n="$(name "$c")"
      if [ -z "$LIB_NAMES" ]; then LIB_NAMES="$n"; else LIB_NAMES="$LIB_NAMES,$n"; fi
    done

    if [ "$WITH_PROVER" = "1" ]; then
      ANTT_IFACE_ARGS=()
      declare -A seen_antt=()
      for d in $(dependencies compiler/antt); do
        if [ -z "${seen_antt[$d]:-}" ]; then
          seen_antt["$d"]=1
          dn="$(name "$d")"
          ANTT_IFACE_ARGS+=(--interface "$S/$dn.interface" --codegen-interface "$S/$dn.codegen-interface")
        fi
      done
      unset seen_antt
      echo "Generating antt.shims..."
      "$R" shims --library-crates "$LIB_NAMES" --crate-name antt \
        --output "$OUT/antt.shims" "${ANTT_IFACE_ARGS[@]}" "$(root compiler/antt)"

      ALL_OBJECTS=()
      declare -A seen_all=()
      for c in $(crates compiler/cli/rattle); do
        if [ -z "${seen_all[$c]:-}" ]; then
          seen_all["$c"]=1
          cn="$(name "$c")"
          if [ ! -f "$S/$cn.object" ]; then
            echo "error: missing prebuilt object: $S/$cn.object" >&2
            exit 1
          fi
          ALL_OBJECTS+=("$S/$cn.object")
        fi
      done
      unset seen_all

      echo "Linking full Darwin ELF image (${#ALL_OBJECTS[@]} crates) with --darwin-shims..."
      "$R" link --unproved --target x86-64-macos --darwin-shims "$OUT/darwin_shims.c" \
        --library-crates "$LIB_NAMES" --crate-name rattle \
        --output "$OUT/rattle-macos.rtimg" "${ALL_OBJECTS[@]}"

      if [ "$NEED_CALL_TABLE" = "1" ]; then
        if [ ! -d "$PWD/build/call-table/src" ]; then
          echo "error: missing VM call table: $PWD/build/call-table/src" >&2
          exit 1
        fi
        mkdir -p "$OUT/call-table"
        cp -a "$PWD/build/call-table/." "$OUT/call-table/"
      fi
    else
      DIRECT_DEPS=()
      declare -A seen_direct=()
      for d in $(dependencies compiler/cli/rattle); do
        case "$d" in
          compiler/antt|compiler/antt/*|compiler/proving/*|compiler/backend/build/assembled)
            continue
            ;;
        esac
        if [ -z "${seen_direct[$d]:-}" ]; then
          seen_direct["$d"]=1
          DIRECT_DEPS+=("$d")
        fi
      done
      unset seen_direct

      ALL_DEPS=()
      declare -A seen_all=()
      for d in "${DIRECT_DEPS[@]}"; do
        for c in $(crates "$d"); do
          if [ -z "${seen_all[$c]:-}" ]; then
            seen_all["$c"]=1
            ALL_DEPS+=("$c")
          fi
        done
      done
      unset seen_all

      DEP_IFACE_ARGS=()
      for d in "${DIRECT_DEPS[@]}"; do
        dn="$(name "$d")"
        DEP_IFACE_ARGS+=(--interface "$S/$dn.interface" --codegen-interface "$S/$dn.codegen-interface")
      done

      ALL_BODIES=()
      ALL_OBJECTS=()
      for c in "${ALL_DEPS[@]}"; do
        case "$c" in
          *antt*|*proving*|*assembled*)
            echo "error: forbidden prover dependency leaked into unproved compiler: $c" >&2
            exit 1
            ;;
        esac
        cn="$(name "$c")"
        if [ ! -f "$S/$cn.object" ]; then
          echo "error: missing prebuilt object: $S/$cn.object" >&2
          exit 1
        fi
        ALL_OBJECTS+=("$S/$cn.object")
        if [ "$BASELINE" != "1" ]; then
          if [ ! -f "$S/$cn.bodies" ]; then
            echo "error: missing prebuilt bodies: $S/$cn.bodies" >&2
            exit 1
          fi
          ALL_BODIES+=("$S/$cn.bodies")
        fi
      done

      echo "Compiling rattle_unproved with ${#ALL_DEPS[@]} pure-Rattle dependency crates..."
      if [ "$BASELINE" = "1" ]; then
        "$R" object --baseline --library-crates "$LIB_NAMES" --crate-name rattle_unproved \
          --output "$OUT/rattle_unproved.object" "${DEP_IFACE_ARGS[@]}" /job/src/unproved.rt
      else
        "$R" interface --library-crates "$LIB_NAMES" --crate-name rattle_unproved \
          --output "$OUT/rattle_unproved.interface" "${DEP_IFACE_ARGS[@]}" /job/src/unproved.rt
        "$R" codegen-interface --library-crates "$LIB_NAMES" --crate-name rattle_unproved \
          --output "$OUT/rattle_unproved.codegen-interface" "${DEP_IFACE_ARGS[@]}" /job/src/unproved.rt
        "$R" bodies --library-crates "$LIB_NAMES" --crate-name rattle_unproved \
          --output "$OUT/rattle_unproved.bodies" "${DEP_IFACE_ARGS[@]}" /job/src/unproved.rt
        "$R" object --library-crates "$LIB_NAMES" --crate-name rattle_unproved \
          --output "$OUT/rattle_unproved.object" "$OUT/rattle_unproved.bodies" "${ALL_BODIES[@]}"
      fi

      echo "Linking standalone Darwin ELF image..."
      "$R" link --unproved --target x86-64-macos --library-crates "$LIB_NAMES" \
        --crate-name rattle_unproved --output "$OUT/rattle-macos.rtimg" \
        "${ALL_OBJECTS[@]}" "$OUT/rattle_unproved.object"
    fi

    echo "Exporting prebuilt stdlib artifacts..."
    : > "$OUT/std/manifest.tsv"
    for c in $(crates library/std); do
      n="$(name "$c")"
      cp -f "$S/$n.interface" "$OUT/std/$n.rti"
      cp -f "$S/$n.codegen-interface" "$OUT/std/$n.rtc"
      cp -f "$S/$n.object" "$OUT/std/$n.rto"
      cp -f "$S/$n.bodies" "$OUT/std/$n.rtb"
      if [ -f "$BUILT/$n.rtg" ] && [ ! "$S/$n.bodies" -nt "$BUILT/$n.rtg" ] && [ ! "$R" -nt "$BUILT/$n.rtg" ]; then
        cp -f "$BUILT/$n.rtg" "$OUT/std/$n.rtg"
      else
        "$R" export --crate-name "$n" --output "$OUT/std/$n.rtg" "$S/$n.bodies"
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
      printf "%s\t%s\n" "$n" "$deps" >> "$OUT/std/manifest.tsv"
    done
  ' -- "$WITH_PROVER" "$BASELINE" "$NEED_CALL_TABLE"

mkdir -p "$HOST_TMP/std"
limactl shell "$VM" -- cat "$VM_TMP/out/rattle-macos.rtimg" > "$HOST_TMP/rattle-macos.rtimg"
limactl shell "$VM" -- tar -cf - -C "$VM_TMP/out/std" . | tar -xf - -C "$HOST_TMP/std"

while IFS=$'\t' read -r n _; do
  [ -n "$n" ] || continue
  ln -sfn "$n.rto" "$HOST_TMP/std/$n.rts"
done < "$HOST_TMP/std/manifest.tsv"

if [ "$WITH_PROVER" -eq 1 ]; then
  limactl shell "$VM" -- cat "$VM_TMP/out/antt.shims" > "$HOST_TMP/antt.shims"
  limactl shell "$VM" -- cat "$VM_TMP/out/darwin_shims.c" > "$HOST_TMP/darwin_shims.c"
  if [ "$NEED_CALL_TABLE" -eq 1 ] && [ ! -d "$REPO_ROOT/rattle/build/call-table/src" ]; then
    mkdir -p "$HOST_TMP/call-table"
    limactl shell "$VM" -- tar -cf - -C "$VM_TMP/out/call-table" . | tar -xf - -C "$HOST_TMP/call-table"
    mkdir -p "$REPO_ROOT/rattle/build"
    rm -rf "$REPO_ROOT/rattle/build/call-table"
    mv "$HOST_TMP/call-table" "$REPO_ROOT/rattle/build/call-table"
  fi

  IMAGE_WS="$REPO_ROOT/rattle/build/macos-image"
  CARGO_DARWIN_DIR="$REPO_ROOT/rattle/build/cargo-darwin"
  mkdir -p "$IMAGE_WS/facade-pkg" "$CARGO_DARWIN_DIR"
  ln -sfn "$REPO_ROOT/rattle/compiler/antt-facade" "$IMAGE_WS/facade"

  cat > "$IMAGE_WS/Cargo.toml" <<EOF
[package]
name = "rattle-darwin-antt"
edition = "2024"

[dependencies]
antt-facade = { path = "facade-pkg" }

[lib]
name = "rattle_darwin_antt"
crate-type = ["staticlib"]
path = "lib.rs"

[profile.release]
lto = "thin"
strip = false
overflow-checks = true
package.antt-appendvec.debug-assertions = true
EOF

  REPO_ROOT_TOML="${REPO_ROOT//\\/\\\\}"
  REPO_ROOT_TOML="${REPO_ROOT_TOML//\"/\\\"}"
  cat > "$IMAGE_WS/facade-pkg/Cargo.toml" <<EOF
[package]
name = "antt-facade"
edition = "2024"

[lib]
path = "../facade/src/lib.rs"

[dependencies]
antt-elab = { path = "$REPO_ROOT_TOML/antt/crates/antt-elab" }
antt-meter = { path = "$REPO_ROOT_TOML/antt/crates/antt-meter" }
antt-native = { path = "$REPO_ROOT_TOML/antt/crates/antt-native" }
antt-process-sys = { path = "$REPO_ROOT_TOML/antt/crates/antt-process-sys" }
antt-terms = { path = "$REPO_ROOT_TOML/antt/crates/antt-terms" }
antt-text = { path = "$REPO_ROOT_TOML/antt/crates/antt-text" }
EOF

  cat > "$IMAGE_WS/lib.rs" <<'EOF'
#![allow(warnings)]

#[path = "antt.shims"]
mod shims;
EOF

  if [ ! -f "$IMAGE_WS/Cargo.lock" ] || ! cmp -s "$REPO_ROOT/antt/Cargo.lock" "$IMAGE_WS/Cargo.lock"; then
    cp -f "$REPO_ROOT/antt/Cargo.lock" "$IMAGE_WS/Cargo.lock"
  fi
  if [ ! -f "$IMAGE_WS/antt.shims" ] || ! cmp -s "$HOST_TMP/antt.shims" "$IMAGE_WS/antt.shims"; then
    cp -f "$HOST_TMP/antt.shims" "$IMAGE_WS/antt.shims"
  fi

  TOOLCHAIN_RUSTC="$(rustup which --toolchain nightly-2026-08-15 rustc)"
  TOOLCHAIN_BIN="$(dirname -- "$TOOLCHAIN_RUSTC")"
  echo "Building librattle_darwin_antt.a for x86_64-apple-darwin..."
  PATH="$TOOLCHAIN_BIN:$PATH" cargo build --release --offline \
    --target x86_64-apple-darwin \
    --manifest-path "$IMAGE_WS/Cargo.toml" \
    --target-dir "$CARGO_DARWIN_DIR"

  STATICLIB="$CARGO_DARWIN_DIR/x86_64-apple-darwin/release/librattle_darwin_antt.a"
  bash "$SCRIPT_DIR/rattle-link-macos.sh" \
    --shims "$HOST_TMP/darwin_shims.c" \
    --link-arg "$STATICLIB" \
    --link-arg -liconv \
    --link-arg -lc \
    --link-arg -lm \
    "$HOST_TMP/rattle-macos.rtimg" \
    "$HOST_TMP/rattle"
else
  bash "$SCRIPT_DIR/rattle-link-macos.sh" "$HOST_TMP/rattle-macos.rtimg" "$HOST_TMP/rattle"
fi

mkdir -p "$OUT_DIR"
STAGE_DIR="$(mktemp -d "$OUT_DIR/.stage.XXXXXX")"
cp -a "$HOST_TMP/std" "$STAGE_DIR/std"
cp -p "$HOST_TMP/rattle" "$STAGE_DIR/rattle"

if [ "$WITH_PROVER" -eq 0 ] && [ -f "$OUT_DIR/has_prover" ]; then
  mv "$OUT_DIR/has_prover" "$STAGE_DIR/has_prover.old"
fi
if [ -d "$OUT_DIR/std" ] && ! mv "$OUT_DIR/std" "$STAGE_DIR/std.old"; then
  [ -f "$STAGE_DIR/has_prover.old" ] && mv "$STAGE_DIR/has_prover.old" "$OUT_DIR/has_prover"
  exit 1
fi
if ! mv "$STAGE_DIR/std" "$OUT_DIR/std"; then
  [ -d "$STAGE_DIR/std.old" ] && mv "$STAGE_DIR/std.old" "$OUT_DIR/std"
  [ -f "$STAGE_DIR/has_prover.old" ] && mv "$STAGE_DIR/has_prover.old" "$OUT_DIR/has_prover"
  exit 1
fi
if ! mv -f "$STAGE_DIR/rattle" "$OUT_DIR/rattle"; then
  if [ -d "$STAGE_DIR/std.old" ]; then
    rm -rf "$OUT_DIR/std"
    mv "$STAGE_DIR/std.old" "$OUT_DIR/std"
  fi
  [ -f "$STAGE_DIR/has_prover.old" ] && mv "$STAGE_DIR/has_prover.old" "$OUT_DIR/has_prover"
  exit 1
fi
if [ "$WITH_PROVER" -eq 1 ]; then
  : > "$OUT_DIR/has_prover"
  LABEL="prover-enabled"
else
  LABEL="prover-free"
fi

STD_COUNT="$(wc -l < "$OUT_DIR/std/manifest.tsv" | tr -d ' ')"
BIN_SIZE="$(wc -c < "$OUT_DIR/rattle" | tr -d ' ')"
echo "Installed $LABEL $OUT_DIR/rattle ($BIN_SIZE bytes) with $STD_COUNT stdlib crates in $OUT_DIR/std"
