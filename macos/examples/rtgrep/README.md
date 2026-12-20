# `rtgrep` (verified core + parallel macOS CLI)

`rtgrep` is a literal byte search CLI built with Rattle and executed natively on Apple Silicon macOS under Rosetta 2.

- `core/` (`rtgrep_core`) is `#![total]` and `#[never_panics]` with zero `unsafe` and zero axioms. Its contracts are checked end-to-end by AnTT (`contracts`, `theorem`, and `typing`):
  - `matches_at`: exact byte-slice match equivalence (`MatchesAt`).
  - `find_from`: soundness, earliest match, and completeness on `None`.
  - `find_line_bounds`: containment, no internal `\n`, and exact line boundaries (handles `\n` positions).
  - `count_newlines_before`: exact match to recursive `count_byte 10 (take pos text)` and `<= pos` bound.
- `src/main.rt` (`rtgrep`) combines `rtgrep_core` with `std::fs` and `std::thread::scope` for deterministic recursive parallel search (skips `.git` and NUL binary files).

## Commands

```sh
bash macos/examples/rtgrep/prove.sh
bash macos/examples/rtgrep/build_macos.sh ./rtgrep
./rtgrep -j 4 "Starter::Darwin" .
bash macos/examples/rtgrep/test_macos.sh
```

`prove.sh` automatically runs `rattle contracts`, `rattle theorem`, and `rattle typing` for `rtgrep_core` (with `#![targets("x86_64-linux")]`) locally on macOS with zero Lima VM calls when `rattle/build/macos/rattle` has `has_prover`, and falls back to `rattle-bootstrap:latest` otherwise (`--local` / `--use-vm` override). Shared `logic.hashes`, `core.logic`, and `core.contracts` are lazily cached and freshness-checked under `rattle/build/macos/prover-cache/` (local) or `build/prover-cache/` (VM). `--only PREFIX` requires `--trial`.

`build_macos.sh` automatically uses the VM-free local macOS compiler (`rattle/build/macos/rattle`) when present, and falls back to the Lima Linux VM otherwise (`--local` / `--use-vm` override). It compiles and links the CLI binary with `rattle build --unproved --target x86-64-macos` (the `std::fs` / `std::thread` shell is unproved on macOS, while the core search crate is proved against the Linux target by AnTT).

CLI notes: single-line literal patterns only (patterns containing `\n` exit with status `2`), flags must precede `PATTERN`, combined short flags (such as `-nl` or `-j4`) are not supported, `-` searches stdin (including alongside file paths), and non-UTF-8 directory entries and symlinks are skipped.
