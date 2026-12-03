# Puts PDAL and LAStools on PATH for this R session. Defaults are this
# repo's dev setup — override both args for your own machine (see README).
# conda_path defaults to the first existing of the system-wide install
# (C:/miniconda3) and the per-user one Miniconda's installer picks for a
# non-admin install (%LOCALAPPDATA%/miniconda3), or a per-user Miniforge
# (%LOCALAPPDATA%/miniforge3, PC026 since its 2026-11 re-image).
configure_lidar_tools <- function(
    conda_path = find_conda_path(),
    lastools_path = "C:/LAStools/bin"
) {
  paths <- strsplit(Sys.getenv("PATH"), .Platform$path.sep)[[1]]

  add_path <- function(p) {
    if (!is.null(p) && !p %in% paths) {
      paths <<- c(p, paths)
      message("  added to PATH: ", p)
    }
  }

  add_path(file.path(conda_path, "Scripts"))
  add_path(file.path(conda_path, "Library", "bin"))
  add_path(lastools_path)

  Sys.setenv(PATH = paste(paths, collapse = .Platform$path.sep))
  invisible(TRUE)
}

find_conda_path <- function(candidates = c(
    "C:/miniconda3",
    file.path(Sys.getenv("LOCALAPPDATA"), "miniconda3"),
    file.path(Sys.getenv("LOCALAPPDATA"), "miniforge3")
)) {
  found <- candidates[nzchar(candidates) & dir.exists(candidates)]
  if (length(found) == 0) candidates[[1]] else found[[1]]
}

# Runs an external CLI tool (PDAL, LAStools) and errors if it exits
# non-zero. Plain system() just returns the exit status, so a tool that
# failed immediately used to be timed by run_bench() as a successful (and
# suspiciously fast) run; erroring here lets run_bench() record it as NA.
run_cli <- function(command) {
  status <- system(command, wait = TRUE)
  if (status != 0) {
    stop(sprintf("'%s' exited with status %d", strsplit(command, " ")[[1]][1], status), call. = FALSE)
  }
  invisible(status)
}
