#!/usr/bin/env python3
"""License texts of the open-source code in the signed app.

  collect --checkouts DIR   write provider-swift/ThirdPartyNotices from the SwiftPM
                            checkouts (a build's `checkouts` folder) and libs/
  check                     fail when a package, a vendored component or a source
                            file with someone else's notice is not covered

`stage-swiftpm-resource-bundles.sh` copies the folder into the app's
Contents/Resources before it is signed. Run `collect` when a dependency is
added or updated, or when adapted code with a new notice comes in. `check`
needs no network and no checkouts; it skips submodules that are not there.
"""
import argparse
import json
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "provider-swift/ThirdPartyNotices"
RESOLVED = ROOT / "provider-swift/Package.resolved"
SDK = ROOT / "libs/mlx-swift-lm"
CMLX = ROOT / "libs/mlx-swift/Source/Cmlx"
XGRAMMAR = SDK / "Libraries/MLXCXGrammar/xgrammar"
NAME = re.compile(r"^(licen[sc]e|notice|copying|third.?party)", re.I)

# Components inside a package, submodule or vendored folder: name, where it comes from, what it is
# for, and its texts. A (path, first line, last line) entry takes a comment out of a source file.
COMPONENTS = [
    ("MLX", "https://github.com/ml-explore/mlx", "arrays and GPU kernels", [CMLX / "mlx/LICENSE"]),
    ("MLX C", "https://github.com/ml-explore/mlx-c", "C interface of MLX", [CMLX / "mlx-c/LICENSE"]),
    ("MLX Swift", "https://github.com/ml-explore/mlx-swift", "Swift interface of MLX", [ROOT / "libs/mlx-swift/LICENSE"]),
    ("MLX Swift LM", "https://github.com/ml-explore/mlx-swift-lm", "models and inference", [SDK / "LICENSE"]),
    ("metal-cpp", "https://developer.apple.com/metal/cpp", "in MLX", [CMLX / "metal-cpp/LICENSE.txt"]),
    ("fmt", "https://github.com/fmtlib/fmt", "in MLX", [CMLX / "fmt/LICENSE"]),
    ("JSON for Modern C++", "https://github.com/nlohmann/json", "in MLX", [CMLX / "json/LICENSE.MIT"]),
    ("pocketfft", "https://github.com/mreineck/pocketfft", "in MLX",
     [(CMLX / "mlx/mlx/3rdparty/pocketfft.h", "This file is part of pocketfft", "*/")]),
    ("XGrammar", "https://github.com/mlc-ai/xgrammar", "constrained answers", [XGRAMMAR / "LICENSE", XGRAMMAR / "NOTICE"]),
    ("PicoJSON", "https://github.com/kazuho/picojson", "in XGrammar",
     [(XGRAMMAR / "3rdparty/picojson/picojson.h", "Copyright 2009-2010 Cybozu Labs", "*/")]),
    ("DLPack", "https://github.com/dmlc/dlpack", "in XGrammar; Apache License 2.0, text in xgrammar.txt",
     [(XGRAMMAR / "3rdparty/dlpack/include/dlpack/dlpack.h", "Copyright (c)", "*/")]),
    ("MLXDecisions", "in MLX Swift LM", "decision models", [SDK / "Libraries/MLXDecisions/LICENSE-APACHE", SDK / "Libraries/MLXDecisions/NOTICE"]),
    ("Splash", "https://github.com/incoai/splash", "adapted attention kernels", [SDK / "ThirdPartyNotices/Splash.md", SDK / "ThirdPartyNotices/splash-Apache-2.0.txt"]),
    ("Flint", "https://github.com/Blaizzy/mlx-vlm, https://github.com/recursive-oss/rec", "adapted model code",
     [SDK / "ThirdPartyNotices/Flint.md", SDK / "ThirdPartyNotices/mlx-vlm-MIT.txt", SDK / "ThirdPartyNotices/recursive-rec-Apache-2.0.txt"]),
    ("Diffusion Gemma", "https://github.com/Blaizzy/mlx-vlm, https://github.com/python-pillow/Pillow", "adapted model code",
     [SDK / "docs/diffusiongemma/LICENSE-MLX-VLM", SDK / "docs/diffusiongemma/LICENSE-PILLOW"]),
    ("oMLX", "https://github.com/jundot/omlx", "adapted kernels and scheduling", [SDK / "docs/mimo-v26/LICENSE-OMLX", SDK / "docs/mimo-v26/provenance.md"]),
    ("Hugging Face Transformers", "https://github.com/huggingface/transformers", "adapted model code (GLM, MiMo, Qwen)", [SDK / "docs/qwen4/LICENSE-APACHE-2.0"]),
    ("Qwen4 Metal sources", "https://github.com/ml-explore/mlx", "Metal sources in the app", [SDK / "Libraries/MLXLMCommon/Resources/Qwen4Metal/LICENSE"]),
    ("TOMLKit", "https://github.com/LebJe/TOMLKit", "provider.toml", [ROOT / "libs/TOMLKit/LICENSE"]),
    ("toml++", "https://github.com/marzer/tomlplusplus", "in TOMLKit",
     [(ROOT / "libs/TOMLKit/Sources/CTOML/Sources/toml.hpp", "// MIT License", "//-----")]),
    ("llhttp", "https://github.com/nodejs/llhttp", "in SwiftNIO", ["checkout:swift-nio/Sources/CNIOLLHTTP/LICENSE"]),
    ("libsodium", "https://github.com/jedisct1/libsodium", "in Swift Sodium", ["checkout:swift-sodium/LICENSE"]),
    ("BoringSSL", "https://boringssl.googlesource.com/boringssl", "in Swift Crypto (0226f304) and SwiftNIO SSL (817ab07e)",
     ["kept:boringssl-0226f304.txt", "kept:boringssl-817ab07e.txt"]),
    ("XKCP", "https://github.com/XKCP/XKCP", "Keccak in Swift Crypto; public domain (CC0 1.0); brg_endian.h by Brian Gladman has its own terms",
     [("checkout:swift-crypto/Sources/CXKCP/FIPS202-opt64/brg_endian.h", "Copyright (c) 1998-2008, Brian Gladman", "Issue Date")]),
    ("cfworker json-schema and Ajv", "https://github.com/cfworker/cfworker, https://github.com/ajv-validator/ajv", "format checks",
     [(ROOT / "provider-swift/Sources/ProviderCore/Inference/Tools/CfworkerFormat.swift", "//", "import"), "kept:cfworker-MIT.txt", "kept:ajv-MIT.txt"]),
]
# Folders whose license files must all be in COMPONENTS (submodules may be missing in a docs-only checkout).
VENDORED = [ROOT / "libs/mlx-swift", SDK, ROOT / "libs/TOMLKit"]
# License files there that belong to nothing in the app.
NOT_IN_APP = {"docs/benchmarks/gemma4-row-mapped-nax-2026-10-26/LICENSE-MLX-MIT", "docs/glm5-next/LICENSE-APACHE-2.0",
              "docs/glm5-next/LICENSE-MODEL", "docs/mimo-v26/LICENSE-APACHE-2.0"}
SOURCES = [ROOT / "provider-swift/Sources", ROOT / "libs/darkbloom-cluster/Sources", SDK / "Libraries", ROOT / "libs/mlx-swift/Source", ROOT / "libs/TOMLKit/Sources"]
SUFFIXES = {".swift", ".h", ".hpp", ".c", ".cc", ".cpp", ".inc", ".m", ".mm", ".metal"}
NOT_COMPILED = {"test", "tests", "examples", "example", "benchmarks", "integrationtests", "codegeneration", "docs", "doc", "python", "fuzzing"}
# The packages' own notice lines; their LICENSE and NOTICE files are collected whole.
PACKAGE_OWN = re.compile(r"(Apple|the ).*\b(project )?(authors|contributors)\b", re.I)
OURS = re.compile(r"Eigen ?Labs|Layr|Darkbloom|SPDX-FileCopyrightText: 2013-\d+ Niels Lohmann", re.I)   # and the JSON library's own line: json-for-modern-c.txt
ADAPTED = re.compile(r"\b(adapted|ported|derived|translated) from\b.*(github|https?:|omlx|mlx-vlm|splash|llama|vllm|recursive|transformers|cfworker|\bajv\b)", re.I)


def pins():
    return {p["identity"]: p["location"] for p in json.loads(RESOLVED.read_text())["pins"]}


def slug(name):
    return re.sub(r"[^a-z0-9.+-]+", "-", name.lower()).strip("-")


def comment(path, first, last):
    lines = path.read_text(errors="replace").splitlines()
    start = next((i for i, line in enumerate(lines) if first in line), None)
    end = next((i for i, line in enumerate(lines) if start is not None and i > start and last in line), None)
    if end is None:
        sys.exit(f"{path}: no comment from '{first}' to '{last}'")
    return "\n".join(re.sub(r"^\s*(//|\*)? ?", "", line) for line in lines[start:end]).strip()


def source_notices(roots, base, own=None):
    """Every comment block in these sources that names someone else's work, with its files."""
    found = {}
    for root in roots:
        for path in sorted(root.rglob("*")) if root.is_dir() else []:
            if path.suffix not in SUFFIXES or NOT_COMPILED & {part.lower() for part in path.relative_to(root).parts[:-1]}:
                continue
            block, inside = [], False
            for line in path.read_text(errors="replace").splitlines() + [""]:
                bare = line.strip()
                if inside or bare.startswith(("//", "/*")):
                    inside = (inside or bare.startswith("/*")) and "*/" not in bare
                    block.append(re.sub(r"^(/\*+|///?|\*+/|\*(?= |$))\s?", "", bare).replace("*/", "").rstrip())
                    continue
                if any(foreign(text, own) for text in block):
                    found.setdefault("\n".join(block).strip(), []).append(str(path.relative_to(base)))
                block = []
    return found


def foreign(text, own=None):
    if ADAPTED.search(text):
        return True
    if not re.search(r"(copyright:?|SPDX-FileCopyrightText:) (?!holder|owner|notice|model|and |for )|©", text, re.I) or OURS.search(text) or (own and own.search(text)):
        return False
    return not re.fullmatch(r"(Copyright )?(©|@|\(c\))?[\s0-9–,-]*Apple( Inc\.?)?\.?", text.strip())   # MLX's own files: mlx-swift-lm.txt


def render_sources(found, where="the app"):
    head = (f"Notices in single source files of {where}.\n\nApache License 2.0: splash.txt has the text. MIT License: mlx-swift-lm.txt has the text,\n"
            "with the copyright holders named here.\n")
    return head + "".join(
        "\n" + "-" * 72 + "\n" + "".join(f"{p}\n" for p in paths) + f"\n{text}\n" for text, paths in sorted(found.items(), key=lambda item: item[1]))


def collect(checkouts):
    kept = {p.name: p.read_text() for p in (OUT / "kept").glob("*")}
    for old in OUT.glob("*.txt"):
        old.unlink()
    rows = []

    def write(name, url, what, texts):
        file = f"{slug(name)}.txt" if texts else "-"
        if texts:
            (OUT / file).write_text(f"{name}\n{url}\n\n" + ("\n\n" + "-" * 72 + "\n\n").join(t.strip("\n") for t in texts) + "\n")
        rows.append((name, url, what, file))

    revisions = {p["identity"]: p["state"]["revision"] for p in json.loads(RESOLVED.read_text())["pins"]}
    for identity, url in sorted(pins().items()):
        folder = next((d for d in checkouts.iterdir() if d.name.lower() == identity.lower()), None)
        files = sorted(p for p in folder.iterdir() if p.is_file() and NAME.match(p.name)) if folder else []
        if not files:
            sys.exit(f"no license text for the package {identity} in {checkouts}")
        if (folder / ".git").exists():
            head = subprocess.run(["git", "-C", str(folder), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
            if head != revisions[identity]:
                sys.exit(f"{folder} is at {head[:9]}, Package.resolved has {revisions[identity][:9]}")
        write(identity, re.sub(r"\.git$", "", url), "Swift package", [p.read_text(errors="replace") for p in files])
    for name, url, what, parts in COMPONENTS:
        texts = []
        for part in parts:
            if isinstance(part, tuple):
                path, first, last = part
                texts.append(comment(checkouts / path.split(":", 1)[1] if isinstance(path, str) else path, first, last))
            elif isinstance(part, str):
                kind, path = part.split(":", 1)
                texts.append((checkouts / path).read_text(errors="replace") if kind == "checkout" else kept[path])
            else:
                texts.append(part.read_text(errors="replace"))
        write(name, url, what, texts)
    (OUT / "source-files.txt").write_text(render_sources(source_notices(SOURCES, ROOT)))
    packages = source_notices([checkouts], checkouts, PACKAGE_OWN)
    (OUT / "package-files.txt").write_text(render_sources(packages, "the Swift packages"))
    table = "".join(f"| {n} | {u} | {w} | {f if f == '-' else f'[{f}]({f})'} |\n" for n, u, w, f in rows)
    (OUT / "README.md").write_text(
        "# Third-party notices\n\n> Written by `scripts/third-party-notices.py collect`; do not edit by hand.\n\n"
        "License texts of the open-source code in Darkbloom.app. In the app: `Contents/Resources/ThirdPartyNotices`.\n"
        "Notices in single source files are in [source-files.txt](source-files.txt) (our code\n"
        "and forks) and [package-files.txt](package-files.txt) (Swift packages).\n\n"
        "| Component | Source | Used for | Text |\n| --- | --- | --- | --- |\n" + table)
    print(f"{len(rows)} components, {len(list(OUT.glob('*.txt')))} texts")


def check():
    bad = []
    index = (OUT / "README.md").read_text()
    for identity in pins():
        if f"| {identity} |" not in index or not (OUT / f"{slug(identity)}.txt").is_file():
            bad.append(f"the package {identity} has no text")
    for name, *_, parts in COMPONENTS:
        if parts and not (OUT / f"{slug(name)}.txt").is_file():
            bad.append(f"{name} has no text")
    covered = {p[0] if isinstance(p, tuple) else p for *_, parts in COMPONENTS for p in parts}
    present = 0
    for root in VENDORED:
        for path in root.rglob("*") if root.is_dir() else []:
            if path.is_file() and NAME.match(path.name) and ".build" not in path.parts and ".git" not in path.parts and "Tests" not in path.parts:
                present += 1
                if path not in covered and str(path.relative_to(root)) not in NOT_IN_APP and "node_modules" not in path.parts:
                    bad.append(f"{path.relative_to(ROOT)} belongs to no component")
    if all(root.is_dir() for root in SOURCES):
        if (OUT / "source-files.txt").read_text() != render_sources(source_notices(SOURCES, ROOT)):
            bad.append("source-files.txt is out of date: a source file has another notice now")
    for path in OUT.glob("*.txt"):
        if not path.read_text().strip():
            bad.append(f"{path.name} is empty")
    for line in bad:
        print(f"third-party-notices: {line}")
    if bad:
        sys.exit("run scripts/third-party-notices.py collect --checkouts <build folder>/checkouts")
    print(f"third-party-notices: {len(pins())} packages, {len(COMPONENTS)} components, {present} vendored license files OK")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("collect").add_argument("--checkouts", type=Path, required=True)
    commands.add_parser("check")
    options = parser.parse_args()
    collect(options.checkouts) if options.command == "collect" else check()
