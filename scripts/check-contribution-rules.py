#!/usr/bin/env python3
"""Check the repository rules that agent and contributor instructions used to state as prose.

Each rule reads the tracked tree only (no network, no build) and names the files that break it:

- ignored-tracked: a tracked file that .gitignore excludes (build output, keys, local
  state such as `.external/` or `.build/`). Files tracked before this check are listed in
  IGNORED_TRACKED_ALLOWED.
- executable-object: a tracked Mach-O, ELF or static-archive file. Build products are not
  committed; signed release artifacts are published by the release workflows.
- platform-code: backend, console and admin code (the retired roots, Go and Rust sources)
  belongs to darkbloom-platform, not here.
- private-checkout: a workflow or action that checks out darkbloom-platform. Provider CI
  runs from public fixtures and never fetches the private platform.
- instruction-references: a `make` target, a workflow or other YAML file, a repository path
  or a relative link named in an agent instruction file (AGENTS.md, CLAUDE.md, .cursorrules,
  .cursor/rules, skills) that does not exist. Links and paths that scripts/docs-check.sh
  already checks (links in docs/ and the root README, CONTRIBUTING and AGENTS files; paths
  cited in docs/) are left to it.
- instruction-size: an agent instruction file over its byte budget (INSTRUCTION_BUDGETS).
- skill-metadata: a skill whose `name` differs from its directory or that has no
  `description`, so agents cannot discover it.
- doc-line-citation: a `path:line` citation in a current doc. Lines rot; cite the path and
  symbol. Frozen records (docs/reports, docs/releases, docs/design) are exempt, and the
  citations listed in LINE_CITATIONS_ALLOWED predate the check.
- plaintext-claim: a doc or landing page claiming the coordinator never sees plaintext,
  which is false under the hop-by-hop encryption model
  (docs/architecture/security/encryption.md).

Usage: python3 scripts/check-contribution-rules.py [--rule NAME ...]
"""
from __future__ import annotations

import argparse
import fnmatch
import functools
import re
import subprocess
import sys
from pathlib import Path
from typing import Callable, Iterable, NamedTuple

ROOT = Path(__file__).resolve().parents[1]

# Tracked before this check existed; new matches fail.
IGNORED_TRACKED_ALLOWED = frozenset({
    "docs/reports/evidence/paged-prefix-2026-09-05/lm-cache-tests.log",
    "docs/reports/evidence/paged-prefix-2026-09-05/lm-deadline-tests.log",
    "docs/reports/evidence/paged-prefix-2026-09-05/provider-tests.log",
    "docs/reports/evidence/qwen-first-runtime-2026-09-06/bundle-stage-failure.log",
    "docs/reports/evidence/qwen-first-runtime-2026-09-06/permission-stage-failure.log",
    "libs/darkbloom-cluster/Tests/ProcessChecks/Fixtures/calibration-swift63-parent.log",
})

OBJECT_MAGIC = {
    b"\xfe\xed\xfa\xce": "Mach-O", b"\xce\xfa\xed\xfe": "Mach-O",
    b"\xfe\xed\xfa\xcf": "Mach-O", b"\xcf\xfa\xed\xfe": "Mach-O",
    b"\xca\xfe\xba\xbe": "universal Mach-O", b"\xbe\xba\xfe\xca": "universal Mach-O",
    b"\x7fELF": "ELF", b"!<arch>\n": "static archive",
}

PLATFORM_ROOTS = ("coordinator/", "console-ui/", "admin-ui/", "deploy/", "e2e/")
PLATFORM_FILES = ("*.go", "go.mod", "go.sum", "*.rs", "Cargo.toml", "Cargo.lock")

SKILL_FILE = ".agents/skills/*/SKILL.md"
INSTRUCTION_PATTERNS = ("AGENTS.md", "*/AGENTS.md", "CLAUDE.md", "*/CLAUDE.md", ".cursorrules",
                        ".cursor/rules/*", SKILL_FILE, "AGENT-HANDOFF.md")
# Budgets in bytes. Every instruction file is loaded into an agent's context; grow one only
# for a rule that no check can enforce.
INSTRUCTION_BUDGETS = {
    "AGENTS.md": 10_700,
    "docs/AGENTS.md": 16_000,
    ".agents/skills/darkbloom-contributor/SKILL.md": 4_800,
    "AGENT-HANDOFF.md": 2_200,
}
DEFAULT_INSTRUCTION_BUDGET = 4_096
SKILL_NAME = re.compile(r"[a-z0-9]+(?:-[a-z0-9]+)*")

# Top-level entries an instruction file may cite as `path` (other inline code is prose).
CITABLE_ROOTS = ("provider-swift", "libs", "landing", "fixtures", "scripts", "docs", ".github",
                 ".agents", "automations", "handoff", "changelog.d", "desktop-app", "infra")
CITABLE_ROOT_FILES = ("Makefile", "mise.toml", "README.md", "CONTRIBUTING.md", "CHANGELOG.md",
                      "AGENTS.md", "AGENT-HANDOFF.md", "JOURNAL.md")
CITED_PATH = re.compile(rf"(?:{'|'.join(map(re.escape, CITABLE_ROOTS))})/[^:]*|"
                        rf"(?:{'|'.join(map(re.escape, CITABLE_ROOT_FILES))})")
INLINE_CODE = re.compile(r"`([^`\n]+)`")
NOT_A_PATH = re.compile(r"[\s*{}<>$|…\[\]]|\.\.\.")
MAKE_TARGET = re.compile(r"`make ([A-Za-z0-9_.-]+)")
YAML_NAME = re.compile(r"`([A-Za-z0-9_.-]+\.ya?ml)`")
MARKDOWN_LINK = re.compile(r"\]\(([^)\s]+)\)")
# Files whose links scripts/docs-check.sh checks (its EXTRA_LINK_FILES and docs/).
DOCS_CHECK_LINK_FILES = ("README.md", "CONTRIBUTING.md", "AGENTS.md")

# The frozen records scripts/docs-check.sh also exempts from path citation checks.
FROZEN_DOCS = ("docs/reports/", "docs/releases/", "docs/design/", "docs/.private/")
# Line citations present before this check, per doc. They have already drifted from the code
# they name; replace each with the path and symbol, then delete its entry here.
LINE_CITATIONS_ALLOWED = {
    "docs/provider/cli-reference.md": frozenset({
        "`provider-swift/Sources/ProviderCore/Config/GemmaOptimizationSettings.swift:16-34`",
        "`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift:397-400`",
        "`provider-swift/Sources/darkbloom/BetaCommand.swift:201-235`",
        "`provider-swift/Sources/darkbloom/ServeRuntimePreparer.swift:24-35`",
    }),
    "docs/provider/quickstart.md": frozenset({
        "`provider-swift/Sources/ProviderCore/Config/GemmaOptimizationEnvironment.swift:14-22`",
        "`provider-swift/Sources/ProviderCore/Config/GemmaOptimizationSettings.swift:10-18`",
        "`provider-swift/Sources/ProviderCore/Config/GemmaOptimizationSettings.swift:16-34`",
        "`provider-swift/Sources/ProviderCore/Config/ProviderConfig.swift:397-400`",
        "`provider-swift/Sources/darkbloom/BetaCommand.swift:201-235`",
        "`provider-swift/Sources/darkbloom/ServeRuntimePreparer.swift:24-35`",
        "`provider-swift/Sources/darkbloom/Start/StartCommand.swift:84-91`",
    }),
}
LINE_CITATION = re.compile(
    r"`[^`\s]+\.(?:swift|py|sh|ts|tsx|js|mjs|go|rs|c|h|cc|cpp|hpp|m|mm|metal|yml|yaml|json|toml|md):[0-9]+(?:-[0-9]+)?`")
PLAINTEXT_CLAIM = re.compile(
    r"coordinator\s+(?:never|cannot|can't|does\s+not|doesn't)\s+(?:sees?|reads?|access(?:es)?)\s+"
    r"(?:the\s+|any\s+)?plaintext", re.IGNORECASE)


class Finding(NamedTuple):
    rule: str
    path: str
    message: str


def git_paths(root: Path, *args: str) -> list[str]:
    output = subprocess.run(["git", "ls-files", "-z", *args], cwd=root, check=True,
                            stdout=subprocess.PIPE).stdout.decode("utf-8")
    return [path for path in output.split("\0") if path]


def matches(path: str, patterns: Iterable[str]) -> bool:
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def strip_fences(text: str) -> str:
    """Markdown without fenced code blocks, whose contents are examples, not claims."""
    kept, fence = [], ""
    for line in text.splitlines():
        marker = re.match(r" {0,3}(`{3,}|~{3,})", line)
        if fence:
            if marker and marker[1][0] == fence[0] and len(marker[1]) >= len(fence):
                fence = ""
            continue
        if marker:
            fence = marker[1]
            continue
        kept.append(line)
    return "\n".join(kept)


def ignored_tracked(root: Path, ignored: list[str]) -> list[Finding]:
    return [Finding("ignored-tracked", path, "tracked file matches .gitignore; untrack it or narrow .gitignore")
            for path in ignored if path not in IGNORED_TRACKED_ALLOWED]


def executable_objects(root: Path, tracked: list[str]) -> list[Finding]:
    findings = []
    for path in tracked:
        try:
            with (root / path).open("rb") as handle:
                head = handle.read(8)
        except (FileNotFoundError, IsADirectoryError, NotADirectoryError):
            continue  # sparse checkouts and uninitialized submodules
        kind = OBJECT_MAGIC.get(head) or OBJECT_MAGIC.get(head[:4])
        if kind:
            findings.append(Finding("executable-object", path, f"tracked {kind} build product"))
    return findings


def platform_code(root: Path, tracked: list[str]) -> list[Finding]:
    return [Finding("platform-code", path, "backend, console and admin code belongs in darkbloom-platform")
            for path in tracked
            if path.startswith(PLATFORM_ROOTS) or matches(path.rsplit("/", 1)[-1], PLATFORM_FILES)]


def private_checkout(root: Path, tracked: list[str]) -> list[Finding]:
    findings = []
    for path in tracked:
        if not (path.startswith(".github/") and path.endswith((".yml", ".yaml"))):
            continue
        text = (root / path).read_text(encoding="utf-8", errors="replace")
        if re.search(r"(?m)^\s*repository:\s*['\"]?[^\s'\"]*darkbloom-platform", text):
            findings.append(Finding("private-checkout", path, "provider CI must not check out darkbloom-platform"))
    return findings


def instruction_files(tracked: list[str]) -> list[str]:
    return [path for path in tracked if matches(path, INSTRUCTION_PATTERNS)]


def makefile_targets(root: Path) -> set[str]:
    makefile = root / "Makefile"
    if not makefile.is_file():
        return set()
    return set(re.findall(r"(?m)^([A-Za-z0-9_.-]+)\s*:(?!=)", makefile.read_text(encoding="utf-8")))


def cited_paths(text: str) -> set[str]:
    """Repository paths an instruction file cites in inline code (not commands, globs or placeholders)."""
    return {span.rstrip(".,") for span in INLINE_CODE.findall(text)
            if not NOT_A_PATH.search(span) and CITED_PATH.fullmatch(span)}


@functools.lru_cache(maxsize=None)
def submodules(root: Path) -> tuple[str, ...]:
    gitmodules = root / ".gitmodules"
    if not gitmodules.is_file():
        return ()
    return tuple(re.findall(r"(?m)^\s*path\s*=\s*(\S+)\s*$", gitmodules.read_text(encoding="utf-8")))


def missing_path(root: Path, path: str) -> bool:
    if (root / path).exists():
        return False
    # A path inside a submodule this checkout has not initialized cannot be verified here.
    for submodule in submodules(root):
        if path.startswith(submodule + "/"):
            directory = root / submodule
            if not directory.is_dir() or not any(directory.iterdir()):
                return False
    return True


def instruction_references(root: Path, tracked: list[str]) -> list[Finding]:
    findings = []
    targets = makefile_targets(root)
    basenames = {path.rsplit("/", 1)[-1] for path in tracked}
    for path in instruction_files(tracked):
        text = strip_fences((root / path).read_text(encoding="utf-8"))
        problems = [f"names missing make target `{target}`"
                    for target in sorted(set(MAKE_TARGET.findall(text))) if target not in targets]
        problems += [f"names missing workflow or file `{name}`"
                     for name in sorted(set(YAML_NAME.findall(text))) if name not in basenames]
        if not path.startswith("docs/"):  # docs-check.sh checks paths cited in docs/
            problems += [f"cites missing path `{cited}`" for cited in sorted(cited_paths(text))
                         if missing_path(root, cited)]
        if not (path in DOCS_CHECK_LINK_FILES or path.startswith("docs/")):  # docs-check.sh checks these links
            problems += [f"links to missing `{target}`" for target in relative_links(text)
                         if not ((root / path).parent / target).exists()]
        findings += [Finding("instruction-references", path, problem) for problem in problems]
    return findings


def relative_links(text: str) -> list[str]:
    targets = (link.split("#", 1)[0] for link in MARKDOWN_LINK.findall(text))
    return [target for target in targets if target and not re.match(r"[a-z]+:", target)]


def instruction_size(root: Path, tracked: list[str]) -> list[Finding]:
    findings = []
    for path in instruction_files(tracked):
        size = (root / path).stat().st_size
        budget = INSTRUCTION_BUDGETS.get(path, DEFAULT_INSTRUCTION_BUDGET)
        if size > budget:
            findings.append(Finding("instruction-size", path,
                                    f"{size} bytes exceeds its {budget}-byte budget; move enforceable rules "
                                    "into checks instead of prose"))
    return findings


def skill_metadata(root: Path, tracked: list[str]) -> list[Finding]:
    findings = []
    for path in tracked:
        if not fnmatch.fnmatchcase(path, SKILL_FILE):
            continue
        directory = path.split("/")[2]
        text = (root / path).read_text(encoding="utf-8")
        front = re.match(r"---\n(.*?)\n---\n", text, re.DOTALL)
        fields = dict(re.findall(r"(?m)^([a-z-]+):\s*(.*?)\s*$", front[1])) if front else {}
        if fields.get("name") != directory or not SKILL_NAME.fullmatch(directory):
            findings.append(Finding("skill-metadata", path,
                                    f"frontmatter name must equal the lowercase kebab-case directory `{directory}`"))
        if not 0 < len(fields.get("description", "")) <= 1024:
            findings.append(Finding("skill-metadata", path, "frontmatter needs a description of 1-1024 characters"))
    return findings


def current_docs(tracked: list[str]) -> list[str]:
    return [path for path in tracked
            if path.startswith("docs/") and path.endswith(".md") and not path.startswith(FROZEN_DOCS)]


def doc_line_citations(root: Path, tracked: list[str]) -> list[Finding]:
    findings = []
    for path in current_docs(tracked):
        text = strip_fences((root / path).read_text(encoding="utf-8"))
        for citation in sorted(set(LINE_CITATION.findall(text)) - LINE_CITATIONS_ALLOWED.get(path, frozenset())):
            findings.append(Finding("doc-line-citation", path, f"{citation} cites a line; cite the path and symbol"))
    return findings


def plaintext_claims(root: Path, tracked: list[str]) -> list[Finding]:
    landing = [path for path in tracked
               if path.startswith("landing/src/") and path.endswith((".ts", ".tsx", ".md", ".mdx"))]
    pages = current_docs(tracked) + landing + (["README.md"] if "README.md" in tracked else [])
    # Instruction files may quote the claim to forbid it; published pages may not make it.
    pages = [path for path in pages if not matches(path, INSTRUCTION_PATTERNS)]
    findings = []
    for path in pages:
        text = (root / path).read_text(encoding="utf-8", errors="replace")
        if PLAINTEXT_CLAIM.search(" ".join(text.split())):
            findings.append(Finding("plaintext-claim", path,
                                    "claims the coordinator never sees plaintext; link "
                                    "docs/architecture/security/encryption.md instead"))
    return findings


RULES: dict[str, Callable[[Path, list[str]], list[Finding]]] = {
    "executable-object": executable_objects,
    "platform-code": platform_code,
    "private-checkout": private_checkout,
    "instruction-references": instruction_references,
    "instruction-size": instruction_size,
    "skill-metadata": skill_metadata,
    "doc-line-citation": doc_line_citations,
    "plaintext-claim": plaintext_claims,
}
ALL_RULES = ("ignored-tracked", *RULES)


def check(root: Path, rules: Iterable[str] = ALL_RULES, tracked: list[str] | None = None,
          ignored: list[str] | None = None) -> list[Finding]:
    rules = list(rules)
    tracked = git_paths(root) if tracked is None else tracked
    findings = []
    if "ignored-tracked" in rules:
        # The repository's .gitignore files only, not a contributor's global excludes.
        ignored = (git_paths(root, "--cached", "--ignored", "--exclude-per-directory=.gitignore")
                   if ignored is None else ignored)
        findings += ignored_tracked(root, ignored)
    for name in rules:
        if name in RULES:
            findings += RULES[name](root, tracked)
    return findings


def main(argv: list[str] | None = None, root: Path = ROOT) -> int:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--rule", action="append", choices=ALL_RULES, help="run only this rule (repeatable)")
    args = parser.parse_args(argv)
    try:
        findings = check(root, args.rule or ALL_RULES)
    except (OSError, subprocess.CalledProcessError, UnicodeError) as error:
        print(f"contribution-rules: cannot read the tracked tree: {error}", file=sys.stderr)
        return 2
    for finding in findings:
        print(f"contribution-rules: {finding.rule}: {finding.path}: {finding.message}", file=sys.stderr)
    if findings:
        print(f"contribution-rules: {len(findings)} problem(s)", file=sys.stderr)
        return 1
    print(f"contribution-rules: {len(args.rule or ALL_RULES)} rule(s) OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
