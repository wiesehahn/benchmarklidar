# Minimal before/after comparison for a "rebuild lasR with custom
# compiler flags on this machine" experiment (see
# data-prep/install_lasr_with_flags.R and
# docs/compiler-flags-benchmark.md). Deliberately separate from the main
# harness (R/bench-harness.R, R/report-helpers.R): this isn't a tracked,
# multi-machine result like data/benchmarks/{nodename}/*.RDS, just a
# scratch snapshot for one local before/after comparison. Not sourced by
# _setup.R -- source it explicitly when doing this comparison.
library(fs)

# Copies the current data/benchmarks/{nodename}/*.RDS aside before you
# overwrite them with a rebuild+rerun, so there's something to diff
# against afterwards. Call this BEFORE reinstalling lasR with new flags.
snapshot_benchmark_results <- function(label, nodename = unname(Sys.info()["nodename"])) {
  src <- fs::path("data/benchmarks", nodename)
  dest <- fs::path("snapshots", paste0(nodename, "__", label))
  fs::dir_create(dest)
  files <- fs::dir_ls(src, glob = "*.RDS")
  fs::file_copy(files, fs::path(dest, fs::path_file(files)), overwrite = TRUE)
  message(sprintf("Snapshotted %d result file(s) to %s", length(files), dest))
  invisible(dest)
}

# Loads a snapshot taken by snapshot_benchmark_results() and the *current*
# data/benchmarks/{nodename}/*.RDS (i.e. after you rebuilt lasR and
# reran the benchmarks), and prints a before/after timing table per
# result file -- elapsed for run_bench()-style results, seconds for
# run_sweep()-style ones.
#
# Two classes of "timing difference" that are NOT a compiler-flag effect
# and would otherwise silently produce nonsense pct_change numbers:
#   - A tool that errored out immediately (e.g. PDAL missing from PATH in
#     one of the two runs) records a near-zero elapsed time, not a fast
#     one -- same problem R/report-helpers.R's na_if_unavailable() exists
#     to catch for the tracked report, applied here too.
#   - A run_sweep() result with an n_ok/n_total column (e.g.
#     workers_raw-to-processed.RDS) where fewer files actually completed
#     -- a run that silently dropped most files finishes "faster" only
#     because it did less work, not because it's quicker. Flagged rather
#     than silently included in the pct_change ranking.
compare_benchmark_snapshot <- function(snapshot_dir, nodename = unname(Sys.info()["nodename"])) {
  current_dir <- fs::path("data/benchmarks", nodename)
  before_files <- fs::dir_ls(snapshot_dir, glob = "*.RDS")

  for (bf in before_files) {
    name <- fs::path_file(bf)
    af <- fs::path(current_dir, name)
    if (!fs::file_exists(af)) {
      message("[skip] ", name, " -- not found in current results, rerun benchmarks first")
      next
    }

    before <- readRDS(bf)
    after  <- readRDS(af)

    value_col <- if ("elapsed" %in% names(before)) "elapsed" else "seconds"
    id_col    <- if ("expression" %in% names(before)) "expression" else names(before)[[1]]
    has_completion <- "n_ok" %in% names(before) && "n_ok" %in% names(after)

    cols_before <- c(id_col, value_col, if (has_completion) c("n_ok", "n_total"))
    cols_after  <- cols_before
    cmp <- merge(
      before[, cols_before], after[, cols_after],
      by = id_col, suffixes = c("_before", "_after")
    )

    # Unavailable tool in either run: elapsed/seconds <= 0 catches most
    # cases (it errored out immediately rather than actually running),
    # but a failed system2() call can still report a small *nonzero*
    # elapsed time (process-spawn overhead before the error) -- so also
    # check the tool's own recorded version string per run (NA/empty =
    # not found on PATH that run), same two-part check
    # R/report-helpers.R::mask_missing_external_tools() uses for the
    # tracked report, keyed by tool name appearing in the expression.
    tool_missing <- function(pkgversions, tool) {
      v <- pkgversions[[tool]]
      is.null(v) || is.na(v) || !nzchar(v)
    }
    is_pdal <- grepl("pdal", cmp[[id_col]], ignore.case = TRUE)
    is_lastools <- grepl("lastools", cmp[[id_col]], ignore.case = TRUE)
    tool_unavailable <-
      (is_pdal & (tool_missing(attr(before, "pkgversions"), "pdal") | tool_missing(attr(after, "pkgversions"), "pdal"))) |
      (is_lastools & (tool_missing(attr(before, "pkgversions"), "lastools") | tool_missing(attr(after, "pkgversions"), "lastools")))

    unavailable <- cmp[[paste0(value_col, "_before")]] <= 0 | cmp[[paste0(value_col, "_after")]] <= 0 | tool_unavailable

    # Incomplete run in either snapshot -- not comparable, flag instead
    # of ranking. n_ok/n_total absent (has_completion == FALSE) counts
    # as "complete" (run_bench()-style results have no such concept).
    if (has_completion) {
      incomplete <- cmp$n_ok_before != cmp$n_total_before | cmp$n_ok_after != cmp$n_total_after
    } else {
      incomplete <- rep(FALSE, nrow(cmp))
    }

    cmp$pct_change <- NA_real_
    comparable <- !unavailable & !incomplete
    cmp$pct_change[comparable] <- round(
      100 * (cmp[[paste0(value_col, "_after")]][comparable] - cmp[[paste0(value_col, "_before")]][comparable]) /
        cmp[[paste0(value_col, "_before")]][comparable], 1
    )

    message("\n=== ", name, " ===  (negative % = faster after rebuild)")
    print(cmp[order(cmp$pct_change), ], row.names = FALSE)

    if (any(unavailable)) {
      message("NOTE: excluded from pct_change (tool unavailable in one run, not actually timed): ",
              paste(cmp[[id_col]][unavailable], collapse = ", "))
    }
    if (any(incomplete)) {
      message("NOTE: excluded from pct_change (didn't complete all files in at least one run -- ",
              "not a fair timing comparison, see n_ok/n_total): ",
              paste(cmp[[id_col]][incomplete], collapse = ", "))
    }
  }
}
