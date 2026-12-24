#!/usr/bin/env python3
"""Read-only macOS interface observations and manual camera-frame analysis.

Python 3.8+, standard library only. No network requests or system configuration.
"""
import argparse
import csv
import datetime
import json
import math
import platform
import re
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path


LIMITATIONS = [
    "Interface counters include ALL applications, not just the selected product.",
    "Interface activity does not prove the product's transport or a direct link.",
    "Network counters do not measure RTT, packet loss, or glass-to-glass latency.",
    "Render size / FPS / bitrate are user labels, not verified negotiated settings.",
    "No resolution, encoder, Wi-Fi, account, or security settings are changed.",
]


def run_readonly(argv, timeout=3):
    try:
        result = subprocess.run(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                text=True, timeout=timeout, check=False)
        # Never persist raw command output/errors: netstat contains addresses.
        if result.returncode:
            return "", "COMMAND_FAILED"
        return result.stdout, "OK"
    except subprocess.TimeoutExpired:
        return "", "TIMEOUT"
    except OSError:
        return "", "UNAVAILABLE"


def parse_netstat(raw):
    """Use link-layer rows only; IP rows repeat the same interface counters."""
    header = None
    result = {}
    for line in raw.splitlines():
        words = line.split()
        if words and words[0] == "Name":
            header = words
            continue
        if header and len(words) == len(header) - 1 and len(words) > 2 and words[2].startswith("<Link#"):
            # lo0 / utun interfaces have an empty Address column on macOS.
            words.insert(3, "-")
        if not header or len(words) != len(header):
            continue
        row = dict(zip(header, words))
        name = row.get("Name", "").rstrip("*")
        if not re.fullmatch(r"[A-Za-z][A-Za-z0-9]*[0-9]", name):
            continue
        if not re.fullmatch(r"<Link#\d+>", row.get("Network", "")):
            continue
        try:
            values = {"rx_bytes": int(row["Ibytes"]), "tx_bytes": int(row["Obytes"])}
        except (ValueError, KeyError):
            continue
        if min(values.values()) < 0:
            continue
        # Duplicate link rows are ambiguous, not something to sum.
        if name in result:
            raise ValueError("duplicate link row")
        result[name] = values
    return result


def percentile(values, fraction):
    ordered = sorted(values)
    return ordered[max(0, math.ceil(len(ordered) * fraction) - 1)] if ordered else None


def delta(previous, current, elapsed):
    if previous is None:
        return "BASELINE", None
    if elapsed <= 0:
        return "INVALID_INTERVAL", None
    change = {key: current[key] - previous[key] for key in ("rx_bytes", "tx_bytes")}
    if min(change.values()) < 0:
        return "COUNTER_RESET", None
    return "OK", {key.replace("_bytes", "_mbps"): value * 8 / elapsed / 1e6
                  for key, value in change.items()}


def new_output(parent, prefix):
    parent = Path(parent).expanduser()
    parent.mkdir(parents=True, exist_ok=True)
    return Path(tempfile.mkdtemp(prefix=prefix, dir=str(parent)))


def write_json(path, data):
    with path.open("x", encoding="utf-8") as handle:
        json.dump(data, handle, ensure_ascii=False, indent=2, allow_nan=False)
        handle.write("\n")


def collect(args):
    if platform.system() != "Darwin":
        raise ValueError("collect requires macOS; camera analysis works on any platform")
    out = new_output(args.output, "sidescreen-lab-")
    metadata = {
        "schema": 1, "started_utc": datetime.datetime.now(datetime.timezone.utc).isoformat(),
        "mode_label": args.mode, "phase_label": args.phase, "trial": args.trial,
        "render_width_label": args.render_width, "render_height_label": args.render_height,
        "target_fps_label": args.fps, "bitrate_mbps_label": args.bitrate,
        "macos": platform.mac_ver()[0], "architecture": platform.machine(),
        "requested_seconds": args.seconds, "interval_seconds": args.interval,
        "transport_verified": False, "limitations": LIMITATIONS,
    }
    write_json(out / "metadata.json", metadata)
    print("Report directory:", out, flush=True)
    print("Read-only capture; Ctrl-C saves a partial report. No packet contents collected.", flush=True)
    previous = {}
    previous_time = None
    rates = {}
    observations = {}
    statuses = {}
    totals = {}
    resets = 0
    interrupted = False
    started = time.monotonic()
    deadline = started + args.seconds
    fields = ["elapsed_s", "interface", "status", "interval_s", "rx_bytes", "tx_bytes",
              "rx_mbps", "tx_mbps"]
    with (out / "interfaces.csv").open("x", newline="", encoding="utf-8") as handle:
        writer = csv.DictWriter(handle, fieldnames=fields)
        writer.writeheader()
        try:
            while time.monotonic() < deadline:
                raw, status = run_readonly(["/usr/sbin/netstat", "-ibn"],
                                          min(3, max(0.01, deadline - time.monotonic())))
                now = time.monotonic()
                current = {}
                if status == "OK":
                    try:
                        current = parse_netstat(raw)
                        if not current:
                            status = "NO_PARSEABLE_LINK_ROWS"
                    except ValueError:
                        status = "AMBIGUOUS_LINK_ROWS"
                        current = {}
                statuses[status] = statuses.get(status, 0) + 1
                elapsed = now - previous_time if previous_time is not None else 0
                if not current:
                    writer.writerow({"elapsed_s": round(now - started, 6), "status": status})
                for name, counters in sorted(current.items()):
                    observations[name] = observations.get(name, 0) + 1
                    state, rate = delta(previous.get(name), counters, elapsed)
                    resets += state == "COUNTER_RESET"
                    row = dict(elapsed_s=round(now - started, 6), interface=name, status=state,
                               interval_s=round(elapsed, 6), **counters)
                    if rate is not None:
                        row.update(rate)
                        rates.setdefault(name, []).append(rate)
                        total = totals.setdefault(name, {"seconds": 0, "rx_bytes": 0, "tx_bytes": 0})
                        total["seconds"] += elapsed
                        for key in ("rx_bytes", "tx_bytes"):
                            total[key] += counters[key] - previous[name][key]
                    writer.writerow(row)
                handle.flush()
                # Any failure/disappearance invalidates the previous baseline.
                previous, previous_time = current, now
                remaining = deadline - time.monotonic()
                if remaining > 0:
                    time.sleep(min(args.interval, remaining))
        except KeyboardInterrupt:
            interrupted = True
    summaries = {}
    for name in observations:
        samples = rates.get(name, [])
        summary = {"observations": observations[name], "valid_intervals": len(samples)}
        for direction in ("rx", "tx"):
            values = [item[direction + "_mbps"] for item in samples]
            total = totals.get(name)
            summary[direction + "_mean_mbps"] = (
                total[direction + "_bytes"] * 8 / total["seconds"] / 1e6 if total else None)
            summary[direction + "_p95_interval_mbps"] = percentile(values, .95)
        summaries[name] = summary
    report = {"interrupted": interrupted, "elapsed_seconds": time.monotonic() - started,
              "command_status_counts": statuses, "counter_resets": resets,
              "interfaces": summaries, "latency": "NOT_MEASURED",
              "quality": "OBSERVATIONS_ONLY" if any(rates.values()) else "INSUFFICIENT_DATA",
              "limitations": LIMITATIONS}
    write_json(out / "summary.json", report)
    print("Saved:", out / "summary.json")
    return 0 if any(rates.values()) else 2


def camera_rows(path):
    samples = []
    seen = set()
    with Path(path).open(newline="", encoding="utf-8-sig") as handle:
        reader = csv.DictReader(handle)
        needed = {"trial", "source_frame", "target_frame", "camera_fps"}
        if not needed.issubset(reader.fieldnames or []):
            raise ValueError("CSV needs trial,source_frame,target_frame,camera_fps")
        for number, row in enumerate(reader, 2):
            try:
                trial = row["trial"].strip()
                source, target = int(row["source_frame"]), int(row["target_frame"])
                fps = float(row["camera_fps"])
                if not trial or trial in seen or source < 0 or target < source:
                    raise ValueError()
                if not math.isfinite(fps) or not 0 < fps <= 10000:
                    raise ValueError()
            except (ValueError, TypeError, AttributeError):
                raise ValueError("Invalid or duplicate camera sample at CSV row %d" % number)
            seen.add(trial)
            samples.append({"trial": trial, "delta_frames": target - source,
                            "relative_display_delay_ms": (target - source) * 1000 / fps,
                            "one_camera_frame_ms": 1000 / fps})
    if not samples:
        raise ValueError("CSV contains no samples")
    return samples


def camera(args):
    samples = camera_rows(args.csv)
    values = [row["relative_display_delay_ms"] for row in samples]
    out = new_output(args.output, "sidescreen-camera-")
    report = {"schema": 1, "mode_label": args.mode, "sample_count": len(samples),
              "median_ms": statistics.median(values), "p95_ms": percentile(values, .95),
              "max_ms": max(values), "samples": samples,
              "small_sample_warning": len(samples) < 30,
              "measurement": "Relative visible delay: tablet minus Mac reference display",
              "limitations": ["NOT pure network latency or exact capture-to-photon latency.",
                              "Use acquisition FPS, NOT the slow-motion playback/export FPS.",
                              "Both screens must show the same mirrored transition in one camera shot.",
                              "Display scanout, rolling shutter and frame selection add uncertainty.",
                              "One-camera-frame values are sampling granularity, NOT total error bounds."]}
    write_json(out / "camera-summary.json", report)
    print(json.dumps(report, ensure_ascii=False, indent=2))
    print("Saved:", out / "camera-summary.json")
    return 0


def bounded_float(low, high):
    def parse(value):
        number = float(value)
        if not math.isfinite(number) or not low <= number <= high:
            raise argparse.ArgumentTypeError("must be between %s and %s" % (low, high))
        return number
    return parse


def positive_int(value):
    number = int(value)
    if number <= 0:
        raise argparse.ArgumentTypeError("must be positive")
    return number


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    modes = ["baseline", "sidecar-wifi", "sidecar-usb", "sidescreen-wifi", "sidescreen-usb"]
    record = commands.add_parser("collect", help="read-only macOS aggregate interface counters")
    record.add_argument("--mode", choices=modes, required=True)
    record.add_argument("--phase", choices=["idle", "static", "motion", "scroll", "flash", "recovery"], required=True)
    record.add_argument("--seconds", type=bounded_float(3, 600), default=60)
    record.add_argument("--interval", type=bounded_float(.5, 10), default=1)
    record.add_argument("--trial", type=positive_int, default=1)
    record.add_argument("--render-width", type=positive_int)
    record.add_argument("--render-height", type=positive_int)
    record.add_argument("--fps", type=bounded_float(1, 1000))
    record.add_argument("--bitrate", type=bounded_float(.1, 10000))
    record.add_argument("--output", default=".")
    record.set_defaults(function=collect)
    video = commands.add_parser("camera", help="analyze manually annotated high-speed camera frames")
    video.add_argument("--csv", required=True)
    video.add_argument("--mode", choices=modes[1:], required=True)
    video.add_argument("--output", default=".")
    video.set_defaults(function=camera)
    args = parser.parse_args(argv)
    if args.command == "collect":
        if bool(args.render_width) != bool(args.render_height):
            parser.error("provide both --render-width and --render-height, or neither")
        if args.interval >= args.seconds:
            parser.error("--interval must be less than --seconds")
    try:
        return args.function(args)
    except (ValueError, OSError) as error:
        print("Error:", error, file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
