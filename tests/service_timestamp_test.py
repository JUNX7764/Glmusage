import os
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


class ServiceTimestampTest(unittest.TestCase):
    def test_service_dates_ignore_locale_but_keep_local_wall_time(self):
        with tempfile.TemporaryDirectory() as temp:
            binary = Path(temp) / "service-timestamp"
            subprocess.run(["swiftc", str(ROOT / "Sources/GLMServiceTimestamp.swift"),
                            str(ROOT / "tests/fixtures/service-timestamp/main.swift"),
                            "-o", str(binary)], check=True, timeout=120)
            for locale in ("th_TH@calendar=buddhist", "ar_EG", "en_US"):
                for zone, start, end in [("Asia/Shanghai", "16", "17"),
                                         ("America/Los_Angeles", "00", "01")]:
                    with self.subTest(locale=locale, zone=zone):
                        first = f"2027-01-15 {start}:00:00"
                        last = f"2027-01-15 {end}:00:00"
                        result = subprocess.run([str(binary), first, "-AppleLocale", locale],
                                                env={**os.environ, "TZ": zone},
                                                check=True, text=True, capture_output=True, timeout=15)
                        self.assertEqual(result.stdout.splitlines(),
                                         [f"startTime={first}", f"endTime={last}", "1800000000"])
