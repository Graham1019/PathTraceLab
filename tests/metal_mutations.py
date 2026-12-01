#!/usr/bin/env python3
"""Inject each MT3 mathematical fault in temporary MSL and verify its specific GPU assertion."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
FAULTS = [
    ("light selection PMF", "const float selection = 1.0f / float(lightCount);",
     "const float selection = 1.0f;", "rectangle PMF direct radiance"),
    ("delta-hit emission", "bounce > 0u && !previousDelta && integrator != 0u",
     "bounce > 0u && integrator != 0u", "delta emission after mirror"),
    ("glass roulette", "pt_max_component(beta) * etaScale",
     "pt_max_component(beta)", "glass RR eta compensation"),
]


def run_case(cli, directory, source, name, expected_assertion=None):
    shader = directory / f"{name}.metal"
    shader.write_text(source)
    result = subprocess.run([str(cli), "--transport-check", "--development-shader", str(shader)],
                            capture_output=True, text=True, timeout=80)
    try:
        report = json.loads(result.stdout)
    except (TypeError, ValueError) as exc:
        raise RuntimeError(f"{name}: missing JSON, exit {result.returncode}, stderr {result.stderr}") from exc
    if report.get("backend") != "metal" or report.get("operation") != "transport_checks":
        raise RuntimeError(f"{name}: failed before the transport assertions: {report}")
    if expected_assertion:
        if (result.returncode != 1 or report.get("ok") is not False
                or report.get("assertion") != expected_assertion
                or not report.get("error", "").startswith(expected_assertion + ": expected ")):
            raise RuntimeError(f"{name}: wrong failure or fault escaped: {report}")
    elif result.returncode != 0 or report.get("ok") is not True:
        raise RuntimeError(f"{name}: clean GPU transport control failed: {report}")
    return {"name": name, "exit": result.returncode, "sha256_msl": hashlib.sha256(shader.read_bytes()).hexdigest(),
            "source_sha": report["source_sha"], "device": report["device"], "registry_id": report["registry_id"],
            "assertion": report.get("assertion"), "detail": report.get("error", "clean transport controls passed")}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("cli", type=Path)
    cli = parser.parse_args().cli.resolve()
    owner = os.environ.get("GRAHAM_GRAPHICS_LAB_LOCK_OWNER", "")
    if not owner:
        cmd = [sys.executable, str(ROOT / "scripts" / "with_lab_lock.py"), "gpu", "--", sys.executable,
               str(Path(__file__).resolve()), str(cli)]
        os.execv(sys.executable, cmd)
    if owner.rsplit(":", 1)[-1] not in ("gpu", "benchmark"):
        parser.error("an outer GPU lock must cover shader compilation and every verification process")
    with tempfile.TemporaryDirectory(prefix="pathtracelab-metal-mutations-") as temp:
        work = Path(temp)
        expanded = work / "expanded.metal"
        subprocess.run([sys.executable, str(ROOT / "scripts" / "expand_msl.py"), str(expanded)], check=True)
        source = expanded.read_text()
        runs = [run_case(cli, work, source, "clean-before")]
        for label, correct, fault, target in FAULTS:
            if source.count(correct) != 1:
                raise RuntimeError(f"{label}: expected exactly one production injection site")
            runs.append(run_case(cli, work, source.replace(correct, fault), label, target))
        runs.append(run_case(cli, work, source, "clean-after"))
        identity = {(r["source_sha"], r["registry_id"]) for r in runs}
        if len(identity) != 1 or runs[0]["sha256_msl"] != runs[-1]["sha256_msl"]:
            raise RuntimeError("source identity, device or clean shader changed during mutation test")
        print(json.dumps({"ok": True, "backend": "metal", "runs": runs}, ensure_ascii=False))


if __name__ == "__main__":
    main()
