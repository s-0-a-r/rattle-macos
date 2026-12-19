# macOS setup for `rattle-macos`

This folder holds reproducible setup files for running AnTT natively on Apple Silicon macOS and bootstrapping the x86-64 Linux Rattle compiler in a Lima VM with Rosetta 2.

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

Start the VM with 8 CPUs, 22 GiB RAM, and a 12 GiB swapfile so total virtual memory reaches 32+ GiB.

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

## Tip for bootstrapping speed

`bootstrap/mounts/generate.sh` writes many small files, which is slow over `virtiofs`. Copy the repository to VM-local ext4 (for example `/var/tmp/rattle-work`) before running `rattle/bootstrap.sh` or individual stages.
