"""Offline regression tests for the installer packaging entry point."""
import base64
import io
import json
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parent.parent
SCRIPT = ROOT / "tools" / "build.py"


class BuildTests(unittest.TestCase):
    def run_build(self, out, *flags):
        return subprocess.run(
            [sys.executable, str(SCRIPT), "--output-dir", str(out), *flags],
            capture_output=True, text=True, check=False,
        )

    def test_portable_packages_are_complete_blank_and_repeatable(self):
        with tempfile.TemporaryDirectory() as tmp:
            a, b = Path(tmp) / "first", Path(tmp) / "second"
            for out in (a, b):
                result = self.run_build(out, "--bat-only")
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                self.assertEqual({p.suffix for p in out.iterdir()}, {".bat", ".zip"})
            for p in a.iterdir():
                self.assertEqual(p.read_bytes(), (b / p.name).read_bytes())
            bat = next(a.glob("*.bat"))
            with zipfile.ZipFile(next(a.glob("*.zip"))) as outer:
                self.assertEqual(outer.namelist(), [bat.name])
                self.assertEqual(outer.read(bat.name), bat.read_bytes())
            command, encoded = bat.read_bytes().split(b"\r\n::PAYDATA::\r\n", 1)
            payload = encoded.split(b"\r\n::ENDPAYLOAD::", 1)[0]
            self.assertIn(b"'ui-wizard.ps1'", command)
            self.assertNotIn(b"'setup-wizard.bat'", command)
            self.assertIn(b"CAMPUS_PKG_SOURCE", command)
            with zipfile.ZipFile(io.BytesIO(base64.b64decode(payload, validate=True))) as inner:
                self.assertIsNone(inner.testzip())
                names = set(inner.namelist())
                self.assertIn("ui-wizard.ps1", names)
                self.assertIn("campus-autologin.ps1", names)
                self.assertIn("brand.png", names)
                self.assertIn("brand.ico", names)
                self.assertIn("webpay_yanglin.png", names)
                self.assertIn("webpay_haiyuan.png", names)
                cfg = json.loads(inner.read("config.json"))
                self.assertEqual([cfg[key] for key in ("Account", "Password", "PortalUrl")], ["", "", ""])
                for name in names - {"config.json"}:
                    self.assertEqual(inner.read(name), (ROOT / "src" / name).read_bytes())

    @unittest.skipIf(sys.platform == "win32", "EXE prerequisite tested on non-Windows")
    def test_full_build_fails_before_touching_output_on_non_windows(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "existing"
            out.mkdir()
            marker = out / "existing.exe"
            marker.write_bytes(b"old output")
            result = self.run_build(out)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("EXE build requires Windows", result.stderr)
            self.assertEqual({p.name for p in out.iterdir()}, {"existing.exe"})
            self.assertEqual(marker.read_bytes(), b"old output")


if __name__ == "__main__":
    unittest.main()
