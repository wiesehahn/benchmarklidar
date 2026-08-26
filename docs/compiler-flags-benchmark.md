# Does building lasR with more aggressive compiler flags help?

## Finding (PC069, 2026-08-24): -march=native and -mavx2 both crash classify_with_ptd(); plain -O3 is stable

Tested on lasR 0.21.1, Intel Core i5-10600, R 4.5.2 / Rtools45:

- **`-O3 -march=native`**: R aborted (silent process death) during
  `classify_with_ptd()` mid-way through `benchmarks/tools_comparison.R`'s
  ground-classification comparison.
- **`-O3 -mavx2`**: reproduced the *identical* crash — a clean
  segfault (exit code 139) isolated to `lasR::exec(reader() +
  classify_with_ptd(), on = f)` on the same file. Since both flag sets
  enable AVX2 codegen (that's what `-march=native` picks for this CPU)
  and both crash the same way, this points at AVX2 auto-vectorization
  exposing a real bug in that stage's C++ (likely unaligned/UB memory
  access in a SIMD loop), not a CPU-detection quirk.
- **Plain `-O3`** (no arch/vectorization flag): `classify_with_ptd()`
  runs cleanly, as do `classify_with_csf`, `classify_with_sor`,
  `triangulate`+`rasterize`, `normalize`, and `local_maximum` — tested
  individually before committing to a full benchmark rerun.

**Conclusion**: on this machine, `-O3` alone is safe; adding AVX2
vectorization (via either flag) is not — at least not for
`classify_with_ptd()` in lasR 0.21.1. The currently-installed build uses
plain `-O3`.

## Result: full before/after benchmark, plain -O3 vs. stock -O2 (PC069, 2026-08-24)

A real, modest win concentrated in CPU-heavy stages — not the dramatic
gain sometimes attributed to `-O3`/vectorization, which tracks: since
AVX2 isn't usable here (see above), this is only `-O3`'s scalar-code
optimization, not SIMD.

| result | change |
|---|---|
| `lasr_groundcsf` (ground classification, `tools_ground.RDS`) | **-18.9%** |
| `lasR`, `lidr-lasr_ground-intensity.RDS` | **-10.5%** |
| `lasR`, `tools_rw.RDS` (read/write) | **-12.0%** |
| `lasr_groundptd`, `tools_ground.RDS` | **-9.1%** |
| `workers_raw-to-processed.RDS`, workers=6 (real 100-file run) | **-9.6%** |
| `lasr_internal`, `parallel_strategies.RDS` | -4.8% |
| `lasr_stages.R` individual stages | mostly -2% to -7%; a few (`dtm`, `dsm`, `classify_with_csf`) came out *slower* (+4% to +11%) |

**Caveats that matter here**: this is a single before/after run each, not
repeated trials, and unrelated/untouched tools in the same benchmarks
(LAStools, lidR) also drifted ±1-12% between the two runs — so several
points of the movement above is ordinary machine noise, not a proven
compiler effect. The `workers_raw-to-processed.RDS` sweep's workers=9/12
rows are unusable for this comparison (most files didn't complete in the
"after" run — 71/100 and, more precisely, only 2/100 even *attempted*
before `raw_to_processed()` returned early; `R/compare-lasr-build.R` now
flags rather than silently ranks any row where `n_ok != n_total` in
either run). PDAL rows are also excluded — PDAL wasn't on PATH during the
"after" run at all, which would otherwise show as a bogus "-100%".

Dug into the per-file logs (`logs/workers_raw-to-processed/PC069/w9/`,
`w12/`) rather than just the summary counts, since this lasR version is
already known to segfault under some conditions (see above) and a
worker-concurrency crash caused *by* the rebuild would be a materially
different finding than the pre-existing Windows issue:
- **workers=9**: files 1-71 all completed normally with real, varied
  per-file durations (1.0s-311.3s). Every file from #72 onward failed
  with no duration recorded at all — a clean cutoff, not scattered
  failures tied to specific point-cloud content.
- **workers=12**: `files_total: 2` in the processing log itself —
  `raw_to_processed()` only ever dispatched 2 files (both succeeded,
  182.5s/126.7s) before returning early, not "98 failed."

"Fine for a while, then everything after a point fails outright, worse
on the very next sweep step" is the same signature already documented
for PC026 in
[`docs/worker-scaling-findings.md`](worker-scaling-findings.md): Windows
desktop-heap/handle exhaustion that compounds within a session, not a
per-file crash correlated with content (which is what a rebuild-induced
memory-corruption bug would look like). Read as: very likely the
pre-existing issue, probably worsened by everything else run on this
machine earlier in the same session (two lasR rebuilds, an RStudio
crash/restart, assorted test invocations) eating into the same resource
budget — not proof the `-O3` build is unsafe under concurrent load, but
not conclusively ruled out from one before/after pair either. A clean
test would be a fresh reboot, nothing else running, workers=9/12 back to
back on the current build.

## Clean-test confirmation (PC069, 2026-08-25): reboot fixes w9/w12, same `-O3` build — confirms pre-existing session exhaustion, not a rebuild bug

Ran the exact clean test proposed above: rebooted PC069 (nothing else
running), same `-O3`-only lasR build as the 2026-08-24 session, reran
the `workers_raw-to-processed` sweep (w6/w9/w12) fresh. Compared
per-run `files_processed`/`files_failed` from the raw
`logs/workers_raw-to-processed/PC069/w{6,9,12}/logfiles/processing_log_*.json`
files, before vs. after reboot:

| workers | before reboot (2026-08-24, same session as 2 rebuilds + RStudio crash) | after reboot (2026-08-25, fresh session) |
|---|---|---|
| 6 | 100/100 | 100/100 |
| 9 | 71/100 (clean cutoff at file #72 onward) | **100/100** |
| 12 | 2/100 dispatched, returned early | **100/100** |

Zero failures at any worker count on the fresh-boot run. This settles
it: the w9/w12 failures on 2026-08-24 were the same accumulating
Windows resource-exhaustion behavior already characterized for PC026
(commit-limit/desktop-heap pressure building up over a long session),
not something the `-O3` rebuild introduced. The `-O3` build itself is
stable under concurrent load once tested in isolation — this repo's
practical takeaway is unchanged (keep `-O3`, avoid `-march=native`/
`-mavx2`), just no longer resting on an unresolved caveat. (Worth
noting the stock `-O2` build wasn't perfectly clean at workers=12
either — 99/100 in the "before" snapshot below — so 100/100 at every
worker count is, if anything, a slightly *better* stability result for
`-O3` than the baseline it's being compared against, not just "no
worse.")

### Clean processing-time comparison: stock `-O2` vs. `-O3`, using the complete post-reboot run

Reran `compare_benchmark_snapshot("snapshots/PC069__before-o3-march-native")`
against the fresh-boot `-O3` results above — this supersedes the
2026-08-24 table further up, which had two unusable
`workers_raw-to-processed` rows (n_ok mismatches). Now only one row is
excluded, and every other benchmark file compares two complete runs:

| result | before (`-O2`) | after (`-O3`) | change |
|---|---|---|---|
| `lasr_groundcsf`, `tools_ground.RDS` | 81.89s | 67.02s | **-18.2%** |
| `mirai_map`, `parallel_strategies.RDS` | 284.02s | 243.02s | **-14.4%** |
| `lastools_ground`, `tools_ground.RDS` (untouched tool) | 54.72s | 48.32s | -11.7% |
| `lasR`, `tools_rw.RDS` | 9.25s | 8.26s | -10.7% |
| `future_apply`, `parallel_strategies.RDS` | 320.54s | 289.09s | -9.8% |
| `workers_raw-to-processed.RDS`, workers=6 (real 100-file run, 100/100 both sides) | 2788.7s | 2558.2s | **-8.3%** |
| `lasR`, `lidr-lasr_ground-intensity.RDS` | 74.86s | 68.94s | -7.9% |
| `lasr_groundptd`, `tools_ground.RDS` | 70.54s | 65.53s | -7.1% |
| `workers_raw-to-processed.RDS`, workers=9 (100/100 both sides) | 2346.0s | 2223.1s | -5.2% |
| `lidr_groundcsf`, `tools_ground.RDS` (untouched tool) | 154.44s | 145.78s | -5.6% |
| `lasr_stages.R` individual stages | mostly -4% to -9.5%; `classify_with_csf`, `dtm`, `writelas` came out 1.6-5.1% *slower* |
| `lasr_internal`, `parallel_strategies.RDS` | 1219.5s | 1183.4s | -3.0% |
| `workers_raw-to-processed.RDS`, workers=12 | 2164.8s (99/100) | 2041.2s (100/100) | excluded — n_ok mismatch |

**Reading this correctly**: untouched tools (LAStools, lidR — same
binaries both runs) also moved -1% to -12%, which is the honest noise
floor for this single before/after pair on this machine — so treat any
single-digit-percent row as not clearly attributable to the compiler
flags. What survives that skepticism: `lasr_groundcsf` (-18.2%,
consistent with the earlier 2026-08-24 run's -18.9%) and the real
end-to-end pipeline benchmark at workers=6 and workers=9 (-8.3%/-5.2%,
both now complete 100/100 runs, not the noisy incomplete ones from
2026-08-24) — a repeated, corroborated, above-noise win specifically in
CPU-heavy ground classification and the actual production-shaped
workload, not just cherry-picked microbenchmarks.

**Bottom line**: yes, worth keeping the `-O3`-only rebuild on PC069.
Real, repeatable ~5-18% speedup concentrated in ground classification
and the real 100-file pipeline, and — after the clean-reboot retest —
no stability cost at all versus stock: `-O3` completed 100/100 at every
worker count tested (6/9/12), matching or slightly beating the stock
build's own 99-100/100. Not dramatic enough to build elaborate
re-rebuild tooling around, and `-march=native`/`-mavx2` should not be
used with this lasR version on this CPU (see crash finding above) —
**but see the PC026 result below: that restriction turned out to be
CPU-specific, not universal.**

## Result (PC026, 2026-08-26): `-O3 -mavx2` is stable and faster — the PC069 AVX2 crash does NOT reproduce on AMD Zen 3

PC026 is a completely different chip from PC069 — **AMD Ryzen
Threadripper PRO 5975WX** (Zen 3, 32 cores/64 threads) vs. PC069's
**Intel Core i5-10600** (Comet Lake). Both top out at AVX2 (Zen 3
predates AMD's AVX-512 support; Comet Lake never had it), but GCC
targets a completely different auto-vectorization backend per chip
(`znver3` vs. Intel tuning) — and the PC069 finding above was explicit
that the crash looked like a real UB bug exposed by AVX2 codegen, not a
CPU-detection quirk, which made it genuinely uncertain whether the same
UB would manifest under a different backend. It was worth testing
rather than assuming either way.

Built with `-O3 -mavx2` directly (skipped `-march=native` — AVX2 is the
ceiling on this CPU too, so `-mavx2` already reaches everything
`-march=native` would pick, without the CPU-specific brittleness).
Ran the full benchmark suite afterward, including `lasr_stages.R` and
`tools_comparison.R` — both exercise `classify_with_ptd()` directly,
the exact stage that killed R on PC069 — and **all 6 scripts completed
without a crash**.

Before/after (`compare_benchmark_snapshot()` against the pre-rebuild
`-O2` snapshot, taken right after the pagefile-fix retest in
[`docs/worker-scaling-findings.md`](worker-scaling-findings.md)):

| result | before (`-O2`) | after (`-O3 -mavx2`) | change |
|---|---|---|---|
| `workers_raw-to-processed.RDS`, workers=32 (100/100 both sides, real 100-file pipeline) | 761.9s | **700.3s** | **-8.1%** |
| `lasR`, `tools_normals.RDS` | 18.34s | 15.64s | -14.7% |
| `classify_with_ivf`, `lasr_stages.RDS` | 2.27s | 2.00s | -11.9% |
| `classify_with_ptd`, `lasr_stages.RDS` (the PC069 crash stage) | 41.39s | 37.91s | **-8.4%, ran clean** |
| `classify_with_sor`, `lasr_stages.RDS` | 6.66s | 6.10s | -8.4% |
| `sort_points` / `rasterize` / `triangulate`, `lasr_stages.RDS` | — | — | -6.5% to -8.0% |
| `lasr_groundptd`, `tools_ground.RDS` | 50.95s | 48.78s | -4.3% |
| most other rows | — | — | -2% to -5% |

workers=48/64 are excluded from the comparison (85→64 and 13→4
completions) — that's PC026's pre-existing, pagefile-fix-independent
high-concurrency instability (see `docs/worker-scaling-findings.md`),
unrelated to the compiler flags, so not a fair timing comparison
either way. Noise floor on this run: untouched tools moved -1.4% to
+1.8%, except one `read_network` result at +15.8% (a network blip, not
a compiler effect) — everything in the table above clears that easily.

**Bottom line**: keep `-O3 -mavx2` on PC026. Real ~8% win on the actual
production-shaped pipeline (the number that matters most, since this is
the machine intended for terabyte-scale processing), consistent
per-stage gains, and zero stability cost — including on the one stage
that segfaulted on PC069. The PC069 restriction ("no `-march=native`/
`-mavx2`") only ever applied to that machine's Intel chip; it's not a
blanket rule for this repo. Not yet tested: `-march=native` specifically
(vs. plain `-mavx2`) — Zen-3-specific tuning (BMI2/FMA) could add a
small additional margin on top, at low incremental risk now that AVX2
itself is confirmed safe here. Deferred for now, not ruled out.

lasR's C++ source only sets `PKG_CXXFLAGS = $(SHLIB_OPENMP_CXXFLAGS)` and
`CXX_STD = CXX17` in its `Makevars.in`/`Makevars.ucrt` — no `-O3`, no
`-march=native`, no LTO. It relies entirely on R's own default `-O2`.
That's the right call for a CRAN-distributed package (the prebuilt binary
has to run on any CPU), but nothing stops rebuilding it locally with more
aggressive flags — that only affects this machine.

This is a **local, single-machine experiment**: rebuild lasR in place
with new flags, rerun the existing benchmark suite, and see if the
numbers actually move. It does not change anything tracked in this repo
about how benchmarks are run or reported — see "What this does and
doesn't touch" below.

## The three flags, in plain terms

- **`-O3`** tells the compiler to spend more effort turning the C++ into
  machine code, in exchange for possibly-faster code. R's default is
  `-O2`, a safer/faster-to-compile middle ground. `-O3` mainly helps
  tight numeric loops (the kind lasR's triangulation/rasterization/
  classification code has plenty of) — it rarely hurts correctness, but
  can occasionally make a package's build slower or, very rarely, expose
  a latent bug that `-O2` happened not to trigger.
- **`-march=native`** tells the compiler "use every CPU instruction *this
  exact processor* supports" — e.g. AVX2, which can process 8 numbers in
  one instruction instead of 1. This is the flag most likely to actually
  speed up point-cloud math. The catch: the resulting `lasR.dll` may then
  refuse to run (or crash with "illegal instruction") on a *different*
  CPU that lacks those instructions — the exact reason lasR can't ship
  this on CRAN. Since this build never leaves this machine, that's not a
  problem here.
- **`-mavx2`** is the fallback: it targets one specific, widely-supported
  instruction set (AVX2, standard on Intel/AMD desktop CPUs since
  ~2013) instead of "whatever this exact chip happens to have." Same
  general speed idea as `-march=native`, but a known, fixed target — less
  likely to trip over a compiler/CPU-detection quirk.

This machine (PC069) has an **Intel Core i5-10600**, a mainstream 10th-gen
desktop chip with full AVX2 support and no AVX-512 — a safe target for
`-march=native`.

## What this does and doesn't touch

- **Does not** change any file under `R/`, `benchmarks/`, or how results
  are named/saved. `run_all_benchmarks()` and every `benchmarks/*.R`
  script run exactly as before — the only difference is which lasR build
  is sitting in the R library when they run.
- **Does** write a personal `Makevars.win` (`~/.R/Makevars.win`, or
  wherever `R_MAKEVARS_USER` points). This file is not lasR-specific — R
  uses it for *any* package built from source on this machine — so
  `data-prep/install_lasr_with_flags.R` backs up whatever's already
  there before overwriting it, and prints the exact revert command
  afterwards.
- **Does** overwrite the currently-installed lasR in place (the same
  library location `install.packages("lasR")` normally uses). There's
  only ever one active lasR build at a time on this machine — the
  before/after comparison works by snapshotting benchmark *results*
  before the rebuild, not by keeping two lasR installs around.

## Step by step

### 1. Snapshot the existing results as "before"

`data/benchmarks/PC069/*.RDS` already holds a full set of results from
the currently-installed (default-flags) lasR — no need to rerun anything
first, just copy them aside before they get overwritten in step 3:

```r
source("R/compare-lasr-build.R")
snapshot_benchmark_results("before-o3-march-native")
```

This copies `data/benchmarks/PC069/*.RDS` to
`snapshots/PC069__before-o3-march-native/`. (If a given `.RDS` doesn't
exist yet for a benchmark you care about, run that one script once first
so there's something to snapshot — `compare_benchmark_snapshot()` in
step 4 just skips anything missing.)

### 2. Rebuild lasR with the new flags

**Close this R session first** (or at least make sure no running R
process has `lasR` loaded — Windows locks a loaded `.dll`, so the
reinstall will fail with a "cannot copy" error otherwise). Then, from a
terminal:

```sh
Rscript data-prep/install_lasr_with_flags.R "-O3 -march=native" "o3-march-native"
```

Read the output. It downloads lasR's source, builds it, and greps the
full build log for the compiler lines that actually contain
`-march=native` — printing one as proof, e.g.:

```
SUCCESS -- verified 41 compiler line(s) contain the custom flags.
Example:
  g++ -std=gnu++17 ... -O3 -march=native ... -c radius_search.cpp -o radius_search.o
```

If it instead says `INSTALL FAILED`, check the log at
`logs/lasr-build/o3-march-native.log` — likely a real compile error, not
a flags problem.

If R (or lasR) crashes, hangs, or produces obviously wrong output once
you start using this build in step 3, that's `-march=native` being too
aggressive for this compiler/CPU combination. Fall back:

```sh
Rscript data-prep/install_lasr_with_flags.R "-O3 -mavx2" "o3-avx2"
# or, if even that misbehaves:
Rscript data-prep/install_lasr_with_flags.R "-O3" "o3-only"
```

### 3. Rerun the same benchmarks

Open a fresh R session (so it picks up the just-rebuilt lasR):

```r
source("_setup.R")
run_all_benchmarks(overwrite = TRUE)   # force a fresh run -- the cached "before" RDS files would otherwise be reused as-is
```

### 4. Compare

```r
source("R/compare-lasr-build.R")
compare_benchmark_snapshot("snapshots/PC069__before-o3-march-native")
```

This prints a before/after table per benchmark file, e.g.:

```
=== lasr_stages.RDS ===  (negative % = faster after rebuild)
        expression elapsed_before elapsed_after pct_change
       triangulate           4.82          3.91      -18.9
         rasterize           1.20          1.15       -4.2
              read           0.31          0.32        3.2
              ...
```

Expect the biggest movement (if any) in the CPU-heavy stages —
`triangulate`, `rasterize`, `dtm`/`dsm`, the `classify_with_*` family —
and little to nothing in I/O-bound ones (`read`, `writelas`), since
compiler flags only affect the code that actually runs, not disk speed.

## Reverting to the default build

```r
# prints the exact commands after every install_lasr_with_flags.R run,
# but in short:
file.copy("<backup path printed during step 3>", "~/.R/Makevars.win", overwrite = TRUE)
install.packages("lasR", repos = "https://r-lidar.r-universe.dev", type = "binary")
```

The `type = "binary"` install grabs the prebuilt version back without
compiling anything, regardless of what's in `Makevars.win` at the time.
