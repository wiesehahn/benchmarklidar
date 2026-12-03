# Preflight check: are the R packages and external tools this repo needs
# actually available on this machine? Run automatically once per session
# by _setup.R, or call directly any time to re-check. Missing R packages
# are installed automatically (from CRAN, r-universe for lasR, or GitHub
# for managelidar) rather than just reported. lasR older than min_version
# is updated, so every machine benchmarks the same lasR (0.22.0 added
# parallel LAZ decoding, which changes read timings a lot).
check_environment <- function(
    pkgs = c("lidR", "RCSF", "fs", "jsonlite", "benchmarkme",
             "future", "future.apply", "mirai", "gt", "knitr"),
    special_pkgs = list(lasR = list(repos = "https://r-lidar.r-universe.dev", min_version = "0.22.0")),
    optional_pkgs = list(managelidar = list(github = "nwfva-b4/managelidar")),
    tools = list(
      pdal     = c("pdal", "--version"),
      lastools = c("las2las64", "-version")
    )
) {
  message("Checking R packages...")
  for (p in pkgs) ensure_package(p)
  for (p in names(special_pkgs)) ensure_package(p, repos = special_pkgs[[p]]$repos,
                                                     min_version = special_pkgs[[p]]$min_version)

  message("Checking optional R packages...")
  for (p in names(optional_pkgs)) ensure_package(p, github = optional_pkgs[[p]]$github)

  message("Checking external tools on PATH...")
  for (nm in names(tools)) {
    cmd <- tools[[nm]][1]
    args <- tools[[nm]][-1]
    found <- nzchar(Sys.which(cmd))
    if (found) {
      out <- tryCatch(
        paste(system2(cmd, args, stdout = TRUE, stderr = TRUE), collapse = " "),
        error = function(e) "(found on PATH, but --version failed)"
      )
      message(sprintf("  [OK     ] %-15s %s", nm, out))
    } else {
      message(sprintf("  [MISSING] %-15s not found on PATH (see R/external-tools.R::configure_lidar_tools())", nm))
    }
  }

  invisible(TRUE)
}

# Installs `pkg` if not already available, then reports OK/MISSING with
# version. `repos` installs from a non-default CRAN-like repo (e.g.
# r-universe); `github` installs via remotes::install_github().
# `min_version` reinstalls an older installed version (checked without
# loading the package, since Windows can't replace a loaded DLL).
ensure_package <- function(pkg, repos = NULL, github = NULL, min_version = NULL) {
  installed <- tryCatch(utils::packageVersion(pkg), error = function(e) NULL)
  too_old <- !is.null(installed) && !is.null(min_version) && installed < min_version
  ok <- !is.null(installed) && !too_old
  if (!ok) {
    if (too_old && pkg %in% loadedNamespaces()) {
      stop(sprintf("%s %s is loaded but >= %s is required: restart R, then source(\"_setup.R\") again.",
                   pkg, installed, min_version))
    }
    message(sprintf("  [INSTALL] %-15s %s, installing...", pkg,
                    if (too_old) sprintf("%s < %s", installed, min_version) else "not found"))
    if (!is.null(github)) {
      if (!requireNamespace("remotes", quietly = TRUE)) install.packages("remotes")
      remotes::install_github(github)
    } else if (!is.null(repos)) {
      install.packages(pkg, repos = repos)
    } else {
      install.packages(pkg)
    }
    ok <- requireNamespace(pkg, quietly = TRUE) &&
      (is.null(min_version) || utils::packageVersion(pkg) >= min_version)
  }
  v <- if (ok) as.character(utils::packageVersion(pkg)) else ""
  message(sprintf("  [%-7s] %-15s %s", if (ok) "OK" else "MISSING", pkg, v))
  invisible(ok)
}
