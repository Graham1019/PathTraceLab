"""Compare paired CPU/Metal linear HDR renders. Run under the outer lab GPU lock."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import math
from pathlib import Path
import statistics
import struct
import subprocess
import sys
import tempfile


WIDTH, HEIGHT, SPP, DEPTH = 32, 24, 16, 6
SEEDS = (101, 211, 307, 401, 503, 607, 709, 809)
ESTIMATORS = ("bsdf", "nee", "mis")
# Predetermined top-left image coordinates, half-open [x0,y0,x1,y1).
REGIONS = {
    "cornell": {"left_wall": (4, 8, 10, 17), "right_wall": (23, 8, 29, 17)},
    "gallery": {"copper": (6, 10, 13, 18), "glass": (13, 8, 20, 17)},
    "lab": {"near_ridges": (9, 13, 24, 19), "far_ridges": (11, 7, 23, 12)},
}
FULL = (0, 0, WIDTH, HEIGHT)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def identity(executable):
    output = subprocess.check_output([executable, "--version"], text=True).split()
    require(len(output) == 2 and len(output[0]) == 40 and
            all(c in "0123456789abcdef" for c in output[0]), f"invalid CLI identity {output}")
    return {"source_sha": output[0], "configuration": output[1]}


def read_pfm(path):
    data = path.read_bytes()
    magic, dims, scale, raster = data.split(b"\n", 3)
    require(magic == b"PF" and dims.split() == [str(WIDTH).encode(), str(HEIGHT).encode()]
            and float(scale) == -1, f"unexpected PFM header in {path}")
    samples = struct.unpack(f"<{WIDTH * HEIGHT * 3}f", raster)
    require(all(math.isfinite(v) and v >= 0 for v in samples), f"invalid linear RGB in {path}")
    require(max(samples) > 0, f"black image in {path}")
    rows = [samples[y * WIDTH * 3:(y + 1) * WIDTH * 3] for y in reversed(range(HEIGHT))]
    return rows, hashlib.sha256(data).hexdigest()


def measure_regions(rows, regions):
    values = {}
    for name, (left, top, right, bottom) in regions.items():
        count = (right - left) * (bottom - top)
        for channel, letter in enumerate("rgb"):
            total = math.fsum(rows[y][3 * x + channel] for y in range(top, bottom)
                              for x in range(left, right))
            values[f"{name}.{letter}"] = total / count
    return values


def render(out, executable, version, backend, scene, estimator, seed, development_shader):
    prefix = Path(scene, estimator, str(seed), backend)
    (out / prefix).parent.mkdir(parents=True, exist_ok=True)
    output = (out / prefix).with_suffix(".pfm")
    command = [str(executable), "--headless", "--scene", scene, "--integrator", estimator,
               "--width", str(WIDTH), "--height", str(HEIGHT), "--spp", str(SPP),
               "--seed", str(seed), "--max-depth", str(DEPTH), "--accel", "sah", "--output", str(output)]
    command += ["--threads", "2"] if backend == "cpu" else ["--batch", "4"]
    if backend == "metal" and development_shader:
        command += ["--development-shader", str(development_shader)]
    result = subprocess.run(command, cwd=out, capture_output=True, text=True)
    log = prefix.with_suffix(".log")
    (out / log).write_text(result.stdout + "\n" + result.stderr, encoding="utf-8")
    row = dict(backend=backend, scene=scene, estimator=estimator, seed=seed, command=command,
               exit_code=result.returncode, log=str(log), pfm=str(prefix.with_suffix(".pfm")),
               metadata=str(prefix.with_suffix(".json")))
    try:
        require(result.returncode == 0, f"{backend} render failed; see {log}")
        metadata = json.loads((out / row["metadata"]).read_text(encoding="utf-8"))
        expected = {**version, "scene": scene, "integrator": estimator, "width": WIDTH, "height": HEIGHT,
                    "spp": SPP, "target_spp": SPP, "max_depth": DEPTH, "seed": seed, "accel": "sah",
                    "yaw": 0, "pitch": 0, "zoom": 1, "gallery_roughness": 0.27,
                    "time_ms": 0, "display_exposure_ev": 0}
        if backend == "metal":
            expected.update(backend="metal", path_samples=WIDTH * HEIGHT * SPP, nonfinite_count=0,
                            accumulation="float32-linear-rgb", generation=1)
            row["device"] = metadata["device"]
        else:
            expected.update(threads=2)
            require(metadata.get("backend", "cpu") == "cpu", "wrong CPU backend metadata")
        for key, value in expected.items():
            require(metadata.get(key) == value, f"{row['metadata']}: {key}={metadata.get(key)!r}, expected {value!r}")
        pixels, row["pfm_sha256"] = read_pfm(output)
        row["linear_means"] = measure_regions(pixels, {"full": FULL, **REGIONS[scene]})
    except (ValueError, KeyError, OSError, struct.error) as exc:
        row["failure"] = str(exc)
    return row


def student_critical(alpha):
    """Two-sided t quantile for the eight independent seed clusters (7 d.f.).

    Substitute x=sqrt(7)*tan(theta) into the t density. Its normalized integral
    becomes that of cos(theta)^6. Integration by parts gives this recurrence.
    """
    def integral(theta):
        total = theta
        for power in (2, 4, 6):
            boundary = math.sin(theta) * math.cos(theta) ** (power - 1)
            total = (boundary + (power - 1) * total) / power
        return total
    target = (1 - alpha) * integral(math.pi / 2)
    low, high = 0, math.pi / 2
    for _ in range(60):
        mid = (low + high) / 2
        if integral(mid) < target:
            low = mid
        else:
            high = mid
    return math.sqrt(7) * math.tan((low + high) / 2)


def interval(mean, se, critical):
    return [mean - critical * se, mean + critical * se]


def compare(rows):
    indexed = {(r["scene"], r["estimator"], r["backend"], r["seed"]): r for r in rows}
    tests = len(ESTIMATORS) * sum((1 + len(regions)) * 3 for regions in REGIONS.values())
    t95, t_family = student_critical(0.05), student_critical(0.05 / tests)
    comparisons = []
    for scene, regions in REGIONS.items():
        for estimator in ESTIMATORS:
            for region in ("full", *regions):
                for channel in "rgb":
                    key = f"{region}.{channel}"
                    def observations(backend):
                        return [indexed[scene, estimator, backend, seed]["linear_means"][key] for seed in SEEDS]
                    cpu, gpu = observations("cpu"), observations("metal")
                    delta = [b - a for a, b in zip(cpu, gpu)]
                    cpu_mean, gpu_mean, bias = map(statistics.mean, (cpu, gpu, delta))
                    cpu_se, gpu_se, paired_se = [statistics.stdev(v) / math.sqrt(len(SEEDS))
                                                 for v in (cpu, gpu, delta)]
                    # Engineering allowance for stable FP32 operations per bounce and
                    # sequential sum/resolve. Branching differences enter the paired SE.
                    scale = max(abs(cpu_mean), abs(gpu_mean), 0.01)
                    floor = (64 * (DEPTH + 1) + SPP + 1) * (2 ** -23) * scale
                    limit = t_family * paired_se + floor
                    comparisons.append(dict(scene=scene, estimator=estimator, measure=key, n=len(SEEDS),
                        cpu_mean=cpu_mean, cpu_ci95=interval(cpu_mean, cpu_se, t95),
                        metal_mean=gpu_mean, metal_ci95=interval(gpu_mean, gpu_se, t95),
                        metal_minus_cpu=bias, paired_se=paired_se, paired_ci95=interval(bias, paired_se, t95),
                        paired_simultaneous_ci=interval(bias, paired_se, t_family),
                        float_floor=floor, allowed_abs_delta=limit, passed=abs(bias) <= limit,
                        all_reference_seeds_zero=not any(cpu)))
    return comparisons, t_family


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cpu", type=Path, required=True)
    parser.add_argument("--metal", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--development-shader", type=Path)
    args = parser.parse_args()
    exes = {b: getattr(args, b).resolve(strict=True) for b in ("cpu", "metal")}
    versions = {b: identity(path) for b, path in exes.items()}
    require(versions["cpu"] == versions["metal"], "CPU and Metal must report matching source SHA and configuration")
    shader = args.development_shader.resolve(strict=True) if args.development_shader else None
    args.out.mkdir(parents=True, exist_ok=True)
    out = Path(tempfile.mkdtemp(prefix="mt3-scenes-", dir=args.out.resolve()))
    print(f"MT3 scene evidence: {out}", flush=True)
    rows = []
    report = dict(start_utc=datetime.now(timezone.utc).isoformat(), identity=versions,
        executable_sha256={name: hashlib.sha256(path.read_bytes()).hexdigest() for name, path in exes.items()},
        development_shader=str(shader) if shader else None, seeds=SEEDS, width=WIDTH, height=HEIGHT,
        spp=SPP, max_depth=DEPTH, top_left_regions={s: {"full": FULL, **rs} for s, rs in REGIONS.items()},
        cpu_precision="binary64 integration, binary32 PFM export",
        metal_precision="binary32 integration and accumulation, binary32 PFM export",
        method="Each observation is one image/channel/region mean. The independent units are eight seeds. "
               "Confidence intervals are two-sided Student t approximations across seeds. Acceptance tests "
               "the paired Metal-minus-CPU difference against a Bonferroni simultaneous 95% interval "
               "plus a float roundoff allowance. Sparse paths reduce power; an interval including zero "
               "indicates consistency at this sample budget, not exact equivalence.", rows_file="rows.jsonl")
    # Persist each command and output individually, including a failed or truncated render.
    with (out / "rows.jsonl").open("w", encoding="utf-8") as stream:
        for scene in REGIONS:
            for estimator in ESTIMATORS:
                for seed in SEEDS:
                    for backend in ("cpu", "metal"):
                        row = render(out, exes[backend], versions[backend], backend, scene, estimator, seed, shader)
                        stream.write(json.dumps(row, allow_nan=False) + "\n")
                        stream.flush()
                        rows.append(row)
                        if "failure" in row:
                            report.update(passed=False, completed=False, runs=len(rows), failure=row["failure"])
                            (out / "summary.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
                            raise RuntimeError(row["failure"])
    metrics, critical = compare(rows)
    failures = [r for r in metrics if not r["passed"]]
    report.update(passed=not failures, completed=True, runs=len(rows), comparisons=metrics,
                  devices=sorted({r["device"] for r in rows if "device" in r}),
                  t_family=critical, failed_comparisons=len(failures))
    summary = out / "summary.json"
    summary.write_text(json.dumps(report, indent=2, allow_nan=False) + "\n", encoding="utf-8")
    print(json.dumps({"summary": str(summary), "observations": len(rows),
                      "comparisons": len(metrics), "failed": len(failures)}))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
