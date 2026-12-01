#!/usr/bin/env python3
"""Expand first-party MSL includes for explicit developer source compilation."""
import argparse
from pathlib import Path
import re

LOCAL_INCLUDE = re.compile(r'^\s*#\s*include\s+"([^"]+)"\s*$')


def expand(path, root, stack=()):
    path = path.resolve()
    if path in stack or root not in path.parents:
        raise ValueError(f"invalid project include {path}")
    output = []
    for line in path.read_text().splitlines(keepends=True):
        include = LOCAL_INCLUDE.match(line)
        if include:
            output.append(expand(path.parent / include[1], root, (*stack, path)))
            output.append("\n")
        else:
            output.append(line)
    return "".join(output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    sources = Path(__file__).resolve().parents[1] / "metal"
    args.output.write_text(expand(sources / "pathtrace.metal", sources))
