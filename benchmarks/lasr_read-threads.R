# How lasR's read time for a single LAZ file scales with thread count.
# lasR 0.22 added parallel LAZ decoding of one file under the
# concurrent_points() strategy (before, only concurrent_files() decoded
# several files in parallel, one thread each). Every other benchmark reads
# at a fixed 4 threads (set_fixed_thread_baseline()), so this sweep is the
# only place the decoding speed-up is measured on its own. It matters for
# whether giving each raw_to_processed() worker more than one lasR thread
# pays off (see docs/worker-scaling-findings.md, "Re-check with lasR 0.22").
#
# Thread count IS the variable under test, so this does NOT call
# set_fixed_thread_baseline().
source("_setup.R")

bench_file <- pick_representative_file(in_laz)

total_cores <- parallel::detectCores(logical = TRUE)
thread_counts <- sort(unique(c(2^(0:6)[2^(0:6) <= total_cores], total_cores)))
message("Thread counts to test: ", paste(thread_counts, collapse = ", "))

# Warm the OS file cache so the first thread count isn't paying for disk
# reads the later ones skip.
lasR::exec(lasR::reader() + lasR:::nothing(stream = TRUE), on = bench_file)

read_with_threads <- function(threads) {
  lasR::set_exec_options(progress = FALSE, ncores = lasR::concurrent_points(threads))
  lasR::read_cloud(bench_file)
  list()
}

# lasR's global exec options outlive this script (see R/run-all.R).
on_exit_reset <- function() {
  lasR::unset_exec_option()
  lasR:::unset_parallel_strategy()
}

tryCatch(
  run_sweep(
    "lasr_read-threads.RDS",
    param_name   = "threads",
    param_values = thread_counts,
    fun          = read_with_threads,
    fileset      = bench_file
  ),
  finally = on_exit_reset()
)
