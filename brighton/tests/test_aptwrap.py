import os
import select
import shutil
import stat
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = ROOT / "ios-tools/aptwrap/brighton_aptwrap.c"

# a stand-in for apt's http method: each request is answered by what its URI asks for
FAKE_METHOD = r'''#!/usr/bin/env python3
import os, sys, time
here = os.path.dirname(os.path.abspath(__file__))
sys.stdout.write("100 Capabilities\nVersion: 1.2\nPipeline: true\n\n")
sys.stdout.flush()
with open(os.path.join(here, "starts.log"), "a") as log:
    log.write("start\n")
def read_message():
    lines = []
    while True:
        line = sys.stdin.readline()
        if not line:
            return None
        if line == "\n":
            return lines
        lines.append(line.rstrip("\n"))
while True:
    message = read_message()
    if message is None:
        sys.exit(0)
    if message[0].startswith("601"):
        with open(os.path.join(here, "starts.log"), "a") as log:
            log.write("configuration " + " ".join(message[1:]) + "\n")
        continue
    fields = dict(line.split(": ", 1) for line in message[1:])
    uri, filename = fields["URI"], fields["Filename"]
    sys.stdout.write("200 URI Start\nURI: %s\n\n" % uri)
    sys.stdout.flush()
    if "hang" in uri:
        time.sleep(600)
    elif "crash" in uri:
        sys.exit(3)
    elif "grow" in uri:
        for _ in range(10):
            with open(filename, "ab") as out:
                out.write(b"x" * 100)
            time.sleep(0.5)
    sys.stdout.write("201 URI Done\nURI: %s\nFilename: %s\n\n" % (uri, filename))
    sys.stdout.flush()
'''


class Session:
    def __init__(self, binary):
        self.process = subprocess.Popen([str(binary)], stdin=subprocess.PIPE, stdout=subprocess.PIPE, bufsize=0)
        self.buffer = b""

    def send(self, text):
        self.process.stdin.write(text.encode())

    def message(self, timeout=10):
        deadline = time.time() + timeout
        while b"\n\n" not in self.buffer:
            left = deadline - time.time()
            if left <= 0 or not select.select([self.process.stdout], [], [], left)[0]:
                return None
            chunk = os.read(self.process.stdout.fileno(), 65536)
            if not chunk:
                return None
            self.buffer += chunk
        message, self.buffer = self.buffer.split(b"\n\n", 1)
        return message.decode()

    def close(self):
        self.process.stdin.close()
        try:
            return self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.kill()
            raise
        finally:
            self.process.stdout.close()

    def kill(self):
        self.process.kill()
        self.process.wait()
        self.process.stdin.close()
        self.process.stdout.close()


class AptWrapTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = Path(tempfile.mkdtemp())
        real = cls.directory / "real"
        real.mkdir()
        method = real / "http"
        method.write_text(FAKE_METHOD)
        method.chmod(method.stat().st_mode | stat.S_IXUSR)
        cls.real = real
        cls.binary = cls.directory / "http"
        subprocess.run([os.environ.get("CC", "cc"), "-std=gnu99", "-Wall", "-Wextra", "-Werror", "-O2",
                        f'-DBRIGHTON_APT_REAL_DIR="{real}"', "-DBRIGHTON_APT_IDLE_SECONDS=2", str(SOURCE), "-o", str(cls.binary)],
                       check=True)

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.directory)

    def setUp(self):
        (self.real / "starts.log").unlink(missing_ok=True)

    def request(self, name):
        return f"600 URI Acquire\nURI: http://example.test/{name}\nFilename: {self.directory}/{name}.out\n\n"

    def test_relays_a_normal_transfer_unchanged(self):
        session = Session(self.binary)
        self.assertTrue(session.message().startswith("100 Capabilities"))
        session.send("601 Configuration\nConfig-Item: Acquire::http::Timeout=20\n\n" + self.request("ok1"))
        self.assertEqual(session.message(), "200 URI Start\nURI: http://example.test/ok1")
        self.assertTrue(session.message().startswith("201 URI Done\nURI: http://example.test/ok1"))
        self.assertEqual(session.close(), 0)

    def test_a_stalled_method_fails_its_request_and_a_new_one_takes_over(self):
        session = Session(self.binary)
        self.assertTrue(session.message().startswith("100 Capabilities"))
        session.send("601 Configuration\nConfig-Item: Acquire::http::Timeout=20\n\n" + self.request("hang1"))
        self.assertEqual(session.message(), "200 URI Start\nURI: http://example.test/hang1")
        started = time.time()
        failure = session.message(timeout=15)
        self.assertEqual(failure, "400 URI Failure\nURI: http://example.test/hang1\nMessage: no data for 2 seconds")
        self.assertLess(time.time() - started, 8)
        session.send(self.request("ok2"))
        # the new method's capabilities are not repeated to apt
        self.assertEqual(session.message(), "200 URI Start\nURI: http://example.test/ok2")
        self.assertTrue(session.message().startswith("201 URI Done\nURI: http://example.test/ok2"))
        self.assertEqual(session.close(), 0)
        log = (self.real / "starts.log").read_text().splitlines()
        self.assertEqual(log.count("start"), 2)
        self.assertEqual([line for line in log if line.startswith("configuration")], ["configuration Config-Item: Acquire::http::Timeout=20"] * 2)

    def test_two_stalled_requests_both_fail(self):
        session = Session(self.binary)
        session.message()
        session.send(self.request("hang_a") + self.request("hang_b"))
        seen = set()
        for _ in range(4):
            message = session.message(timeout=15)
            if message and message.startswith("400 "):
                seen.add(message.splitlines()[1])
        self.assertEqual(seen, {"URI: http://example.test/hang_a", "URI: http://example.test/hang_b"})
        session.kill()

    def test_a_growing_download_is_not_cut(self):
        session = Session(self.binary)
        session.message()
        session.send(self.request("grow1"))
        self.assertEqual(session.message(), "200 URI Start\nURI: http://example.test/grow1")
        done = session.message(timeout=15)
        self.assertTrue(done and done.startswith("201 URI Done"), done)
        self.assertEqual((self.directory / "grow1.out").stat().st_size, 1000)
        self.assertEqual(session.close(), 0)

    def test_the_method_exit_status_is_passed_on(self):
        session = Session(self.binary)
        session.message()
        session.send(self.request("crash1"))
        self.assertEqual(session.message(), "200 URI Start\nURI: http://example.test/crash1")
        self.assertEqual(session.process.wait(timeout=10), 3)
        session.process.stdin.close()
        session.process.stdout.close()

    def test_an_idle_method_with_nothing_requested_is_left_alone(self):
        session = Session(self.binary)
        session.message()
        time.sleep(3)
        self.assertIsNone(session.process.poll())
        self.assertEqual(session.close(), 0)

    def test_a_message_too_long_to_track_is_still_relayed(self):
        session = Session(self.binary)
        session.message()
        long_value = "y" * 9000
        session.send(f"600 URI Acquire\nURI: http://example.test/ok3\nFilename: {self.directory}/ok3.out\nPadding: {long_value}\n\n")
        self.assertEqual(session.message(), "200 URI Start\nURI: http://example.test/ok3")
        self.assertEqual(session.close(), 0)

    def test_only_http_and_https_names_run(self):
        other = self.directory / "ftp"
        shutil.copy(self.binary, other)
        result = subprocess.run([str(other)], capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 100)
        self.assertIn(b"run it as http or https", result.stderr)

    def test_a_missing_method_is_an_error_not_a_hang(self):
        (self.directory / "https").write_bytes(self.binary.read_bytes())
        (self.directory / "https").chmod(0o755)
        result = subprocess.run([str(self.directory / "https")], capture_output=True, timeout=10, input=b"")
        self.assertEqual(result.returncode, 127)
        self.assertIn(b"cannot run", result.stderr)


if __name__ == "__main__":
    unittest.main()
