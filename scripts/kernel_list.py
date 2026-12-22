#!/usr/bin/env python3
"""Make the kernel list a load compiles ahead of time from a recording of one load.

usage: kernel_list.py RECORDING.jsonl provider-swift/Sources/CKernelLists/qwen4-m5-ultra.jsonl.xz

Record a first load with a build that is not a production build and
DARKBLOOM_KERNEL_RECORDING=RECORDING.jsonl. The list keeps the source, options,
functions and constants in the order of first use, without times or threads, so
two recordings of the same kernels give the same file.
"""

import json
import lzma
from pathlib import Path
import sys


def kernel_list(recording: str) -> str:
    lines = []
    ids = {}  # the recording's library id -> the list's
    libraries = {}  # source and options -> the list's id
    pipelines = set()
    for number, text in enumerate(recording.splitlines(), 1):
        if not text:
            continue
        entry = json.loads(text)
        library = entry["library"]
        if "source" in entry:
            key = (entry["utils"], entry["source"], entry["options"])
            if key not in libraries:
                libraries[key] = len(libraries) + 1
                lines.append({"library": libraries[key], "utils": key[0], "source": key[1], "options": key[2]})
            ids[library] = libraries[key]
        elif entry["listed"]:
            if library != 0 and library not in ids:
                raise ValueError(f"line {number} names an unknown library")
            row = {"library": ids.get(library, 0), "listed": True, "function": entry["function"],
                   "hash_name": entry["hash_name"], "constants": entry["constants"]}
            key = json.dumps(row, sort_keys=True)
            if key not in pipelines:
                pipelines.add(key)
                lines.append(row)
    if not lines:
        raise ValueError("the recording has no kernels")
    return "".join(json.dumps(line, sort_keys=True) + "\n" for line in lines)


def main() -> int:
    if len(sys.argv) != 3:
        print(__doc__, file=sys.stderr)
        return 2
    text = kernel_list(Path(sys.argv[1]).read_text())
    data = lzma.compress(text.encode(), format=lzma.FORMAT_XZ, preset=9 | lzma.PRESET_EXTREME)
    Path(sys.argv[2]).write_bytes(data)
    entries = [json.loads(line) for line in text.splitlines()]
    sources = sum("source" in entry for entry in entries)
    print(f"{sources} libraries, {len(entries) - sources} pipelines, {len(text)} bytes, {len(data)} compressed")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
