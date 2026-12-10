"""Run with: python3 ShellHelperTests/test_helper.py /path/to/jika-shell"""
import contextlib
import os
import re
import select
import shlex
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

HELPER = Path(sys.argv.pop(1)).resolve()
HEADER = struct.Struct("!BI")


def send(child, opcode, data=b""):
    child.stdin.write(HEADER.pack(ord(opcode), len(data)) + data)
    child.stdin.flush()


def exact(stream, count):
    result = bytearray()
    deadline = time.monotonic() + 5
    while len(result) < count:
        if not select.select([stream], [], [], max(0, deadline - time.monotonic()))[0]:
            raise TimeoutError("helper output timed out")
        part = os.read(stream.fileno(), count - len(result))
        if not part:
            raise EOFError
        result.extend(part)
    return bytes(result)


def receive(child):
    op, count = HEADER.unpack(exact(child.stdout, HEADER.size))
    if count > 16384:
        raise ValueError("oversized helper frame")
    return chr(op), exact(child.stdout, count)


def receive_until(child, pattern, *, allow_titles=True):
    output = bytearray()
    deadline = time.monotonic() + 5
    while time.monotonic() < deadline:
        op, data = receive(child)
        if op == "T" and allow_titles:
            continue
        if op != "D":
            raise AssertionError(f"unexpected message {op}: {data!r}")
        output.extend(data)
        match = re.search(pattern, output)
        if match:
            return match
    raise AssertionError(f"expected {pattern!r} in {output[-200:]!r}")


def receive_output_until_exit(child):
    output = bytearray()
    while True:
        op, data = receive(child)
        if op == "E":
            return output
        if op == "D":
            output.extend(data)
        elif op != "T":
            raise AssertionError(f"unexpected message {op}: {data!r}")


@contextlib.contextmanager
def launch():
    # No user profiles, history or working project are accessed by this shell.
    with tempfile.TemporaryDirectory(prefix="jika-helper-") as temporary:
        home = Path(temporary).resolve()
        project = home / "Café dir"
        project.mkdir()
        (home / ".zprofile").write_text("export JIKA_LOGIN_MARKER=profile-loaded\n")
        env = {"HOME": str(home), "SHELL": "/bin/zsh", "ZDOTDIR": str(home),
               "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "en_US.UTF-8"}
        child = subprocess.Popen([str(HELPER)], cwd=project, env=env, stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, bufsize=0)
        try:
            yield child, project
        finally:
            child.stdin.close()
            child.stdout.close()
            if child.poll() is None:
                child.terminate()
            child.wait(timeout=3)
            child.stderr.close()


class HelperTests(unittest.TestCase):
    def assert_next_title(self, child, title):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            op, data = receive(child)
            if op != "D":
                self.assertEqual((op, data), ("T", title))
                return
        self.fail(f"expected title {title!r}")

    def assert_no_title(self, child, duration=.5):
        deadline = time.monotonic() + duration
        while time.monotonic() < deadline:
            if not select.select([child.stdout], [], [], max(0, deadline - time.monotonic()))[0]:
                return
            op, data = receive(child)
            self.assertEqual(op, "D", f"unexpected message {op}: {data!r}")

    def test_title_follows_foreground_job_independently_in_each_terminal(self):
        with launch() as (first, _), launch() as (second, _):
            for child in (first, second):
                send(child, "O", struct.pack("!HH", 80, 24))
                self.assert_next_title(child, b"zsh")

            send(first, "I", b"/bin/sleep 30\n")
            self.assert_next_title(first, b"sleep")

            send(second, "I", b"/bin/sleep 30 & if kill -0 $!; then printf '\\n%s%s\\n' BG _READY; fi\n")
            receive_until(second, rb"\r?\nBG_READY\r?\n", allow_titles=False)
            self.assert_no_title(second)

            send(first, "I", b"\x03")
            self.assert_next_title(first, b"zsh")
            self.assert_no_title(first)
            self.assert_no_title(second)

    def test_tty_login_resize_input_and_exit(self):
        with launch() as (child, project):
            send(child, "O", struct.pack("!HH", 80, 24))
            line = b"stty -echo; printf '\\n%s%s\\n' REA DY\n"
            packet = HEADER.pack(ord("I"), len(line)) + line
            for piece in (packet[:2], packet[2:6], packet[6:]):
                child.stdin.write(piece)
            receive_until(child, rb"\r?\nREADY\r?\n")
            send(child, "R", struct.pack("!HH", 112, 33))
            send(child, "I", "stty size; pwd; echo $JIKA_LOGIN_MARKER; printf 'Café\\n'; exit 23\n".encode())
            output = receive_output_until_exit(child)
            self.assertIn(b"33 112", output)
            self.assertIn(os.fsencode(project), output)
            self.assertIn(b"profile-loaded", output)
            self.assertIn("Café".encode(), output)
            self.assertEqual(child.wait(timeout=3), 0)

    def test_tty_erases_whole_utf8_characters(self):
        with launch() as (child, _):
            send(child, "O", struct.pack("!HH", 80, 24))
            send(child, "I", b"printf '\\n%s=%s\\n' IUTF8 \"$(stty -a | grep -c '[[:space:]]iutf8')\"\n")
            receive_until(child, rb"\r?\nIUTF8=1\r?\n")

    def test_output_precedes_shell_exit(self):
        with launch() as (child, _):
            send(child, "O", struct.pack("!HH", 80, 24))
            send(child, "I", b"head -c 65536 /dev/zero | tr '\\000' X; exit\n")
            output = receive_output_until_exit(child)
            self.assertIn(b"X" * 65536, output)
            self.assertEqual(child.wait(timeout=3), 0)

    def test_optional_pixel_dimensions_on_open_and_resize(self):
        with launch() as (child, _):
            code = 'import fcntl, struct, termios; print(*struct.unpack("HHHH", fcntl.ioctl(0, termios.TIOCGWINSZ, bytes(8))))'
            probe = f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n".encode()
            send(child, "O", struct.pack("!HHHH", 80, 24, 640, 384))
            send(child, "I", probe)
            receive_until(child, rb"\r?\n24 80 640 384\r?\n")
            send(child, "R", struct.pack("!HHHH", 100, 30, 800, 480))
            send(child, "I", probe)
            receive_until(child, rb"\r?\n30 100 800 480\r?\n")

    def test_input_before_open_is_rejected(self):
        with launch() as (child, _):
            send(child, "I", b"echo unopened\n")
            with self.assertRaises(EOFError):
                receive(child)
            self.assertNotEqual(child.wait(timeout=2), 0)

    def test_invalid_dimensions_are_rejected(self):
        with launch() as (child, _):
            send(child, "O", struct.pack("!HH", 501, 24))
            with self.assertRaises(EOFError):
                receive(child)
            self.assertNotEqual(child.wait(timeout=2), 0)

    def test_parent_closing_pipe_terminates_foreground_job(self):
        with launch() as (child, _):
            send(child, "O", struct.pack("!HH", 80, 24))
            send(child, "I", b"""sh -c 'trap "" HUP; echo JOB=$$; exec sleep 30'\n""")
            pid = int(receive_until(child, rb"JOB=(\d+)\r?\n").group(1))
            child.stdin.close()
            child.wait(timeout=3)
            for _ in range(30):
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    return
                time.sleep(.05)
            self.fail("the foreground job survived the parent pipe closing")

    def test_parent_closing_pipe_lets_a_job_finish_its_hangup_handler(self):
        with launch() as (child, project):
            # One process that announces itself only after its handler is installed. A shell
            # trap around a child command can lose a hangup that arrives while the child starts.
            code = ('import os, signal, sys, time; '
                    'signal.signal(signal.SIGHUP, lambda *_: (signal.signal(signal.SIGHUP, signal.SIG_IGN), '
                    'time.sleep(.5), open("marker", "w").close(), sys.exit())); '
                    'print("JOB=%d" % os.getpid(), flush=True); time.sleep(30)')
            send(child, "O", struct.pack("!HH", 80, 24))
            send(child, "I", f"{shlex.quote(sys.executable)} -c {shlex.quote(code)}\n".encode())
            receive_until(child, rb"JOB=(\d+)\r?\n")
            child.stdin.close()
            child.wait(timeout=3)
            self.assertTrue((project / "marker").exists(), "the job was killed before its hangup handler finished")

    def test_parent_closing_pipe_does_not_wait_for_a_job_that_ends_at_once(self):
        with launch() as (child, _):
            send(child, "O", struct.pack("!HH", 80, 24))
            self.assert_next_title(child, b"zsh")
            send(child, "I", b"/bin/sleep 30\n")
            self.assert_next_title(child, b"sleep")
            closed = time.monotonic()
            child.stdin.close()
            child.wait(timeout=3)
            # A full second here means an exited job was still counted as running.
            self.assertLess(time.monotonic() - closed, .8)


if __name__ == "__main__":
    unittest.main()
