# `raw_to_processed()` parallelization: findings

> **2026-08-17 fix, superseded below:** `managelidar::map_las()` used to
> silently clamp any requested `workers` to half of logical cores, no
> matter what was asked for, so the original single-machine sweep result
> that used to be here was an artifact of that clamp, not genuine scaling
> behavior. It's been replaced below with a fresh sweep across all 4
> machines, run after the fix.

Investigation of how to best parallelize `managelidar::raw_to_processed()`
(converts raw ALS LAZ/LAS tiles into quality-controlled, standardized point
clouds: CRS fix, reclassification, noise/ground classification, intensity
normalization, spatial indexing, overview image, VPC metadata, JSON log).
It needs to run over **thousands of files**, so wall-clock throughput
matters a lot. Benchmark script: `benchmarks/workers_raw-to-processed.R`.

## Two parallelization axes that exist

1. **mirai (used today)** — `raw_to_processed(..., workers = N)` spawns `N`
   separate R processes (via `mirai::mirai_map()`, see `managelidar::map_las()`),
   each pulling the next file from a shared queue and running the *entire*
   per-file pipeline independently. Default heuristic (when `workers = NULL`):
   half of `parallel::detectCores(logical = TRUE)`, but *only* kicks in
   automatically when 20+ files are detected — otherwise runs sequentially.
   The "half of cores" choice is explicitly about leaving memory headroom
   too (every worker holds a full point cloud in memory), not just CPU
   contention.
2. **lasR's own internal OpenMP threading (deliberately unused)** — every
   `lasR::exec()` call inside `raw_to_processed_per_file()` is hardcoded to
   `with = list(progress = FALSE, ncores = 1)`, i.e. fully sequential C++
   execution. lasR supports richer strategies via `lasR::concurrent_points(n)`,
   `concurrent_files(n)`, `nested(n, n2)` (see `?lasR::multithreading`).
   **Architectural note:** the code calls `lasR::exec()` on an
   already-loaded, single in-memory point cloud, not on a batch of file
   paths — so `concurrent_files()` does not apply to this usage pattern at
   all. Only `concurrent_points()` (multithreads point-level operations
   *within* one already-loaded file) is relevant here.

## Settled: internal lasR threading is NOT worth adding

Tested on a 12-core/32GB dev machine (Windows) against real ALS tiles (the
package's bundled toy sample data is too small/sparse for meaningful
timing or even reliable classification).

**Step 1 — where does time actually go?** Profiled a single 148MB/33.7M-point
file (`Rprof`, `workers=1`). ~96% of measured time was inside
`lasR::exec()`/`lasR::read_cloud()` (lasR's C++ code); R-level overhead
(GDAL raster stats/translate/webp conversion, VPC/JSON writing) was only a
few seconds out of ~89s measured. This means lasR-level threading *in
principle* targets the actual dominant cost — worth testing seriously.

**Step 2 — grid search, 3-4 real files (~4MB-880MB), varying `workers` and
lasR `ncores`:**

| config | seconds | notes |
|---|---|---|
| workers=1, ncores=1 (sequential baseline) | 298.7 | |
| workers=1, ncores=11 (all lasR threading, no mirai) | 261.1 | only 1.14x — weak |
| workers=3, ncores=1 (mirai only, one worker per file) | 161.7 | 1.85x — strong |
| workers=3, ncores=2 (hybrid, 6 cores total) | 149.0 | |
| workers=3, ncores=4 (hybrid, 12 cores total) | 148.8 | **identical to ncores=2** — saturates fast |

**Step 3 — decisive test: fixed total core budget (12), threading vs. more
workers**, on the full 8-file/1.9GB set:

| config (12 cores total either way) | seconds |
|---|---|
| workers=6, ncores=1 (today's literal default heuristic) | 372.6 |
| workers=6, ncores=2 (hybrid) | 364.8 |
| **workers=12, ncores=1 (all cores as file-concurrency, zero threading)** | **359.5 — fastest** |

**Conclusion:** at a fixed core budget, spending cores on *more concurrent
files* beats spending them on *per-file internal threading*. Not all lasR
pipeline stages are internally parallelizable, so a core reserved for
threading is wasted more often than a core given to an independent
additional file-worker. A tentative `ncores = concurrent_points(2)` default
was implemented, benchmarked, and then reverted. **Do not re-attempt an
internal-threading default without new contradicting evidence.**

> **2026-11-27:** this conclusion was re-checked with lasR 0.22's parallel LAZ
> decoding and still holds. See
> [Re-check with lasR 0.22](#re-check-with-lasr-022-pc069-2026-11-27).

## Full-queue sweep, all 4 machines (post-fix)

`benchmarks/workers_raw-to-processed.R` run against the full 100-tile
sample corpus, sweeping `workers` at 50%/75%/100% of each machine's own
logical core count. Full numbers and per-machine caveats are in the
rendered report (`report/benchmark-report.qmd`'s Worker-Count Scaling
section); summary:

| machine | cores | 50% | 75% | 100% |
|---|---|---|---|---|
| LB-3D2026 | 16 | 15.2 s/file | 15.3 s/file | **12.7 s/file** |
| pc069 | 12 | 27.9 s/file | 23.5 s/file | **21.6 s/file** |
| PC166 | 6 | 51.4 s/file | 40.8 s/file | **34.3 s/file** |
| PC026 | 64 | 7.8 s/file (96/100 files) | 2.9 s/file (**only 13/100 files**) | 3.6 s/file (**only 16/100 files**) |

**On the three machines that completed all 100 files at every worker
count**, using 100% of cores is consistently faster than 50-75% — a
genuine, now-trustworthy improvement (12-33% faster at 100% vs. 50%).
`workers=NULL`'s default heuristic (half of cores) is measurably
conservative on all three.

**PC026 is the open question.** ~~It only completed all 100 files at 50%
of cores~~ — **correction below: 50% isn't reliable either**, just less
bad. At 75% and 100% most files failed outright (13/100 and 16/100
completed). Its fast per-file times there are an artifact of that
failure — most of the corpus never finished — not a real speed
advantage, and should not be read as "PC026 is fastest." This looks like
a stability or resource-contention issue specific to very high
concurrency (48-64 concurrent R worker processes) on that machine, not
a RAM problem (256GB is ample headroom for this workload).

**2026-08-20 reproducibility check:** re-ran the same sweep on PC026 a
second time to rule out a one-off fluke:

| workers (% cores) | run 1 | run 2 |
|---|---|---|
| 32 (50%) | 90/100, 740s | 91/100, 745s |
| 48 (75%) | 20/100, 309s | 12/100, 292s |
| 64 (100%) | 28/100, 879s | 25/100, 367s |

Confirmed reproducible, not noise — 75%/100% reliably tank completion on
both runs. Also notable: even 50% no longer reliably completes all 100
files (90-91/100 now vs. 96/100 in the original run above), so "50% is
safe on PC026" should be treated as provisional, not settled. Wall-clock
at 100% varied a lot between runs (879s vs. 367s) for a similar
completion count, consistent with contention/retries rather than a clean
fast failure.

**2026-08-20 RAM/other-users check — both ruled out (before-run state, at
least).** Added `get_resource_snapshot()` (free RAM, CPU load, other
logged-in sessions) to `sweep_workers()`, recorded before each worker
count. Third PC026 run:

| workers (% cores) | seconds | n_ok/100 | free RAM before | free RAM after | CPU load before | other sessions |
|---|---|---|---|---|---|---|
| 32 (50%) | 746 | 87 | 236.4 GB | 237.4 GB | 3% | 1 |
| 48 (75%) | 320 | 26 | 237.4 GB | 237.4 GB | 1% | 1 |
| 64 (100%) | 337 | 26 | 237.3 GB | 237.4 GB | 3% | 1 |

Free RAM stays flat at ~237/256 GB across all three — the corpus is only
~4.5GB/100 files, nowhere near enough to pressure that much headroom even
at 64 concurrent workers. CPU load and other-session count were also low
and *identical* whether the run mostly succeeded (32) or mostly failed
(48, 64) — a second session was present throughout, including the
successful run, so it doesn't track with the failures either. Neither
"the machine doesn't have enough RAM" nor "someone else was using it"
hypothesis is supported by the before-run state. (Caveat: this only
snapshots state *before* each run starts, not during — a spike caused by
mirai spawning many R processes at once wouldn't show up here.)

The diagnostic trail took two fixes to actually survive long enough to
read. `sweep_workers()` in `benchmarks/workers_raw-to-processed.R` had
two bugs that destroyed its own evidence: (1) `log_dir` pointed at the
same directory deleted via `on.exit(unlink(...))` right after each call,
and (2) the whole call was wrapped in `suppressWarnings()`. Fixed
2026-08-17→2026-08-20 in two passes — first moved `log_dir` out of
`out_dir`, then discovered even that wasn't enough: pointing it at
`tempdir()` still loses everything the moment the R session closes,
since R deletes its entire per-session temp directory on exit. `log_dir`
now lives at `logs/workers_raw-to-processed/{nodename}/w{workers}/`
(project-relative, gitignored, immune to both bugs).

**2026-08-20, settled: Windows commit-limit (RAM + pagefile) exhaustion,
not physical RAM.** A user caught the w48 log before the R session
closed. Two failure signatures, 74/100 files, dominate:

```
"in 'reader_las' while processing the point cloud: Memory reallocation failed: Insufficient memory"

"kann shared object '.../rlas/libs/x64/rlas.dll' nicht laden:
  LoadLibrary failure: Die Auslagerungsdatei ist zu klein, um diesen Vorgang durchzuführen."
```

The second one translates to **"the paging file is too small for this
operation"** — Windows naming the pagefile as the failure point
directly. A third, seemingly unrelated failure mode also showed up only
at high worker counts — `raw_to_processed()`'s per-file boundary lookup
(`region = NULL` triggers a `download.file()` call) failing with
`"Internet-Routinen können nicht geladen werden"` (WinINet failed to
initialize) — which fits the same explanation: initializing a networking
DLL is another way to hit a commit-limit wall, not evidence of an actual
network outage (it never happened at 32 workers).

This resolves why `free_ram_gb` looked fine (~237/256GB free) while
files were failing: physical RAM headroom and the *commit limit* are
different ceilings. The commit limit is `RAM + pagefile size`, and
Windows enforces it against the sum of all processes' reserved/committed
virtual memory — even memory that's reserved but never actually touched
counts against it. Spawning 48-64 separate R processes at once, each
loading its own R runtime + lasR/rlas DLLs + point-cloud buffers, can
rack up enough aggregate commit charge to hit a small pagefile's ceiling
long before physical RAM runs low — plausible on a machine with 256GB of
RAM, where Windows often sizes the pagefile conservatively small on the
assumption it won't be needed.

`get_resource_snapshot()` now also records `free_commit_gb`
(`Win32_OperatingSystem.FreeVirtualMemory`, WMI's name for remaining
commit headroom) alongside `free_ram_gb`, so the next PC026 run confirms
this numerically — expect `free_commit_gb_before` to be much lower than
`free_ram_gb_before`, and to shrink further at 48/64 workers.

**2026-08-20, correction: 50% of cores (32 workers) isn't reliable
either.** The user shared the w32 log too: 13/100 failed, same
signatures (`std::bad_alloc`, `"Memory reallocation failed: Insufficient
memory"`). Across the three independent PC026 runs so far, 50% has
completed 87, 90-91, and 96 out of 100 — never a clean 100. Also notable:
the *specific* files that fail aren't fixed (e.g. one file failed in the
50%-worker run here but succeeded in an earlier 75%-worker run) — it's
which files happen to land concurrently on workers at any given moment,
spiking peak commit demand when several large tiles get processed at
once by chance, not a per-file defect. So there's no worker count on
PC026 in this sweep design that's been observed to guarantee 100/100;
higher worker counts just make the failure much more frequent.

Two ways to actually fix this, evaluated 2026-08-20:
1. **Grow PC026's pagefile** — the direct fix, but the user doesn't have
   admin rights on PC026, so this needs escalating to whoever does,
   armed with the diagnostic evidence above (the literal "Auslagerungsdatei
   ist zu klein" error plus `Win32_PageFileUsage`/`Win32_OperatingSystem`
   readings, all queryable without admin rights).
2. **Retry failed files at low/no concurrency** — decided to be
   `managelidar`'s responsibility, not this repo's. This repo stays
   diagnostic-only (measuring and explaining the failure), not a place to
   build production reliability behavior; that belongs in
   `raw_to_processed()`/`map_las()` itself.

**2026-08-20, pagefile confirmed small — idle-state check.** User ran
the read-only queries above directly on PC026:

| metric | value |
|---|---|
| RAM (total / free) | 255.8 GB / 236.9 GB |
| Pagefile (`AllocatedBaseSize`) | 29.8 GB, `AutomaticManagedPagefile: True` |
| Commit limit (`TotalVirtualMemorySize`) | 285.6 GB (= RAM + pagefile, checks out) |
| Free commit (`FreeVirtualMemory`) | 255.4 GB (idle) |
| Free disk on C: | ~396 GB |

Pagefile is **11.7% of RAM** — confirms the "Windows sizes the pagefile
conservatively small on huge-RAM machines" theory with real numbers,
not just inference. Disk space isn't the constraint (396GB free); even
with `AutomaticManagedPagefile: True`, Windows evidently isn't growing
it generously for 256GB of RAM on its own. Pagefile `CurrentUsage`/
`PeakUsage` both read 0 — this snapshot was taken at idle (machine
appears to have been idle or rebooted since the last failing run), so
it doesn't yet show commit headroom collapsing *during* a failing run.
That's exactly what `free_commit_gb_before`/`_after` in the sweep
results are for — next actionable step is one more sweep run to get
that live reading and close out the "settled" status with direct
during-run evidence, not just idle-state inference.

**2026-08-21, correction: the commit-limit theory doesn't hold up —
desktop heap exhaustion fits the evidence much better.** A fourth PC026
run came back *worse* than every previous one — 64 workers completed
only 1/100 (down from 26/100), 48 workers only 6/100 (down from 26/100),
32 workers 70/100 (down from 87-96/100) — and this time
`free_commit_gb_before`/`_after` were captured live: 256.37GB →
256.39GB at 64 workers, barely moving, *while 99 of 100 files failed*.
If system-wide commit exhaustion were the actual cause, that number
should have collapsed during the run; it didn't. Several failures also
now happen at the very first step of a worker's life — loading
`lasR.dll`/`rlas.dll` for the first time in a brand-new R process —
before any point-cloud data is even touched. And the failure rate
getting *worse* run over run in the same session points at something
accumulating/fragmenting over time, not a fixed ceiling being hit the
same way each time.

None of that fits "pagefile too small." It fits a different, better-
known Windows problem: **desktop heap exhaustion**. Desktop heap is a
tiny, separate quota (KB-scale) allocated per window station/desktop,
completely decoupled from RAM/pagefile — and Windows frequently reports
desktop-heap exhaustion using the *same generic* "Die Auslagerungsdatei
ist zu klein" message when a process fails to load a DLL, which is
misleading (this is a documented, known-confusing Windows behavior, not
speculation). It's a classic failure mode specifically when spawning
many child processes rapidly — exactly what `mirai` does, launching
32-64 separate R.exe processes — and heap fragmentation from repeated
spawn/exit cycles within one session would explain the run-over-run
degradation.

Checked PC026's desktop heap config (read-only registry query, no admin
needed):

```
SharedSection=1024,20480,768
```

These are Windows' stock defaults (identical to an unrelated test
machine) — nobody has ever tuned this on PC026. That means whatever
window station mirai's worker processes land on has either a 20MB
(interactive) or a mere 768KB (non-interactive) heap shared across all
processes on it. Split across 32-64 R processes each loading GDAL/PROJ/
sf/lasR/rlas natively, that's a very plausible bottleneck.

**2026-08-21, decisive test run: `workers = 1` completes 100/100, zero
failures.** Ran the full 100-file corpus fully sequentially (outside the
regular sweep — `sweep_workers(1, in_laz)` called directly, logged to
`logs/workers_raw-to-processed/PC026/w1/`). Result: `files_processed:
100, files_failed: 0` — every single file succeeded, no
`std::bad_alloc`, no DLL-load errors, nothing. Took ~3 hours
(10786s total, mean 107.8s/file, range 0.7-196s).

This settles the "is it concurrency" question completely: the exact
same corpus that failed 74-99% of the time at 48-64 workers, and even
4-13% of the time at 32 workers, fails **0%** of the time with zero
concurrency. It's not a corrupt file, not a corpus problem, not a bug
triggered by specific inputs — it is purely a function of how many R
worker processes run at once. It doesn't by itself distinguish
commit-limit vs. desktop-heap (both predict "no concurrency → no
failure"), but combined with the earlier evidence — `free_commit_gb`
barely moving while 99% of files failed, failures happening at DLL-load
time, and `SharedSection` sitting at untouched stock defaults — desktop
heap remains the better-fitting explanation of the two.

It also retroactively confirms something flagged back in the original
full-queue sweep: PC026's "fast" per-file times at 75%/100% workers
were never real throughput — they were an artifact of most files never
finishing. True sequential throughput is ~108s/file; a production
pipeline needs *some* concurrency to be worth running on a 64-core
machine at all, which is exactly why "just run sequentially" isn't a
real fix, only a diagnostic control.

**2026-08-21, decisive: live monitoring during an actual run confirms
commit-limit exhaustion directly — the desktop-heap detour above was
built on the same measurement blind spot flagged next, and turned out
to be wrong.** The `free_ram_gb`/`free_commit_gb_before`/`_after`
snapshots used throughout this investigation are taken right before a
worker count starts and right after `raw_to_processed()` *returns* —
but that call is synchronous, so by the time it returns every worker
process has already exited, releasing whatever it held. The snapshot
can only ever see idle-adjacent bookend values, never the actual trough
during concurrent processing — a gap that was pointed out directly
(credit: user) rather than found by the investigation itself.

Fix: `diagnostics/live_resource_monitor.ps1`, a standalone poller run
in a separate window throughout a sweep, logging RAM/commit/pagefile/
CPU/network/disk/R-process handle+memory every 5s
(`logs/live-monitor/{nodename}/`). First real run, correlated against
`r_process_count`:

| time | r_process_count | free_ram_gb | free_commit_gb |
|---|---|---|---|
| idle, before sweep | 0 | ~237 | ~254-264 |
| 32 workers start | 32 | 230 → 223 | 119.66 → **0.88** (within 7s) |
| 32-worker phase (whole 8 min) | 32 | 175-225 | **0.01-10** throughout |
| between phases | 0 | 237 | 275.75 (fully recovered) |
| 48 workers start | 48 | 227 | **0.03** |
| 48-worker phase | 47-48 | 225-227 | **0.03-0.14** throughout |
| between phases | 0 | 237 | 275.77 (fully recovered) |
| 64 workers start | 64 | 225 | 4.05 → 0.06 → **0.01** |

Free RAM never drops much (worst point ~170GB of 256GB free — stays
genuinely healthy). Free **commit** collapses to near-zero within
seconds of any worker phase starting, stays there for the entire phase,
and fully recovers between phases every time. This is a direct,
during-run observation, not an inference — it settles the commit-limit
question the earlier before/after data structurally couldn't answer.

Extra corroborating evidence from the same run: at the exact moment
commit hit 0.88GB (13:01:07), `Get-CimInstance` itself failed —
`"Für diesen Vorgang sind nicht genügend Speicherressourcen verfügbar"`
(`ERROR_OUTOFMEMORY`) followed by the WMI provider reporting
`WBEM_E_SHUTTING_DOWN`. Windows' own core WMI service couldn't get
memory either, at the same instant — this is a genuine system-wide
commit crisis, not something isolated to R worker processes. CPU load
also stayed surprisingly low throughout every worker phase (mostly
single digits to twenties, on 64 cores with 32-64 processes
"running") — consistent with processes stalling on failed
memory-commit attempts rather than doing actual computation.

**Correction to the practical implication above:** growing PC026's
pagefile is very likely the right fix after all. Desktop heap isn't
ruled out as a *contributing* factor, but it's no longer the leading
explanation — commit exhaustion is now directly observed, not inferred
from a proxy. The `SharedSection` finding stays as a secondary thing
worth checking, but the primary ask to IT should be the pagefile.

**2026-08-21, independent confirmation: Windows' own Resource Exhaustion
Detector logged the identical condition, unprompted.** Checked
`Microsoft-Windows-Resource-Exhaustion-Detector/Operational` (a built-in
Windows diagnostic, not anything from this repo) for the same run —
`diagnostics/check_event_log.ps1`. Found 18 Event ID 1003 warnings, all
reading (German original): *"Die Windows-Ressourcenauslastungserkennung
hat eine Benachrichtigung mit der Information empfangen, dass der
virtuelle Speicher des Computers unzureichend ist"* — "Windows Resource
Exhaustion Detection received a notification that the computer's
**virtual memory** is insufficient." Note it names virtual memory
(commit), not physical RAM — matching the finding precisely, not just a
generic low-memory complaint. Timestamps land exactly inside the three
failing phases and nowhere else:

- 13:03:25–13:05:26 → during the 32-worker phase
- 13:10:54–13:11:44 → during the 48-worker phase
- 13:15:09–13:15:48 → during the 64-worker phase

Zero warnings during idle periods, corpus staging, or the sequential
control run. This is Windows' own dedicated resource-exhaustion
subsystem independently corroborating the live-monitoring data, not a
second interpretation of the same numbers — different data source
entirely, same conclusion. Between the live commit-collapse
correlation, the WMI failure at the exact crash moment, and this,
commit-limit exhaustion is about as confirmed as it can get without
literally being IT staff with server-side tooling. The pagefile
recommendation can go to IT with confidence.

**2026-08-24/25, pagefile grown on PC026: workers=32 now reliably
100/100; 48/64 improved but still unreliable and noisy.** IT grew
PC026's pagefile per the recommendation above (`free_commit_gb` at idle
went from ~254-264GB pre-fix to ~364-366GB after). Two full sweeps run
since:

| workers | best pre-fix result | 2026-08-24 (post-fix) | 2026-08-25 (post-fix) |
|---|---|---|---|
| 32 (50%) | 87-96/100, never a clean 100 | **100/100** | **100/100** |
| 48 (75%) | 6-26/100 | 59/100 | 85/100 |
| 64 (100%) | 1-28/100 | 50/100 | 13/100 |

workers=32 is now confirmed reliable across two independent post-fix
runs — the first worker count on PC026 ever to hit 100/100 more than
once. 48 and 64 clearly improved on average but stayed noisy in the
same way documented above (compare 48 going 59→85 while 64 went
50→**13** in the very next sweep, same session) — the pagefile was a
real, large contributing factor, but it doesn't fully eliminate
high-concurrency instability on this machine. **Practical takeaway:
use workers=32 on PC026** — it's the only worker count validated
reliable both before and after the fix; 48/64 remain a gamble.

**2026-08-25, unrelated bug found and fixed: `sweep_workers()`'s fixed
`log_dir` accumulated stale logs across sessions, breaking
`raw_to_processed()` outright.** Between the runs above, a sweep
started erroring instantly (~5s, before any file was dispatched) with
`"Anzahl der Spalten der Argumente unterschiedlich"` ("numbers of
columns of arguments do not match") from a bare `rbind()`. Ruled out
resource exhaustion first — reproduced identically on a fresh reboot
with 245GB free RAM / 366GB free commit, i.e. plenty of headroom — and
ruled out a bad input file — `workers=1` against a fresh, empty
`log_dir` completed 100/100 with zero failures. A full traceback
(`options(error = traceback)`) then pinned it exactly:

```
9: do.call(rbind, entries)
8: read_log_entries(dir_logfiles)
7: raw_to_processed(files, out_dir = out_dir, log_dir = log_dir, ...)
```

`raw_to_processed()` reads *every* `processing_log_*.json` already
sitting in `log_dir` and `rbind`s them together internally — but
`sweep_workers()` pointed `log_dir` at the same bare `w{workers}/` path
on every run, going back to 2026-08-20. Old logs from different
sessions (and possibly different `managelidar`/logging-format versions)
piled up there, and once their entry schemas drifted apart, the
internal `rbind` broke — before a single file that session was even
touched. This is a bug in this repo's benchmark script, not in
`managelidar` or PC026 itself.

Fix: `benchmarks/workers_raw-to-processed.R`'s `sweep_workers()` now
timestamps `log_dir` per run (`w{workers}/{YYYYMMDD_HHMMSS}/`), so a
fresh directory is used every time. The old accumulated logs were moved
to `logs/workers_raw-to-processed/PC026/archive_pre-2026-08-25/` rather
than deleted (their timestamps are cited earlier in this document). The
2026-08-25 sweep in the table above is the first one run against the
fixed script.

## Re-check with lasR 0.22, PC069, 2026-11-27

lasR 0.22 decodes LAZ in parallel under `concurrent_points(n)`, about 3.5×
faster than 0.21, but `raw_to_processed()` runs lasR with `ncores = 1`, so
it only benefits when given more threads. Profiling one file, the
whole `raw_to_processed()` pipeline at 4 threads took about 85 s, against about
110 s at 1 thread. That raised the question of whether fewer workers with more
threads each could now beat one thread per worker.

**Script:** `diagnostics/workers-threads_raw-to-processed.R` (one-off, not in
`run_all_benchmarks()`; results in `logs/`, not tracked). managelidar has no
threads argument, so in the `wW_tT` configs the script starts its own W mirai
workers. Each worker sets `lasR::set_exec_options(ncores = concurrent_points(T))`
(the global option overrides the `ncores = 1` passed to `exec()`) and then calls
`raw_to_processed(file, workers = 1)`. The `native_wW` configs call
`raw_to_processed(files, workers = W)` exactly as in production.

**Setup:** 100 files (4.49 GB), lasR 0.22.0 (`333b014`), managelidar 0.1.8.
Each run started with 16–21 GB of RAM free.

| config | workers × threads | seconds | files OK | files/hour |
|---|---|---:|---:|---:|
| **native_w12** | 12 × 1 | **2042** | 96/100 | **169** |
| w6_t2 | 6 × 2 | 2536 | 100/100 | 142 |
| w6_t1 | 6 × 1 | 2646 | 100/100 | 136 |
| native_w6 | 6 × 1 | 2680 | 100/100 | 134 |
| w4_t3 | 4 × 3 | 3027 | 100/100 | 119 |
| w3_t4 | 3 × 4 | 3526 | 100/100 | 102 |
| w12_t1 | 12 × 1 | (296) | 13/100 | crashed |
| *native_w12, lasR 0.21.1 (earlier sweep)* | 12 × 1 | *2165* | *99/100* | *165* |

native_w12 was run separately (`logs/workers-threads_raw-to-processed/PC069/native_w12/`),
so it isn't in the RDS. The script now includes a native config at max workers.

**Findings:**

1. **The 2026-08 conclusion still holds: more workers beat more threads per
   worker.** At the same 12-thread budget, 12×1 is about 20% faster than the
   best mix (6×2), and throughput drops steadily as threads replace workers
   (6×2 > 4×3 > 3×4). Parallel decoding saves only about 3 s per file because
   the rest of the pipeline barely scales with threads.
2. **Threads help only where workers are capped.** At 6 workers, 2 threads
   instead of 1 gives about 4% (2536 s vs 2646 s). That's worth having on a
   machine where RAM, not cores, limits the worker count (PC026 at 32 workers
   on 64 cores). It isn't worth it where workers can use all cores.
3. **Memory is the real limit at full worker count.** At 12 workers, 4 of 100
   files failed with `std::bad_alloc` in `classify_with_ptd()`. These are the
   largest tiles meeting at the same time, and the run continued. The 0.21.1
   run lost 1 file under the same conditions, which is within the variation
   in which large tiles happen to overlap.
4. **The harness is unreliable near the memory limit.** w12_t1 (the same
   12 × 1 as native_w12) lost all workers after 1–2 files each. managelidar's
   own `map_las()` survives the same OOM errors. Use the harness only for
   configs with clear memory headroom, and trust native runs at the limit.
5. **Harness and native agree when there's headroom:** w6_t1 2646 s vs
   native_w6 2680 s (1%).

**Recommendation for thousands of files:**

- Run `raw_to_processed(files, workers = <all logical cores>)` as a first
  pass. This gives the highest throughput, at the cost of a few percent of
  files failing with OOM.
- Run the same call again on the same `out_dir`/`log_dir` with
  `workers = <half of cores>`. `raw_to_processed()` skips files already in its
  logs, so this pass retries only the failures, at lower memory pressure.
- Where RAM caps the worker count below the core count, giving each worker 2
  lasR threads (via the global `set_exec_options()` in each worker, as the
  script does) is worth about 5%. This needs a threads option in managelidar
  to use in production.

## PC026 after re-image: pagefile fix lost, 2026-11-30

PC026 was re-imaged in November 2026, which reinstalled R (4.6.1, empty
library), removed conda/PDAL and LAStools, and reset the pagefile to
Windows-managed (`AutomaticManagedPagefile: True`, 38 GB allocated). Free
commit at idle fell back to about 266–268 GB, from about 348–366 GB after
IT's 2026-08 fix, so roughly the pre-fix level.

Full sweep with lasR 0.22.0 (`333b014`), managelidar 0.1.8:

| workers | 2026-10 (pagefile fixed, lasR 0.21) | 2026-11-30 (re-imaged, lasR 0.22) |
|---|---|---|
| 32 (50%) | 100/100, 668 s | **91/100**, 755 s |
| 48 (75%) | 73/100, 488 s | **0/100**, 71 s |
| 64 (100%) | 23/100, 286 s | 31/100, 883 s |

Failures from the per-file logs and console:

- **32 workers:** 3 × `Memory reallocation failed: Insufficient memory` in
  `reader_las`, 2 × `std::bad_alloc`.
- **48 workers:** every worker died at about 1% with `OpenBLAS error: Memory
  allocation still failed after 10 retries`. OpenBLAS isn't R's BLAS (R's
  `Rblas.dll` is stock); it's linked into the GDAL-based packages (lasR,
  rlas, sf, terra) and only surfaces when an allocation fails.
- **64 workers:** 9 × `Die Auslagerungsdatei ist zu klein` (pagefile too
  small), plus DLL load failures for `lasR.dll`/`rlas.dll` and
  `bad_alloc`. 2 files failed on region auto-detection (federal-state
  boundary download), which is a network issue, not memory.

**Conclusion:** the same commit-limit exhaustion as before the 2026-08 fix.
The workers=32 run that was reliably 100/100 now loses 9 files. The
pagefile needs to be enlarged again (same request to IT as in 2026-08)
before PC026's worker sweep is comparable with earlier runs; re-run
`benchmarks/workers_raw-to-processed.R` with `overwrite = TRUE` after.
Logs: `logs/workers_raw-to-processed/PC026/w{32,48,64}/20261130_*`.

> **2026-12-07:** the pagefile has been enlarged and the sweep re-run, see
> the next section.

## PC026 with pagefile enlarged again, 2026-12-07

The pagefile is fixed-size again (`AutomaticManagedPagefile: False`,
`C:\pagefile.sys` 128 GB allocated, 256 GB maximum; a `D:\pagefile.sys`
setting of 256–512 GB exists but no file is allocated there). Commit limit
is 384 GB, and free commit at idle is 353–355 GB, the same level as after
the 2026-08 fix. The machine was last booted 2026-12-03.

Full suite re-run with `run_all_benchmarks(overwrite = TRUE)`: lasR 0.22.0
(`333b014`), managelidar 0.1.8, R 4.6.1, no other sessions, 1–3% CPU load
before each run.

| workers | 2026-08-26 (pagefile fixed, lasR 0.21) | 2026-10-19 (pagefile fixed, lasR 0.21) | 2026-11-30 (re-imaged, pagefile reset, lasR 0.22) | 2026-12-07 (pagefile fixed, lasR 0.22) |
|---|---|---|---|---|
| 32 (50%) | 100/100, 762 s | 100/100, 668 s | 91/100, 755 s | **99/100, 721 s** |
| 48 (75%) | 85/100, 576 s | 73/100, 488 s | 0/100, 71 s | **29/100, 325 s** |
| 64 (100%) | 13/100, 258 s | 23/100, 286 s | 31/100, 883 s | **8/100, 325 s** |
| free commit before | 364–367 GB | 348–350 GB | 266–268 GB | 353–355 GB |

Failures from the per-file logs:

- **32 workers:** 1 × `std::bad_alloc`.
- **48 workers:** 46 × `Memory reallocation failed: Insufficient memory`
  (45 in `reader_las`, 1 in `add_attribute`), 14 × `std::bad_alloc`, and
  7 × region auto-detection (federal-state boundary download failed).
- **64 workers:** 49 × `Memory reallocation failed` in `reader_las`,
  18 × `std::bad_alloc`, 8 × DLL load failures for `rlas.dll`/`lasR.dll`
  with `Die Auslagerungsdatei ist zu klein`, and 4 × region
  auto-detection. The console also showed `OpenBLAS error: Memory
  allocation still failed after 10 retries` and `Mingw-w64 runtime
  failure: VirtualProtect failed with code 0x5af` (0x5AF is Windows error
  1455, the paging file is too small).

**Findings:**

1. **The pagefile fix restores workers=32:** 99/100 against 91/100 a week
   earlier with the same software. It isn't the clean 100/100 of the two
   lasR 0.21 runs; one file still fails with `std::bad_alloc`. A single
   run can't tell whether that is lasR 0.22 or the variation in which
   large tiles overlap.
2. **48 and 64 workers are worse than in October despite the same commit
   headroom:** 29/100 and 8/100 against 73/100 and 23/100. Every memory
   failure is still a commit-limit failure (error 1455), so 384 GB of
   commit is not enough for 48 or more workers. The software changed
   between the two runs (lasR 0.21 → 0.22, R reinstalled as 4.6.1, new
   package library); this run doesn't separate those.
3. **The 48 and 64 timings are not usable.** Both ended after 325.46 s and
   325.49 s. Two runs that differ by 21 completed files finishing within
   0.03 s of each other points to a timeout, not processing time. Where
   that timeout comes from was not investigated.
4. **Region auto-detection fails under memory pressure too:** 11 files
   across the 48 and 64 runs, none at 32. The boundary download is the
   only step of the sweep that needs the network during processing.

**Network:** the sweep reads its input from a local `tempdir()` copy and
writes its output to a local temp directory, so the connection to `Y:`
only carries the per-file JSON logs. PC026's drive benchmark
(`drives_local-vs-network.RDS`, one 39 MB file, one run each) had a
network-write penalty over local of 0.41–0.50 s in every run from
2026-08-18 to 2026-10-19 (2.35–2.39 s against 1.87–1.94 s), and 0.11 s on
2026-11-30 and 0.17 s on 2026-12-07. The adapter (Intel X710) links at
10 Gbps today; earlier link speeds weren't recorded.

**Conclusion:** unchanged. On PC026, use `workers = 32` and re-run the
same call afterwards to pick up the occasional failed file; 48 and 64
workers stay unusable with a 384 GB commit limit.
Logs: `logs/workers_raw-to-processed/PC026/w{32,48,64}/20261207_*`,
console output in `logs/run_all_PC026_20261207.log`.

## Gotchas hit while benchmarking

1. **mirai workers load the *installed* package, not any `devtools::load_all()`
   in-memory dev version.** `map_las()` spawns daemons with
   `mirai::daemons(n, ..args = list(.expr = quote(library(managelidar))))` —
   a fresh `library()` load in each worker process. If you've been
   iterating via `devtools::load_all()` and then test with `workers > 1`,
   the workers silently run whatever's actually installed (possibly stale),
   not your current edits. Run `devtools::install(quiet = TRUE, upgrade = "never")`
   before any `workers > 1` benchmark if package source has changed since
   the last install.
2. **`options()` set in the main R process do not propagate to mirai's
   worker processes** (separate OS processes, not forks) — only
   environment variables (inherited at process-spawn time) or values
   captured directly in the closure passed to `mirai_map()` propagate
   correctly.
3. Long-running R benchmark commands should run in the background with
   generous timeouts and be checked back on — a single sequential-baseline
   run over ~300MB of real data took ~5 minutes; full grid searches over
   more configs can run well past 10 minutes.
