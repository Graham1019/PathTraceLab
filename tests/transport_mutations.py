"""Build three temporary estimator mutants and run the same independent mean check."""
import pathlib
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[1]
SOURCE = (ROOT / "src/transport.cpp").read_text()
FAULTS = {
    "pmf": ("1.0 / static_cast<double>(scene.lights.size())", "1.0"),
    "hit": ("powerWeight(previousPdf,competingPdf)", "1.0"),
    "jacobian": ("pmf * dot(offset,offset) / (light.area * cosine)", "pmf / light.area"),
}


def run():
    with tempfile.TemporaryDirectory(prefix="pt-mutants-") as temp:
        folder = pathlib.Path(temp)
        build = folder / "build"
        root = ROOT.as_posix()
        cmake = [
            "cmake_minimum_required(VERSION 3.20)",
            "project(TransportMutants LANGUAGES CXX)",
            "set(CMAKE_CXX_STANDARD 20)",
            "set(CMAKE_CXX_STANDARD_REQUIRED ON)",
            f'include_directories("{root}/include")',
            'add_library(shared STATIC ' + ' '.join(f'"{root}/src/{name}.cpp"' for name in ("bsdf","geometry","bvh","scenes")) + ')',
        ]
        for name, (before, after) in FAULTS.items():
            if SOURCE.count(before) != 1:
                raise RuntimeError(f"expected one injection site for {name}")
            (folder / f"{name}.cpp").write_text(SOURCE.replace(before, after))
            cmake += [f'add_executable({name} {name}.cpp "{root}/tests/transport_mis.cpp")',
                      f'target_link_libraries({name} PRIVATE shared)']
        (folder / "CMakeLists.txt").write_text("\n".join(cmake))
        subprocess.run(["cmake","-S",temp,"-B",str(build),"-DCMAKE_BUILD_TYPE=Release"],check=True)
        subprocess.run(["cmake","--build",str(build),"--config","Release","--parallel","2"],check=True)
        for name in FAULTS:
            path = next(p for p in build.rglob("*") if p.name in (name, name+".exe") and p.is_file())
            outcome = subprocess.run([str(path)],capture_output=True,text=True)
            if outcome.returncode != 2 or "estimator_mean_outside_reference" not in outcome.stderr:
                raise RuntimeError(f"{name} escaped reference or failed for another reason: {outcome}")
            print(f"{name} detected: {outcome.stdout.splitlines()[-1]}")


if __name__ == "__main__":
    run()
