#!/usr/bin/env python3
# setup-test: tmux Codex status
"""Tests for the clocks of tmux Codex panes."""

from __future__ import annotations

import runpy
import unittest
from pathlib import Path
from unittest import mock


SCRIPT = Path(__file__).parents[2] / "dotfiles" / ".bin" / "tmux-codex-status"
TMUX_CONFIG = Path(__file__).parents[2] / "dotfiles" / ".tmux.conf"
SCRIPT_GLOBALS = runpy.run_path(str(SCRIPT))
WATCH = SCRIPT_GLOBALS["watch"]
CLEAR_UPDATER_REGISTRATION = SCRIPT_GLOBALS["clear_updater_registration"]
APPLY_NATIVE_ELAPSED = SCRIPT_GLOBALS["apply_native_elapsed"]
NATIVE_PANE = SCRIPT_GLOBALS["NativePane"]
NATIVE_STATE_CLASS = SCRIPT_GLOBALS["native_state_class"]


class TmuxConfigTests(unittest.TestCase):
    def test_visible_panes_allow_terminal_passthrough(self) -> None:
        config = TMUX_CONFIG.read_text(encoding="utf-8")
        self.assertIn("set -wg allow-passthrough on", config)


class NativeElapsedTests(unittest.TestCase):
    socket_path = Path("/tmp/tmux-test.sock")

    def test_native_titles_map_to_stable_state_classes(self) -> None:
        self.assertEqual(NATIVE_STATE_CLASS("codex", "⠋ setup"), "BUSY")
        self.assertEqual(NATIVE_STATE_CLASS("codex", "[ ! ] Action Required | setup"), "ACTION")
        self.assertEqual(NATIVE_STATE_CLASS("codex", "setup"), "IDLE")
        self.assertEqual(NATIVE_STATE_CLASS("zsh", "⠋ setup"), "")

    def test_elapsed_time_persists_until_native_state_changes(self) -> None:
        panes = [
            NATIVE_PANE("%1", "codex", "⠋ setup", "BUSY", "90", "9s"),
            NATIVE_PANE("%2", "codex", "setup", "BUSY", "90", "9s"),
            NATIVE_PANE("%3", "zsh", "host", "IDLE", "90", "9s"),
        ]
        tmux = mock.Mock()
        with mock.patch.dict(
            APPLY_NATIVE_ELAPSED.__globals__,
            {"list_native_panes": mock.Mock(return_value=panes), "tmux": tmux},
        ):
            desired = APPLY_NATIVE_ELAPSED(self.socket_path, now=100)

        self.assertEqual(desired["%1"], ("BUSY", "90", "10s"))
        self.assertEqual(desired["%2"], ("IDLE", "100", "0s"))
        self.assertEqual(desired["%3"], ("", "", ""))
        tmux.assert_called_once()


class WatcherOwnershipTests(unittest.TestCase):
    socket_path = Path("/tmp/tmux-test.sock")

    def watcher_globals(self, **replacements: object) -> mock._patch_dict:
        return mock.patch.dict(WATCH.__globals__, replacements)

    def test_superseded_watcher_exits_before_updating(self) -> None:
        apply_native_elapsed = mock.Mock()
        clear_registration = mock.Mock()
        with self.watcher_globals(
            apply_native_elapsed=apply_native_elapsed,
            await_updater_registration=mock.Mock(return_value=True),
            clear_updater_registration=clear_registration,
            configured_interval=mock.Mock(return_value=10.0),
            owns_updater_registration=mock.Mock(return_value=False),
            signal=mock.Mock(SIGINT=2, SIGTERM=15),
        ):
            self.assertEqual(WATCH(self.socket_path), 0)

        apply_native_elapsed.assert_not_called()
        clear_registration.assert_called_once_with(self.socket_path)

    def test_owner_updates_once_then_exits_when_superseded(self) -> None:
        apply_native_elapsed = mock.Mock()
        clock = mock.Mock()
        clock.monotonic.side_effect = [10.0, 10.0]
        clear_registration = mock.Mock()
        with self.watcher_globals(
            apply_native_elapsed=apply_native_elapsed,
            await_updater_registration=mock.Mock(return_value=True),
            clear_updater_registration=clear_registration,
            configured_interval=mock.Mock(return_value=10.0),
            owns_updater_registration=mock.Mock(side_effect=[True, False]),
            signal=mock.Mock(SIGINT=2, SIGTERM=15),
            time=clock,
        ):
            self.assertEqual(WATCH(self.socket_path), 0)

        apply_native_elapsed.assert_called_once_with(self.socket_path)
        clock.sleep.assert_called_once_with(10.0)
        clear_registration.assert_called_once_with(self.socket_path)

    def test_cleanup_scopes_unregister_to_current_process(self) -> None:
        tmux = mock.Mock()
        process = mock.Mock()
        process.getpid.return_value = 12345
        with mock.patch.dict(CLEAR_UPDATER_REGISTRATION.__globals__, {"os": process, "tmux": tmux}):
            CLEAR_UPDATER_REGISTRATION(self.socket_path)

        tmux.assert_called_once_with(
            self.socket_path,
            "if-shell",
            "-F",
            "#{==:#{@codex_status_updater_pid},12345}",
            "set-option -guq @codex_status_updater_pid",
            allow_empty_failure=True,
        )


if __name__ == "__main__":
    unittest.main()
