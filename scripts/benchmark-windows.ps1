<#
.SYNOPSIS
Samples one already-running SurfLyrics process without changing playback or settings.
.DESCRIPTION
Run on the same machine with the same track, display refresh rate, timing and settings.
Close the settings window and allow the app to warm up before each run. The label and
scenario describe the run you arranged. This script does not start or stop any apps.
Working set includes shared pages. Private bytes are committed memory, including pages
that may have been swapped out. Sample maxima may miss brief allocation spikes.
.EXAMPLE
pwsh -File scripts/benchmark-windows.ps1 -Build WPF -Scenario Playback -Seconds 120
.EXAMPLE
pwsh -File scripts/benchmark-windows.ps1 -Build Rust -Scenario Playback -Seconds 120
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)] [ValidateSet('WPF','Rust')] [string] $Build,
    [Parameter(Mandatory)] [ValidateSet('Idle','Playback','TrackChanges')] [string] $Scenario,
    [ValidateRange(1,3600)] [int] $Seconds = 60,
    [ValidateRange(100,1000)] [int] $IntervalMs = 1000,
    [ValidateRange(0,2147483647)] [int] $ProcessId = 0
)

$ErrorActionPreference = 'Stop'
if ($ProcessId -eq 0) {
    $matchesByName = @(Get-Process -Name SurfLyrics -ErrorAction SilentlyContinue)
    if ($matchesByName.Count -ne 1) {
        throw 'Expected one running SurfLyrics process. Use -ProcessId if several are running.'
    }
    $app = $matchesByName[0]
} else {
    $app = Get-Process -Id $ProcessId
}

try {
    if ($app.ProcessName -ne 'SurfLyrics') { throw 'ProcessId must refer to SurfLyrics.' }
    $initialCpu = $app.TotalProcessorTime.TotalSeconds
    $timer = [Diagnostics.Stopwatch]::StartNew()
    $samples = 0
    $sumWorkingSet = $sumPrivate = $peakWorkingSet = $peakPrivate = 0.0
    while ($true) {
        $app.Refresh()
        if ($app.HasExited) { throw 'SurfLyrics exited during sampling.' }
        $workingSet = $app.WorkingSet64 / 1MB
        $privateBytes = $app.PrivateMemorySize64 / 1MB
        $sumWorkingSet += $workingSet
        $sumPrivate += $privateBytes
        $peakWorkingSet = [Math]::Max($peakWorkingSet, $workingSet)
        $peakPrivate = [Math]::Max($peakPrivate, $privateBytes)
        $samples++
        $remaining = $Seconds * 1000 - $timer.Elapsed.TotalMilliseconds
        if ($remaining -le 0) { break }
        Start-Sleep -Milliseconds ([Math]::Min($IntervalMs, [int][Math]::Ceiling($remaining)))
    }
    $cpuSeconds = $app.TotalProcessorTime.TotalSeconds - $initialCpu
    $timer.Stop()
    $elapsed = $timer.Elapsed.TotalSeconds
    [ordered]@{
        build = $Build
        scenario = $Scenario
        seconds = [Math]::Round($elapsed, 3)
        samples = $samples
        cpuSeconds = [Math]::Round($cpuSeconds, 4)
        cpuPercentOfOneCore = [Math]::Round(100 * $cpuSeconds / $elapsed, 3)
        meanWorkingSetMiB = [Math]::Round($sumWorkingSet / $samples, 2)
        maxSampledWorkingSetMiB = [Math]::Round($peakWorkingSet, 2)
        meanPrivateMiB = [Math]::Round($sumPrivate / $samples, 2)
        maxSampledPrivateMiB = [Math]::Round($peakPrivate, 2)
    } | ConvertTo-Json
} finally {
    $app.Dispose()
}
