# benchmarklidar

Evidence base for ALS (airborne laser scanning) tooling and parallelization
decisions before processing **terabytes** of production point-cloud data.
Every script here measures wall-clock processing time under a specific,
controlled comparison, and every result is saved with the system/package
versions that produced it so numbers stay traceable and comparable over
time and across machines.

## What's benchmarked

- **Tool comparison** (`benchmarks/tools_comparison.R`) — lidR vs lasR vs
  PDAL vs LAStools for read+write, COPC conversion, normals, ground
  classification.
- **lasR internal pipeline stages** (`benchmarks/lasr_stages.R`) — read,
  write (LAS/LAZ/COPC), triangulate, rasterize, DTM/DSM, normalize, ground/
  noise classifiers, etc.
- **lasR read thread scaling** (`benchmarks/lasr_read-threads.R`) — read
  time of one LAZ file at 1, 2, 4, … threads, measuring lasR 0.22's
  parallel LAZ decoding under `concurrent_points()`.
- **lidR vs lasR, ground + intensity pipeline** (`benchmarks/lidr-lasr_ground-intensity.R`).
- **Local vs. network drive I/O** (`benchmarks/drives_local-vs-network.R`).
- **Parallelization strategies** (`benchmarks/parallel_strategies.R`) —
  lasR's own internal file-concurrency threading vs. `future.apply` vs.
  `mirai`.
- **`managelidar::raw_to_processed()` worker scaling**
  (`benchmarks/workers_raw-to-processed.R`) — the most direct evidence
  toward the terabyte-scale question: how throughput scales with `workers`
  on real hardware. See [`docs/worker-scaling-findings.md`](docs/worker-scaling-findings.md)
  for the investigation so far.

## Repo layout

```
benchmarklidar/
├── _setup.R                # bootstrap: source this first in any benchmarks/*.R script
├── R/                       # reusable helpers (harness, tool config, staging, reporting)
├── data-prep/                # one-off scripts to acquire sample data from network shares
├── benchmarks/               # the benchmark scripts themselves
├── report/                   # Quarto report rendering all saved results
├── docs/                     # deeper investigation write-ups + published report (GitHub Pages)
└── data/
    ├── pointclouds/          # sample ALS corpus (gitignored, ~4.5GB, regenerable)
    └── benchmarks/{nodename}/*.RDS   # saved results — tracked in git
```

## Requirements / setup

R packages: `lidR`, `RCSF` (lidR's CSF ground-classification algorithm),
`lasR`, `fs`, `jsonlite`, `benchmarkme`, `future`,
`future.apply`, `mirai`, `gt`, `knitr` (for the report); `managelidar`
only for the worker-scaling benchmark. `source("_setup.R")` installs any
of these that are missing automatically — `lidR` and friends from CRAN,
`lasR` from its r-universe repo (and updated there if older than
0.22.0, so all machines benchmark the same lasR), `managelidar` via
`remotes::install_github("nwfva-b4/managelidar")` — via
`check_environment()` in `R/check-environment.R`. External tools: PDAL
and LAStools, installed separately (PDAL via
`conda install -c conda-forge pdal`; LAStools from
[rapidlasso](https://rapidlasso.de/downloads/)) — `configure_lidar_tools()`
in `R/external-tools.R` puts both on `PATH`; edit the
`conda_path`/`lastools_path` arguments for your machine's install
locations.

**No `renv` lockfile, deliberately.** This project's entire purpose is
comparing how tool *versions* perform, possibly differently, across
different machines over time — a shared lockfile would work against that.
Instead, every saved result records the exact R/lidR/lasR/PDAL/LAStools
versions that produced it (`get_pkgversions()` in `R/bench-harness.R`),
which is the right-grained reproducibility mechanism for this use case.

## Sample data

`data/pointclouds/` holds the real ALS tiles used as benchmark input: a
fixed random sample of 100 tiles (seed 42, reproducible across machines)
from Lower Saxony's 2016 statewide ALS campaign
(`J:/lidar/als/ni/2016/landesbefliegung`, ~22,500 tiles total). Chosen
over a single forest-region acquisition because its smaller per-tile size
(~4.5GB total for 100 tiles vs. ~13GB for the previous 33-tile forest
corpus) makes a 100-file sample practical — large enough to properly
stress-test worker-queue scaling (see `docs/worker-scaling-findings.md`)
while staying a manageable total download. Regenerate it with `data-prep/fetch_sample_data.R` (needs access
to the `J:` network share — see "known limitations" below). `_setup.R`
automatically stages a local `tempdir()` copy of this corpus on every run
via `stage_sample_data()`, so most benchmarks measure processing time,
not network read latency (the drive-speed benchmark is the deliberate
exception).

## How to run a benchmark

Run everything on this machine with a single call:

```r
source("_setup.R")
run_all_benchmarks()                # skips any sub-benchmark whose result
                                     # already exists for this machine
run_all_benchmarks(overwrite = TRUE) # force a fresh run of everything
```

Or run one script at a time:

```r
source("_setup.R")
source("benchmarks/tools_comparison.R")  # or any other benchmarks/*.R script
```

`source("_setup.R")` runs a one-time preflight check (`R/check-environment.R`)
that installs any missing required R package and confirms every external
tool (PDAL, LAStools) is actually available, plus what's being
staged/configured — useful for catching a missing dependency before a
multi-hour run rather than partway through it. Every benchmark then reports progress as it goes: which
sub-benchmark is running, `[cached]` vs. `[running]`/`[ran]`, and
per-expression timing as each one finishes.

Results auto-save to `data/benchmarks/{nodename}/*.RDS`. Re-running is a
no-op for any sub-benchmark whose RDS already exists, unless `overwrite =
TRUE` (passed to `run_all_benchmarks()`, or directly to an individual
`run_bench()`/`run_sweep()` call) or the cached file is deleted. Worth
doing periodically for `benchmarks/drives_local-vs-network.R` in
particular, since network/drive speed drifts over time independently of
everything else (see PC166 vs. the other machines in the machine table
below).

## How to view results

Render the report:

```sh
quarto render report/benchmark-report.qmd
```

**Publish to GitHub Pages** (served from `docs/` on `main`, no CI): after
re-rendering, copy the output over the published copy and commit it —

```sh
cp report/benchmark-report.html docs/index.html
git add docs/index.html
git commit -m "Update published report"
git push
```

Live at <https://wiesehahn.github.io/benchmarklidar/> once GitHub Pages
is configured (Settings → Pages → Deploy from a branch → `main` /
`docs`).

Or explore interactively from the console:

```r
source("R/report-helpers.R")
results <- load_all_benchmarks()
results$named   # tool/stage comparisons
results$sweep   # parameter sweeps (e.g. worker scaling)
```

## Machine/hardware context

| nodename | CPU | cores | RAM | notes |
|---|---|---|---|---|
| pc069 | Intel Core i5-10600 | 12 | 32GB | dev machine |
| LB-3D2026 | (unrecorded) | 16 | 62GB | |
| PC026 | AMD Threadripper PRO 5975WX | 64 (32c/64t) | 256GB | **production target machine** |
| PC166 | (unrecorded) | 6 | (unrecorded) | slow network connection |

PC166's `drives_local-vs-network.RDS` is a real example of why network
infrastructure matters as much as tooling for terabyte-scale throughput:
its network read/write is measurably slower than the other machines'
(e.g. ~2.4x slower writes than local, vs. a much smaller gap elsewhere) —
a genuinely slower connection, not a one-off historical comparison.

## Compiler flags experiment

lasR ships with only R's default `-O2` (no `-O3`/`-march=native`/LTO),
since CRAN builds must stay portable across arbitrary CPUs. Nothing stops
rebuilding it locally with more aggressive flags on a single machine —
see [`docs/compiler-flags-benchmark.md`](docs/compiler-flags-benchmark.md)
for the full walkthrough (`data-prep/install_lasr_with_flags.R` to
rebuild with verified flags, `R/compare-lasr-build.R` for a local
before/after comparison). This is separate from the tracked
multi-machine results above — a single-machine, in-place rebuild
experiment, not a new comparison axis in the shared benchmark suite.

## Known limitations

- `data-prep/fetch_sample_data.R` and `benchmarks/drives_local-vs-network.R`
  hardcode network share paths (`J:`, `Y:`) specific to this
  organization's setup — only reproducible from a machine with the same
  mappings.
- Several benchmarks intentionally reduce a multi-file corpus down to one
  deterministically-chosen representative file (`pick_representative_file()`)
  so multi-tool comparisons stay apples-to-apples — see the comment at each
  call site for why.
- **Sample data must be spatially indexed** (`data-prep/fetch_sample_data.R`
  runs `lasR::write_lax()` after fetching). Without a `.lax` index, lasR
  treats a file collection as unindexed and auto-inserts its own
  `write_lax()` at the start of every pipeline — which, per lasR's own
  docs, "cannot be run in parallel". This silently penalizes any benchmark
  that hands a full multi-file collection to a single `lasR::exec()` call
  (only `benchmarks/parallel_strategies.R`'s `lasr_internal` does this) far
  more than strategies that process one file per worker process. Confirmed
  by testing: on the same 100-file corpus, `lasr_internal` went from
  1280.3s (unindexed) to 272.8s (indexed) — a ~4.7x difference that had
  nothing to do with the strategy itself. Also note: `write_lax()`'s
  default `overwrite = FALSE` ("skip if already indexed") false-positives
  on this corpus even with zero `.lax` files present — `overwrite = TRUE`
  is required to actually build the index.

## Reproducibility notes

Every `run_bench()`/`run_sweep()` result carries `systeminfo`, `fileinfo`
(or `filesetinfo`), and `pkgversions` attributes captured at the moment it
ran — `R/report-helpers.R::load_benchmark()` surfaces all of them.

## Related project

[`managelidar`](https://github.com/nwfva-b4/managelidar) is the production
R package this benchmarking informs — specifically its
`raw_to_processed()` pipeline function. The worker-scaling benchmark here
evaluates that function directly; see
[`docs/worker-scaling-findings.md`](docs/worker-scaling-findings.md) for
the full write-up.
