"""Measure CPU/Metal exports, isolated command buffers, and fixed-time HDR error."""
import argparse
import array
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import platform
import statistics
import subprocess
import sys
import tempfile
import threading
import time

from with_lab_lock import BUSY, LOCK_DIR, OWNER_ENV


WORKLOADS = (("lab", 48, 36), ("gallery", 640, 480), ("gallery", 1280, 720))
SEEDS = (101, 211, 307)
CPU_THREADS, DEPTH, SPP, BUDGET_MS = 6, 6, 8, 300
REFERENCE_SPP = 1024


class Interference(Exception):
    pass


def require(ok, msg):
    if not ok:
        raise RuntimeError(msg)


def now():
    return datetime.now(timezone.utc).isoformat()


def dump(path, value):
    path.write_text(json.dumps(value, indent=2, ensure_ascii=False, allow_nan=False) + "\n", encoding="utf-8")


def sha(path):
    h = hashlib.sha256()
    with path.open("rb") as f:
        for block in iter(lambda: f.read(1024 * 1024), b""):
            h.update(block)
    return h.hexdigest()


def optional_command(*command):
    result = subprocess.run(command, text=True, capture_output=True)
    return dict(command=command, exit_code=result.returncode, text=(result.stdout+result.stderr).strip())


def lock_receipt():
    owner = os.environ.get(OWNER_ENV, "")
    pid, _, mode = owner.partition(":")
    require(mode == "benchmark" and pid.isdecimal() and int(pid) == os.getppid(),
            "run as the direct child of scripts/with_lab_lock.py benchmark")
    inherited = {}
    for name in ("host-load.lock", "gpu-validation.lock"):
        inode = (LOCK_DIR / name).stat()
        for entry in os.listdir("/dev/fd"):
            try:
                stat = os.fstat(int(entry))
            except (ValueError, OSError):
                continue
            if (stat.st_dev, stat.st_ino) == (inode.st_dev, inode.st_ino):
                inherited[name] = {"fd": int(entry), "inode": inode.st_ino, "device": inode.st_dev}
                break
        require(name in inherited, f"missing inherited lock descriptor for {name}")
    return dict(owner_pid=int(pid), process_group=os.getpgrp(), mode=mode, inherited=inherited)


def process_scan():
    command = ["ps", "-A", "-o", "pid=,pgid=,pcpu=,comm="]
    result = subprocess.run(command, check=True, capture_output=True, text=True)
    editors = {"unity", "unrealeditor", "ue4editor", "pt_viewer", "pt_metal_viewer",
               "pbr_renderlab", "pbr_viewer", "renderlab", "tiny2d-showcase", "fluidlab"}
    disruptive, observed = [], []
    for line in result.stdout.splitlines():
        fields = line.strip().split(maxsplit=3)
        if len(fields) != 4 or int(fields[1]) == os.getpgrp():
            continue
        pid, name, cpu = int(fields[0]), Path(fields[3]).name, float(fields[2])
        lower = name.lower()
        editor = lower in editors or lower.startswith(("unrealeditor-", "ue4editor-"))
        build = lower in {"clang", "clang++", "clang-cc", "cc1", "metal", "metallib", "ninja",
                          "swift-frontend", "shadercompileworker"} and cpu >= 25
        if editor or build or cpu >= 25:
            record = dict(pid=pid, process=name, cpu_percent=cpu)
            observed.append(record)
            if editor or build:
                disruptive.append(record)
    return dict(utc=now(), disruptive=disruptive, high_cpu_or_editor=observed)


class Monitor:
    def __init__(self, path):
        self.path = path
        self.blocked = threading.Event()
        self.stopping = threading.Event()
        self.last = None
        self.previous_heavy = set()
        self.thread = threading.Thread(target=self.loop, daemon=True)

    def sample(self, file):
        try:
            observation = process_scan()
            heavy = {p["pid"] for p in observation["high_cpu_or_editor"] if p["cpu_percent"] >= 100}
            observation["persistent_external_core_load_pids"] = sorted(heavy & self.previous_heavy)
            self.previous_heavy = heavy
        except (OSError, ValueError, subprocess.CalledProcessError) as exc:
            observation = dict(utc=now(), error=str(exc))
        file.write(json.dumps(observation) + "\n")
        file.flush()
        if observation.get("disruptive") or observation.get("persistent_external_core_load_pids") or "error" in observation:
            self.last = observation
            self.blocked.set()

    def loop(self):
        with self.path.open("a", encoding="utf-8") as file:
            while not self.stopping.wait(2):
                self.sample(file)

    def start(self):
        with self.path.open("w", encoding="utf-8") as file:
            self.sample(file)
        self.thread.start()
        self.check()

    def check(self):
        if self.blocked.is_set():
            raise Interference(f"external activity or process monitor unavailable: {self.last}")

    def finish(self):
        self.stopping.set()
        if self.thread.is_alive():
            self.thread.join()


def pfm(path, size, pixels=False):
    width, height = size
    with path.open("rb") as f:
        require(f.readline().strip() == b"PF" and f.readline().split() == [str(width).encode(), str(height).encode()]
                and float(f.readline()) == -1, f"invalid RGB32F PFM header: {path}")
        require(path.stat().st_size-f.tell() == 12*width*height, f"truncated PFM: {path}")
        if not pixels:
            return None
        data = array.array("f")
        data.fromfile(f, width*height*3)
    if sys.byteorder != "little":
        data.byteswap()
    require(all(math.isfinite(v) and v >= 0 for v in data), "invalid linear RGB sample")
    # Materialize the file's bottom-up scanlines as top-down image coordinates.
    return [v for y in reversed(range(height)) for v in data[3*y*width:3*(y+1)*width]]


def mse(a, b):
    require(len(a) == len(b) and a, "mismatched HDR image sizes")
    return math.fsum((x-y)**2 for x,y in zip(a,b))/len(a)


def describe(values):
    good = sorted(x for x in values if x is not None and math.isfinite(x))
    if not good:
        return dict(n=0, median=None, p95=None)
    return dict(n=len(good), median=statistics.median(good), p95=good[math.ceil(0.95*len(good))-1])


def gpu_time(value):
    return value if value is not None and value > 0 and math.isfinite(value) else None


class Experiment:
    def __init__(self, args, out, monitor):
        self.args, self.out, self.monitor = args, out, monitor
        self.exes = dict(cpu=args.cpu.resolve(strict=True), metal=args.metal.resolve(strict=True))
        self.rows, self.thermals = [], []
        self.thermal_start = None

    def thermal(self, stage):
        status = json.loads(subprocess.check_output([self.exes["metal"], "--device"], text=True))
        require(status.get("source_sha") == self.args.expected_sha and status.get("device_available"),
                "Metal device probe identity/availability")
        state = status.get("thermal_state", "unknown")
        self.thermals.append(dict(stage=stage, utc=now(), **status))
        dump(self.out/"device-history.json", self.thermals)
        if state in ("serious", "critical") or (state != "unknown" and self.thermal_start not in (None,"unknown",state)):
            raise Interference(f"thermal state changed or high at {stage}: {self.thermal_start} -> {state}")
        if self.thermal_start is None:
            self.thermal_start = state
        return status

    def render(self, workload, variant, phase, rep, seed, spp=SPP, budget=0):
        self.monitor.check()
        scene, w, h = workload
        backend = "cpu" if variant in ("cpu","reference") else "metal"
        batch = 1 if variant in ("batch1","budget_metal") else 4
        detailed = variant in ("batch1","batch4","display")
        label = f"{len(self.rows):03}-{scene}-{w}x{h}-{variant}-{phase}-r{rep}"
        dest = self.out/"renders"/label
        dest.mkdir(parents=True)
        image = dest/"film.pfm"
        command = [str(self.exes[backend]), "--headless", "--scene", scene, "--integrator", "mis", "--accel", "sah",
                   "--width", str(w), "--height", str(h), "--max-depth", str(DEPTH), "--seed", str(seed),
                   "--spp", str(spp), "--output", str(image)]
        if backend == "cpu":
            command += ["--threads", str(CPU_THREADS)]
        else:
            command += ["--batch", str(batch)]
            if detailed:
                command += ["--timings"]
            if variant == "display":
                command += ["--profile-display","1"]
            if self.args.development_shader:
                command += ["--development-shader",str(self.args.development_shader)]
        if budget:
            command += ["--time-ms",str(budget)]
        start_utc = now()
        start = time.perf_counter_ns()
        result = subprocess.run(command, cwd=dest, capture_output=True, text=True)
        wall_ms = (time.perf_counter_ns()-start)*1e-6
        row = dict(label=label, backend=backend, variant=variant, phase=phase, rep=rep, scene=scene,
                   width=w,height=h,seed=seed,target_spp=spp,budget_ms=budget, command=command, start_utc=start_utc,
                   exit_code=result.returncode, external_process_wall_ms=wall_ms, files={})
        self.rows.append(row)
        (dest/"stdout.log").write_text(result.stdout,encoding="utf-8")
        (dest/"stderr.log").write_text(result.stderr,encoding="utf-8")
        try:
            require(result.returncode==0, f"render failed: {label}, see {dest/'stderr.log'}")
            meta = json.loads(result.stdout)
            persisted = json.loads((dest/"film.json").read_text())
            expected = dict(scene=scene,width=w,height=h,source_sha=self.args.expected_sha,configuration="Release",
                            integrator="mis",accel="sah",max_depth=DEPTH,seed=seed,target_spp=spp,time_ms=budget,
                            yaw=0,pitch=0,zoom=1,gallery_roughness=0.27,display_exposure_ev=0)
            if backend=="metal":
                expected.update(backend="metal",nonfinite_count=0,accumulation="float32-linear-rgb",
                                summation="kahan",film_storage_bytes=w*h*28+16)
            else:
                expected.update(threads=CPU_THREADS)
            for key,value in expected.items():
                require(meta.get(key)==value and persisted.get(key)==value, f"{label}: wrong metadata {key}")
            actual = meta["spp"]
            require(actual == persisted["spp"] and (actual == spp if not budget else 0 < actual < spp),
                    f"{label}: missing work or budget cap reached")
            pfm(image, (w,h))
            for name in ("film.pfm","film.png","film.json","stdout.log","stderr.log"):
                path = dest/name
                row["files"][name] = dict(path=str(path.relative_to(self.out)),bytes=path.stat().st_size,sha256=sha(path))
            row.update(actual_spp=actual,path_samples=w*h*actual,metadata=meta)
            if backend=="metal":
                require(meta["path_samples"] == row["path_samples"], "path sample workload mismatch")
            if detailed:
                cursor = 0
                for p in meta["passes"]:
                    require(p["first_sample"]==cursor and 0 < p["batch"] <= batch, "pass coverage mismatch")
                    cursor += p["batch"]
                require(cursor==actual, "trace batches do not cover all samples")
            if variant=="display":
                require("gpu_display_cb_ms" in meta, "missing isolated display command timing")
            self.monitor.check()
            row["valid"] = True
            return row
        except BaseException as exc:
            row.update(valid=False,error=str(exc))
            raise
        finally:
            with (self.out/"rows.jsonl").open("a",encoding="utf-8") as stream:
                stream.write(json.dumps(row,allow_nan=False)+"\n")

    def fixed(self, workload):
        name = f"{workload[0]}-{workload[1]}x{workload[2]}"
        self.thermal(name+" preflight")
        variants = ["cpu", "metal", "batch1", "batch4", "display"]
        for v in variants:
            self.render(workload,v,"first_process_warmup",0,SEEDS[0])
        self.thermal(name+" warmup complete")
        pairs = []
        for rep in range(1,4):
            seed = SEEDS[0]
            # Rotate variant order to avoid assigning one variant the same thermal/order position.
            order = variants[(rep-1)*2:] + variants[:(rep-1)*2]
            rows = {v:self.render(workload,v,"measured",rep,seed) for v in order}
            hashes = {rows[v]["files"]["film.pfm"]["sha256"] for v in ("metal","batch1","batch4","display")}
            require(len(hashes)==1, f"{name} rep {rep}: batch/instrumentation changed HDR")
            a, b = rows["batch1"]["metadata"]["passes"], rows["batch4"]["metadata"]["passes"]
            def total_gpu(passes):
                data = [gpu_time(p["gpu_trace_cb_ms"]) for p in passes]
                return sum(data) if all(v is not None for v in data) else None
            a_gpu,b_gpu = total_gpu(a),total_gpu(b)
            pairs.append(dict(seed=seed,pfm_sha256=hashes.pop(),
                batch1_gpu_total_ms=a_gpu,batch4_gpu_total_ms=b_gpu,
                batch1_over_batch4_gpu=a_gpu/b_gpu if a_gpu and b_gpu else None,
                batch1_trace_wall_ms=rows["batch1"]["metadata"]["trace_loop_wall_ms"],
                batch4_trace_wall_ms=rows["batch4"]["metadata"]["trace_loop_wall_ms"],
                equal_work_process_wall_cpu_over_metal=rows["cpu"]["external_process_wall_ms"]/rows["metal"]["external_process_wall_ms"]))
            self.thermal(f"{name} measured rep {rep} complete")
            print(f"{name}: measured repeat {rep}/3",flush=True)
        measured = [r for r in self.rows if r["phase"]=="measured" and (r["scene"],r["width"],r["height"])==workload]
        def variant_rows(v):
            return [r for r in measured if r["variant"]==v]
        summary = dict(workload=list(workload), paired=pairs, per_variant={})
        for v in variants:
            rows = variant_rows(v)
            m = [r["metadata"] for r in rows]
            item = {"external_process_wall_ms":describe(r["external_process_wall_ms"] for r in rows)}
            cold = next(r for r in self.rows if r["variant"] == v and r["phase"] == "first_process_warmup"
                        and (r["scene"],r["width"],r["height"]) == workload)
            item["first_observed_process_wall_ms"] = cold["external_process_wall_ms"]
            if v=="cpu":
                item.update(cpu_sampling_wall_ms=describe(1000*meta["seconds"] for meta in m),
                            cpu_bvh_ms=describe(meta["build_ms"] for meta in m))
            else:
                for key in ("pipeline_ms","cpu_pack_ms","cpu_bvh_ms","upload_ms","allocation_ms","clear_wall_ms",
                            "trace_loop_wall_ms","readback_wall_ms","cpu_resolve_ms","save_wall_ms","cli_wall_ms"):
                    item[key]=describe(meta[key] for meta in m)
                if v=="display":
                    item["gpu_display_cb_ms"]=describe(gpu_time(meta["gpu_display_cb_ms"]) for meta in m)
                if v in ("batch1","batch4"):
                    for key in ("cpu_encode_ms","cpu_submit_ms","gpu_trace_cb_ms","trace_cb_encode_submit_wait_wall_ms"):
                        def samples(group):
                            return [gpu_time(p[key]) if key=="gpu_trace_cb_ms" else
                                    (p.get(key, p.get("submit_to_complete_wall_ms")) if key=="trace_cb_encode_submit_wait_wall_ms" else p[key])
                                    for meta in m for p in group(meta["passes"])]
                        item["first_pass_"+key]=describe(samples(lambda ps:ps[:1]))
                        item["later_pass_"+key]=describe(samples(lambda ps:ps[1:]))
            summary["per_variant"][v]=item
        summary["cpu_over_metal_process_wall"]=describe(p["equal_work_process_wall_cpu_over_metal"] for p in pairs)
        summary["batch1_over_batch4_gpu"]=describe(p["batch1_over_batch4_gpu"] for p in pairs)
        return summary

    def convergence(self):
        workload=WORKLOADS[0]
        self.thermal("convergence preflight")
        def pixels(row):
            return pfm(self.out/row["files"]["film.pfm"]["path"],workload[1:],pixels=True)
        ref=[pixels(self.render(workload,"reference","reference",i,seed,REFERENCE_SPP))
             for i,seed in enumerate((8419,9091),1)]
        reference=[(a+b)*0.5 for a,b in zip(*ref)]
        measurements=[]
        for rep,seed in enumerate(SEEDS,1):
            for variant in (("cpu","budget_metal") if rep%2 else ("budget_metal","cpu")):
                row=self.render(workload,variant,"fixed_time",rep,seed,1000000,BUDGET_MS)
                meta=row["metadata"]
                elapsed=meta["seconds"]*1000 if row["backend"]=="cpu" else meta["trace_loop_wall_ms"]
                measurements.append(dict(backend=row["backend"],seed=seed,spp=row["actual_spp"],path_samples=row["path_samples"],
                    rmse=math.sqrt(mse(pixels(row),reference)),effective_sampling_ms=elapsed,
                    external_process_wall_ms=row["external_process_wall_ms"],raw_row=row["label"]))
            self.thermal(f"convergence rep {rep} complete")
        return dict(reference_seeds=[8419,9091],reference_spp_each=REFERENCE_SPP,
                    reference_variance_mse_estimate=mse(*ref)/4,measurements=measurements,
                    per_backend={b:{k:describe(r[k] for r in measurements if r["backend"]==b)
                        for k in ("spp","rmse","effective_sampling_ms","external_process_wall_ms")} for b in ("cpu","metal")})


def report_markdown(summary):
    def pair(s):
        return f"{s['median']:.3f} / {s['p95']:.3f}" if s["n"] else "unavailable"
    lines=["# Metal performance experiment","",f"Release source `{summary['source_sha']}`. Fixed-workload seed 101. "
           "Each warmed group contains three fresh-process repeats. Wall times include startup, complete rendering and export.",
           "", "| Scene | Pixels | CPU first, ms | Metal first, ms | CPU median / P95, ms | Metal median / P95, ms | Paired CPU / Metal wall, median | Batch 1 / 4 GPU, median |",
           "|---|---:|---:|---:|---:|---:|---:|---:|"]
    for item in summary["fixed"]:
        scene,w,h=item["workload"]
        cpu=item["per_variant"]["cpu"]
        metal=item["per_variant"]["metal"]
        ratio=item["batch1_over_batch4_gpu"]["median"]
        ratio_text=f"{ratio:.3f}" if ratio is not None else "unavailable"
        lines.append(f"| {scene} | {w} × {h} | {cpu['first_observed_process_wall_ms']:.3f} | "
                     f"{metal['first_observed_process_wall_ms']:.3f} | {pair(cpu['external_process_wall_ms'])} | "
                     f"{pair(metal['external_process_wall_ms'])} | {item['cpu_over_metal_process_wall']['median']:.3f} | {ratio_text} |")
    lines += ["", "Each A/B pair matched its PFM SHA-256. GPU ratios use the sum of completed trace-only command-buffer intervals for all eight samples. "
              "A ratio above one favors batch 4. The separate offscreen display probe has its own GPU timing in summary.json.",
              "", "| 300 ms sampling budget | Seed | Actual spp | Actual sampling ms | Linear RGB RMSE |",
              "|---|---:|---:|---:|---:|"]
    for r in summary["reference_and_budget"]["measurements"]:
        lines.append(f"| {r['backend']} | {r['seed']} | {r['spp']} | {r['effective_sampling_ms']:.2f} | {r['rmse']:.6f} |")
    lines += ["", "Timing boundaries, GPU availability and thermal observations appear in summary.json and device-history.json. "
              "Each command, exit code, metadata, artifact path, size and hash appears in rows.jsonl. "
              "Process observation records are in process-samples.jsonl."]
    return "\n".join(lines)+"\n"


def main():
    parser=argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--cpu",type=Path,required=True)
    parser.add_argument("--metal",type=Path,required=True)
    parser.add_argument("--expected-sha",required=True)
    parser.add_argument("--out",type=Path,required=True)
    parser.add_argument("--development-shader",type=Path)
    args=parser.parse_args()
    locks=lock_receipt()
    require(len(args.expected_sha)==40 and all(c in "0123456789abcdef" for c in args.expected_sha),"exact source SHA required")
    args.out.mkdir(parents=True,exist_ok=True)
    out=Path(tempfile.mkdtemp(prefix="mt5-",dir=args.out.resolve()))
    monitor=Monitor(out/"process-samples.jsonl")
    exp=Experiment(args,out,monitor)
    summary=dict(start_utc=now(),source_sha=args.expected_sha,configuration="Release",locks=locks,
        raw_rows="rows.jsonl",process_samples="process-samples.jsonl",device_history="device-history.json",
        build_identity={},fixed=[],reference_and_budget=None,seeds=SEEDS,spp=SPP,max_depth=DEPTH,
        cpu_threads=CPU_THREADS,fixed_seed=SEEDS[0],integrator="mis",acceleration="sah",budget_ms=BUDGET_MS,
        percentile="nearest rank, ceil(0.95*n)",presentation="offscreen; VSync and present do not participate")
    print(f"MT5 evidence: {out}",flush=True)
    try:
        monitor.start()
        for backend,exe in exp.exes.items():
            version=subprocess.check_output([exe,"--version"],text=True).strip()
            require(version==args.expected_sha+" Release",f"{backend} identity mismatch: {version}")
            summary["build_identity"][backend]=dict(path=str(exe),version=version,sha256=sha(exe))
        if args.development_shader:
            args.development_shader=args.development_shader.resolve(strict=True)
            shader=args.development_shader
            shader_mode="explicit-development-source"
        else:
            bin_dir=exp.exes["metal"].parent
            shader=next((p for p in (bin_dir/"pt.metallib",bin_dir.parent/"share/pathtracelab/pt.metallib") if p.is_file()),None)
            require(shader is not None,"missing executable-relative metallib")
            shader_mode="offline-metallib"
        summary["shader"]=dict(path=str(shader),sha256=sha(shader),mode=shader_mode,
                               precision="Kahan FP32 RGB sums, MSL 2.4 fast math disabled; CPU double, PFM binary32")
        summary["host"]=dict(platform=platform.platform(),machine=platform.machine(),cpu=optional_command("sysctl","-n","machdep.cpu.brand_string"),
            memory_bytes=optional_command("sysctl","-n","hw.memsize"),cores=optional_command("sysctl","-n","hw.physicalcpu"),
            thermal_info=optional_command("pmset","-g","therm"),metal=exp.thermal("session preflight"))
        for workload in WORKLOADS:
            summary["fixed"].append(exp.fixed(workload))
            dump(out/"summary.json",summary)
            print("completed",*workload,flush=True)
        summary["reference_and_budget"]=exp.convergence()
        exp.thermal("session end")
        monitor.check()
        summary["valid"]=True
        (out/"report.md").write_text(report_markdown(summary),encoding="utf-8")
        return 0
    except Interference as exc:
        summary.update(valid=False,status="busy_or_interfered",error=str(exc))
        print(str(exc),file=sys.stderr)
        return BUSY
    except Exception as exc:
        summary.update(valid=False,status="failed",error=str(exc))
        raise
    finally:
        monitor.finish()
        summary.update(end_utc=now(),raw_run_count=len(exp.rows))
        dump(out/"summary.json",summary)
        print(out/"summary.json",flush=True)


if __name__=="__main__":
    sys.exit(main())
