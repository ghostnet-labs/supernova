#!/usr/bin/env python3
# setup-test: Compatibility checks
"""tests/compatibility.py runs before a release. This only keeps it complete."""

import runpy
import unittest
from pathlib import Path

CHECKS = runpy.run_path(str(Path(__file__).parents[1] / "compatibility.py"))


class CompletenessTests(unittest.TestCase):
    def test_every_managed_tool_has_a_check(self):
        self.assertEqual(CHECKS["without_check"](), set(), "add a check for each to tests/compatibility.py")

    def test_held_tools_are_managed_ones(self):
        self.assertLessEqual(CHECKS["held_tools"](), CHECKS["managed"]())


if __name__ == "__main__":
    unittest.main()
