# Live resource poller for the worker-scaling investigation
# (docs/worker-scaling-findings.md). Run in a SEPARATE PowerShell window,
# started BEFORE a benchmarks/workers_raw-to-processed.R sweep and
# stopped (Ctrl+C) after it finishes. Logs one row every $IntervalSeconds
# to a CSV under logs/live-monitor/, correlatable against the per-file
# timestamps in the sweep's own JSON logs (logs/workers_raw-to-processed/).
#
# Exists because get_resource_snapshot() (R/bench-harness.R) only samples
# right before a worker count starts and right after raw_to_processed()
# returns -- by then every worker process has already exited, releasing
# whatever it held, so that snapshot is structurally blind to the actual
# peak during concurrent processing. This polls continuously instead.
#
# Covers, beyond RAM/commit: network (raw_to_processed() hits the network
# per file for its federal-boundary lookup when region=NULL) and disk
# (files are read/written locally, but still worth ruling in/out), plus
# per-R-process handle count, working set, and private bytes.
#
# 2026-08-21: a first live run showed system-wide free_commit_gb collapsing
# to near-zero within seconds of a worker phase starting (see docs). That
# confirms commit exhaustion is happening, but WorkingSet (physical RAM a
# process has resident) doesn't prove the R worker processes themselves are
# the ones consuming the commit charge -- PrivateBytes (committed virtual
# memory) is the metric that actually maps to commit charge. Added here so
# the sum of R processes' own PrivateBytes can be checked directly against
# the system-wide collapse, ruling out anything else on the machine being
# responsible.

$IntervalSeconds = 5
$OutFile = "logs\live-monitor\$env:COMPUTERNAME\monitor_$(Get-Date -Format 'yyyy-MM-dd_HH-mm-ss').csv"
New-Item -ItemType Directory -Force -Path (Split-Path $OutFile) | Out-Null

$header = "timestamp,free_ram_gb,free_commit_gb,pagefile_used_mb,cpu_load_pct," +
          "net_bytes_per_sec,disk_bytes_per_sec,disk_queue_length," +
          "r_process_count,r_handle_count_sum,r_workingset_gb_sum,r_privatebytes_gb_sum"
Set-Content -Path $OutFile -Value $header -Encoding utf8

Write-Output "Logging to $OutFile every ${IntervalSeconds}s. Ctrl+C to stop."

while ($true) {
    $ts = Get-Date -Format "o"

    $os = Get-CimInstance Win32_OperatingSystem
    $freeRamGb = [math]::Round($os.FreePhysicalMemory / 1MB, 2)
    $freeCommitGb = [math]::Round($os.FreeVirtualMemory / 1MB, 2)

    $pf = Get-CimInstance Win32_PageFileUsage | Select-Object -First 1
    $pagefileUsedMb = $pf.CurrentUsage

    $cpu = (Get-CimInstance Win32_Processor | Measure-Object -Property LoadPercentage -Average).Average

    # Excludes loopback/isatap so this reflects real external traffic
    # (the per-file federal-boundary download), not local plumbing.
    $net = Get-CimInstance Win32_PerfFormattedData_Tcpip_NetworkInterface |
        Where-Object { $_.Name -notmatch "Loopback|isatap" } |
        Measure-Object -Property BytesTotalPersec -Sum
    $netBytesPerSec = $net.Sum

    $disk = Get-CimInstance Win32_PerfFormattedData_PerfDisk_PhysicalDisk |
        Where-Object { $_.Name -eq "_Total" }
    $diskBytesPerSec = [int64]$disk.DiskBytesPersec
    $diskQueueLength = $disk.CurrentDiskQueueLength

    # mirai daemons run as "R" or "Rscript" processes (WMI perf-counter
    # instance names get a "#2"/"#3" suffix for duplicates of the same
    # process name, hence the regex rather than an exact match).
    $rProcs = Get-CimInstance Win32_PerfFormattedData_PerfProc_Process |
        Where-Object { $_.Name -match "^(R|Rscript)(#\d+)?$" }
    $rCount = ($rProcs | Measure-Object).Count
    $rHandles = ($rProcs | Measure-Object -Property HandleCount -Sum).Sum
    $rWorkingSetGb = [math]::Round((($rProcs | Measure-Object -Property WorkingSet -Sum).Sum) / 1GB, 2)
    $rPrivateBytesGb = [math]::Round((($rProcs | Measure-Object -Property PrivateBytes -Sum).Sum) / 1GB, 2)

    $row = "$ts,$freeRamGb,$freeCommitGb,$pagefileUsedMb,$cpu,$netBytesPerSec,$diskBytesPerSec,$diskQueueLength,$rCount,$rHandles,$rWorkingSetGb,$rPrivateBytesGb"
    Add-Content -Path $OutFile -Value $row -Encoding utf8

    Start-Sleep -Seconds $IntervalSeconds
}
