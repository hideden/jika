"""Exercise JIKA's privileged power policy with a temporary, unprivileged fake pmset."""
import os
from pathlib import Path
import signal
import subprocess
import tempfile
import time
import unittest


DRIVER = """
import Darwin
import Foundation

let root = URL(fileURLWithPath: CommandLine.arguments[1])
guard let journal = LidPowerJournal(parentPath: root.path, owner: getuid()) else { exit(2) }
let history = root.appendingPathComponent("settings")
var failRelease = false
var failRead = false
var delayedRestore = false
var clients = [String: UUID]()
let state = LidPowerState(journal: journal, readDisabled: {
    guard !failRead, let byte = try? Data(contentsOf: history).last else { return nil }
    return byte == UInt8(ascii: "1")
}, setDisabled: { disabled in
    if !disabled && failRelease { return false }
    guard let file = try? FileHandle(forWritingTo: history) else { return false }
    defer { try? file.close() }
    do {
        try file.seekToEnd()
        try file.write(contentsOf: Data(disabled ? [49] : [48]))
        return true
    } catch { return false }
}, confirmEffective: { $0 || !delayedRestore })
func report(_ success: Bool) { print(success ? "ok" : "failed"); fflush(stdout) }
report(state.recoverIfIdle())
while let line = readLine() {
    let fields = line.components(separatedBy: " ")
    switch fields[0] {
    case "hold", "release":
        let id = clients[fields[1]] ?? UUID()
        clients[fields[1]] = id
        report(state.setHeld(fields[0] == "hold", for: id))
    case "failRelease": failRelease = true; report(true)
    case "allowRelease": failRelease = false; report(true)
    case "failRead": failRead = true; report(true)
    case "allowRead": failRead = false; report(true)
    case "delayRestore": delayedRestore = true; report(true)
    case "finishRestore": delayedRestore = false; report(true)
    case "recover": report(state.recoverIfIdle())
    case "stop": report(state.shutDown()); exit(0)
    case "child":
        // Model the inherited stdin of an in-flight pmset, without changing any power setting.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["10"]
        child.standardInput = FileHandle(fileDescriptor: journal.directory, closeOnDealloc: false)
        child.standardOutput = FileHandle.nullDevice
        try! child.run()
        print(child.processIdentifier); fflush(stdout)
    case "parse":
        let result = LidPowerSettings.parse(fields.dropFirst().joined(separator: " ").replacingOccurrences(of: "|", with: "\\n"))
        print(result.map { $0 ? "on" : "off" } ?? "unknown"); fflush(stdout)
    default: exit(3)
    }
}
"""


class ClosedLidPowerTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        build = tempfile.TemporaryDirectory(prefix="jika-lid-build-")
        cls.addClassCleanup(build.cleanup)
        path = Path(build.name)
        main = path / "main.swift"
        main.write_text(DRIVER)
        mac = Path(__file__).resolve().parents[1]
        sources = [mac / "LidPowerProtocol.swift", mac / "LidPowerHelper/LidPowerState.swift"]
        cls.driver = path / "driver"
        compiler = ["xcrun", "swiftc", "-module-cache-path", path / "modules", *sources]
        subprocess.run([*compiler, main, "-o", cls.driver], check=True)
        subprocess.run([*compiler, mac / "LidPowerHelper/main.swift", "-o", path / "daemon"], check=True)

    def setUp(self):
        directory = tempfile.TemporaryDirectory(prefix="jika-lid-test-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.settings = self.root / "settings"
        self.settings.write_text("0")
        self.marker = self.root / "dev.hideden.jika.lid-power/restore-sleep"

    def launch(self, expected="ok"):
        proc = subprocess.Popen([self.driver, self.root], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)

        def cleanup():
            if proc.poll() is None:
                proc.kill()
            proc.wait(timeout=5)
            proc.stdin.close()
            proc.stdout.close()

        self.addCleanup(cleanup)
        self.assertEqual(proc.stdout.readline().strip(), expected)
        return proc

    def command(self, proc, command, result="ok"):
        proc.stdin.write(command + "\n")
        proc.stdin.flush()
        self.assertEqual(proc.stdout.readline().strip(), result)

    def test_client_holds_and_releases_are_idempotent_and_shared(self):
        proc = self.launch()
        for command in ["hold dev", "hold dev", "hold release", "release dev", "release dev", "recover"]:
            self.command(proc, command)
        self.assertEqual(self.settings.read_text(), "01")
        self.assertTrue(self.marker.exists())
        self.command(proc, "release release")
        self.assertEqual(self.settings.read_text(), "010")
        self.assertFalse(self.marker.exists())

    def test_preexisting_setting_is_preserved_on_disconnect_and_shutdown(self):
        self.settings.write_text("1")
        proc = self.launch()
        for command in ["hold a", "release a", "hold b", "stop"]:
            self.command(proc, command)
        self.assertEqual(self.settings.read_text(), "1")
        self.assertFalse(self.marker.exists())

    def test_restarts_restore_before_accepting_requests(self):
        proc = self.launch()
        self.command(proc, "hold a")
        proc.kill()
        proc.wait(timeout=5)
        self.assertEqual(self.settings.read_text(), "01")
        self.launch()
        self.assertEqual(self.settings.read_text(), "010")
        self.assertFalse(self.marker.exists())

    def test_intent_persisted_before_an_interrupted_write(self):
        self.marker.parent.mkdir(mode=0o700)
        self.marker.touch(mode=0o600)
        self.launch()
        self.assertEqual(self.settings.read_text(), "0")
        self.assertFalse(self.marker.exists())

    def test_inflight_child_keeps_exclusive_lock_after_daemon_crash(self):
        proc = self.launch()
        self.command(proc, "hold a")
        proc.stdin.write("child\n")
        proc.stdin.flush()
        child = int(proc.stdout.readline())
        try:
            proc.kill()
            proc.wait(timeout=5)
            duplicate = subprocess.run([self.driver, self.root], input="", text=True, timeout=5)
            self.assertEqual(duplicate.returncode, 2)
            self.assertEqual(self.settings.read_text(), "01")
        finally:
            os.kill(child, signal.SIGTERM)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            recovered = subprocess.run([self.driver, self.root], input="", capture_output=True, text=True, timeout=5)
            if recovered.returncode == 0:
                break
            time.sleep(0.05)
        self.assertEqual(recovered.stdout.strip(), "ok")
        self.assertEqual(self.settings.read_text(), "010")

    def test_failed_recovery_is_retried_and_blocks_new_holds_until_safe(self):
        proc = self.launch()
        self.command(proc, "hold a")
        self.command(proc, "failRelease")
        self.command(proc, "release a", "failed")
        self.command(proc, "hold b", "failed")
        self.assertTrue(self.marker.exists())
        self.command(proc, "allowRelease")
        self.command(proc, "recover")
        self.assertEqual(self.settings.read_text(), "010")
        self.assertFalse(self.marker.exists())

    def test_unknown_state_and_untrusted_marker_are_not_modified(self):
        proc = self.launch()
        self.command(proc, "failRead")
        self.command(proc, "hold a", "failed")
        self.assertFalse(self.marker.exists())
        self.command(proc, "allowRead")
        self.marker.symlink_to(self.settings)
        self.command(proc, "hold a", "failed")
        self.assertTrue(self.marker.is_symlink())
        self.assertEqual(self.settings.read_text(), "0")

    def test_persistent_write_precedes_effective_restore(self):
        proc = self.launch()
        self.command(proc, "hold a")
        self.command(proc, "delayRestore")
        self.command(proc, "release a", "failed")
        self.assertEqual(self.settings.read_text(), "010")
        self.assertTrue(self.marker.exists())
        self.command(proc, "finishRestore")
        self.command(proc, "recover")
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.settings.read_text(), "010")

    def test_disagreement_before_acquisition_leaves_existing_kernel_policy_alone(self):
        proc = self.launch()
        self.command(proc, "delayRestore")
        self.command(proc, "hold a", "failed")
        self.assertFalse(self.marker.exists())
        self.assertEqual(self.settings.read_text(), "0")

    def test_second_daemon_cannot_restore_an_active_first_daemon(self):
        proc = self.launch()
        self.command(proc, "hold a")
        duplicate = subprocess.run([self.driver, self.root], input="", text=True, timeout=5)
        self.assertEqual(duplicate.returncode, 2)
        self.assertEqual(self.settings.read_text(), "01")
        self.command(proc, "stop")
        self.assertEqual(self.settings.read_text(), "010")

    def test_pmset_output_is_validated(self):
        proc = self.launch()
        for output, result in [
            ("System-wide power settings:| SleepDisabled 1", "on"),
            ("System-wide power settings:| SleepDisabled 0", "off"),
            ("System-wide power settings:| SomeUnrelatedKey 1", "off"),
            ("System-wide power settings:", "off"),
            ("Currently in use:| sleep 1", "off"),
            ("System-wide power settings:|Currently in use:| SleepDisabled 1", "off"),
            ("SleepDisabled 1", "unknown"),
            ("System-wide power settings:| SleepDisabled unexpected", "unknown"),
            ("", "unknown"),
        ]:
            self.command(proc, "parse " + output, result)


if __name__ == "__main__":
    unittest.main()
