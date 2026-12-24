import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
HISTORY = ROOT / "Sources" / "QuotaCycleHistory.swift"
MODEL = ROOT / "Sources" / "QuotaPace.swift"
OVERVIEW = ROOT / "Sources" / "QuotaOverview.swift"
FIXTURE = ROOT / "tests" / "fixtures" / "quota-pace" / "main.swift"


class QuotaPaceTest(unittest.TestCase):
    def test_pure_reference_math_and_details(self):
        with tempfile.TemporaryDirectory() as tmp:
            runner = Path(tmp) / "quota-pace-runner"
            compiled = subprocess.run(
                ["swiftc", "-target", "arm64-apple-macos13.0",
                 str(HISTORY), str(OVERVIEW), str(MODEL), str(FIXTURE), "-o", str(runner)],
                capture_output=True, text=True)
            self.assertEqual(compiled.returncode, 0,
                             "failed to compile quota pace runner:\n" + compiled.stderr)
            result = subprocess.run([str(runner)], capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
            self.assertIn("QuotaPace pure regression: PASS", result.stdout)


if __name__ == "__main__":
    unittest.main()
