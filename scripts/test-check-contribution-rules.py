#!/usr/bin/env python3
"""Exercise scripts/check-contribution-rules.py against small temporary trees."""
from __future__ import annotations

import contextlib
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parent / "check-contribution-rules.py"
SPEC = importlib.util.spec_from_file_location("check_contribution_rules", SCRIPT)
RULES = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(RULES)


class ContributionRulesTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="contribution-rules-")
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        self.tracked: list[str] = []
        self.write("Makefile", "docs-check: ## Lint docs\n\t./scripts/docs-check.sh\nOUT := x\n")
        self.write(".github/workflows/ci-dev.yml", "name: CI\n")
        self.write("scripts/docs-check.sh", "#!/bin/sh\n")

    def write(self, path: str, text: str | bytes) -> Path:
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(text, bytes):
            target.write_bytes(text)
        else:
            target.write_text(text, encoding="utf-8")
        if path not in self.tracked:
            self.tracked.append(path)
        return target

    def findings(self, *rules: str, ignored: list[str] | None = None):
        return [(f.rule, f.path) for f in RULES.check(self.root, rules, tracked=self.tracked, ignored=ignored or [])]

    def messages(self, *rules: str) -> list[str]:
        return [f.message for f in RULES.check(self.root, rules, tracked=self.tracked, ignored=[])]

    def test_a_clean_tree_passes_every_rule(self):
        self.write("AGENTS.md", "# Repo\n\nRun `make docs-check` and read [docs](docs/README.md).\n")
        self.write("docs/README.md", "# Docs\n\nSee `scripts/docs-check.sh` and `ci-dev.yml`.\n")
        self.assertEqual(self.findings(*RULES.ALL_RULES), [])

    def test_ignored_tracked_files_fail_except_the_frozen_list(self):
        frozen = sorted(RULES.IGNORED_TRACKED_ALLOWED)[0]
        self.assertEqual(self.findings("ignored-tracked", ignored=[".external/checkout/README.md", frozen]),
                         [("ignored-tracked", ".external/checkout/README.md")])

    def test_executable_objects_fail_by_content_not_name(self):
        self.write("tools/helper", b"\xcf\xfa\xed\xfe\x07\x00\x00\x01rest")
        self.write("tools/linux-helper.bin", b"\x7fELF\x02\x01\x01")
        self.write("tools/libx.txt", b"!<arch>\nmember")
        self.write("docs/assets/picture.png", b"\x89PNG\r\n\x1a\n")
        self.tracked.append("libs/missing-submodule/file")  # absent on disk: skipped
        self.assertEqual(self.findings("executable-object"), [
            ("executable-object", "tools/helper"), ("executable-object", "tools/linux-helper.bin"),
            ("executable-object", "tools/libx.txt")])

    def test_platform_code_belongs_in_the_platform_repository(self):
        self.write("coordinator/api/server.go", "package api\n")
        self.write("scripts/sidecar/src/main.rs", "fn main() {}\n")
        self.write("tools/go.mod", "module x\n")
        self.write("scripts/goal.py", "print('go')\n")
        self.assertEqual(self.findings("platform-code"), [
            ("platform-code", "coordinator/api/server.go"), ("platform-code", "scripts/sidecar/src/main.rs"),
            ("platform-code", "tools/go.mod")])

    def test_workflows_never_check_out_the_private_platform(self):
        self.write(".github/workflows/bad.yml",
                   "steps:\n  - uses: actions/checkout\n    with:\n      repository: Layr-Labs/darkbloom-platform\n")
        self.write(".github/workflows/fine.yml", "# docs: https://github.com/Layr-Labs/darkbloom-platform\n")
        self.assertEqual(self.findings("private-checkout"), [("private-checkout", ".github/workflows/bad.yml")])

    def test_instruction_files_cite_only_existing_paths_targets_and_workflows(self):
        self.write("docs/README.md", "# Docs\n")
        self.write("docs/threat-model.yaml", "threats: []\n")
        # docs-check.sh checks links in docs/ and paths cited there; this rule leaves them to it.
        self.write("docs/AGENTS.md", "Read [gone](missing.md) and `scripts/gone.py`; run `make vanished-docs`;\n"
                   "update `threat-model.yaml`.\n")
        self.write(".agents/skills/helper/SKILL.md", "---\nname: helper\ndescription: Helps.\n---\n"
                   "Run `make docs-check`, `make vanished`, `make docs-check FILES=x`.\n"
                   "Read [the docs](../../../docs/README.md) and [gone](../../../docs/missing.md).\n"
                   "Cite `scripts/docs-check.sh`, `scripts/removed.py`, `changelog.d/<topic>.md`,\n"
                   "`.external/` and `console-ui/src/lib/telemetry-types.ts` (another repository).\n"
                   "See `ci-dev.yml` and `gone.yml`.\n\n```sh\nmake fenced-example\n`scripts/fenced.py`\n```\n")
        self.assertEqual(sorted((f.path, f.message) for f in RULES.check(
            self.root, ["instruction-references"], tracked=self.tracked, ignored=[])), [
            (".agents/skills/helper/SKILL.md", "cites missing path `scripts/removed.py`"),
            (".agents/skills/helper/SKILL.md", "links to missing `../../../docs/missing.md`"),
            (".agents/skills/helper/SKILL.md", "names missing make target `vanished`"),
            (".agents/skills/helper/SKILL.md", "names missing workflow or file `gone.yml`"),
            ("docs/AGENTS.md", "names missing make target `vanished-docs`")])

    def test_uninitialized_submodule_paths_are_not_reported(self):
        self.write(".gitmodules", '[submodule "libs/mlx-swift"]\n\tpath = libs/mlx-swift\n'
                   '[submodule "libs/mlx"]\n\tpath = libs/mlx\n')
        (self.root / "libs/mlx-swift").mkdir(parents=True)  # initialized checkouts fill it; CI leaves it empty
        self.write("libs/local/README.md", "A directory of this repository.\n")
        self.write("AGENTS.md", "Build from `libs/mlx-swift/Source/Cmlx/mlx` and `libs/mlx/mlx/backend`;\n"
                   "see `libs/local/README.md` and `libs/local/missing.md`.\n")
        self.assertEqual(self.messages("instruction-references"), ["cites missing path `libs/local/missing.md`"])

    def test_instruction_files_have_byte_budgets(self):
        self.write("AGENTS.md", "x" * (RULES.INSTRUCTION_BUDGETS["AGENTS.md"] + 1))
        self.write("landing/AGENTS.md", "y" * (RULES.DEFAULT_INSTRUCTION_BUDGET + 1))
        self.write("CLAUDE.md", "short\n")
        self.assertEqual(self.findings("instruction-size"), [
            ("instruction-size", "AGENTS.md"), ("instruction-size", "landing/AGENTS.md")])

    def test_skills_are_discoverable(self):
        self.write(".agents/skills/good-skill/SKILL.md", "---\nname: good-skill\ndescription: Does it.\n---\nBody\n")
        self.write(".agents/skills/renamed/SKILL.md", "---\nname: other\ndescription: Does it.\n---\nBody\n")
        self.write(".agents/skills/silent/SKILL.md", "---\nname: silent\n---\nBody\n")
        self.write(".agents/skills/Bad_Name/SKILL.md", "Body only\n")
        self.assertEqual(sorted(self.findings("skill-metadata")), [
            ("skill-metadata", ".agents/skills/Bad_Name/SKILL.md"), ("skill-metadata", ".agents/skills/Bad_Name/SKILL.md"),
            ("skill-metadata", ".agents/skills/renamed/SKILL.md"), ("skill-metadata", ".agents/skills/silent/SKILL.md")])

    def test_current_docs_cite_symbols_not_lines(self):
        self.write("docs/architecture/x.md", "See `provider-swift/Sources/A.swift:120` and `scripts/b.py:3-9`.\n"
                   "Ports such as `127.0.0.1:8080` and `A.swift` (`Symbol`) are fine.\n"
                   "```text\nexample.swift:12\n```\n")
        self.write("docs/reports/2026-01-01-x.md", "Frozen: `provider-swift/Sources/A.swift:120`.\n")
        frozen_doc, frozen = next(iter(RULES.LINE_CITATIONS_ALLOWED.items()))
        self.write(frozen_doc, f"Predates the check: {sorted(frozen)[0]}; new: `scripts/c.py:7`.\n")
        self.assertEqual(sorted(self.messages("doc-line-citation")), [
            "`provider-swift/Sources/A.swift:120` cites a line; cite the path and symbol",
            "`scripts/b.py:3-9` cites a line; cite the path and symbol",
            "`scripts/c.py:7` cites a line; cite the path and symbol"])

    def test_pages_do_not_claim_the_coordinator_never_sees_plaintext(self):
        self.write("docs/provider/a.md", "Sealed, so the coordinator\nnever sees plaintext.\n")
        self.write("landing/src/content/b.ts", "export const copy = 'The coordinator cannot read the plaintext';\n")
        self.write("docs/AGENTS.md", '"the coordinator never sees plaintext" is false and must not appear.\n')
        self.write("docs/reports/2026-01-01-old.md", "The coordinator never sees plaintext.\n")
        self.write("docs/architecture/c.md", "The coordinator decrypts and sees plaintext for routing.\n")
        self.assertEqual(sorted(self.findings("plaintext-claim")), [
            ("plaintext-claim", "docs/provider/a.md"), ("plaintext-claim", "landing/src/content/b.ts")])

    def test_main_reports_each_problem_and_fails(self):
        self.write("coordinator/main.go", "package main\n")
        stdout, stderr = io.StringIO(), io.StringIO()
        original = RULES.git_paths
        RULES.git_paths = lambda root, *args: [] if args else list(self.tracked)
        self.addCleanup(setattr, RULES, "git_paths", original)
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            status = RULES.main(["--rule", "platform-code"], self.root)
        self.assertEqual(status, 1)
        self.assertIn("contribution-rules: platform-code: coordinator/main.go: backend", stderr.getvalue())
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            self.assertEqual(RULES.main(["--rule", "private-checkout"], self.root), 0)
        self.assertIn("1 rule(s) OK", stdout.getvalue())


if __name__ == "__main__":
    unittest.main()
