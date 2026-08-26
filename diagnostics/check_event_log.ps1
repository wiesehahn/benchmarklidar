# Read-only, no admin rights needed. Run on PC026.
# Checks Windows' own event logs around the exact timestamps where
# logs/live-monitor/.../monitor_*.csv showed free_commit_gb collapsing, to
# see if Windows independently logged anything.
#
# 2026-08-21: System/Application came back essentially empty for these
# windows -- expected, since the R/lasR allocation failures are caught
# exceptions (clean "status": "failed" entries in the JSON logs), not
# unhandled crashes, so Windows Error Reporting never triggers. The
# Resource-Exhaustion-Detector channel below is a better fit: it's a
# dedicated Windows diagnostic specifically for low-memory/commit
# conditions (lists top memory-consuming processes when it fires), not
# tied to any particular process crashing.

$windows = @(
    @{ Name = "32 workers start";  Start = "2026-08-21 13:00:50"; End = "2026-08-21 13:01:20" }
    @{ Name = "48 workers start";  Start = "2026-08-21 13:09:50"; End = "2026-08-21 13:10:10" }
    @{ Name = "64 workers start";  Start = "2026-08-21 13:13:55"; End = "2026-08-21 13:14:30" }
)

foreach ($w in $windows) {
    Write-Output "=== $($w.Name): $($w.Start) to $($w.End) ==="
    foreach ($log in @("System", "Application")) {
        Write-Output "--- $log ---"
        try {
            Get-WinEvent -FilterHashtable @{
                LogName   = $log
                StartTime = $w.Start
                EndTime   = $w.End
            } -ErrorAction Stop |
                Format-Table TimeCreated, Id, LevelDisplayName, ProviderName, @{n='Message';e={$_.Message -replace "`r`n"," " }} -AutoSize -Wrap
        } catch {
            Write-Output "(no events found or log unavailable: $($_.Exception.Message))"
        }
    }
}

Write-Output ""
Write-Output "=== Resource-Exhaustion-Detector, full monitoring window (12:59-13:23) ==="
try {
    Get-WinEvent -FilterHashtable @{
        LogName   = "Microsoft-Windows-Resource-Exhaustion-Detector/Operational"
        StartTime = "2026-08-21 12:59:00"
        EndTime   = "2026-08-21 13:23:00"
    } -ErrorAction Stop |
        Format-Table TimeCreated, Id, LevelDisplayName, @{n='Message';e={$_.Message -replace "`r`n"," " }} -AutoSize -Wrap
} catch {
    Write-Output "(no events found or log unavailable: $($_.Exception.Message))"
}
