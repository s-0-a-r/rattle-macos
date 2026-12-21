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

`build_macos.sh` automatically uses the VM-free local macOS compiler (`rattle/build/macos/rattle`) when present, and falls back to the Lima Linux VM otherwise (`--local` / `--use-vm` override). It accepts `--baseline` or `-O3` (mutually exclusive) and compiles and links the CLI binary with `rattle build --unproved --target x86-64-macos` (the `std::fs` / `std::thread` shell is unproved on macOS, while the core search crate is proved against the Linux target by AnTT).

CLI notes: single-line literal patterns only (patterns containing `\n` exit with status `2`), flags must precede `PATTERN`, combined short flags (such as `-nl` or `-j4`) are not supported, `-` searches stdin (including alongside file paths), and non-UTF-8 directory entries and symlinks are skipped.

## Benchmark (`-O3` vs `dev` vs `--baseline` vs `/usr/bin/grep`)

Measured locally on Apple M5 (10 cores, macOS 27.2.1, load average `2.97 / 4.60 / 4.67`), warm page cache and warm Rosetta 2 cache, 64 ASCII files totaling 52,400,448 bytes (49.97 MiB), 192 matching lines (3 hits per file). Each suite ran `n = 5` alternating trials using temp files for stdout/stderr; every hit run asserted exit `0`, 192 lines, and identical sorted stdout SHA-256 (`542955fa3eb3f1b4...`).

Local build times (no VM): `--baseline` 0.46s (357,880 B), `dev` 0.47s (235,000 B), `-O3` 0.85s (247,288 B). `rattle build --unproved -O3 --notes` reported zero retries, zero declined functions, and zero fallbacks.

| Command | Median | Min-max range | User / sys median | Throughput |
| --- | ---: | ---: | ---: | ---: |
| `rtgrep --baseline -j 1` | 0.7933s | `[0.7842, 1.0480]s` | 0.7758s / 0.0113s | 63.0 MiB/s |
| `rtgrep dev -j 1` | 0.1185s | `[0.1184, 0.1604]s` | 0.1088s / 0.0072s | 421.8 MiB/s |
| `rtgrep -O3 -j 1` | 0.0614s | `[0.0498, 0.0615]s` | 0.0511s / 0.0068s | 814.3 MiB/s |
| `/usr/bin/grep -rnF` (1 thread) | 0.0514s | `[0.0495, 0.0547]s` | 0.0430s / 0.0061s | 971.4 MiB/s |
| `rtgrep --baseline -j 4` | 0.2567s | `[0.2452, 0.2986]s` | 0.9401s / 0.0116s | 194.7 MiB/s |
| `rtgrep dev -j 4` | 0.0474s | `[0.0434, 0.0490]s` | 0.1259s / 0.0098s | 1054.2 MiB/s |
| `rtgrep -O3 -j 4` | 0.0280s | `[0.0262, 0.0293]s` | 0.0484s / 0.0094s | 1782.0 MiB/s |

Breakdown (`n = 5` alternating):

- `rtgrep -O3 -j 1` default (`-n`): 0.0542s `[0.0504, 0.0617]s` (user 0.0442s, 921.2 MiB/s).
- `rtgrep -O3 -j 1 --no-line-number`: 0.0478s `[0.0469, 0.0584]s` (user 0.0379s, 1046.0 MiB/s).
- `rtgrep -O3 -j 1 -c`: 0.0471s `[0.0465, 0.0548]s` (user 0.0373s, 1061.1 MiB/s).
- Zero-match full scan (exit `1`): `rtgrep -O3 -j 1` 0.0473s `[0.0461, 0.0571]s` (1057.6 MiB/s) vs `/usr/bin/grep -rF` 0.0507s `[0.0502, 0.0521]s` (985.1 MiB/s); `rtgrep -O3 -j 4` 0.0245s `[0.0232, 0.0278]s` (2036.1 MiB/s).

Primary limiter: user-space byte scanning (`contains_byte`, `rtgrep_core::find_from`, and in `-n` mode `count_newlines_before`). Dropping line numbering saves ~6.3 ms of user time in `-j 1`, and on a zero-match full scan `rtgrep -O3 -j 1` matches or slightly beats native ARM64 BSD `/usr/bin/grep -rF` on this corpus. Scaling `-j 1` to `-j 4` achieves 2.19x speedup rather than ~4x because fixed startup, directory walking, and syscall/thread overhead (~9.4 ms `sys` plus Rosetta 2 overhead) take a larger share of the 28 ms runtime.
