#!/usr/bin/env python3
"""Collect ziPUI benchmark data into bench/results.csv.

Runs the Zig microbenchmarks in ReleaseFast, then adds external measurements:
binary size, startup time, resident memory and idle CPU for each example.
The chart example (bench/charts.zig) embeds results.csv.

Usage: python3 bench/collect.py
"""

import os
import pathlib
import statistics
import subprocess
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
OUT = ROOT / "bench" / "results.csv"
EXAMPLES = ["example_basic", "example_gallery", "example_calculator"]
LABELS = {"example_basic": "Basic", "example_gallery": "Studio", "example_calculator": "Calculator"}


def run(cmd, **kw):
    return subprocess.run(cmd, cwd=ROOT, check=True, stdout=subprocess.PIPE, text=True, **kw)


def microbenchmarks():
    out = run(["zig", "build", "bench", "-Doptimize=ReleaseFast"]).stdout
    rows = {}
    for line in out.splitlines():
        parts = line.strip().split(",")
        if len(parts) == 3:
            rows[(parts[0], parts[1])] = float(parts[2])
    return rows


def binary_kib(name):
    return (ROOT / "zig-out" / "bin" / name).stat().st_size / 1024.0


def startup_ms(name, runs=12):
    binary = str(ROOT / "zig-out" / "bin" / name)
    env = dict(os.environ, ZIPUI_HEADLESS="1")
    samples = []
    for _ in range(runs):
        t0 = time.perf_counter()
        subprocess.run([binary], cwd=ROOT, env=env, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        samples.append((time.perf_counter() - t0) * 1000.0)
    return statistics.median(samples)


def _mem_kib(pid):
    """(rss, anonymous, file-backed) in KiB."""
    vals = {"VmRSS": 0, "RssAnon": 0, "RssFile": 0}
    try:
        with open(f"/proc/{pid}/status") as f:
            for line in f:
                key = line.split(":")[0]
                if key in vals:
                    vals[key] = int(line.split()[1])
    except OSError:
        pass
    return vals["VmRSS"], vals["RssAnon"], vals["RssFile"]


def _cpu_ticks(pid):
    with open(f"/proc/{pid}/stat") as f:
        parts = f.read().split()
    return int(parts[13]) + int(parts[14])


def _launch(name):
    env = dict(os.environ)
    if "DISPLAY" not in env:
        return None
    return subprocess.Popen([str(ROOT / "zig-out" / "bin" / name)], cwd=ROOT, env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)


def _stop(p):
    p.terminate()
    try:
        p.wait(timeout=2)
    except subprocess.TimeoutExpired:
        p.kill()
        p.wait()


def mem_mib(name, runs=3):
    rss, anon, fback = [], [], []
    for _ in range(runs):
        p = _launch(name)
        if p is None:
            return {"rss": 0.0, "anon": 0.0, "file": 0.0}
        time.sleep(1.2)
        r, a, f = _mem_kib(p.pid)
        rss.append(r)
        anon.append(a)
        fback.append(f)
        _stop(p)
        time.sleep(0.2)
    return {
        "rss": statistics.median(rss) / 1024.0,
        "anon": statistics.median(anon) / 1024.0,
        "file": statistics.median(fback) / 1024.0,
    }


def idle_cpu_ticks(name, window=3.0, runs=2):
    """CPU ticks consumed while idle; min over runs to dodge pointer motion."""
    best = None
    for _ in range(runs):
        p = _launch(name)
        if p is None:
            return 0
        time.sleep(1.5)
        a = _cpu_ticks(p.pid)
        time.sleep(window)
        b = _cpu_ticks(p.pid)
        _stop(p)
        best = (b - a) if best is None else min(best, b - a)
        time.sleep(0.2)
    return best or 0


def main():
    # Examples are measured as shipped (small, stripped); microbenchmarks
    # run in ReleaseFast for meaningful throughput numbers.
    run(["zig", "build", "-Doptimize=ReleaseSmall"])
    micro = microbenchmarks()

    rows = []

    def add(section, label, value, unit):
        rows.append((section, label, value, unit))

    # Throughput in megapixels/second.
    for key, label in [
        ("fill_1080p", "Solid fill"),
        ("alpha_1080p", "Alpha blend"),
        ("sdf_card_shadow", "SDF card + shadow"),
        ("sdf_card_flat", "SDF card flat"),
        ("gradient_linear_1080p", "Linear gradient"),
        ("gradient_radial_1080p", "Radial glow"),
        ("layer_blit_1080p", "Layer blit"),
    ]:
        add("raster", label, micro[(key, "mpx_s")], "Mpx/s")

    for key, label in [("fill_720p", "720p"), ("fill_1080p", "1080p"),
                       ("fill_1440p", "1440p"), ("fill_4k", "4K")]:
        add("scaling", label, micro[(key, "ms")], "ms")

    add("text", "Body 128 chars", micro[("text_body_128ch", "ms")], "ms")
    add("text", "Heading x3", micro[("text_heading_x3", "ms")], "ms")
    add("text", "100 damage rects", micro[("dirty_100_rects", "ms")], "ms")

    for name in EXAMPLES:
        add("binary", LABELS[name], binary_kib(name), "KiB")
    mem = {}
    for name in EXAMPLES:
        mem[name] = mem_mib(name)
        add("rss", LABELS[name], mem[name]["rss"], "MiB")
    add("rss", "Studio anonymous", mem["example_gallery"]["anon"], "MiB")
    add("rss", "Studio file-backed", mem["example_gallery"]["file"], "MiB")
    for name in EXAMPLES:
        add("startup", LABELS[name], startup_ms(name), "ms")
    for name in EXAMPLES:
        add("cpu", LABELS[name], idle_cpu_ticks(name), "ticks")

    add("static", "Font atlas", micro[("font_atlas", "kib")], "KiB")
    add("static", "DrawCommand", micro[("draw_command", "bytes")], "bytes")
    add("static", "Context", micro[("context", "kib")], "KiB")

    with open(OUT, "w") as f:
        f.write("section,label,value,unit\n")
        for section, label, value, unit in rows:
            f.write(f"{section},{label},{value:.4f},{unit}\n")
    print(f"wrote {OUT} ({len(rows)} rows)")


if __name__ == "__main__":
    main()
