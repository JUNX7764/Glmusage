import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ResetSafetyTest(unittest.TestCase):
    def test_pending_storage_and_confirmation(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "reset-safety"
            sources = ["GLMPrivateFile.swift", "GLMPendingResetStore.swift", "GLMResetConfirmation.swift", "GLMResetIdentity.swift"]
            subprocess.run(["swiftc", "-target", "arm64-apple-macos13.0",
                            *(str(ROOT / "Sources" / name) for name in sources),
                            str(ROOT / "tests/fixtures/reset-safety/main.swift"),
                            "-o", str(binary)], cwd=ROOT, check=True, timeout=120)
            result = subprocess.run([str(binary), str(Path(tmp) / "fixture")], cwd=ROOT,
                                    capture_output=True, text=True, timeout=15)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("reset safety fixture passed", result.stdout)
            self.assertIn("reset confirmation fixture passed", result.stdout)
