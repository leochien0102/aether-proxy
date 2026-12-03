"""Offline CLI contract tests: temporary files only, no target/host kernel access."""

import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "tools" / "tcp_revoke_kconfig.py"
SYMBOLS = ("CONFIG_INET_DIAG", "CONFIG_INET_TCP_DIAG", "CONFIG_INET_DIAG_DESTROY")
BUILTIN = "".join(f"{symbol}=y\n" for symbol in SYMBOLS)
MODULAR = BUILTIN.replace("CONFIG_INET_DIAG=y", "CONFIG_INET_DIAG=m").replace(
    "CONFIG_INET_TCP_DIAG=y", "CONFIG_INET_TCP_DIAG=m"
)
TARGET_SUMMARY = MODULAR.replace("CONFIG_INET_DIAG_DESTROY=y", "# CONFIG_INET_DIAG_DESTROY is not set")


class GateTests(unittest.TestCase):
    def invoke(self, text, *options):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / ".config"
            path.write_text(text, encoding="utf-8")
            process = subprocess.run(
                [sys.executable, str(SCRIPT), str(path), *options],
                capture_output=True, text=True, check=False, timeout=10,
            )
        result = json.loads(process.stdout)
        self.assertFalse(result["runtime_verified"])
        self.assertFalse(result["disconnect_attempted"])
        return process.returncode, result

    def test_target_summary_compile_block_beats_inventory(self):
        for options in ((), ("--tool-status", "present", "--modules-status", "present")):
            with self.subTest(options=options):
                code, result = self.invoke(TARGET_SUMMARY, *options)
                self.assertEqual((code, result["status"]), (1, "blocked_compile"))
                self.assertEqual(result["reasons"], ["CONFIG_INET_DIAG_DESTROY=n"])
                self.assertEqual(result["required_modules"], ["inet_diag", "tcp_diag"])

    def test_builtin_static_positive(self):
        code, result = self.invoke(BUILTIN, "--tool-status", "present")
        self.assertEqual((code, result["status"]), (0, "static_prerequisites_only"))
        self.assertEqual(result["required_modules"], [])
        self.assertEqual(result["inventory"]["modules"], "unknown")

    def test_modular_static_positive(self):
        code, result = self.invoke(MODULAR, "--tool-status", "present", "--modules-status", "present")
        self.assertEqual((code, result["status"]), (0, "static_prerequisites_only"))
        self.assertEqual(result["required_modules"], ["inet_diag", "tcp_diag"])

    def test_inventory_fail_closed(self):
        for kind, text in (("modules", MODULAR), ("tool", BUILTIN)):
            for state in ("missing", "unknown"):
                with self.subTest(kind=kind, state=state):
                    options = ["--tool-status", "present"] if kind == "modules" else []
                    code, result = self.invoke(text, *options, f"--{kind}-status", state)
                    self.assertEqual((code, result["status"]), (1, "blocked_inventory"))
                    self.assertIn(state, " ".join(result["reasons"]))

    def test_each_compile_requirement(self):
        for symbol in SYMBOLS:
            for replacement in (f"{symbol}=n", f"# {symbol} is not set"):
                with self.subTest(replacement=replacement):
                    code, result = self.invoke(BUILTIN.replace(f"{symbol}=y", replacement))
                    self.assertEqual((code, result["status"]), (1, "blocked_compile"))
                    self.assertIn(f"{symbol}=n", result["reasons"])

    def test_incomplete_is_not_explicit_disabled(self):
        for text in ("", "# config fragment\n", BUILTIN.replace("CONFIG_INET_DIAG_DESTROY=y\n", "")):
            with self.subTest(text=text):
                code, result = self.invoke(text)
                self.assertEqual((code, result["status"]), (2, "invalid_config"))
                self.assertTrue(any("missing" in reason for reason in result["reasons"]))

    def test_invalid_and_duplicates(self):
        for extra in ("CONFIG_INET_DIAG=y", "CONFIG_INET_DIAG=n", "CONFIG_INET_TCP_DIAG=wat",
                      "CONFIG_INET_DIAG_DESTROY=m", "CONFIG_INET_DIAG=y trailing",
                      "# CONFIG_INET_DIAG is not set trailing", "#CONFIG_INET_DIAG is not set",
                      "CONFIG_INET_DIAG = y"):
            with self.subTest(extra=extra):
                code, result = self.invoke(BUILTIN + extra + "\n")
                self.assertEqual((code, result["status"]), (2, "invalid_config"))

    def test_destroy_is_bool(self):
        code, result = self.invoke(BUILTIN.replace("CONFIG_INET_DIAG_DESTROY=y", "CONFIG_INET_DIAG_DESTROY=m"))
        self.assertEqual((code, result["status"]), (2, "invalid_config"))
        self.assertTrue(any("is bool" in reason for reason in result["reasons"]))

    def test_normal_format_and_unrelated_symbols(self):
        text = "\r\n".join("  " + line for line in BUILTIN.rstrip().splitlines())
        text += '\r\nCONFIG_OTHER="a string"\r\n# CONFIG_UNRELATED is not set'
        code, result = self.invoke(text, "--tool-status", "present")
        self.assertEqual((code, result["status"]), (0, "static_prerequisites_only"))
        self.assertEqual(set(result["symbols"]), set(SYMBOLS))

    def test_io_errors(self):
        with tempfile.TemporaryDirectory() as directory:
            for path in (Path(directory) / "absent", Path(directory)):
                with self.subTest(path=str(path)):
                    process = subprocess.run([sys.executable, str(SCRIPT), str(path)],
                                             capture_output=True, text=True, timeout=10)
                    result = json.loads(process.stdout)
                    self.assertEqual((process.returncode, result["status"]), (2, "invalid_config"))
                    self.assertFalse(result["disconnect_attempted"])

    def test_cli_errors(self):
        for options in ([], ["ignored", "--tool-status", "invalid"]):
            with self.subTest(options=options):
                process = subprocess.run([sys.executable, str(SCRIPT), *options],
                                         capture_output=True, text=True, timeout=10)
                self.assertEqual(process.returncode, 2)
                self.assertIn("usage:", process.stderr)


if __name__ == "__main__":
    unittest.main()
