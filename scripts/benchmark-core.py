#!/usr/bin/env python3
"""Compare two optimized macOS core implementations without launching a player.

Run from a working copy with git history, Xcode and Cargo available. This measures
synthetic decoding, matching, caching and line lookup. It excludes network I/O,
UI, media events and idle time. The baseline defaults to the last common Swift-only macOS sources.
"""

import argparse
import json
from pathlib import Path
from statistics import median
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
FILES = (
    "Models", "LRCParser", "LyricsCandidateMatcher", "LyricsProvider", "LyricsCache",
    "LyricsPayloadDecoder", "AppPreferences", "AppleEventClient", "SpotifyClientConnection",
    "SpotifyClientLyricsClient", "SpotifyClientEndpoint", "SpotifyConnectionLauncher",
)


def output(*args):
    return subprocess.check_output(args, cwd=ROOT)


def build(temp, baseline):
    archived = temp / "swift"
    archived.mkdir()
    for name in FILES:
        (archived / f"{name}.swift").write_bytes(
            output("git", "show", f"{baseline}:SurfLyrics/{name}.swift")
        )
    binaries = {"swift": temp / "before", "rust": temp / "after"}
    compiler = [
        "xcrun", "swiftc", "-swift-version", "6", "-O", "-parse-as-library",
        "-module-cache-path", temp / "modules", ROOT / "scripts/benchmark-core.swift",
    ]
    subprocess.run(
        [*compiler, *sorted(archived.glob("*.swift")), "-o", binaries["swift"]], check=True
    )
    core = ROOT / "rust/core"
    subprocess.run([
        "cargo", "build", "--release", "--locked", "--manifest-path", core / "Cargo.toml",
        "--target-dir", temp / "target",
    ], check=True, cwd=ROOT)
    subprocess.run([
        *compiler, *(ROOT / f"SurfLyrics/{name}.swift" for name in (*FILES, "SurfCore")),
        "-import-objc-header", core / "include/SurfCore.h",
        temp / "target/release/libsurflyrics_core.a",
        "-framework", "Security", "-framework", "CoreFoundation", "-o", binaries["rust"],
    ], check=True)
    return binaries


def compare(binaries, scenario, tracks, runs):
    samples = {name: [] for name in binaries}
    checksums = set()
    for iteration in range(runs):
        # Alternate the order so that one implementation is not always first.
        order = list(binaries)
        if iteration % 2:
            order.reverse()
        for name in order:
            total, cpu, wall, rss = output(binaries[name], str(tracks), scenario).split()
            checksums.add(int(total))
            samples[name].append({
                "cpu_seconds": float(cpu),
                "wall_seconds": float(wall),
                "peak_rss_mib": int(rss) / 2**20,
            })
    if len(checksums) != 1:
        raise SystemExit(f"{scenario} produced inconsistent output")
    medians = {
        name: {key: median(row[key] for row in rows) for key in rows[0]}
        for name, rows in samples.items()
    }
    return {"checksum": checksums.pop(), "median": medians, "runs": samples}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--baseline", default="93fab38bd1056c5ef4f4f45530865d398a4c129a")
    parser.add_argument("--tracks", type=int, default=2000, help="tracks per scenario per run")
    parser.add_argument("--runs", type=int, default=5, help="runs per implementation")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("this benchmark requires macOS")
    if not 1 <= args.runs <= 100 or not 1 <= args.tracks <= 1_000_000:
        parser.error("choose 1 to 100 runs and 1 to 1,000,000 tracks")
    baseline = output(
        "git", "rev-parse", "--verify", "--end-of-options", args.baseline + "^{commit}"
    ).decode().strip()
    with tempfile.TemporaryDirectory(prefix="surflyrics-bench-") as directory:
        binaries = build(Path(directory), baseline)
        report = {
            "baseline": baseline,
            "tracks_per_run": args.tracks,
            "lookups_per_track": 192,
            "search_candidates": 16,
            "scenarios": {
                scenario: compare(binaries, scenario, args.tracks, args.runs)
                for scenario in ("spotify", "exact", "search")
            },
        }
    print(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
