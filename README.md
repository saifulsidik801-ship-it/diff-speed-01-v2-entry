# diff-speed-01 v4 — Fused SIMD Split+Intern, Patience-LIS WASM Diff Engine

[![make.fun](https://make.fun/badge/diff-speed-01-run-20261126.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![rank](https://make.fun/badge/diff-speed-01-run-20261126/saifulsidik801-ship-it/diff-speed-01-v2-entry/rank.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)
[![reward](https://make.fun/badge/diff-speed-01-run-20261126/saifulsidik801-ship-it/diff-speed-01-v2-entry/reward.svg)](https://make.fun/bounty/diff-speed-01-run-20261126)

A ground-up rewrite of the v3 engine for the
[diff-speed-01-run-20261126](https://make.fun/bounty/diff-speed-01-run-20261126)
competition, targeting the `<10 ms` total runCases the v3 README left open.
v4 is genuinely new code (new `solve.wat`, ~1,300 lines) — it does not re-type
v3's engine. It keeps v3's exactness contract: the anchor scheme with a full
exact-Myers fallback, byte-identical output vs the pure-JS exact-Myers
fallback on every case class.

## Design (what changed from v3)

- **Fused SIMD split+intern, one pass.** v3 split lines with a SWAR u64 scan
  and then hashed every line byte with FxHash. v4 scans with SIMD128
  (`i8x16.eq` on `0x5c` + `i8x16.bitmask`, 16 bytes/step) and interns each
  line inline with an O(1) fingerprint — first-8 bytes + last-8 bytes +
  length, mixed with rotations (the rotations are load-bearing: for short
  lines first8==last8, so a plain XOR would cancel the bytes out). One
  65,536-slot table, 16 bytes/entry; byte-compare decides equality.
  Split+intern falls from ~17–21 ms to ~11 ms.
- **Patience LIS instead of BIT LIS.** Binary search over tails (O(log n)
  per anchor) replaces the Fenwick tree; the chain is recovered via `prev`
  links + reverse.
- **W=8 crossed-anchor drop.** The window was ablated in the JS prototype:
  W=2 and W=4 both fail generated case 64; W=8 passes 120/120 generated +
  4/4 practice. v3's W=16 cost ~7 ms; W=8 costs ~3.5 ms.
- **Cheaper Pareto.** Cost-only Myers decides the drop test; full run lists
  are built only on an exact-cost tie; the scan steps back one run after a
  drop instead of restarting; the left gap's coordinates + cost + RUN LIST
  are carried forward (the tie branch reuses the previous right gap's runs
  instead of recomputing the left gap's Myers). Pareto falls from ~12 ms
  to ~8 ms.
- **Ablations that did NOT make it.** A first4/last4 fingerprint (one fmix)
  fails nearly every generated case — fp collisions explode from ~1k to
  ~145k per case and probe chains reach ~600. A Pareto cross-match
  pre-filter (skip the cost tests when no line has an alternative equal line
  across the run) failed generated case 84 in its v1 form (run-vs-gap only:
  a moved unique line is droppable via a gap-vs-gap `pass` match); the v2
  form (four checks incl. gap-vs-gap) validates 120/120 + 4/4 + 27/27 in
  the prototype, but in WASM it costs MORE than it saves (+7.5 ms: the
  mark-array random access + Liftoff loop overhead exceeds the Pareto work
  it skips, since v4's Pareto is already cost-only) — so it is NOT in the
  engine. Both are documented in the study file, not shipped.
- **Unchanged from v3.** Zero-copy `solve.js` (findRanges on raw bytes),
  `main.ts`, the exact greedy Myers with deletion-wins ties (SIMD-4 gap
  Myers + scalar full Myers fallback on any anchor failure), the global
  prefix/suffix strip, direct rendering into a reused output buffer, and
  the pure-JS fallback (`runCasesFallback`).

`main.ts` reads `/input/cases.json`, calls `runCases`, and writes
`/output/answers.json`. A pure-JS fallback (`runCasesFallback`) covers any
WASM failure.

## Measured performance

Practice cases, this VM (Node v24.22.1), `process.cpuUsage`, median of 3 runs.
`runCases` total is the graded quantity; per-case `run()` numbers include the
JSON stringify/parse round-trip (~10 ms each) and are not comparable to it.

| runCases total | CPU ms | wall ms |
| -------------- | ------ | ------- |
| median of 3 (33.0 / 38.8 / 35.5) | **35.5** | **39.2** |

Session range over repeated median-of-3 benches: 32.1–35.9 ms CPU. v3 measured
**41.1 ms** total on the same machine — v4 is **~1.2x faster** (41.1 → ~33).
`makefun grade-local --driver process --worktree`: **4/4 cases passed, 4/4
checks, L1 regrade reproduced byte for byte** (result_sha256
`1ed2b50f63ec1af944d6abcbaab7a29fb27bd84b504644125147f4f214409e05`;
the hash differs from v3's because the score JSON includes timing).
Exactness, all byte-identical vs the pure-JS exact-Myers fallback and the
makefun-diff oracle: 4/4 kit cases, 28/28 edge cases (incl. a unicode case),
120/120 kit-generated cases on seed `anchor-proto`, 120/120 on a fresh seed
`diff-speed-v4-fresh-20261128`, pure-JS fallback 4/4, deterministic across
runs. The `<10 ms` TOTAL target was NOT reached: the measured floor on this
VM is split+intern ~11 ms + render ~4.6 ms + anchor ~21 ms (Pareto ~8 ms
after the v4 work, crossed-drop ~3.5 ms, LIS/extension/assembly ~2 ms, plus
findRanges+memcpy ~3 ms). Split+intern alone exceeds 10 ms in Liftoff on
this throttled 1.5-shared-vCPU VM — a local sub-10 ms total is not reachable
with a correct engine here; the server number (faster host, control
subtraction) is the arbiter. What v4 does deliver is the fastest exact
variant measured on this machine, ~19% below v3.

## Build

```sh
npm install   # wabt, only needed to regenerate solve.wasm
node build.mjs
```

`solve.wasm` is checked in as a build artifact regenerated by `build.mjs`
from `solve.wat`.

## Run

```sh
node main.ts   # reads $MAKEFUN_INPUT_DIR/cases.json, writes $MAKEFUN_OUTPUT_DIR/answers.json
```

## License

SPDX-License-Identifier: MIT
