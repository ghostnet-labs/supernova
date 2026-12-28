#!/usr/bin/env python3
# setup-test: Live readings for a page of your own
"""supernova live, with a page on this computer and a stand-in for launchctl. The command itself needs a Mac."""

import importlib.util
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).parents[2]


def load(path):
    spec = importlib.util.spec_from_file_location("live", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class Page:
    """Answers each reading with the next of its answers, and then with the last one."""

    def __init__(self, test, *answers):
        self.got, self.came, left = [], threading.Condition(), list(answers)

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def do_POST(handler):
                reading = json.loads(handler.rfile.read(int(handler.headers["Content-Length"])))
                status, said = left.pop(0) if len(left) > 1 else left[0]
                body = json.dumps(said).encode()
                handler.send_response(status)
                handler.send_header("Content-Length", str(len(body)))
                handler.end_headers()
                handler.wfile.write(body)
                with self.came:
                    self.got.append((handler.path, handler.client_address, reading))
                    self.came.notify_all()

            def log_message(self, *_):
                pass

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        test.addCleanup(server.server_close)
        test.addCleanup(server.shutdown)
        self.url = f"http://127.0.0.1:{server.server_port}"

    def wait(self, count):
        with self.came:
            return self.came.wait_for(lambda: len(self.got) >= count, timeout=20)


class ReadingTests(unittest.TestCase):
    live = load(ROOT / "setup/live.py")

    def test_battery(self):
        def said(source, rest):
            return self.live.battery(f"Now drawing from '{source} Power'\n -InternalBattery-0 (id=1234)\t{rest} present: true\n")

        for source, rest, want in (
            ("Battery", "78%; discharging; 6:42 remaining", (78, False, False, 402)),
            ("Battery", "78%; discharging; (no estimate)", (78, False, False, None)),
            ("AC", "61%; charging; 1:05 remaining", (61, True, True, 65)),
            ("AC", "100%; charged; 0:00 remaining", (100, True, False, None)),
            ("AC", "80%; AC attached; not charging", (80, True, False, None)),
        ):
            with self.subTest(rest):
                got = said(source, rest)
                self.assertEqual((got["percent"], got["plugged"], got["charging"], got["left"]), want)
        self.assertIsNone(self.live.battery("Now drawing from 'AC Power'\n"))

    def test_what_macos_prints(self):
        net = "Name Mtu Network Address Ipkts Ierrs Ibytes Opkts Oerrs Obytes Coll\nen0 1500 <Link#9> aa:bb 10 0 5000 20 0 700 0\nen0 1500 192.0.2 192.0.2.2 10 - 5000 20 - 700 -\n"
        self.assertEqual((self.live.traffic(net, "en0"), self.live.traffic(net, "en5")), ((5000, 700), None))
        self.assertEqual(self.live.shares([(10, 100), (2**32 - 5, 2**32 - 10)], [(60, 200), (5, 10)]), [0.5, 0.5], "the counters start over")
        vm = 'Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages wired down: 10.\nPages purgeable: 1.\nAnonymous pages: 20.\nPages occupied by compressor: 5.\n"Translation faults": 99.\n'
        self.assertEqual(self.live.memory(vm), 34 * 16384)
        ps = " 60.0 /Applications/Big App.app/Contents/MacOS/Big App\n 36.0 /Applications/Big App.app/Contents/Frameworks/Big App Helper.app/Contents/MacOS/Big App Helper\n 24.0 /usr/libexec/somethingd\n 1.0 /opt/tool\n"
        self.assertEqual(self.live.busiest(ps, 12), [["Big App", 8], ["macOS itself", 2]])


class SendingTests(unittest.TestCase):
    def test_a_reading_each_second_with_names_only_while_somebody_looks(self):
        folder = Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, folder)
        live, last = load(shutil.copy(ROOT / "setup/live.py", folder)), folder / "last"

        class Computer:
            def look(self, watched):
                return {"cpu": 1, "busy": [["Mail", 5]] if watched else []}

        live.Computer = Computer
        page = Page(self, (200, {"watched": True}), (200, {"watched": True}), (403, {"error": "Not yours"}))
        sender = threading.Thread(target=live.keep_sending, args=(page.url, last), daemon=True)
        # The first pause after a failure is where the test stops it.
        failed = threading.Event()
        sleep = time.sleep
        live.time = type("Time", (), {"time": time.time, "monotonic": time.monotonic, "sleep": staticmethod(lambda s: failed.set() or sleep(0.05) if s >= 5 else sleep(s))})
        began = time.monotonic()
        sender.start()
        self.assertTrue(page.wait(3))
        self.assertLess(1.5, time.monotonic() - began)
        self.assertTrue(failed.wait(5))
        self.assertEqual([(path, reading["busy"], reading["wait"]) for path, _, reading in page.got[:3]], [("/api/reading", [], True), ("/api/reading", [["Mail", 5]], True), ("/api/reading", [["Mail", 5]], True)])
        self.assertEqual(len({who for _, who, _ in page.got[:3]}), 1, "one connection stays open")
        self.assertRegex(last.read_text(), r"^failed\t\d+\tNot yours\n$")
        os.utime(folder / "live.py", (1, 1))
        sender.join(5)
        self.assertFalse(sender.is_alive(), "an update of the file ends it, and launchd starts the new one")


@unittest.skipUnless(sys.platform == "darwin", "needs a Mac")
class CommandTests(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, self.folder)
        self.repo, self.home, stubs = self.folder / "repo", self.folder / "home", self.folder / "bin"
        for made in (self.repo / "setup", self.repo / ".local", self.home, stubs):
            made.mkdir(parents=True)
        for name in ("live.py", "live.sh", "nightly_job.sh", "status_output.sh"):
            shutil.copy(ROOT / "setup" / name, self.repo / "setup")
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        launchctl = stubs / "launchctl"
        launchctl.write_text(f'#!/bin/sh\necho "$1" >>"{self.folder}/launchctl"\n[ "$1" = bootstrap ]\n')
        launchctl.chmod(0o755)
        self.env = {**{k: v for k, v in os.environ.items() if k not in ("SETUP_LOCAL_ENV_FILE", "WORK_ENV")}, "HOME": str(self.home), "PATH": f"{stubs}:{os.environ['PATH']}"}
        self.plist = self.home / "Library/LaunchAgents/local.supernova-live.plist"

    def live(self, *arguments):
        ran = subprocess.run(["bash", self.repo / "setup/live.sh", *arguments], env=self.env, capture_output=True, text=True, timeout=30)
        return ran.returncode, ran.stdout + ran.stderr

    def off(self):
        return not self.plist.exists() and not (self.folder / "launchctl").exists()

    def test_on_and_off(self):
        page = Page(self, (200, {"watched": False}))
        self.assertIn("Nobody", self.live()[1])
        code, said = self.live("--install", page.url)
        self.assertEqual(code, 0, said)
        [(_, _, reading)] = page.got
        self.assertEqual((reading["wait"], reading["busy"], len(reading["cores"])), (False, [], os.cpu_count()))
        self.assertIn(f"<string>{self.repo}/dotfiles/.bin/supernova</string>", self.plist.read_text())
        self.assertNotIn(page.url, self.plist.read_text())
        (self.repo / ".local/live/last").write_text(f"ok\t{int(time.time())}\t\n")
        self.assertIn("127.0.0.1, which got a reading at", self.live()[1])
        self.assertEqual(self.live("--install")[0], 0, "it knows the address by now")
        self.assertEqual(self.live("--uninstall")[0], 0)
        self.assertFalse(self.plist.exists() or (self.repo / ".local/live").exists())

    def test_stays_off_when_the_page_refuses(self):
        code, said = self.live("--install", Page(self, (403, {"error": "Not one of your computers"})).url)
        self.assertEqual((code, self.off()), (1, True), said)
        self.assertIn("Not one of your computers", said)

    def test_readings_only_leave_encrypted(self):
        for address in ("http://dashboard.example.com", "ftp://localhost", "https://dashboard.example.com/$(id)", "dashboard.example.com", ""):
            code, said = self.live("--install", address)
            self.assertEqual((code, self.off()), (2, True), said)

    def test_a_work_computer_sends_nothing(self):
        page = Page(self, (200, {"watched": False}))
        (self.repo / ".local/.env.zsh").write_text("export WORK_ENV=true\n")
        code, said = self.live("--install", page.url)
        self.assertEqual((code, page.got, self.off()), (1, [], True), said)
        self.assertIn("work computer", said)


if __name__ == "__main__":
    unittest.main()
