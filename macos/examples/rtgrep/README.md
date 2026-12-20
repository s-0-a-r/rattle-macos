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

`prove.sh` runs `rattle contracts`, `rattle theorem`, and `rattle typing` for `rtgrep_core` inside `rattle-bootstrap:latest` using fresh output files per run. Shared `logic.hashes`, `core.logic`, and `core.contracts` are lazily cached under `build/prover-cache/` in the Lima VM workspace.

`build_macos.sh` links the CLI binary with `rattle build --unproved --target x86-64-macos` (since the `std::fs` / `std::thread` shell is unproved on macOS, while the core search crate itself is proved by AnTT).
