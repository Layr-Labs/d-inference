#!/usr/bin/env python3
"""Make the `KnownWeightFiles` line of one weight file.

Reads the file once. The same bytes give its SHA-256 and the sum over its 1 MiB
parts, and nothing is printed unless the SHA-256 and the size are the ones the
model's published manifest lists for that path. The manifest itself only counts
if its files give the aggregate the public catalog lists for the model.
"""
import argparse
import concurrent.futures
import hashlib
import json
import struct
import sys
from pathlib import Path

HEADING = b"darkbloom weight file parts v1\n"
CHUNK = 1 << 20
WINDOW = 16 * CHUNK


def sums(path, chunk=CHUNK, window=WINDOW):
    """The file's size, SHA-256 and part sum, from one read."""
    assert window % chunk == 0
    whole, digests, size = hashlib.sha256(), [], 0
    with open(path, "rb", buffering=0) as file, concurrent.futures.ThreadPoolExecutor(8) as pool:
        while True:
            data = bytearray()
            while len(data) < window and (more := file.read(window - len(data))):
                data += more
            if not data:
                break
            view = memoryview(bytes(data))
            chain = pool.submit(whole.update, view)
            digests += pool.map(
                lambda start: hashlib.sha256(view[start:start + chunk]).digest(), range(0, len(view), chunk))
            chain.result()
            size += len(view)
    parts = hashlib.sha256(HEADING + struct.pack("<QQ", size, chunk) + b"".join(digests))
    return size, whole.hexdigest(), parts.hexdigest()


def aggregate(files):
    """The model's digest, as `ManifestBuilder` combines its files' digests."""
    ordered = sorted(files, key=lambda entry: entry["path"].encode())
    return hashlib.sha256(b"".join(bytes.fromhex(entry["sha256"]) for entry in ordered)).hexdigest()


def published(manifest, expected, path):
    listed = json.loads(Path(manifest).read_bytes())["files"]
    if aggregate(listed) != expected.lower():
        raise SystemExit(f"{manifest} is not the published manifest: its files give {aggregate(listed)}")
    files = [entry for entry in listed if entry["path"] == path]
    if len(files) != 1:
        raise SystemExit(f"{path} is listed {len(files)} times in {manifest}")
    return files[0]["size_bytes"], files[0]["sha256"].lower()


def line(size, sha256, parts, chunk=CHUNK):
    return (f'        .init(sha256: "{sha256}",\n'
            f"              byteCount: {size:_}, chunkSize: {chunk:_},\n"
            f'              partSum: "{parts}"),')


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("file", type=Path, help="the weight file")
    parser.add_argument("--manifest", type=Path, required=True, help="the model's published manifest.json")
    parser.add_argument("--aggregate", required=True, help="the model's aggregate_sha256 in the public catalog")
    parser.add_argument("--path", help="the file's path in the manifest (default: its name)")
    args = parser.parse_args()
    expected = published(args.manifest, args.aggregate, args.path or args.file.name)
    size, sha256, parts = sums(args.file)
    if (size, sha256) != expected:
        sys.exit(f"not the published file: {size} bytes, {sha256}; the manifest lists {expected[0]} bytes, {expected[1]}")
    print(line(size, sha256, parts))


if __name__ == "__main__":
    main()
