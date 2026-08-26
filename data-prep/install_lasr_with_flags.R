# Rebuilds lasR from source with custom compiler flags, on this machine
# only, by writing a personal Makevars.win (backed up first) and running
# R CMD INSTALL with full output captured to a log file -- so you can
# *see*, not just hope, that -O3/-march=native actually reached the
# compiler. See docs/compiler-flags-benchmark.md for the full walkthrough
# and what these flags mean.
#
# Run this from a terminal as its own fresh R process -- do NOT source()
# it inside an RStudio session that has already loaded lasR (e.g. via
# _setup.R). Windows locks a loaded .dll file, so overwriting the install
# while it's in use fails with a "cannot copy over locked file" error.
#
#   Rscript data-prep/install_lasr_with_flags.R "-O3 -march=native" "o3-march-native"
#
# If that build crashes or misbehaves, fall back to a safer instruction
# set or drop the vectorization flag entirely:
#
#   Rscript data-prep/install_lasr_with_flags.R "-O3 -mavx2" "o3-avx2"
#   Rscript data-prep/install_lasr_with_flags.R "-O3" "o3-only"

args <- commandArgs(trailingOnly = TRUE)
if (length(args) < 2) {
  stop("Usage: Rscript install_lasr_with_flags.R \"<cxxflags>\" \"<label>\"\n",
       "Example: Rscript install_lasr_with_flags.R \"-O3 -march=native\" \"o3-march-native\"")
}
cxxflags <- args[[1]]
label    <- args[[2]]

if ("lasR" %in% loadedNamespaces()) {
  stop("lasR is already loaded in this R process -- run this script fresh via ",
       "Rscript from a terminal, not sourced inside a session that already used lasR.")
}

makevars_path <- Sys.getenv("R_MAKEVARS_USER")
if (!nzchar(makevars_path)) {
  makevars_path <- file.path(Sys.getenv("HOME"), ".R", "Makevars.win")
} else {
  message("NOTE: R_MAKEVARS_USER is already set in your environment to: ", makevars_path,
          "\n      Writing there instead of the default ~/.R/Makevars.win.")
}

dir.create(dirname(makevars_path), recursive = TRUE, showWarnings = FALSE)

# Back up whatever's already there -- this file isn't lasR-specific, R
# uses it for every package built from source on this machine, so
# clobbering it silently could affect unrelated builds too.
backup_path <- NA_character_
if (file.exists(makevars_path)) {
  backup_path <- paste0(makevars_path, ".backup-", format(Sys.time(), "%Y%m%d-%H%M%S"))
  file.copy(makevars_path, backup_path)
  message("Existing Makevars.win backed up to: ", backup_path)
} else {
  message("No existing Makevars.win found at ", makevars_path, " (nothing to back up).")
}

# Plain assignment, not +=: R's own Makeconf.win already defines these
# (default -O2), and a personal Makevars is meant to override them
# outright -- documented to work reliably across R/Rtools versions,
# unlike relying on Make's `+=` append semantics against a variable R
# itself defines.
#
# Every CXX<N>FLAGS variant, not just CXXFLAGS: R's Windows toolchain
# defines a *separate*, independently-hardcoded flags variable per C++
# standard level (CXX11FLAGS, CXX14FLAGS, CXX17FLAGS, CXX20FLAGS) --
# none of them inherit from plain CXXFLAGS (confirmed via
# `R CMD config CXX17FLAGS`, which still returned the untouched default
# -O2 even with CXXFLAGS successfully overridden). lasR declares
# CXX_STD = CXX17, so CXX17FLAGS is the one that actually reaches its
# compile lines; the others are set too so this works for packages using
# a different standard.
makevars_lines <- c(
  sprintf("CXXFLAGS = %s", cxxflags),
  sprintf("CXX11FLAGS = %s", cxxflags),
  sprintf("CXX14FLAGS = %s", cxxflags),
  sprintf("CXX17FLAGS = %s", cxxflags),
  sprintf("CXX20FLAGS = %s", cxxflags)
)
writeLines(makevars_lines, makevars_path)
message("Wrote to ", makevars_path, ":\n  ", paste(makevars_lines, collapse = "\n  "))

# Point the R CMD INSTALL subprocess (below) at this exact file, instead
# of trusting it to rediscover the same ~/.R/Makevars.win path on its
# own -- R's own HOME/"~" resolution on Windows doesn't always agree with
# Sys.getenv("HOME") (e.g. a mapped network home drive), which silently
# produced an unmodified -O2 build the first time this ran without this.
Sys.setenv(R_MAKEVARS_USER = makevars_path)

log_dir <- "logs/lasr-build"
dir.create(log_dir, recursive = TRUE, showWarnings = FALSE)
log_file <- file.path(log_dir, paste0(label, ".log"))

message("\nDownloading lasR source package...")
tarball_info <- download.packages("lasR", destdir = tempdir(),
                                   repos = "https://r-lidar.r-universe.dev", type = "source")
tarball <- tarball_info[1, 2]
message("Got: ", tarball)

message("\nInstalling (this can take a few minutes) -- full build log: ", log_file)
r_bin <- file.path(R.home("bin"), if (.Platform$OS.type == "windows") "R.exe" else "R")
status <- system2(
  r_bin,
  args = c("CMD", "INSTALL", "--no-multiarch", "--preclean", shQuote(tarball)),
  stdout = log_file, stderr = log_file
)

log_lines <- readLines(log_file, warn = FALSE)
compiler_lines <- grep("g\\+\\+|gcc", log_lines, value = TRUE)
flag_lines <- grep("-O3|-march=native|-mavx2|-mtune", compiler_lines, value = TRUE)

message("\n=== Result ===")
if (status != 0) {
  message("INSTALL FAILED (exit code ", status, "). See ", log_file)
} else if (length(flag_lines) > 0) {
  message("SUCCESS -- verified ", length(flag_lines), " compiler line(s) contain the custom flags.")
  message("Example:\n  ", flag_lines[[1]])
} else {
  message("Install succeeded, but no compiler line in the log matched the custom flags -- ",
          "check ", log_file, " manually before trusting this build.")
}

message("\nTo revert to the default flags later:")
if (is.na(backup_path)) {
  message("  file.remove(\"", makevars_path, "\")")
} else {
  message("  file.copy(\"", backup_path, "\", \"", makevars_path, "\", overwrite = TRUE)")
}
message("  ...then reinstall lasR again -- from source for a clean -O2 rebuild, or")
message("  install.packages(\"lasR\", repos=\"https://r-lidar.r-universe.dev\", type=\"binary\")")
message("  to just grab the prebuilt version back without compiling anything.")
