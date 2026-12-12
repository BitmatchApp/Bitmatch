"""Exercise both paired simulator phases without invoking Xcode or a device."""
import contextlib
import io
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import Mock, patch


cart = runpy.run_path(str(Path(__file__).with_name("test-remote-cart.py")))


class SimulatorCartTests(unittest.TestCase):
    def test_device_and_ambiguous_destinations_stop_before_build(self):
        for destination in ("platform=iOS,id=phone", "id=phone", "platform=macOS",
                            "platform=iOS Simulator", "platform=iOS Simulator,id=",
                            "platform=iOS Simulator,platform=iOS,id=phone",
                            "platform=iOS Simulator,name=Cart, platform = iOS"):
            with self.subTest(destination=destination):
                errors = io.StringIO()
                with patch.object(sys, "argv", ["cart", "--destination", destination]), \
                        patch("subprocess.run") as build, patch("subprocess.Popen") as launch, \
                        contextlib.redirect_stderr(errors):
                    launch.return_value.poll.return_value = 0
                    launch.return_value.returncode = 0
                    launch.return_value.wait.return_value = 0
                    with self.assertRaises(SystemExit) as stopped:
                        cart["main"]()
                self.assertEqual(stopped.exception.code, 2)
                self.assertIn("test-physical-cart.py", errors.getvalue())
                build.assert_not_called()
                launch.assert_not_called()

    def test_both_mobile_phases_use_the_simulator_sdk(self):
        for destination in ("platform=iOS Simulator,name=BitMatch iPad,OS=27.0",
                            "platform=iOS Simulator,id=SIMULATOR-ID"):
            with self.subTest(destination=destination):
                process = Mock(returncode=0)
                process.poll.return_value = 0
                process.wait.return_value = 0
                with patch.object(sys, "argv", ["cart", "--destination", destination, "--jobs", "1"]), \
                        patch("subprocess.run") as build, patch("subprocess.Popen", return_value=process) as launch:
                    cart["main"]()
                for phase in (build, launch):
                    self.assertEqual(phase.call_count, 2)
                    host, mobile = (call.args[0] for call in phase.call_args_list)
                    self.assertNotIn("iphonesimulator", host)
                    self.assertEqual(mobile[mobile.index("-sdk") + 1], "iphonesimulator")
                    self.assertEqual(mobile[mobile.index("-destination") + 1], destination)
                    for command in (host, mobile):
                        self.assertEqual(command[command.index("-jobs") + 1], "1")


if __name__ == "__main__":
    unittest.main()
