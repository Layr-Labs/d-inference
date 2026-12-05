#!/usr/bin/env python3
"""Fail when documentation-sensitive source changes omit canonical docs.

Also report current docs whose content changed without moving their `> Last updated:`
stamp: a warning by default, a failure with --strict-stamps (or DOCS_IMPACT_STRICT_STAMPS=1).
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable, Optional


ROOT = Path(__file__).resolve().parents[1]
DEFAULT_RULES = ROOT / "scripts" / "docs-impact-rules.json"
OVERRIDE_LABEL = "docs-not-needed"
STAMP = re.compile(r"^> Last updated: ([0-9]{4}-[0-9]{2}-[0-9]{2})", re.MULTILINE)
# Frozen records keep their dates; scripts/docs-check.sh exempts the same directories.
FROZEN_DOCS = ("docs/reports/", "docs/releases/", "docs/design/", "docs/.private/")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base", default=os.getenv("DOCS_IMPACT_BASE", "origin/master"))
    parser.add_argument("--rules", type=Path, default=DEFAULT_RULES)
    parser.add_argument(
        "--changed-file",
        action="append",
        default=[],
        help="Supply a changed path directly; repeat for tests or local checks.",
    )
    parser.add_argument(
        "--strict-stamps",
        action="store_true",
        default=os.getenv("DOCS_IMPACT_STRICT_STAMPS") == "1",
        help="Fail, instead of warn, when a changed current doc keeps an old stamp.",
    )
    return parser.parse_args()


def load_rules(path: Path) -> dict[str, Any]:
    with path.open(encoding="utf-8") as handle:
        config = json.load(handle)
    if config.get("version") != 1 or not isinstance(config.get("rules"), list):
        raise ValueError(f"{path}: expected version 1 with a rules list")
    return config


def changed_files(base: str) -> list[str]:
    commands = [
        ["git", "diff", "--name-only", f"{base}...HEAD"],
        ["git", "diff", "--name-only"],
        ["git", "diff", "--cached", "--name-only"],
        ["git", "ls-files", "--others", "--exclude-standard"],
    ]
    paths: set[str] = set()
    for command in commands:
        result = subprocess.run(
            command,
            cwd=ROOT,
            check=True,
            text=True,
            stdout=subprocess.PIPE,
        )
        paths.update(line for line in result.stdout.splitlines() if line)
    return sorted(paths)


def git(*args: str) -> str:
    return subprocess.run(["git", *args], cwd=ROOT, check=True, text=True, stdout=subprocess.PIPE).stdout


def base_reader(base: str) -> Callable[[str], Optional[str]]:
    """Read a file at the merge base of `base` and HEAD; None if it did not exist there."""
    merge_base = git("merge-base", base, "HEAD").strip()

    def read(path: str) -> Optional[str]:
        if not git("ls-tree", "--name-only", merge_base, "--", path).strip():
            return None
        return git("show", f"{merge_base}:{path}")

    return read


def head_reader(path: str) -> Optional[str]:
    file = ROOT / path
    return file.read_text(encoding="utf-8") if file.is_file() else None


def head_date() -> str:
    """The HEAD commit's UTC date. A stamp on or after it is current: a same-day re-edit
    cannot move a stamp that scripts/docs-stamp.sh already set to that day."""
    seconds = int(git("log", "-1", "--format=%ct", "HEAD").strip())
    return datetime.fromtimestamp(seconds, tz=timezone.utc).strftime("%Y-%m-%d")


def unmoved_stamps(paths: list[str], before: Callable[[str], Optional[str]],
                   after: Callable[[str], Optional[str]], current: str) -> list[str]:
    """Current docs whose content changed while their `> Last updated:` date stayed
    the base's and is older than `current` (YYYY-MM-DD)."""
    unmoved = []
    for path in paths:
        if not (path.startswith("docs/") and path.endswith(".md")) or path.startswith(FROZEN_DOCS):
            continue
        old, new = before(path), after(path)
        if old is None or new is None or old == new:
            continue
        old_stamp, new_stamp = STAMP.search(old), STAMP.search(new)
        if old_stamp and new_stamp and old_stamp.group(1) == new_stamp.group(1) < current:
            unmoved.append(path)
    return sorted(unmoved)


def matches(path: str, patterns: list[str]) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def override_requested() -> bool:
    raw = os.getenv("DOCS_IMPACT_LABELS", "[]")
    labels = json.loads(raw)
    return isinstance(labels, list) and OVERRIDE_LABEL in labels


def violations(config: dict[str, Any], paths: list[str]) -> list[tuple[dict[str, Any], list[str]]]:
    ignored = config.get("ignore_patterns", [])
    source_paths = [path for path in paths if not matches(path, ignored)]
    changed_docs = {path for path in paths if (ROOT / path).is_file()}
    missing: list[tuple[dict[str, Any], list[str]]] = []
    for rule in config["rules"]:
        hits = sorted(path for path in source_paths if matches(path, rule["source_patterns"]))
        if not hits:
            continue
        if changed_docs.isdisjoint(rule["docs_any_of"]):
            missing.append((rule, hits))
    return missing


def main() -> int:
    args = parse_args()
    try:
        config = load_rules(args.rules)
        paths = sorted(set(args.changed_file or changed_files(args.base)))
        if override_requested():
            print(f"docs-impact: bypassed by maintainer label {OVERRIDE_LABEL}")
            return 0
        # Paths given with --changed-file have no base to compare stamps against.
        stale = [] if args.changed_file else unmoved_stamps(
            paths, base_reader(args.base), head_reader, head_date())
    except (OSError, subprocess.CalledProcessError, ValueError, json.JSONDecodeError) as exc:
        print(f"docs-impact: unable to evaluate documentation impact: {exc}", file=sys.stderr)
        return 2

    missing = violations(config, paths)
    for path in stale:
        level = "" if args.strict_stamps else "warning: "
        print(f"docs-impact: {level}{path} changed without moving its `> Last updated:` stamp; "
              f"run scripts/docs-stamp.sh {path}", file=sys.stderr)
    if not missing and not (stale and args.strict_stamps):
        print(f"docs-impact: {len(paths)} changed file(s), canonical documentation coverage OK")
        return 0

    for rule, hits in missing:
        print(f"docs-impact: {rule['name']} source changed without canonical documentation", file=sys.stderr)
        for path in hits:
            print(f"  source: {path}", file=sys.stderr)
        print("  update one of:", file=sys.stderr)
        for path in rule["docs_any_of"]:
            print(f"    - {path}", file=sys.stderr)
    print(
        f"docs-impact: update the mapped docs and stamps, or ask a maintainer to apply {OVERRIDE_LABEL}",
        file=sys.stderr,
    )
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
