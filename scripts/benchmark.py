#!/usr/bin/env python3
"""Measure path tracing error from actual linear PFM images and CLI render timers."""
import argparse
from collections import defaultdict
from datetime import datetime, timezone
import hashlib
import json
import math
from pathlib import Path
import platform
import statistics
import struct
import subprocess
import tempfile
import threading
import time


SEEDS = (101, 211, 307)
REFERENCE_SEEDS = (8419, 9091)
INTEGRATORS = ("bsdf", "nee", "mis")
LEVELS = (8, 32, 128)
WIDTH, HEIGHT, DEPTH, THREADS = 48, 36, 6, 4
REFERENCE_SPP = 1024
BUDGET_MS = 300


def read_pfm(path):
    with path.open("rb") as stream:
        magic = stream.readline().strip()
        dimensions = tuple(map(int, stream.readline().split()))
        scale = float(stream.readline())
        if magic != b"PF" or dimensions != (WIDTH, HEIGHT) or abs(scale) != 1:
            raise ValueError(f"unexpected HDR header in {path}")
        data = stream.read()
    # Every image is bottom-first. A common row permutation preserves the RGB squared error.
    values = struct.unpack(("<" if scale < 0 else ">") + f"{WIDTH * HEIGHT * 3}f", data)
    if not all(math.isfinite(x) for x in values):
        raise ValueError(f"non-finite HDR image in {path}")
    return values


def mse(left, right):
    return math.fsum((a - b) ** 2 for a, b in zip(left, right)) / len(left)


def text_command(args):
    result = subprocess.run(args, capture_output=True, text=True, check=False)
    return result.stdout.strip() if result.returncode == 0 else ""


class LoadMonitor:
    """Observe other CPU work from process snapshots without changing its scheduling."""
    def __init__(self):
        self.stop = threading.Event()
        self.observations = 0
        self.peaks = defaultdict(float)
        self.heavy = {}
        self.status = "sampled"
        self.thread = threading.Thread(target=self.monitor, daemon=True)

    def monitor(self):
        if platform.system() not in ("Darwin", "Linux"):
            self.status = "process list unavailable on this platform"
            return
        try:
            while True:
                snapshot = text_command(["ps", "-A", "-o", "pcpu=,comm="])
                if not snapshot:
                    self.status = "process-list permissions unavailable"
                    return
                self.observations += 1
                for line in snapshot.splitlines():
                    fields = line.strip().split(maxsplit=1)
                    if len(fields) != 2:
                        continue
                    name = Path(fields[1]).name.strip("()")
                    cpu = float(fields[0])
                    if name == "pt_cli" or cpu < 10:
                        continue
                    self.peaks[name] = max(self.peaks[name], cpu)
                    if cpu >= 20 and any(word in name.lower() for word in
                                         ("clang", "g++", "gcc", "cmake", "ninja", "fluidlab",
                                          "renderlab", "pt_viewer", "tiny2d")):
                        self.heavy[name] = self.peaks[name]
                if self.stop.wait(2):
                    return
        except (ValueError, OSError) as exc:
            self.status = str(exc)

    def finish(self):
        self.stop.set()
        self.thread.join()
        peaks = sorted(self.peaks.items(), key=lambda pair: -pair[1])
        return {"status": self.status, "observations": self.observations,
                "observed_build_or_render_processes_above_20_percent": self.heavy,
                "other_process_peaks_percent_one_core": dict(peaks[:10])}


def measure(cli, stage_dir, expected_sha):
    rows = []
    counter = 0

    def render(group, integrator, accel, seed, spp, budget=None):
        nonlocal counter
        counter += 1
        label = f"{group}-{integrator}-{accel}-{seed}-{spp}"
        image = stage_dir / (label + ".pfm")
        options = ["--headless", "--scene", "lab", "--width", str(WIDTH), "--height", str(HEIGHT),
                   "--max-depth", str(DEPTH), "--threads", str(THREADS), "--seed", str(seed),
                   "--integrator", integrator, "--accel", accel, "--spp", str(spp)]
        if budget:
            options.extend(["--time-ms", str(budget)])
        print(f"[{counter}] {label}", flush=True)
        start = time.perf_counter()
        subprocess.run([cli, *options, "--output", image], check=True, stdout=subprocess.DEVNULL)
        process_seconds = time.perf_counter() - start
        meta = json.loads(image.with_suffix(".json").read_text())
        actual = meta["spp"]
        expected = {"source_sha": expected_sha, "configuration": "Release", "scene": "lab",
                    "width": WIDTH, "height": HEIGHT, "threads": THREADS, "max_depth": DEPTH,
                    "integrator": integrator, "accel": accel, "seed": seed, "target_spp": spp,
                    "time_ms": budget or 0}
        if any(meta.get(key) != value for key, value in expected.items()):
            raise ValueError(f"unexpected render settings: {meta}")
        if (budget is None and actual != spp) or not 0 < actual <= spp:
            raise ValueError(f"wrong completed sample count: {meta}")
        if budget and actual < spp and meta["seconds"] + 0.001 < budget / 1000:
            raise ValueError(f"timer stopped earlier than its requested budget: {meta}")
        if meta["seconds"] <= 0 or abs(meta["samples_per_second"] * meta["seconds"]
                                       / (WIDTH * HEIGHT * actual) - 1) > 0.001:
            raise ValueError(f"inconsistent throughput: {meta}")
        row = {"group": group, "cli_options": options, "seed": seed, "integrator": integrator,
               "accel": accel, "budget_ms": budget, "pfm": image.name,
               "pfm_sha256": hashlib.sha256(image.read_bytes()).hexdigest(),
               "process_seconds": process_seconds, "metadata": meta}
        rows.append(row)
        return row, read_pfm(image)

    references = [render("reference", "mis", "sah", seed, REFERENCE_SPP)[1]
                  for seed in REFERENCE_SEEDS]
    reference = tuple((x + y) * 0.5 for x, y in zip(*references))
    floor_mse = mse(*references) / 4
    baseline = None
    # Cycle estimator order across seeds to distribute warm-up and thermal drift.
    for i, seed in enumerate(SEEDS):
        order = INTEGRATORS[i:] + INTEGRATORS[:i]
        for level in LEVELS:
            for integrator in order:
                row, image = render("fixed", integrator, "sah", seed, level)
                row["mse"] = mse(image, reference)
                row["rmse"] = math.sqrt(row["mse"])
                if seed == SEEDS[0] and level == 32 and integrator == "mis":
                    baseline = image
        for integrator in order:
            row, image = render("timed", integrator, "sah", seed, 10000000, BUDGET_MS)
            row["mse"] = mse(image, reference)
            row["rmse"] = math.sqrt(row["mse"])
    for accel in ("brute", "equal"):
        row, image = render("acceleration", "mis", accel, SEEDS[0], 32)
        row["max_abs_diff_from_sah"] = max(abs(x - y) for x, y in zip(image, baseline))
        if row["max_abs_diff_from_sah"] != 0:
            raise ValueError(f"accelerator changed reference pixels: {row}")
    return rows, floor_mse


def report(data):
    rows = data["runs"]
    def average(group, key):
        return statistics.mean(row["metadata"][key] for row in group)
    lines = [
        "# CPU 性能与收敛实验", "",
        f"测试平台为 {data['cpu']}，{data['platform']}，{data['machine']}。Release 二进制内嵌的源码 SHA 为 "
        f"`{data['source_sha']}`。计时单位为秒。下表取自同一轮连续运行。", "",
        "Sampling & BVH Lab 使用 48 × 36 像素、深度 6、4 个工作线程与确定性像素采样。三个观测 seed 为 "
        "101、211、307。同一个 seed 在不同 spp 下共享样本前缀。表中误差是线性浮点 RGB 三通道、全部像素的平均平方误差及其平方根。"
        "参考图是两个不同 seed（8419、9091）各 1024 spp 的 MIS 图逐像素平均。", "",
        f"两张参考图的线性 MSE 除以 4 得到平均参考图自身的方差估计 {data['estimated_reference_mse']:.6g}。"
        "有限参考也含噪声。物理均值的独立验证见积分器测试。", "",
        "## 固定 spp", "",
        "每行汇总三个 seed。CPU 时间是完整图像采样的平均墙钟时间，吞吐率为各次 samples/s 的算术平均。"
        "启动、BVH 构建、PFM/PNG/JSON 写入另记在原始数据或进程总耗时中。RMSE 后的 ± 表示跨 seed 样本标准差。", "",
        "| 模式 | spp | CPU 秒 | samples/s | MSE | RMSE ± SD |",
        "|---|---:|---:|---:|---:|---:|"]
    for mode in INTEGRATORS:
        for level in LEVELS:
            group = [r for r in rows if r["group"] == "fixed" and r["integrator"] == mode
                     and r["metadata"]["spp"] == level]
            errors = [r["rmse"] for r in group]
            lines.append(f"| {mode} | {level} | {average(group, 'seconds'):.4f} | "
                         f"{average(group, 'samples_per_second'):,.0f} | "
                         f"{statistics.mean(r['mse'] for r in group):.6g} | "
                         f"{statistics.mean(errors):.5f} ± {statistics.stdev(errors):.5f} |")
    lines += ["", "## 固定时间", "",
              "目标为每幅 300 ms。程序在整幅 pass 边界检查时限并保留实际完成的 spp。表中依 seed 顺序列出实际 spp 和采样墙钟时间。"
              "同一 pass 内的工作会造成越限，系统调度也会影响计时。", "",
              "| 模式 | 实际 spp | 实际毫秒 | 平均 MSE | 平均 RMSE ± SD |", "|---|---|---|---:|---:|"]
    for mode in INTEGRATORS:
        group = [r for r in rows if r["group"] == "timed" and r["integrator"] == mode]
        counts = ", ".join(str(r["metadata"]["spp"]) for r in group)
        times = ", ".join(f"{r['metadata']['seconds'] * 1000:.1f}" for r in group)
        errors = [r["rmse"] for r in group]
        lines.append(f"| {mode} | {counts} | {times} | {statistics.mean(r['mse'] for r in group):.6g} | "
                     f"{statistics.mean(errors):.5f} ± {statistics.stdev(errors):.5f} |")
    lines += ["", "## BVH 成本", "",
              "同场景、seed 101、MIS、32 spp。三份 PFM 在此平台和构建逐元素一致。索引内存含数组容量。"
              "构建期临时数组另占空间。box tests 计入被剔除的节点。", "",
              "| 模式 | CPU 秒 | samples/s | 构建 ms | 索引字节 | box tests | 图元测试 |",
              "|---|---:|---:|---:|---:|---:|---:|"]
    accel_rows = [r for r in rows if r["group"] == "acceleration"]
    accel_rows.append(next(r for r in rows if r["group"] == "fixed" and r["integrator"] == "mis"
                           and r["seed"] == SEEDS[0] and r["metadata"]["spp"] == 32))
    for row in accel_rows:
        m = row["metadata"]
        lines.append(f"| {row['accel']} | {m['seconds']:.4f} | {m['samples_per_second']:,.0f} | "
                     f"{m['build_ms']:.5f} | {m['bvh_bytes']:,} | {m['nodes']:,} | {m['primitive_tests']:,} |")
    load = data["other_load"]
    heavy = load["observed_build_or_render_processes_above_20_percent"]
    if heavy:
        observation = "采样期间观察到并发构建或渲染负载，计时存在干扰：" + ", ".join(heavy)
    elif load["status"] != "sampled":
        observation = "进程负载采样不可用，外部干扰程度未知。"
    else:
        observation = f"{load['observations']} 次进程快照中，没有观察到占用超过单核 20% 的其他已知渲染或构建程序。"
    lines += ["", "## 复现与计时范围", "", observation + " 原始 JSON 保留其他程序的 CPU 峰值。"
              "桌面系统的短任务、温度和调度仍可能改变结果。", "",
              "下列命令会在 build 下保留每次试验的 PFM、显示 PNG 和渲染元数据。每次创建独立运行目录。"
              "使用原始 SHA 对应的 Release 二进制可复核固定 spp 图。固定时长模式允许实际 spp 随负载变化。", "",
              "```sh", "python3 scripts/benchmark.py --cli build/release/pt_cli \\",
              f"  --expected-sha {data['source_sha']}", "```", "",
              "逐次参数、输出 SHA-256、深度截断计数、进程总耗时和 CLI 计时见 [原始数据](evidence/benchmark.json)。"
              "本节实验均由 headless CLI 运行。真实窗口的纹理上传和显示计时见[窗口验证](viewer.md)。", ""]
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cli", type=Path, required=True)
    parser.add_argument("--expected-sha", required=True, help="full source SHA built into the Release CLI")
    parser.add_argument("--output-root", type=Path, default=Path("build/benchmarks"))
    parser.add_argument("--json", type=Path, help="additional copy of the raw JSON")
    parser.add_argument("--report", type=Path, help="additional copy of the Markdown report")
    args = parser.parse_args()
    cli = args.cli.resolve(strict=True)
    if text_command([cli, "--version"]).split()[:2] != [args.expected_sha, "Release"]:
        parser.error("CLI --version must match --expected-sha and Release")
    args.output_root.mkdir(parents=True, exist_ok=True)
    run_dir = Path(tempfile.mkdtemp(prefix="lab-", dir=args.output_root))
    monitor = LoadMonitor()
    monitor.thread.start()
    start_utc = datetime.now(timezone.utc).isoformat()
    try:
        rows, reference_mse = measure(cli, run_dir, args.expected_sha)
    finally:
        other_load = monitor.finish()
    cpu = platform.processor()
    if platform.system() == "Darwin":
        cpu = text_command(["sysctl", "-n", "machdep.cpu.brand_string"]) or cpu
    data = {"start_utc": start_utc, "cpu": cpu, "machine": platform.machine(),
            "platform": platform.platform(), "source_sha": args.expected_sha,
            "binary_sha256": hashlib.sha256(cli.read_bytes()).hexdigest(), "other_load": other_load,
            "estimated_reference_mse": reference_mse, "runs": rows}
    raw = json.dumps(data, indent=2, ensure_ascii=False) + "\n"
    summary = report(data)
    for path, content in ((run_dir / "benchmark.json", raw), (run_dir / "PERFORMANCE.md", summary),
                          (args.json, raw), (args.report, summary)):
        if path:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(content, encoding="utf-8")
    print(run_dir)


if __name__ == "__main__":
    main()
