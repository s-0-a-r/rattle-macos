# macOS setup for `rattle-macos`

This folder holds reproducible setup files for running AnTT natively on Apple Silicon macOS, bootstrapping the x86-64 Linux Rattle compiler in a Lima VM with Rosetta 2, and building, testing, and running native x86-64 Mach-O Rattle binaries under Rosetta 2.

This repository is an unofficial personal fork of [`anthropics/rattle`](https://github.com/anthropics/rattle).

## Prerequisites on macOS

Install Homebrew tools and the Rust toolchain matching `antt/rust-toolchain.toml`.

```sh
brew install rustup bazelisk bash coreutils findutils gnu-sed gnu-tar lima
/opt/homebrew/opt/rustup/bin/rustup toolchain install nightly-2026-08-15 --profile minimal --component clippy,rustfmt
softwareupdate --install-rosetta --agree-to-license
```

## Build native ARM64 `antt`

`antt-elab` reads Mach-O `LC_UUID` load commands via `std::env::current_exe()` so the on-disk proof cache works on macOS.

```sh
cd antt
PATH="/opt/homebrew/opt/rustup/bin:$PATH" cargo build --release --locked -p antt -p antt-core
PATH="/opt/homebrew/opt/rustup/bin:$PATH" cargo test --locked -p antt-elab --lib artifact
```

Memory watching (`/proc`) and the `proved` kernel remain Linux-only.

## Start the x86-64 Rosetta 2 bootstrap VM

Start the VM with 8 CPUs, 22 GiB RAM, and a 12 GiB swapfile so total virtual memory reaches 32 GiB or more.

```sh
limactl start --name=rattle-linux --tty=false macos/rattle-linux.yaml
limactl shell rattle-linux -- sudo fallocate -l 12G /swapfile
limactl shell rattle-linux -- sudo chmod 600 /swapfile
limactl shell rattle-linux -- sudo mkswap /swapfile
limactl shell rattle-linux -- sudo swapon /swapfile
```

Build the x86-64 bootstrap image and verify AVX2 execution under Rosetta 2.

```sh
limactl shell rattle-linux -- nerdctl build --platform linux/amd64 -t rattle-bootstrap:latest macos
limactl shell rattle-linux -- nerdctl run --rm --platform linux/amd64 -v "$(pwd)/macos:/probe:ro" rattle-bootstrap:latest \
  bash -lc 'uname -m && gcc -O2 -mavx2 /probe/avx2_probe.c -o /tmp/avx2_probe && /tmp/avx2_probe'
```

On Apple M5, `avx2_probe` reports non-zero `avx2`, `bmi2`, and `fma` flags and passes `_mm256_add_epi32`.

## Bootstrap `rattle` through Stage 3

Copy the repository onto VM-local ext4 before running `macos/bootstrap_stage3.sh`. That avoids slow small-file writes over `virtiofs`, such as `bootstrap/mounts/generate.sh`.

```sh
REPO="$(pwd)"
mkdir -p "$REPO/rattle/build"
limactl shell rattle-linux -- bash -lc "rm -rf /var/tmp/rattle-work && cp -a '$REPO' /var/tmp/rattle-work"
limactl shell rattle-linux -- nerdctl run --rm --platform linux/amd64 \
  -v /var/tmp/rattle-work:/work/rattle \
  -v "$REPO/rattle/build:/host-build" \
  rattle-bootstrap:latest \
  bash /work/rattle/macos/bootstrap_stage3.sh
```

The script pre-warms Cargo crates with `cargo fetch --locked` before Stage 2 runs `build_image --offline`, and it sets `chmod a+rx build/cargo/release/antt` to restore execute bits that can be dropped when copying from `virtiofs`. After Stage 3 finishes, it copies `stage2-rattle`, `stage3-rattle`, and `rattle` into `rattle/build/` on macOS, then compiles and runs `tests/programs/hello/src/main.rt` as a smoke test.

To verify the output on macOS after the script exits, check `rattle/build/rattle`.

```sh
ls -lh rattle/build/rattle
```

Measured wall-clock times on Apple M5 (32 GiB RAM, 8 vCPUs allocated to `rattle-linux`, 22 GiB guest RAM plus 12 GiB swap):

- Stage 0 `build_antt` took 11m 36s, `generate_sources` took 22.9s, and `bootstrap/mounts/generate.sh` took 8m 27s over `virtiofs`.
- Stage 1 `compile_with_antt` completed inside a run spanning 775m 14s wall-clock (including overnight Mac sleep; 576m 54s user, 54m 46s sys).
- Stage 2 `compile_with_prover` took 38m 36s, `build_image` took 11m 09s, and `link` took 32.6s.
- Stage 3 `optimize` took 7m 13s and `link` took 4.4s.
- Compiling the seven standard library crates and `tests/programs/hello` with `stage3/rattle` and running the result took 11s.

## Build and run native macOS x86-64 binaries

Build a standalone Rattle source file directly into a native Mach-O x86-64 executable with one command. The wrapper streams sources into the `rattle-linux` VM, runs `rattle build --unproved --target x86-64-macos` inside `rattle-bootstrap:latest` (lazily caching standard library `.rtg` exports under `build/stage3-built/`), and wraps the resulting `.rtimg` with `macos/rattle-link-macos.sh`. The resulting binary runs natively on Apple Silicon under Rosetta 2 with no Linux VM at runtime.

```sh
bash macos/rattle-macos-build.sh app.rt ./app
./app
```

Common options for `macos/rattle-macos-build.sh`:

- `--src-dir DIR` compiles a multi-file crate rooted inside `DIR`.
- `--no-std` builds a bare crate without prebuilt standard library crates.
- `--baseline` selects baseline code generation instead of dev mode.
- `-O3` selects whole-program optimizing code generation (mutually exclusive with `--baseline`).
- `--crate-name NAME` overrides the crate name derived from `<root.rt>`.

To invoke `rattle build` or `rattle link` directly inside `rattle-bootstrap:latest`:

```sh
limactl shell rattle-linux -- nerdctl run --rm --platform linux/amd64 \
  -v /var/tmp/rattle-work:/work/rattle \
  -v "$(pwd)/out:/host-out" \
  rattle-bootstrap:latest \
  /work/rattle/rattle/build/stage3/rattle link --unproved --target x86-64-macos --crate-name hello --output /host-out/hello.rtimg ...
bash macos/rattle-link-macos.sh out/hello.rtimg hello
./hello
```

`--target x86-64-macos` is supported by `build` (dev, `--baseline`, `--incremental`, and `-O3`) and `link` (without `--image`).

`macos/darwin_host.c` supplies the `Starter::Darwin` runtime host table:

- Memory management (`mmap`, `munmap`, and grow-only `remap_pages`).
- Synchronization (`__ulock_wait` / `__ulock_wake` with clamped finite timeouts).
- Threads (`pthread_create` with page-aligned per-thread `mmap` TLS blocks and stack guards via `spawn_stub` in `rattle/compiler/backend/runtime/src/darwin.rt`).
- Core filesystem, process, and pipe syscalls including `getdents64` (via `__getdirentries64`), `statx` (including `st_birthtimespec`), `readlink` / `readlinkat` (mapping `/proc/self/exe` to `_NSGetExecutablePath`), `utimensat`, `flock`, `linkat`, `symlinkat`, `fchmodat`, `renameat2` (flags=0), `pipe2`, `dup3`, `fcntl`, `sched_getaffinity`, and `gettid`.

Current macOS limitations:

- Networking, sockets, `epoll` / `kqueue`, signal delivery, `inotify`, `timerfd`, and xattrs.
- Direct Mach-O emission and `--image` C FFI on macOS.
- `ioctl(TCGETS)` zeroes the 36-byte `termios` buffer (only `isatty` status is checked).

## VM-free local macOS compiler and AnTT prover

Build the full `rattle` compiler with in-process `x86_64-apple-darwin` AnTT (`rattle/build/macos/rattle`), prebuilt stdlib cache (`rattle/build/macos/std/`), and `has_prover` marker once using the Lima Linux VM:

```sh
bash macos/build_macos_compiler.sh
```

After that, `macos/rattle-macos-build.sh`, `macos/examples/rtgrep/build_macos.sh`, and `macos/examples/rtgrep/prove.sh` all run locally on macOS (under Rosetta 2) with zero Lima VM calls by default.

- `--with-prover` (default in `build_macos_compiler.sh`) links `x86_64-apple-darwin` `libantt_facade` via `--darwin-shims` and `RattleDarwinHost::shims`.
- `--no-prover` builds the smaller prover-free `unproved.rt` compiler only (supports `--baseline`; omits AnTT).
- `--local` requires the local macOS compiler (and `has_prover` for `prove.sh`).
- `--use-vm` forces execution inside the Lima Linux VM.
- `--compiler PATH` selects a custom local compiler binary (implies `--local`).
- `--std-dir PATH` selects a custom prebuilt stdlib directory (default: `<compiler-dir>/std`).

The local compiler runs `logic`, `contracts`, `theorem`, and `typing` locally on macOS using `rattle/build/macos/prover-cache/`. Proved macOS *output* binaries (`runtime::object` with `Starter::Darwin`) are not yet supported.

## Run host boundary tests

```sh
bash macos/test_macos.sh
```

This checks shell syntax across `macos/*.sh` and `macos/examples/rtgrep/*.sh`, confirms `macos/rattle-link-macos.sh` rejects missing images, verifies `macos/build_macos_compiler.sh` and `macos/rattle-macos-build.sh` CLI and path validation offline, compiles `macos/test_darwin_host.c` with `clang -arch x86_64 -O2 -Wall -Wextra -Werror`, and runs all syscall, memory, wait/wake, spawn, and directory tests under Rosetta 2.

## Examples

- [`macos/examples/rtgrep/`](examples/rtgrep/README.md) is a parallel literal byte search CLI whose core crate (`rtgrep_core`) is `#![total]` and `#[never_panics]` and proved end-to-end with AnTT (`contracts`, `theorem`, and `typing`).

## Incremental compiler rebuilds

After editing compiler crates (such as `rattle/compiler/backend/runtime/src/darwin.rt`), sync the edited files to `/var/tmp/rattle-work` inside `rattle-linux` and rebuild only the modified crates and their transitive reverse dependents:

```sh
limactl shell rattle-linux -- nerdctl run --rm --platform linux/amd64 \
  -v /var/tmp/rattle-work:/work/rattle \
  -v "$(pwd)/rattle/build:/host-build" \
  rattle-bootstrap:latest \
  bash /work/rattle/macos/rebuild_compiler_incremental.sh compiler/backend/runtime
```
