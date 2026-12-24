import contextlib
import io
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import lab


HEADER = "Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll\n"
LINK = "en0 1500 <Link#4> aa:bb:cc:dd:ee:ff 10 0 1000 20 0 2000 0\n"
IP = "en0 1500 192.0.2 192.0.2.22 10 - 1000 20 - 2000 -\n"


class LabTests(unittest.TestCase):
    def test_link_only_no_double_count_or_addresses(self):
        result = lab.parse_netstat(HEADER + LINK + IP)
        self.assertEqual(result, {"en0": {"rx_bytes": 1000, "tx_bytes": 2000}})
        self.assertNotIn("aa:bb", json.dumps(result))
        self.assertNotIn("192.0", json.dumps(result))

    def test_addressless_interfaces_and_down_flag(self):
        result = lab.parse_netstat(HEADER + "utun0* 1500 <Link#3> 1 0 30 2 0 50 0\n")
        self.assertEqual(result["utun0"], {"rx_bytes": 30, "tx_bytes": 50})

    def test_unknown_is_not_zero(self):
        self.assertEqual(lab.parse_netstat("Permission denied"), {})
        self.assertEqual(lab.parse_netstat(HEADER + LINK.replace("1000", "-")), {})
        self.assertEqual(lab.parse_netstat(HEADER + LINK.replace("1000", "-1")), {})

    def test_duplicate_is_ambiguous(self):
        with self.assertRaises(ValueError):
            lab.parse_netstat(HEADER + LINK + LINK)

    def test_delta_and_reset(self):
        before = {"rx_bytes": 100, "tx_bytes": 200}
        after = {"rx_bytes": 1000100, "tx_bytes": 2000200}
        self.assertEqual(lab.delta(before, after, 2), ("OK", {"rx_mbps": 4, "tx_mbps": 8}))
        self.assertEqual(lab.delta(after, before, 2), ("COUNTER_RESET", None))
        self.assertEqual(lab.delta(None, after, 2), ("BASELINE", None))
        self.assertEqual(lab.delta(before, after, 0), ("INVALID_INTERVAL", None))

    def test_percentiles(self):
        self.assertEqual(lab.percentile([3, 1, 2], .5), 2)
        self.assertEqual(lab.percentile(list(range(1, 101)), .95), 95)
        self.assertIsNone(lab.percentile([], .95))

    def test_errors_are_redacted(self):
        failed = subprocess.CompletedProcess([], 1, "SECRET", "SECRET_IP")
        with patch("lab.subprocess.run", return_value=failed):
            self.assertEqual(lab.run_readonly(["dummy"]), ("", "COMMAND_FAILED"))
        with patch("lab.subprocess.run", side_effect=subprocess.TimeoutExpired("dummy", 1)):
            self.assertEqual(lab.run_readonly(["dummy"]), ("", "TIMEOUT"))
        with patch("lab.subprocess.run", side_effect=FileNotFoundError()):
            self.assertEqual(lab.run_readonly(["dummy"]), ("", "UNAVAILABLE"))

    def test_camera_example(self):
        rows = lab.camera_rows(Path(__file__).with_name("camera-example.csv"))
        self.assertEqual(rows[0]["relative_display_delay_ms"], 25)
        self.assertAlmostEqual(rows[0]["one_camera_frame_ms"], 1000/240)

    def test_camera_cli_even_median(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "camera.csv"
            path.write_text("trial,source_frame,target_frame,camera_fps\na,0,2,100\nb,0,4,100\n")
            with contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(lab.main(["camera", "--mode", "sidecar-wifi", "--csv", str(path),
                                          "--output", directory]), 0)
            report = json.loads(next(Path(directory).glob("*/camera-summary.json")).read_text())
            self.assertEqual(report["median_ms"], 30)
            self.assertEqual(report["p95_ms"], 40)
            self.assertTrue(report["small_sample_warning"])

    def test_no_counters_is_insufficient(self):
        clock = [0.0]
        def sleep(seconds):
            clock[0] += seconds
        with tempfile.TemporaryDirectory() as directory:
            with patch("lab.platform.system", return_value="Darwin"), \
                 patch("lab.run_readonly", return_value=("", "COMMAND_FAILED")), \
                 patch("lab.time.monotonic", side_effect=lambda: clock[0]), \
                 patch("lab.time.sleep", side_effect=sleep), contextlib.redirect_stdout(io.StringIO()):
                code = lab.main(["collect", "--mode", "baseline", "--phase", "idle",
                                 "--seconds", "3", "--output", directory])
            self.assertEqual(code, 2)
            report = json.loads(next(Path(directory).glob("*/summary.json")).read_text())
            self.assertEqual(report["quality"], "INSUFFICIENT_DATA")
            self.assertEqual(report["interfaces"], {})

    def test_camera_invalid(self):
        cases = ["x,10,9,240", "x,0,2,nan", "x,0,2,0", "x,-1,2,240",
                 "x,0,2,inf", ",0,2,240", "x,0,2,240\nx,3,4,240"]
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "data.csv"
            for body in cases:
                path.write_text("trial,source_frame,target_frame,camera_fps\n" + body)
                with self.assertRaises(ValueError):
                    lab.camera_rows(path)
            path.write_text("wrong,header\n")
            with self.assertRaises(ValueError):
                lab.camera_rows(path)

    def test_argument_rejection(self):
        with contextlib.redirect_stderr(io.StringIO()):
            for extra in (["--seconds", "nan"], ["--seconds", "900"],
                          ["--render-width", "1920"], ["--seconds", "3", "--interval", "5"]):
                with self.assertRaises(SystemExit):
                    lab.main(["collect", "--mode", "baseline", "--phase", "idle"] + extra)

    def test_collection_failure_then_recovery_and_privacy(self):
        # Deterministic fake time and command results; no real device/network access.
        current_time = [0.0]
        def sleep(seconds):
            current_time[0] += seconds
        reads = [(HEADER + LINK + IP, "OK"), ("", "COMMAND_FAILED"),
                 (HEADER + LINK, "OK"), (HEADER + LINK.replace("1000", "2000"), "OK")]
        with tempfile.TemporaryDirectory() as directory:
            with patch("lab.platform.system", return_value="Darwin"), \
                 patch("lab.run_readonly", side_effect=reads), \
                 patch("lab.time.monotonic", side_effect=lambda: current_time[0]), \
                 patch("lab.time.sleep", side_effect=sleep), contextlib.redirect_stdout(io.StringIO()):
                result = lab.main(["collect", "--mode", "baseline", "--phase", "idle",
                                   "--seconds", "4", "--output", directory])
            self.assertEqual(result, 0)
            output = next(Path(directory).iterdir())
            summary = json.loads((output / "summary.json").read_text())
            self.assertEqual(summary["interfaces"]["en0"]["valid_intervals"], 1)
            self.assertEqual(summary["command_status_counts"]["COMMAND_FAILED"], 1)
            for file in output.iterdir():
                self.assertNotIn("aa:bb", file.read_text())
                self.assertNotIn("192.0.2", file.read_text())

    def test_interrupt_saves_partial(self):
        with tempfile.TemporaryDirectory() as directory:
            with patch("lab.platform.system", return_value="Darwin"), \
                 patch("lab.run_readonly", side_effect=KeyboardInterrupt()), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(lab.main(["collect", "--mode", "baseline", "--phase", "idle",
                                          "--output", directory]), 2)
            summary = json.loads(next(Path(directory).glob("*/summary.json")).read_text())
            self.assertTrue(summary["interrupted"])
            self.assertEqual(summary["quality"], "INSUFFICIENT_DATA")

    def test_output_never_overwrites(self):
        with tempfile.TemporaryDirectory() as directory:
            first = lab.new_output(directory, "test-")
            second = lab.new_output(directory, "test-")
            self.assertNotEqual(first, second)
            lab.write_json(first / "one.json", {"original": True})
            with self.assertRaises(FileExistsError):
                lab.write_json(first / "one.json", {})


if __name__ == "__main__":
    unittest.main()
