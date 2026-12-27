#!/usr/bin/env python3
# setup-test: Compatibility checks
"""tests/compatibility.py runs before a release. This only keeps it complete, and
checks that it notices an app that doesn't stay open."""

import os
import runpy
import shutil
import tempfile
import time
import types
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest import mock

CHECKS = runpy.run_path(str(Path(__file__).parents[1] / "compatibility.py"))


class CompletenessTests(unittest.TestCase):
    def test_every_managed_tool_has_a_check(self):
        self.assertEqual(CHECKS["without_check"](), set(), "add a check for each to tests/compatibility.py")

    def test_held_tools_are_managed_ones(self):
        self.assertLessEqual(CHECKS["held_tools"](), CHECKS["managed"]())


class AppTests(unittest.TestCase):
    def test_only_apps_that_stay_open_pass(self):
        """All at once, with stand-ins for open and the apps, and a clock that runs ten times as fast."""
        tmp = Path(tempfile.mkdtemp()).resolve()
        self.addCleanup(shutil.rmtree, tmp)
        # An app is a file here: how long it takes to start, and how long it then runs.
        for name, text in (("open", '#!/bin/bash\nread -r wait run <"$3" || exit 1\n'
                                    '(sleep "$wait"; exec -a "$3/Contents/MacOS/x" sleep "$run") >/dev/null 2>&1 &\necho $! >"$3.open"\n'),
                           ("osascript", '#!/bin/sh\nfor app in "${0%/*}/"*.open; do\n'
                                         '  case $4 in *"${app%.open}"*) kill "$(cat "$app")"; rm "$app" ;; esac\ndone\n')):
            (tmp / name).write_text(text)
            (tmp / name).chmod(0o755)
        apps = {"Stays": "0 60", "Slow": "1.5 60", "Quits": "0 0.5", "Quits later": "0 2"}
        for name, times in apps.items():
            (tmp / f"{name}.app").write_text(times + "\n")

        def problem(name):
            try:
                CHECKS["stays_open"](tmp / f"{name}.app")
            except Exception as failure:  # As attempt() does.
                return type(failure).__name__
            return None

        fast = types.SimpleNamespace(time=lambda: time.time() * 10, sleep=lambda seconds: time.sleep(seconds / 10))
        names = [*apps, "Not there"]
        with mock.patch.dict(CHECKS["stays_open"].__globals__, time=fast), \
                mock.patch.dict(os.environ, PATH=f"{tmp}:{os.environ['PATH']}"), ThreadPoolExecutor() as pool:
            problems = dict(zip(names, pool.map(problem, names)))
        self.assertEqual(problems, {"Stays": None, "Slow": None, "Quits": "Failed", "Quits later": "Failed", "Not there": "CalledProcessError"})
        self.assertEqual(sorted(path.name for path in tmp.glob("*.open")), ["Quits later.app.open", "Quits.app.open"], "it closes what it opened")


if __name__ == "__main__":
    unittest.main()
