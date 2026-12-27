"""Run a test file's cases side by side, for files whose cases mostly wait."""
import subprocess
import sys
import unittest
from concurrent.futures import ThreadPoolExecutor


def main(jobs=8):
    if sys.argv[1:]:
        unittest.main()
    suites = [suite for suite in unittest.defaultTestLoader.loadTestsFromModule(sys.modules["__main__"])]
    names = [case.id().removeprefix("__main__.") for suite in suites for case in suite]
    with ThreadPoolExecutor(jobs) as pool:
        runs = list(pool.map(lambda name: subprocess.run([sys.executable, sys.argv[0], name], stdin=subprocess.DEVNULL, text=True,
                                                         stdout=subprocess.PIPE, stderr=subprocess.STDOUT), names))
    print("".join(run.stdout for run in runs if run.returncode), end="", file=sys.stderr)
    sys.exit(any(run.returncode for run in runs))
