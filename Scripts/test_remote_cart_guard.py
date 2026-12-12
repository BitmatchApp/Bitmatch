"""Exercise both paired simulator phases without invoking Xcode or a device."""
import contextlib
import io
import json
from pathlib import Path
import runpy
import sys
import unittest
from unittest.mock import Mock, patch


cart = runpy.run_path(str(Path(__file__).with_name("test-remote-cart.py")))


passed = json.dumps(dict(result="Passed", passedTests=1, totalTestCount=1))


class SimulatorCartTests(unittest.TestCase):
    def test_a_clean_exit_cannot_hide_a_skipped_or_missing_walkthrough(self):
        for side in ("Mac", "Simulator"):
            for summary in (dict(result="Passed", passedTests=0, totalTestCount=1),
                            dict(result="Passed", passedTests=0, totalTestCount=0),
                            dict(result="Failed", passedTests=1, totalTestCount=2)):
                with self.subTest(side=side, summary=summary):
                    process = Mock(returncode=0)
                    process.poll.return_value = process.wait.return_value = 0
                    replies = [json.dumps(summary), passed]
                    if side == "Simulator":
                        replies.reverse()
                    with patch.object(sys, "argv", ["cart", "--destination", "platform=iOS Simulator,name=Cart"]), \
                            patch("subprocess.run"), patch("subprocess.Popen", return_value=process), \
                            patch("subprocess.check_output", side_effect=replies):
                        with self.assertRaisesRegex(RuntimeError, side):
                            cart["main"]()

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

    def test_start_plan_change_and_lost_reply_are_separate_walkthroughs(self):
        args = ["cart", "--destination", "platform=iOS Simulator,name=Cart", "--change-start-plan"]
        process = Mock(returncode=0)
        process.poll.return_value = process.wait.return_value = 0
        with patch.object(sys, "argv", args), patch("subprocess.run"), \
                patch("subprocess.Popen", return_value=process) as launch, \
                patch("subprocess.check_output", return_value=passed), \
                contextlib.redirect_stdout(io.StringIO()):
            cart["main"]()
        self.assertEqual(launch.call_count, 2)
        for call in launch.call_args_list:
            env = call.kwargs["env"]
            self.assertEqual(env["TEST_RUNNER_BITMATCH_REMOTE_UI_CHANGE_PLAN"], "1")
            self.assertEqual(env["TEST_RUNNER_BITMATCH_REMOTE_UI_DROP_START_REPLY"], "0")
        with patch.object(sys, "argv", args + ["--drop-start-reply"]), \
                patch("subprocess.run") as build, contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as stopped:
                cart["main"]()
            self.assertEqual(stopped.exception.code, 2)
            build.assert_not_called()

    def test_receiver_stall_is_simulated_on_both_sides_and_excludes_success(self):
        args = ["cart", "--destination", "platform=iOS Simulator,name=Cart", "--parashoot-timeout"]
        process = Mock(returncode=0)
        process.poll.return_value = process.wait.return_value = 0
        with patch.object(sys, "argv", args), patch("subprocess.run"), \
                patch("subprocess.Popen", return_value=process) as launch, \
                patch("subprocess.check_output", return_value=passed), \
                contextlib.redirect_stdout(io.StringIO()):
            cart["main"]()
        self.assertEqual(launch.call_count, 2)
        for call in launch.call_args_list:
            self.assertEqual(call.kwargs["env"]["TEST_RUNNER_BITMATCH_REMOTE_UI_PARASHOOT"], "timeout")
        with patch.object(sys, "argv", args + ["--parashoot"]), \
                patch("subprocess.run") as build, contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as stopped:
                cart["main"]()
            self.assertEqual(stopped.exception.code, 2)
            build.assert_not_called()

    def test_both_mobile_phases_use_the_simulator_sdk(self):
        for destination in ("platform=iOS Simulator,name=BitMatch iPad,OS=27.0",
                            "platform=iOS Simulator,id=SIMULATOR-ID"):
            with self.subTest(destination=destination):
                process = Mock(returncode=0)
                process.poll.return_value = 0
                process.wait.return_value = 0
                with patch.object(sys, "argv", ["cart", "--destination", destination, "--jobs", "1"]), \
                        patch("subprocess.run") as build, patch("subprocess.Popen", return_value=process) as launch, \
                        patch("subprocess.check_output", return_value=passed) as check, \
                        contextlib.redirect_stdout(io.StringIO()):
                    cart["main"]()
                self.assertEqual(check.call_count, 2)
                for call, result in zip(launch.call_args_list, check.call_args_list):
                    command = call.args[0]
                    self.assertEqual(command[command.index("-resultBundlePath") + 1], result.args[0][-1])
                self.assertNotEqual(check.call_args_list[0].args[0][-1], check.call_args_list[1].args[0][-1])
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
