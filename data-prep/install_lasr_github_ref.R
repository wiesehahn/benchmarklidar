# Builds lasR from a GitHub ref (commit, branch or PR head) into a separate
# library folder, libs/<label>, leaving the main R library untouched -- for
# testing an unreleased lasR change (e.g. an open pull request) against the
# commit it branches from. Load a build by prepending its folder to the
# library path before lasR is loaded, e.g. via the R_LIBS environment
# variable for a fresh Rscript process:
#
#   Rscript data-prep/install_lasr_github_ref.R <ref> <label> ["<cxxflags>"]
#   Rscript data-prep/install_lasr_github_ref.R 4138006 lasr-pr365-base
#   Rscript data-prep/install_lasr_github_ref.R 0112033 lasr-pr365-head
#   R_LIBS=libs/lasr-pr365-head Rscript -e 'packageDescription("lasR")$RemoteSha'
#
# Compiler flags: R picks up ~/.R/Makevars.win for every source build, so a
# leftover file from data-prep/install_lasr_with_flags.R (e.g. -O3) would
# silently differ from a stock build. This script always points
# R_MAKEVARS_USER at its own file: empty (R's default flags, -O2, as used
# by the r-universe binaries) unless <cxxflags> is given. Both builds of
# a comparison should use the same flags.
#
# Run as its own Rscript process, not inside a session that already loaded
# lasR (Windows locks the loaded DLL).

args <- commandArgs(trailingOnly = TRUE)
if (length(args) < 2) {
  stop("Usage: Rscript install_lasr_github_ref.R <ref> <label> [\"<cxxflags>\"]")
}
ref      <- args[[1]]
label    <- args[[2]]
cxxflags <- if (length(args) >= 3) args[[3]] else ""

lib_dir <- file.path("libs", label)
dir.create(lib_dir, recursive = TRUE, showWarnings = FALSE)
lib_dir <- normalizePath(lib_dir, winslash = "/")

makevars_path <- file.path(lib_dir, "Makevars.win")
makevars_lines <- if (nzchar(cxxflags)) {
  sprintf("%s = %s", c("CXXFLAGS", "CXX11FLAGS", "CXX14FLAGS", "CXX17FLAGS", "CXX20FLAGS"), cxxflags)
} else {
  character(0)
}
writeLines(makevars_lines, makevars_path)
Sys.setenv(R_MAKEVARS_USER = makevars_path)
message("Compiler flags: ", if (nzchar(cxxflags)) cxxflags else "R defaults (no Makevars override)")

message("Installing r-lidar/lasR@", ref, " into ", lib_dir)
remotes::install_github(
  "r-lidar/lasR", ref = ref, lib = lib_dir,
  dependencies = FALSE, upgrade = "never", force = TRUE,
  build_vignettes = FALSE, INSTALL_opts = c("--no-multiarch", "--no-test-load")
)

d <- packageDescription("lasR", lib.loc = lib_dir)
message(sprintf("Installed lasR %s (RemoteSha %s) in %s", d$Version, d$RemoteSha, lib_dir))
