#!/usr/bin/env python3
"""Exercise review.sh in disposable repositories, without running real suites."""
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


REVIEW = Path(__file__).resolve().parents[1] / "review.sh"


class ReviewTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.repo = self.root / "repo"
        self.repo.mkdir()
        self.trace = self.root / "calls"
        self.env = dict(os.environ, HOME=str(self.root),
                        GIT_CONFIG_NOSYSTEM="1", CALLS=str(self.trace))
        for key in list(self.env):
            if key.startswith("GIT_") and key != "GIT_CONFIG_NOSYSTEM":
                del self.env[key]
        self.env.pop("CI_TOOLS_DIR", None)
        self.git("init", "-b", "main")
        self.git("config", "user.name", "Review Test")
        self.git("config", "user.email", "review@example.invalid")
        self.put("tests/review.sh", REVIEW.read_text())
        self.put(".gitignore", "tests/host/prefix/\n")
        self.stub("tests/host/bootstrap.sh", 'echo bootstrap >> "$CALLS"\n'
                  '[ "${FAIL_STAGE:-}" != bootstrap ] || exit 7\n'
                  'mkdir -p tests/host/prefix/bin\n'
                  'printf "#!/bin/sh\\nexit 0\\n" > tests/host/prefix/bin/ucode\n'
                  'chmod +x tests/host/prefix/bin/ucode\n')
        self.stub("tests/host/ucode", 'case "$*" in\n'
                  'tests/run.uc) stage=unit ;;\n'
                  '*) stage=compile ;;\nesac\n'
                  'echo "$stage $*" >> "$CALLS"\n'
                  '[ "${FAIL_STAGE:-}" != "$stage" ] || exit 7\n'
                  'echo ok\n')
        for stage, path in (("cli", "tests/cli/run.sh"),
                            ("xray", "tests/ci/xray.sh")):
            self.stub(path, f'echo {stage} >> "$CALLS"\n'
                      f'[ "${{FAIL_STAGE:-}}" != {stage} ] || exit 7\n'
                      'echo ok\n')
        self.commit()
        self.base = self.git("rev-parse", "HEAD").stdout.strip()
        self.git("checkout", "-b", "task")
        self.put("sample.uc", "print('ok');\n")
        self.commit()
        cache = self.root / "cache"
        (cache / "xray-test").mkdir(parents=True)
        (cache / "xray-test/xray").touch()
        self.env["CI_TOOLS_DIR"] = str(cache)

    def put(self, path, text):
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(text)

    def stub(self, path, body):
        self.put(path, "#!/bin/sh\n" + body)
        (self.repo / path).chmod(0o755)

    def git(self, *args):
        return subprocess.run(["git", *args], cwd=self.repo, env=self.env,
                              text=True, capture_output=True, check=True)

    def commit(self, message="🧪 测试夹具"):
        self.git("add", ".")
        self.git("commit", "-m", message)

    def run_review(self, *args, code=0):
        result = subprocess.run(["bash", "tests/review.sh", *args],
                                cwd=self.repo, env=self.env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, code, result.stdout + result.stderr)
        return result.stdout + result.stderr

    def calls(self):
        return self.trace.read_text().splitlines() if self.trace.exists() else []

    def test_default_and_explicit_base_run_all_suites(self):
        for args in ((), (self.base,)):
            with self.subTest(args=args):
                self.trace.unlink(missing_ok=True)
                self.run_review(*args)
                stages = [line.split()[0] for line in self.calls()]
                self.assertIn("unit", stages)
                self.assertIn("cli", stages)
                self.assertIn("xray", stages)
                self.assertIn("compile", stages)

    def test_lint_only_keeps_bootstrap_and_compile(self):
        for args in (("--lint-only",), ("--lint-only", self.base)):
            with self.subTest(args=args):
                shutil.rmtree(self.repo / "tests/host/prefix", ignore_errors=True)
                self.trace.unlink(missing_ok=True)
                out = self.run_review(*args)
                self.assertEqual(self.calls(), ["bootstrap", "compile -c -o /dev/null sample.uc"])
                self.assertIn("caller", out.lower())
                for suite in ("tests/run.uc", "tests/cli/run.sh", "tests/ci/xray.sh"):
                    self.assertIn(suite, out)
                self.assertIn("vs " + (args[1] if len(args) > 1 else "main"), out)

    def test_explicit_base_changes_reviewed_diff(self):
        self.put("aether-proxy/bad.sh", "false || true\n")
        self.commit()
        alternate = self.git("rev-parse", "HEAD").stdout.strip()
        self.put("another.uc", "print('ok');\n")
        self.commit()
        for args in ((), ("--lint-only",)):
            with self.subTest(args=args):
                self.run_review(*args, code=1)
                self.trace.unlink()
                self.run_review(*args, alternate)
                compile_calls = [line for line in self.calls() if line.startswith("compile ")]
                self.assertEqual(compile_calls, ["compile -c -o /dev/null another.uc"])

    def test_existing_bootstrap_is_reused(self):
        self.run_review("--lint-only")
        self.trace.unlink()
        self.run_review("--lint-only")
        self.assertFalse(any(line == "bootstrap" for line in self.calls()))

    def test_failure_propagation(self):
        for stage in ("bootstrap", "compile", "unit", "cli", "xray"):
            with self.subTest(stage=stage):
                shutil.rmtree(self.repo / "tests/host/prefix", ignore_errors=True)
                self.env["FAIL_STAGE"] = stage
                args = ("--lint-only",) if stage in ("bootstrap", "compile") else ()
                self.trace.unlink(missing_ok=True)
                self.run_review(*args, code=1)
                stages = [line.split()[0] for line in self.calls()]
                self.assertIn(stage, stages)
                if stage == "bootstrap":
                    self.assertEqual(stages, ["bootstrap"])
                elif not args:
                    for expected in ("unit", "cli", "xray", "compile"):
                        self.assertIn(expected, stages)

    def test_invalid_arguments_fail_before_bootstrap(self):
        for args in (("--unknown",), ("--lint-only", "--unknown"),
                     ("main", "extra"), ("--lint-only", "main", "extra"),
                     ("main", "--lint-only"), ("--lint-only", "--lint-only"),
                     ("",), ("--lint-only", ""),
                     ("missing-base",), ("--lint-only", "missing-base")):
            with self.subTest(args=args):
                self.run_review(*args, code=2)
                self.assertEqual(self.calls(), [])

    def test_lint_only_rejects_static_violations(self):
        cases = (
            ("aether-proxy/bad.sh", "false 2>/dev/null\n", "swallows errors"),
            ("aether-proxy/src/lib/bad.uc", "system('bad');\n", "outside sys.uc"),
            ("bad.uc", "[].join(',');\n", "calls .join()"),
            ("reports/result.txt", "artifact\n", "reports/ is local only"),
        )
        for path, content, diagnostic in cases:
            with self.subTest(path=path):
                self.git("reset", "--hard", "task")
                self.put(path, content)
                self.commit()
                out = self.run_review("--lint-only", code=1)
                self.assertIn(diagnostic, out)
                self.git("reset", "--hard", "HEAD~1")

    def test_lint_only_preserves_scope_warnings(self):
        for path in ("docs/note.md", "tests/run.uc", "tests/host/bootstrap.sh",
                     ".github/workflows/test.yml"):
            self.put(path, "# changed\n")
        # Retain a usable bootstrap while testing the shared-infrastructure warning.
        self.put("tests/host/prefix/bin/ucode", "#!/bin/sh\nexit 0\n")
        (self.repo / "tests/host/prefix/bin/ucode").chmod(0o755)
        self.commit()
        out = self.run_review("--lint-only")
        for diagnostic in ("docs/ changed", "tests/run.uc changed",
                           "tests/host/bootstrap.sh changed", "test.yml changed"):
            self.assertIn(diagnostic, out)

    def test_lint_only_checks_commit_messages(self):
        for message, diagnostic in (("missing emoji", "must start with an emoji"),
                                    ("🧪 fixture\n\nCo-authored-by: bot", "attribution")):
            with self.subTest(message=message):
                self.git("commit", "--allow-empty", "-m", message)
                self.assertIn(diagnostic, self.run_review("--lint-only", code=1))
                self.git("reset", "--hard", "HEAD~1")

    def test_default_without_xray_cache_warns(self):
        del self.env["CI_TOOLS_DIR"]
        self.assertIn("xray -test skipped", self.run_review())
        self.assertNotIn("xray", self.calls())


if __name__ == "__main__":
    unittest.main()
