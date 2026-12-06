#!/usr/bin/env python3
"""Check that the automatic release graph can handle failed and skipped ancestors."""

import importlib.util
from pathlib import Path
import re
import unittest

WORKFLOWS = Path(__file__).resolve().parents[2] / ".github" / "workflows"
SCRIPTS = WORKFLOWS.parents[1] / "scripts"
JOB = re.compile(r"^  ([a-zA-Z0-9_-]+):\s*$", re.MULTILINE)
FIELD = re.compile(r"^    ([a-zA-Z0-9_-]+):([^\n]*)", re.MULTILINE)
STATUS_CHECK = re.compile(r"(?:!\s*cancelled|\balways)\(\)")
RESULT_CHECK = re.compile(r"\bneeds\.([a-zA-Z0-9_-]+)\.result\b")


def read_jobs(path):
    """Read job-level keys and their continuations without a YAML dependency."""
    lines = path.read_text().split("\njobs:\n", 1)[1]
    jobs = {}
    matches = list(JOB.finditer(lines))
    for index, job in enumerate(matches):
        end = matches[index + 1].start() if index + 1 < len(matches) else len(lines)
        block = lines[job.end():end]
        fields = {}
        keys = list(FIELD.finditer(block))
        for number, field in enumerate(keys):
            end = keys[number + 1].start() if number + 1 < len(keys) else len(block)
            tail = block[field.end():end].strip()
            fields[field[1]] = "\n".join((field[2].strip(), tail)).strip()
        jobs[job[1]] = fields
    return jobs


def dependencies(value):
    if value.startswith("- "):
        return {line.removeprefix("- ").strip() for line in map(str.strip, value.splitlines()) if line}
    return {item.strip() for item in value.strip("[]").split(",") if item.strip()}


class WorkflowTests(unittest.TestCase):
    def test_dependent_jobs_override_implicit_success_and_check_a_dependency(self):
        for name in ("auto-release.yml", "auto-release-watch.yml"):
            jobs = read_jobs(WORKFLOWS / name)
            self.assertTrue(jobs)
            for job, fields in jobs.items():
                if "needs" not in fields:
                    continue
                with self.subTest(workflow=name, job=job):
                    direct = dependencies(fields["needs"])
                    self.assertTrue(direct and direct <= jobs.keys(), "expected valid direct dependencies")
                    condition = fields.get("if", "")
                    self.assertRegex(condition, STATUS_CHECK, "job relies on implicit success()")
                    self.assertTrue(set(RESULT_CHECK.findall(condition)) & direct,
                                    "condition must check a direct dependency result")

    def test_scope_decides_before_any_candidate_gate_or_promotion(self):
        jobs = read_jobs(WORKFLOWS / "auto-release.yml")
        scope, candidate = jobs["scope"], jobs["candidate"]

        def condition(job):
            return " ".join(job["if"].removeprefix(">-").split())

        self.assertNotIn("needs", scope)
        self.assertIn("scripts/omarchy-auto-release.py ci-scope", scope["steps"])
        self.assertEqual(scope["permissions"].split(), ["contents:", "read", "actions:", "read"])
        # The scope job runs for exactly the events the candidate accepts, including a green CI conclusion.
        self.assertIn("github.event.workflow_run.conclusion == 'success'", scope["if"])
        self.assertTrue(condition(candidate).endswith(" && " + condition(scope)))
        self.assertEqual(dependencies(candidate["needs"]), {"scope"})
        # Only an explicit verdict proceeds; an empty or missing output can never start a release.
        self.assertTrue(condition(candidate).startswith(
            "!cancelled() && needs.scope.result == 'success' && needs.scope.outputs.scope == 'proceed' && "))
        for job in ("native_candidate", "promote", "watch_promotion"):
            with self.subTest(job=job):
                self.assertIn("needs.candidate.result == 'success'"
                              if job != "watch_promotion" else "needs.promote.result == 'success'", jobs[job]["if"])

    def test_scope_inventory_is_every_omarchy_ci_job(self):
        spec = importlib.util.spec_from_file_location("auto_release", SCRIPTS / "omarchy-auto-release.py")
        auto = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(auto)
        text = (WORKFLOWS / "omarchy-ci.yml").read_text().split("\njobs:\n", 1)[1]
        names, matrices = [], {}
        for job in re.finditer(r"^  [a-zA-Z0-9_-]+:\n((?:    .*\n|\n)*)", text, re.MULTILINE):
            name = re.search(r"^    name: (.+)$", job[1], re.MULTILINE)[1]
            names.append(name.replace(auto.MATRIX, "{arch}"))
            if auto.MATRIX in name:
                matrices[name] = set(re.findall(r"arch: (?:\[([^]]+)\]|(\S+))", job[1]))
        self.assertEqual(sorted(names), sorted(auto.CI_JOBS))
        for name, found in matrices.items():
            with self.subTest(matrix=name):
                arches = {arch.strip() for listed, single in found for arch in (listed or single).split(",")}
                self.assertEqual(arches, set(auto.promotion.ARCHITECTURES))
        self.assertLessEqual(set(auto.UNFILTERED_JOBS) | set(auto.BUILD_JOBS), set(auto.CI_JOBS))

    def test_watch_rehearsal_inherits_read_only_permissions(self):
        path = WORKFLOWS / "auto-release.yml"
        dry_run = read_jobs(path)["watch_dry_run"]
        self.assertRegex(path.read_text(), r"(?m)^permissions:\n  contents: read\n\n")
        self.assertNotIn("permissions", dry_run)
        self.assertNotIn("uses", dry_run)
        self.assertIn("inputs.force_failure", dry_run["if"])
        self.assertIn("python3 -I scripts/tests/test_omarchy_auto_release.py --rehearse-retract", dry_run["steps"])

    def test_production_watch_retracts_only_after_evaluation_and_never_on_dispatch(self):
        watch = read_jobs(WORKFLOWS / "auto-release-watch.yml")
        self.assertEqual(dependencies(watch["retract"]["needs"]), {"evaluate"})
        self.assertIn("needs.evaluate.outputs.action == 'retract'", watch["retract"]["if"])
        self.assertIn("synthetic_verdict", dependencies(watch["evaluate"]["needs"]))
        self.assertIn("inputs.dry_run && needs.synthetic_verdict.result == 'success'", watch["evaluate"]["if"])
        self.assertIn("needs.synthetic_verdict.outputs.attempts", watch["evaluate"]["steps"])
        self.assertIn("inputs.dry_run &&", watch["synthetic_verdict"]["if"])
        self.assertIn("!inputs.dry_run", watch["native_published"]["if"])
        self.assertIn("--rehearse-retract", watch["retract"]["steps"])
        self.assertIn("!inputs.dry_run && github.event_name !=", watch["retract"]["steps"])


if __name__ == "__main__":
    unittest.main()
