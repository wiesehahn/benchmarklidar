# Single entry point: run every benchmarks/*.R script on this machine.
#
# Each script's own run_bench()/run_sweep() calls already cache results to
# data/benchmarks/{nodename}/*.RDS, so simply sourcing every script is
# cheap when results already exist — each individual sub-benchmark (e.g.
# tools_comparison.R's rw/copc/normals/ground) is skipped independently if
# its RDS is already there, and only missing/new ones actually run.
# overwrite = TRUE forces every sub-benchmark to re-run regardless — worth
# doing periodically for benchmarks/drives_local-vs-network.R in
# particular, since network/drive speed can drift over time (see PC166's
# numbers vs. the other machines in the machine table in README.md for a
# real example of a genuinely slower connection).
#
# `exclude`: scripts to skip, e.g. the hours-long worker sweep when only
# the other results need refreshing:
#   run_all_benchmarks(TRUE, exclude = "benchmarks/workers_raw-to-processed.R")
run_all_benchmarks <- function(overwrite = FALSE, exclude = character(0)) {
  source("_setup.R")

  old_opt <- getOption("benchmarklidar.overwrite")
  options(benchmarklidar.overwrite = overwrite)
  on.exit(options(benchmarklidar.overwrite = old_opt))

  scripts <- c(
    "benchmarks/tools_comparison.R",
    "benchmarks/lasr_stages.R",
    "benchmarks/lasr_read-threads.R",
    "benchmarks/lidr-lasr_ground-intensity.R",
    "benchmarks/drives_local-vs-network.R",
    "benchmarks/parallel_strategies.R",
    "benchmarks/workers_raw-to-processed.R"
  )
  scripts <- setdiff(scripts, exclude)

  results <- data.frame(script = scripts, status = NA_character_, seconds = NA_real_)

  # set_fixed_thread_baseline() (R/lasr-options.R) sets lasR's *global*
  # exec options and lidR's thread count, both of which outlive the script
  # that called it -- and lasR's global options take precedence over the
  # ncores= a later script passes to exec(). Running every script in one
  # session therefore made e.g. parallel_strategies.R's lasr_internal run
  # at concurrent_points(4) instead of concurrent_files(kernels), ~12x
  # slower. Reset both after every script so each starts from defaults.
  # lasR::unset_exec_option() alone does NOT clear ncores: set_exec_options()
  # stores it via set_parallel_strategy(), whose reset is unexported
  # (checked in lasR 0.21.1).
  lidr_threads <- lidR::get_lidr_threads()

  for (i in seq_along(scripts)) {
    s <- scripts[i]
    message(sprintf("[%s] START %s", format(Sys.time(), "%H:%M:%S"), s))
    t0 <- Sys.time()

    status <- tryCatch({
      source(s)
      "done"
    }, error = function(e) {
      message("  ERROR: ", conditionMessage(e))
      "failed"
    }, finally = {
      lasR::unset_exec_option()
      lasR:::unset_parallel_strategy()
      lidR::set_lidr_threads(lidr_threads)
    })

    secs <- round(as.numeric(difftime(Sys.time(), t0, units = "secs")), 1)
    results$status[i] <- status
    results$seconds[i] <- secs
    message(sprintf("[%s] %s %s - %.1fs\n", format(Sys.time(), "%H:%M:%S"), toupper(status), s, secs))
  }

  message("=== run_all_benchmarks() summary ===")
  print(results, row.names = FALSE)
  invisible(results)
}
