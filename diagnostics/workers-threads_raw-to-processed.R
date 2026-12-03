# Sweep workers x lasR threads per worker for managelidar::raw_to_processed(),
# to find the fastest way to process large collections (thousands of files).
#
# One-off investigation, NOT part of run_all_benchmarks(): the result
# (more workers beat more threads per worker) is in
# docs/worker-scaling-findings.md. Takes ~5h on PC069. Run from the repo
# root: Rscript diagnostics/workers-threads_raw-to-processed.R. Results go
# to logs/ (gitignored), not data/benchmarks/, so the report skips them.
#
# Why threads per worker: raw_to_processed() runs one file per mirai worker
# and passes ncores = 1 to its in-memory lasR pipeline (noise/ground
# classification, sort, rasterize, write). Only its read_cloud() call gets
# lasR's default threads (concurrent_points(half_cores()), which since lasR
# 0.22 decodes LAZ in parallel). On one file (PC069, lasR 0.22.0), decoding
# is only ~4s of ~110s, but running the *whole* pipeline at 4 threads cut
# the file from ~110s to ~85s. So fewer workers with more threads each could
# beat one thread per worker, and needs less RAM (fewer point clouds in
# memory at once), which matters on machines that run out of memory before
# they run out of cores (PC026, see docs/worker-scaling-findings.md).
#
# How: managelidar has no threads argument, and its workers start with
# --vanilla (no .Rprofile). This script therefore runs its own mirai
# workers, sets lasR's global thread option in each (which takes precedence
# over the ncores = 1 that raw_to_processed() passes to exec()), and calls
# raw_to_processed(file, workers = 1) per file. Each worker writes to its
# own log_dir, so concurrent calls can't overwrite each other's processing
# log (named by timestamp). The "native" config calls raw_to_processed() on
# all files with workers = W, as in production, to check this harness
# against the real thing.
#
# Does NOT call set_fixed_thread_baseline(): threads are the variable here.
source("_setup.R")
library(managelidar)

files <- in_laz
if (length(files) == 0) stop("No files staged. Check data/pointclouds/ and _setup.R::stage_sample_data().")
message(sprintf("Benchmark set: %d files, %.2f GB total",
                length(files), sum(file.info(files)$size, na.rm = TRUE) / 1024^3))

# ---------------------------------------------------------------------------
# Configurations: about one thread per logical core in total (W x T ~ cores),
# plus half of cores at 1 thread (the current recommendation) and the same
# worker count through raw_to_processed() itself. max_workers caps W on
# machines where many workers are known to exhaust memory (PC026: set
# options(benchmarklidar.max_workers = 32)).
# ---------------------------------------------------------------------------
total_cores <- parallel::detectCores(logical = TRUE)
max_workers <- getOption("benchmarklidar.max_workers", total_cores)
half <- max(1L, total_cores %/% 2L)

# native at all cores too: on PC069 (lasR 0.22.0) 12 single-thread workers
# beat every threads-per-worker combination by ~20%, losing ~4% of files to
# std::bad_alloc in PTD -- the harness at the same worker count crashed
# outright, so the native run is the one to trust near the memory limit.
configs <- data.frame(mode = "native", workers = unique(c(min(half, max_workers), max_workers)),
                      threads = NA_integer_)
for (t in 1:4) {
  configs <- rbind(configs, data.frame(mode = "harness", workers = min(max(1L, total_cores %/% t), max_workers), threads = t))
}
configs <- rbind(configs, data.frame(mode = "harness", workers = min(half, max_workers), threads = 1L))
configs <- unique(configs)
configs$config <- ifelse(configs$mode == "native",
                         sprintf("native_w%d", configs$workers),
                         sprintf("w%d_t%d", configs$workers, configs$threads))

message("Logical cores detected: ", total_cores)
message("Configurations: ", paste(configs$config, collapse = ", "))

# ---------------------------------------------------------------------------
# One run
# ---------------------------------------------------------------------------
run_config <- function(config, files) {
  cfg <- configs[configs$config == config, ]
  out_dir <- fs::file_temp("bench_wt_")
  dir.create(out_dir)
  on.exit(unlink(out_dir, recursive = TRUE), add = TRUE)

  nodename <- unname(Sys.info()["nodename"])
  log_dir <- fs::path("logs/workers-threads_raw-to-processed", nodename, config,
                      format(Sys.time(), "%Y%m%d_%H%M%S"))
  fs::dir_create(log_dir)
  message(sprintf("    per-file logs for %s kept at: %s", config, log_dir))

  before <- get_resource_snapshot()
  message(sprintf(
    "    before run: %.1fGB free RAM, %.1fGB free commit, %.0f%% CPU load, %s other session(s)",
    before$free_ram_gb, before$free_commit_gb, before$cpu_load_pct, before$other_sessions
  ))

  if (cfg$mode == "native") {
    res <- raw_to_processed(files, out_dir = out_dir, log_dir = log_dir, region = NULL,
                            verbose = FALSE, workers = cfg$workers)
    n_ok <- sum(!vapply(res, is.null, logical(1)))
  } else {
    log_dir_abs <- normalizePath(log_dir, winslash = "/")
    out_dir_abs <- normalizePath(out_dir, winslash = "/")
    threads <- cfg$threads

    process_file <- function(f) {
      if (!isTRUE(getOption("bench_wt.ready"))) {
        suppressPackageStartupMessages(library(managelidar))
        lasR::set_exec_options(progress = FALSE, ncores = lasR::concurrent_points(threads))
        options(bench_wt.ready = TRUE)
      }
      worker_log <- file.path(log_dir_abs, paste0("worker_", Sys.getpid()))
      out <- tryCatch(
        managelidar::raw_to_processed(f, out_dir = out_dir_abs, log_dir = worker_log,
                                      region = NULL, verbose = FALSE, workers = 1),
        error = function(e) NULL
      )
      length(out) > 0 && !is.null(out[[1]])
    }

    mirai::daemons(cfg$workers)
    on.exit(mirai::daemons(0), add = TRUE)
    m <- mirai::mirai_map(files, process_file, threads = threads,
                          log_dir_abs = log_dir_abs, out_dir_abs = out_dir_abs)
    ok <- m[]
    n_ok <- sum(vapply(ok, isTRUE, logical(1)))
  }

  after <- get_resource_snapshot()
  list(
    mode = cfg$mode, workers = cfg$workers, threads = cfg$threads,
    n_ok = n_ok, n_total = length(files),
    free_ram_gb_before = before$free_ram_gb, free_ram_gb_after = after$free_ram_gb,
    free_commit_gb_before = before$free_commit_gb, free_commit_gb_after = after$free_commit_gb,
    cpu_load_pct_before = before$cpu_load_pct, other_sessions_before = before$other_sessions
  )
}

results <- run_sweep(
  "workers-threads_raw-to-processed.RDS",
  param_name   = "config",
  param_values = configs$config,
  fun          = run_config,
  files        = files,
  fileset      = files,
  results_dir  = "logs/workers-threads_raw-to-processed"
)

results$files_per_hour <- round(results$n_ok / results$seconds * 3600, 1)
message("\n=== Summary (sorted by time) ===")
print(results[order(results$seconds), c("config", "seconds", "n_ok", "n_total", "files_per_hour")], row.names = FALSE)
