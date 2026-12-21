#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

bash -n \
  "$SCRIPT_DIR/build_macos_compiler.sh" \
  "$SCRIPT_DIR/rattle-link-macos.sh" \
  "$SCRIPT_DIR/rattle-macos-build.sh" \
  "$SCRIPT_DIR/rebuild_compiler_incremental.sh" \
  "$SCRIPT_DIR/test_macos.sh" \
  "$SCRIPT_DIR/examples/rtgrep/prove.sh" \
  "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" \
  "$SCRIPT_DIR/examples/rtgrep/test_macos.sh"

bash "$SCRIPT_DIR/build_macos_compiler.sh" --help >/dev/null
bash "$SCRIPT_DIR/rattle-macos-build.sh" --help >/dev/null

if bash "$SCRIPT_DIR/build_macos_compiler.sh" --bogus >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to fail on unknown option" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/build_macos_compiler.sh" --work-dir "relative/path" >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to reject relative --work-dir" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/build_macos_compiler.sh" --out-dir "" >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to reject empty --out-dir" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/build_macos_compiler.sh" --vm "" >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to reject empty --vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/build_macos_compiler.sh" --work-dir "" >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to reject empty --work-dir" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/build_macos_compiler.sh" --with-prover --no-prover >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to reject --with-prover with --no-prover" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/build_macos_compiler.sh" --baseline >/dev/null 2>&1; then
  echo "error: expected build_macos_compiler.sh to reject --baseline without --no-prover" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-link-macos.sh" "$TMP_DIR/missing.rtimg" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-link-macos.sh to fail on missing image" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-link-macos.sh" --shims "$TMP_DIR/missing.c" "$TMP_DIR/missing.rtimg" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-link-macos.sh to fail on missing shims" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-link-macos.sh" --shims "" "$TMP_DIR/missing.rtimg" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-link-macos.sh to reject empty --shims" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-link-macos.sh" --link-arg "" "$TMP_DIR/missing.rtimg" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-link-macos.sh to reject empty --link-arg" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-macos-build.sh" "$TMP_DIR/missing.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to fail on missing source" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-macos-build.sh" --bogus "$TMP_DIR/missing.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to fail on unknown option" >&2
  exit 1
fi

touch "$TMP_DIR/valid.rt"
for bad_name in 123bad _ crate self Self super extern; do
  if bash "$SCRIPT_DIR/rattle-macos-build.sh" --crate-name "$bad_name" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
    echo "error: expected rattle-macos-build.sh to reject crate name $bad_name" >&2
    exit 1
  fi
done

if bash "$SCRIPT_DIR/rattle-macos-build.sh" --src-dir "" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject empty --src-dir" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-macos-build.sh" "$TMP_DIR/valid.rt" "$TMP_DIR/no-such-dir/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject missing output directory" >&2
  exit 1
fi

if bash "$SCRIPT_DIR/rattle-macos-build.sh" --work-dir "relative/path" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject relative --work-dir" >&2
  exit 1
fi

touch "$TMP_DIR/a,b.rt"
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --crate-name comma_test "$TMP_DIR/a,b.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject comma in source path" >&2
  exit 1
fi

mkdir -p "$TMP_DIR/src"
ln -s "$TMP_DIR/valid.rt" "$TMP_DIR/src/escape.rt"
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --src-dir "$TMP_DIR/src" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject root outside --src-dir" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --src-dir "$TMP_DIR/src" "$TMP_DIR/src/escape.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject symlink escaping --src-dir" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --local --use-vm "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject --local with --use-vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --use-vm --compiler "$TMP_DIR/rattle" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject --use-vm with --compiler" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --local --vm other-vm "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject --local with --vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --compiler "$TMP_DIR/rattle" --vm other-vm "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject --compiler with --vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --local --compiler "$TMP_DIR/no-such-rattle" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject missing local compiler" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --local --compiler "$TMP_DIR/src" "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject directory as --compiler" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" --baseline -O3 "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject --baseline with -O3" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/rattle-macos-build.sh" -O3 --baseline "$TMP_DIR/valid.rt" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rattle-macos-build.sh to reject -O3 with --baseline" >&2
  exit 1
fi
printf '#!/usr/bin/env bash\nexit 99\n' > "$TMP_DIR/stub-rattle"
chmod +x "$TMP_DIR/stub-rattle"
mkdir -p "$TMP_DIR/stub-std"
printf 'core\t\n' > "$TMP_DIR/stub-std/manifest.tsv"
touch "$TMP_DIR/stub-std/core.rti" "$TMP_DIR/stub-std/core.rtc"
if ERR_OUT="$(bash "$SCRIPT_DIR/rattle-macos-build.sh" --local -O3 --compiler "$TMP_DIR/stub-rattle" --std-dir "$TMP_DIR/stub-std" "$TMP_DIR/valid.rt" "$TMP_DIR/out" 2>&1)"; then
  echo "error: expected rattle-macos-build.sh -O3 to reject missing .rtb artifact" >&2
  exit 1
fi
if ! printf '%s\n' "$ERR_OUT" | grep -q "missing stdlib artifact: .*core\.rtb"; then
  echo "error: unexpected error for missing .rtb in rattle-macos-build.sh: $ERR_OUT" >&2
  exit 1
fi
bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" --help >/dev/null
if bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" --baseline -O3 "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rtgrep build_macos.sh to reject --baseline with -O3" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" -O3 --baseline "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rtgrep build_macos.sh to reject -O3 with --baseline" >&2
  exit 1
fi
if ERR_OUT="$(bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" --local -O3 --compiler "$TMP_DIR/stub-rattle" --std-dir "$TMP_DIR/stub-std" "$TMP_DIR/out" 2>&1)"; then
  echo "error: expected rtgrep build_macos.sh -O3 to reject missing .rtb artifact" >&2
  exit 1
fi
if ! printf '%s\n' "$ERR_OUT" | grep -q "missing stdlib artifact: .*core\.rtb"; then
  echo "error: unexpected error for missing .rtb in rtgrep build_macos.sh: $ERR_OUT" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" --local --use-vm "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rtgrep build_macos.sh to reject --local with --use-vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" --compiler "$TMP_DIR/rattle" --vm other-vm "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rtgrep build_macos.sh to reject --compiler with --vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/build_macos.sh" --local --compiler "$TMP_DIR/no-such-rattle" "$TMP_DIR/out" >/dev/null 2>&1; then
  echo "error: expected rtgrep build_macos.sh to reject missing local compiler" >&2
  exit 1
fi
bash "$SCRIPT_DIR/examples/rtgrep/prove.sh" --help >/dev/null
if bash "$SCRIPT_DIR/examples/rtgrep/prove.sh" --only matches_at >/dev/null 2>&1; then
  echo "error: expected prove.sh to reject --only without --trial" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/prove.sh" --local --use-vm >/dev/null 2>&1; then
  echo "error: expected prove.sh to reject --local with --use-vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/prove.sh" --compiler "$TMP_DIR/rattle" --vm other-vm >/dev/null 2>&1; then
  echo "error: expected prove.sh to reject --compiler with --vm" >&2
  exit 1
fi
if bash "$SCRIPT_DIR/examples/rtgrep/prove.sh" --local --compiler "$TMP_DIR/no-such-rattle" >/dev/null 2>&1; then
  echo "error: expected prove.sh to reject missing local compiler" >&2
  exit 1
fi

clang -arch x86_64 -O2 -Wall -Wextra -Werror \
  -I"$SCRIPT_DIR" \
  "$SCRIPT_DIR/test_darwin_host.c" \
  -o "$TMP_DIR/test_darwin_host"

"$TMP_DIR/test_darwin_host"
