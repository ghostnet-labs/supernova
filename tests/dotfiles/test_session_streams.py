#!/usr/bin/env python3
# setup-test: Agent session streams
"""Provider protocol, incremental cache, and browser metadata regression tests."""

import io
import base64
import json
import os
from pathlib import Path
import runpy
import select
import sqlite3
import subprocess
import tempfile
import time
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[2]
CODEX = runpy.run_path(str(ROOT / "dotfiles/.bin/codex-sessions"))["main"].__globals__
CLAUDE = runpy.run_path(str(ROOT / "dotfiles/.bin/claude-sessions"))["main"].__globals__
Cache = CODEX["JsonlCache"]
read_transcript = CODEX["run_stream"].__globals__["read_transcript"]


def line(value):
    return (json.dumps(value) + "\n").encode()


def rollout(path, identity="root", source="user", parent=None):
    path.parent.mkdir(parents=True, exist_ok=True)
    meta = {
        "id": identity,
        "session_id": parent or identity,
        "thread_source": source,
        "cwd": str(path.parent),
        "timestamp": "2026-10-04T12:00:00Z",
    }
    if parent:
        meta["parent_thread_id"] = parent
    path.write_bytes(
        line({"type": "session_meta", "payload": meta})
        + line(
            {
                "type": "event_msg",
                "timestamp": "2026-10-04T12:00:00Z",
                "payload": {"type": "task_started", "turn_id": "t"},
            }
        )
    )
    return meta


class CacheTests(unittest.TestCase):
    def test_unchanged_append_partial_replacement_and_truncate_regrow(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "records.jsonl"
            path.write_bytes(line({"n": 1}))
            cache = Cache()

            def consume(state, record, offset):
                state.append(record["n"])

            self.assertEqual(cache.read(path, list, consume), [1])
            count = cache.bytes_read
            self.assertEqual(cache.read(path, list, consume), [1])
            self.assertEqual(cache.bytes_read, count)
            with path.open("ab") as stream:
                stream.write(b'{"n":2}')
            self.assertEqual(cache.read(path, list, consume), [1])
            with path.open("ab") as stream:
                stream.write(b"\n")
            self.assertEqual(cache.read(path, list, consume), [1, 2])
            old = path.stat()
            replacement = path.with_suffix(".new")
            replacement.write_bytes(path.read_bytes().replace(b"1", b"9"))
            os.utime(replacement, ns=(old.st_atime_ns, old.st_mtime_ns))
            replacement.replace(path)
            self.assertEqual(cache.read(path, list, consume), [9, 2])
            path.write_bytes(line({"n": 7}) * 5)
            self.assertEqual(cache.read(path, list, consume), [7] * 5)
            path.write_bytes(line({"n": 4}))
            self.assertEqual(cache.read(path, list, consume), [4])

    def test_disk_cache_restores_without_parsing_and_tolerates_corruption(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "records.jsonl"
            path.write_bytes(
                line({"type": "user", "uuid": "a", "message": {"content": "hello"}})
            )
            directory = Path(temporary) / "cache"
            directory.mkdir()
            first = Cache(directory)
            state = CLAUDE["scan_transcript"](path, first)
            second = Cache(directory)
            self.assertEqual(CLAUDE["scan_transcript"](path, second), state)
            self.assertEqual(second.records_read, 0)
            second.disk_path(path).write_text("broken")
            third = Cache(directory)
            self.assertEqual(CLAUDE["scan_transcript"](path, third), state)
            self.assertEqual(third.records_read, 1)

    def test_reducer_version_rebuilds_old_summaries_then_reuses_new_cache(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "records.jsonl"
            path.write_bytes(line({"type": "user", "message": {"content": "hello"}}))
            old = Cache(Path(temporary))
            old.read(path, CLAUDE["claude_summary"], lambda *args: None)
            updated = Cache(Path(temporary), version=3)
            self.assertEqual(CLAUDE["scan_transcript"](path, updated)["first"], "hello")
            self.assertEqual(updated.records_read, 1)
            restored = Cache(Path(temporary), version=3)
            self.assertEqual(CLAUDE["scan_transcript"](path, restored)["first"], "hello")
            self.assertEqual(restored.records_read, 0)


class SnapshotTests(unittest.TestCase):
    def codex_snapshot(self, home, exercise, live=None, proc=None):
        def run(_provider, _interval, collect, **_):
            return exercise(collect)

        # A fake /proc runs the real Linux liveness reader; otherwise it is stubbed.
        real = CODEX["linux_live_rollouts"]
        liveness = (
            {"linux_live_rollouts": lambda sessions: real(sessions, proc=proc)}
            if proc
            else {"live_rollouts": lambda *a, **k: live or {}}
        )
        with (
            mock.patch.dict(
                os.environ,
                {"CODEX_HOME": str(home), "XDG_CACHE_HOME": str(home / "cache")},
            ),
            mock.patch.dict(CODEX, {"run_stream": run, **liveness}),
        ):
            return CODEX["stream_snapshots"](5)

    def test_the_cache_forgets_old_conversations(self):
        with tempfile.TemporaryDirectory() as temporary, mock.patch.dict(os.environ, {"XDG_CACHE_HOME": temporary}):
            cache = CODEX["JsonlCache"].persistent("codex", temporary).directory
            for name, days in ("deleted", 31), ("recent", 29):
                (cache / f"{name}.json").touch()
                os.utime(cache / f"{name}.json", (time.time() - days * 86400,) * 2)
            CODEX["JsonlCache"].persistent("codex", temporary)
            self.assertEqual(os.listdir(cache), ["recent.json"])

    def test_codex_queue_changes_without_transcript_growth(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            rollout(home / "sessions/rollout-root.jsonl")
            state = home / ".codex-global-state.json"
            first = {"id": "one", "text": "  Next\nrequest  ", "createdAt": 1791192000000}
            second = {"id": "two", "text": "", "pausedReason": "interrupted"}
            state.write_text(json.dumps({"queued-follow-ups": {"root": [first, second], "other": [first]}}))

            def exercise(collect):
                row = collect()["sessions"][0]
                self.assertEqual([m["text"] for m in row["queued_messages"]], [first["text"], "[Queued attachments]"])
                self.assertTrue(row["queued_messages"][1]["is_paused"])
                state.write_text(json.dumps({"queued-follow-ups": {"root": [second, first]}}))
                updated = collect()["sessions"][0]
                self.assertEqual(updated["file_bytes"], row["file_bytes"])
                self.assertEqual([m["id"] for m in updated["queued_messages"]], ["two", "one"])
                state.write_text(json.dumps({"queued-follow-ups": {}}))
                self.assertEqual(collect()["sessions"][0]["queued_messages"], [])

            self.codex_snapshot(home, exercise)
            queue = CODEX["CodexQueue"](home)
            state.write_text(json.dumps({"queued-follow-ups": {"root": [first, first, None, {}]}}))
            self.assertEqual(len(queue.read()["root"]), 1)
            with mock.patch.object(Path, "open", side_effect=AssertionError("unchanged state reparsed")):
                self.assertEqual(queue.read()["root"][0]["text"], first["text"])
            state.write_text("{")
            self.assertEqual(queue.read()["root"][0]["id"], "one")
            state.unlink()
            self.assertEqual(queue.read(), {})

    def test_claude_queue_incremental_removal_delivery_and_reset(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "claude.jsonl"
            path.touch()
            cache = Cache(Path(temporary), version=5)

            def append(operation, content=None):
                with path.open("ab") as stream:
                    stream.write(line({"type": "queue-operation", "operation": operation,
                                       "timestamp": "2026-10-21T12:00:00Z", "content": content}))

            def queued(reader=cache):
                return CLAUDE["session_row"](path, None, reader)["queued_messages"]

            append("enqueue", "First\nrequest")
            append("enqueue", "Second request")
            append("enqueue", "Second request")
            first = queued()
            self.assertEqual([m["text"] for m in first], ["First\nrequest", "Second request", "Second request"])
            self.assertEqual(len({m["id"] for m in first}), 3)
            count = cache.records_read
            self.assertEqual(queued(), first)
            self.assertEqual(cache.records_read, count)
            self.assertEqual(queued(Cache(Path(temporary), version=5)), first)
            append("remove", "Second request")
            self.assertEqual([m["text"] for m in queued()], ["First\nrequest", "Second request"])
            append("dequeue")
            self.assertEqual([m["text"] for m in queued()], ["Second request"])
            append("dequeue")
            append("enqueue", "<task-notification>internal</task-notification>")
            self.assertEqual(queued(), [])
            append("dequeue")
            append("enqueue")
            self.assertIn("preview unavailable", queued()[0]["text"])
            path.write_bytes(line({"type": "user", "message": {"content": "Replacement"}}))
            self.assertEqual(queued(), [])

    def test_claude_redacted_queue_delivery_is_acknowledged_once(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "claude.jsonl"
            path.touch()
            cache = Cache(Path(temporary), version=5)

            def append(record):
                with path.open("ab") as stream:
                    stream.write(line(record))

            def queued():
                return CLAUDE["session_row"](path, None, cache)["queued_messages"]

            first_time, second_time = "2026-10-22T05:27:12.388Z", "2026-10-22T05:35:53.507Z"
            for timestamp in [first_time, second_time]:
                append({"type": "queue-operation", "operation": "enqueue", "timestamp": timestamp})
            append({"type": "queue-operation", "operation": "enqueue", "content": "Same request"})
            original = queued()
            self.assertEqual(len(original), 3)

            def delivery(timestamp, identity):
                return {"type": "attachment", "uuid": identity, "attachment": {"type": "queued_command",
                    "prompt": "Same request", "timestamp": timestamp, "origin": {"kind": "human"},
                    "source_uuid": "command-" + identity, "delivery_id": "delivery-" + identity}}

            def removal(identity):
                return {"type": "queue-operation", "operation": "remove", "content": "Same request",
                        "reason": "absorbed_mid_turn", "commandUuid": "command-" + identity,
                        "deliveryId": "delivery-" + identity}

            # A later queued message can be delivered first; timestamp beats identical text.
            append(delivery(second_time, "second"))
            self.assertEqual([m["id"] for m in queued()], [original[0]["id"], original[2]["id"]])
            # It came right after a save, so a restart reads that record again, and saves; the next one reads nothing.
            for records in (1, 0):
                cache = Cache(Path(temporary), version=5)
                self.assertEqual(len(queued()), 2)
                self.assertEqual(cache.records_read, records)
            append(removal("second"))
            append(delivery(second_time, "second"))
            self.assertEqual(len(queued()), 2, "delivery, removal, and replay must consume one entry only")
            append({**delivery(first_time, "child"), "isSidechain": True})
            self.assertEqual(len(queued()), 2, "child activity cannot drain the parent queue")
            append(delivery(first_time, "first"))
            append(removal("first"))
            self.assertEqual([m["id"] for m in queued()], [original[2]["id"]])
            append({"type": "queue-operation", "operation": "dequeue"})
            self.assertEqual(queued(), [])

            # A cancellation can reveal content that was omitted at enqueue time.
            append({"type": "queue-operation", "operation": "enqueue", "timestamp": first_time})
            append(removal("cancelled"))
            self.assertEqual(queued(), [])
            append({"type": "queue-operation", "operation": "enqueue", "content": "Same request"})
            append(delivery(first_time, "cancelled"))
            self.assertEqual(len(queued()), 1, "a delayed attachment after removal cannot consume another request")
            records = cache.records_read
            queued()
            self.assertEqual(cache.records_read, records, "unchanged polls do not reread the transcript")

    def test_claude_rows_kept_from_the_last_look_match_new_ones(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary) / "home"
            root = home / "projects/one/root.jsonl"
            child = root.with_suffix("") / "subagents/agent-child.jsonl"
            meta = child.with_suffix(".meta.json")
            child.parent.mkdir(parents=True)

            def append(path, kind, **values):
                with path.open("ab") as stream:
                    stream.write(line({"type": kind, "message": {"content": "text", "stop_reason": "end_turn"}, **values}))

            append(root, "user", cwd="/one", gitBranch="first")
            append(child, "assistant", isSidechain=True)
            running, archived = {}, {}
            builds = mock.Mock(wraps=CLAUDE["session_row"])

            def look(cache):
                rows = CLAUDE["collect_rows"](home, False, True, None, cache, strict=True, include_finished=True)
                return [{key: value for key, value in row.items() if not key.startswith("state_elapsed")} for row in rows]

            def start():
                running["root"] = CLAUDE["LiveSession"](1, "root", "/one", "idle", 5, 5, "cli", "", herdr_pane="%1")

            kept = Cache()
            changes = [
                ("first look", lambda: None),
                ("the parent moved to another branch", lambda: append(root, "user", cwd="/two", gitBranch="second")),
                ("the child went on", lambda: append(child, "assistant", isSidechain=True)),
                ("its description came later", lambda: meta.write_text(json.dumps({"description": "Look", "agentType": "scout"}))),
                ("archived", lambda: archived.update(root=True)),
                ("the parent runs again", start),
                ("and ended without writing", running.clear),
            ]
            with mock.patch.dict(CLAUDE, {"live_sessions": lambda *a, **k: running, "session_row": builds,
                                          "desktop_archive_flags": lambda *a: archived}):
                for name, change in changes:
                    with self.subTest(name):
                        change()
                        self.assertEqual(look(kept), look(Cache()))
                builds.reset_mock()
                look(kept)
                builds.assert_not_called()

    def test_all_history_archives_titles_names_refresh_and_active_subagents(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            for i in range(12):
                rollout(home / "sessions" / f"rollout-{i}.jsonl", str(i))
            archive = home / "archived_sessions/rollout-archive.jsonl"
            rollout(archive, "archive")
            agent = home / "sessions/rollout-agent.jsonl"
            rollout(agent, "agent", "subagent", "0")
            (home / "session_index.jsonl").write_bytes(
                line({"id": "0", "thread_name": "Saved title"})
            )

            def exercise(collect):
                first = collect()
                self.assertEqual(first["health"], "ok")
                self.assertEqual(len(first["sessions"]), 13)
                rows = {r["session_id"]: r for r in first["sessions"]}
                self.assertTrue(rows["archive"]["archived"])
                self.assertEqual(rows["0"]["title"], "Saved title")
                self.assertTrue(rows["0"]["file_identity"])
                self.assertEqual(
                    rows["0"]["transcript_path"], str(home / "sessions/rollout-0.jsonl")
                )
                self.assertEqual(first["active_subagents"][0]["parent_thread_id"], "0")
                (home / "session_index.jsonl").write_bytes(
                    line({"id": "0", "thread_name": "Renamed"})
                )
                second = collect()
                self.assertEqual(
                    next(r for r in second["sessions"] if r["session_id"] == "0")[
                        "title"
                    ],
                    "Renamed",
                )
                with agent.open("ab") as f:
                    f.write(
                        line(
                            {
                                "type": "event_msg",
                                "payload": {"type": "task_complete", "turn_id": "t"},
                            }
                        )
                    )
                self.assertEqual(collect()["active_subagents"], [])

            self.codex_snapshot(
                home, exercise, {agent.resolve(): CODEX["LiveRollout"](pid=1)}
            )

    def test_codex_opens_its_database_only_after_a_change(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            rollout(home / "sessions/rollout-root.jsonl")
            threads = sqlite3.connect(home / "state_5.sqlite")
            threads.execute("pragma journal_mode=wal")
            threads.execute("create table threads (id text, cwd text, name text)")
            threads.execute("insert into threads values ('root', '/tmp', 'First')")
            threads.commit()

            def exercise(collect):
                with mock.patch.object(sqlite3, "connect", wraps=sqlite3.connect) as connect:
                    self.assertEqual([collect()["sessions"][0]["title"] for _ in range(3)], ["First"] * 3)
                    self.assertEqual(connect.call_count, 1)
                    # Codex keeps the database open, so this reaches only its log.
                    threads.execute("update threads set name = 'Second'")
                    threads.commit()
                    self.assertEqual([collect()["sessions"][0]["title"] for _ in range(2)], ["Second"] * 2)
                    self.assertEqual(connect.call_count, 2)
                    # One that can't be read isn't taken for an empty one.
                    threads.execute("update threads set name = 'Third'")
                    threads.commit()
                    with mock.patch.object(sqlite3, "connect", side_effect=sqlite3.OperationalError("busy")):
                        collect()
                    self.assertEqual(collect()["sessions"][0]["title"], "Third")

            self.codex_snapshot(home, exercise)
            threads.close()

    def test_rollouts_from_before_thread_source_stream_as_roots(self):
        with tempfile.TemporaryDirectory() as temporary:
            home = Path(temporary)
            # Codex 0.128 and older wrote no thread_source; only its subagents
            # had an object source. A Desktop fork is still the user's session.
            spawned = {"subagent": {"thread_spawn": {"parent_thread_id": "cli"}}}
            for directory, identity, fields in [
                ("sessions", "cli", {"source": "cli"}),
                ("sessions", "fork", {"source": "vscode", "forked_from_id": "cli"}),
                ("archived_sessions", "old", {"source": "cli"}),
                ("sessions", "agent", {"source": spawned, "forked_from_id": "cli"}),
            ]:
                path = home / directory / f"rollout-{identity}.jsonl"
                path.parent.mkdir(parents=True, exist_ok=True)
                meta = {"id": identity, "cwd": temporary, **fields}
                path.write_bytes(line({"type": "session_meta", "payload": meta}))
            rollout(
                home / "sessions/rollout-review.jsonl",
                "review",
                "guardian_review",
                "cli",
            )

            def exercise(collect):
                rows = collect()["sessions"]
                self.assertEqual(
                    {
                        r["session_id"]: (r["thread_source"], r["archived"], r["cwd"])
                        for r in rows
                    },
                    {
                        "cli": ("user", False, temporary),
                        "fork": ("user", False, temporary),
                        "old": ("user", True, temporary),
                    },
                )

            self.codex_snapshot(home, exercise)

    def test_codex_linux_host_credits_daemon_rollouts_to_their_terminal(self):
        # The SSH reader on a Linux host: Codex's app-server daemon holds every
        # rollout but has no terminal, so the pane comes from the matching TUI.
        with tempfile.TemporaryDirectory() as temporary:
            home, proc = Path(temporary), Path(temporary) / "proc"
            root = home / "sessions/rollout-root.jsonl"
            agent = home / "sessions/rollout-agent.jsonl"
            other = home / "sessions/other/rollout-other.jsonl"
            rollout(root)
            rollout(agent, "agent", "subagent", "root")
            rollout(other, "other")
            ticks, boot = os.sysconf("SC_CLK_TCK"), 1_700_000_000
            started = CODEX["parse_start_timestamp"]("2026-10-04T12:00:02Z", 0)
            proc.mkdir()
            (proc / "stat").write_text(f"cpu 1 2 3\nbtime {boot}\n")

            def process(pid, command, tty, cwd, environ, held=()):
                directory = proc / str(pid)
                (directory / "fd").mkdir(parents=True)
                (directory / "comm").write_text("codex\n")
                (directory / "cmdline").write_bytes("\0".join(command).encode() + b"\0")
                (directory / "environ").write_bytes(
                    "\0".join(f"{k}={v}" for k, v in environ.items()).encode() + b"\0"
                )
                start = int((started - boot) * ticks)
                (directory / "stat").write_text(
                    f"{pid} (codex) S 1 {pid} {pid} {tty} {'0 ' * 14}{start} 0\n"
                )
                os.symlink(cwd, directory / "cwd")
                for fd, path in enumerate(held, 20):
                    os.symlink(path, directory / "fd" / str(fd))

            launcher = {"HERDR_SOCKET_PATH": "launcher", "HERDR_PANE_ID": "0"}
            process(7, ["codex", "app-server", "--listen", "unix://"], 0, "/",
                    launcher, (root, agent, other))
            process(42, ["codex"], 34816, str(root.parent),
                    {"TMUX": "/tmp/tmux-1000/default,9,0", "TMUX_PANE": "%60"})
            keys = ("liveness", "live_pid", "tmux_socket", "tmux_pane", "herdr_socket")

            def exercise(collect):
                state = collect()
                rows = {
                    r["session_id"]: tuple(r[k] for k in keys)
                    for r in state["sessions"] + state["active_subagents"]
                }
                tui = ("OPEN", 42, "/tmp/tmux-1000/default", "%60", "")
                self.assertEqual(rows["root"], tui)
                self.assertEqual(rows["agent"], tui)
                # Unmatched daemon rollouts stay live without the launcher's pane.
                self.assertEqual(rows["other"], ("OPEN", 7, "", "", ""))

            with mock.patch("sys.platform", "linux"):
                self.codex_snapshot(home, exercise, proc=proc)

    def test_codex_incremental_metrics_and_only_small_last_record_is_retained(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "rollout.jsonl"
            meta = rollout(path)
            cache = Cache()

            def scan():
                return CODEX["scan_rollout"](
                    {"path": path, "stat": path.stat(), "metadata": meta},
                    {},
                    CODEX["Counter"](),
                    cache,
                )

            first = scan()
            count = cache.records_read
            self.assertEqual(scan()["records"], first["records"])
            self.assertEqual(cache.records_read, count)
            with path.open("ab") as f:
                f.write(
                    line(
                        {
                            "type": "event_msg",
                            "payload": {
                                "type": "token_count",
                                "info": {
                                    "total_token_usage": {"total_tokens": 99},
                                    "last_token_usage": {"total_tokens": 20},
                                    "model_context_window": 100,
                                },
                            },
                        }
                    )
                )
            result = scan()
            self.assertEqual(
                (
                    result["tokens_total"],
                    result["context_used_tokens"],
                    result["context_window_tokens"],
                ),
                (99, 20, 100),
            )
            self.assertEqual(cache.records_read, count + 1)
            with path.open("ab") as f:
                f.write(
                    line(
                        {
                            "type": "response_item",
                            "payload": {
                                "type": "function_call_output",
                                "output": "x" * 100000,
                            },
                        }
                    )
                )
            scan()
            self.assertLess(
                len(json.dumps(vars(cache.entries[path][2])["last_record"])), 150
            )

    def test_provider_errors_are_not_empty_successes(self):
        with mock.patch.dict(
            CODEX,
            {
                "linux_live_rollouts": lambda _: None,
                "darwin_live_rollouts": lambda _: None,
            },
        ):
            with self.assertRaises(RuntimeError):
                CODEX["live_rollouts"](Path("/missing"), strict=True)
        with mock.patch("sys.platform", "linux"), mock.patch(
            "subprocess.run", side_effect=subprocess.TimeoutExpired("ps", 5)
        ):
            with self.assertRaises(RuntimeError):
                CLAUDE["process_contexts"]([123], strict=True)

    def test_claude_native_semantics_and_estimates(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "root.jsonl"
            cache = Cache()
            records = [
                {
                    "type": "user",
                    "uuid": "u",
                    "message": {
                        "content": [
                            {"type": "text", "text": "one"},
                            {"type": "text", "text": "two"},
                            {"type": "image"},
                        ]
                    },
                },
                {
                    "type": "assistant",
                    "uuid": "a",
                    "message": {
                        "id": "m",
                        "model": "claude-opus-5-5",
                        "usage": {
                            "input_tokens": 10,
                            "cache_creation_input_tokens": 50000,
                            "cache_read_input_tokens": 250000,
                            "output_tokens": 8,
                        },
                        "content": [
                            {"type": "text", "text": "reply"},
                            {"type": "thinking"},
                            {"type": "tool_use"},
                        ],
                        "stop_reason": "end_turn",
                    },
                },
                {"type": "assistant", "uuid": "a", "message": {"content": "duplicate"}},
                {
                    "type": "user",
                    "uuid": "side",
                    "isSidechain": True,
                    "message": {"content": "hidden"},
                },
                {"type": "custom-title", "customTitle": "Custom"},
                {"type": "ai-title", "aiTitle": "AI"},
            ]
            path.write_bytes(b"".join(map(line, records)))
            row = CLAUDE["session_row"](path, None, cache)
            self.assertEqual(row["title"], "Custom")
            self.assertEqual(
                row["last_user_request"], "one\n\ntwo\n\n[Image attachment]"
            )
            self.assertEqual(
                (
                    row["tokens_total"],
                    row["context_used_tokens"],
                    row["context_window_tokens"],
                ),
                (300018, 300010, 1000000),
            )
            self.assertTrue(row["context_window_is_estimated"])
            self.assertEqual(
                (
                    row["user_turns"],
                    row["assistant_messages"],
                    row["tool_calls"],
                    row["reasoning_items"],
                    row["task_completes"],
                ),
                (1, 1, 1, 1, 1),
            )
            with path.open("ab") as f:
                f.write(
                    line({"type": "system", "subtype": "compact_boundary"})
                    + line(
                        {
                            "type": "assistant",
                            "uuid": "synthetic",
                            "message": {
                                "model": "<synthetic>",
                                "usage": {"input_tokens": 0},
                            },
                        }
                    )
                )
            row = CLAUDE["session_row"](path, None, cache)
            self.assertIsNone(row["context_used_tokens"])
            self.assertEqual(row["tokens_total"], 300018)
            self.assertEqual(row["model"], "claude-opus-5-5")


class RemoteTranscriptTests(unittest.TestCase):
    def test_discovery_boundary_chunks_appends_and_replacement(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "session.jsonl"
            path.write_bytes(b"first\n")
            sessions = {"a": {"transcript_path": str(path)}}
            command = {"session_id": "a", "offset": 0}
            first = read_transcript(command, sessions)
            self.assertEqual(base64.b64decode(first["data"]), b"first\n")
            command.update(offset=6, file_identity=first["file_identity"],
                           anchor=first["data"])
            self.assertEqual(read_transcript(command, sessions)["data"], "")
            with path.open("ab") as stream:
                stream.write(b"second\n")
            append = read_transcript(command, sessions)
            self.assertEqual(append["offset"], 6)
            self.assertEqual(base64.b64decode(append["data"]), b"second\n")
            # Same inode, rewritten and regrown beyond the previous offset.
            path.write_bytes(b"different content\n")
            self.assertEqual(read_transcript(command, sessions)["offset"], 0)
            replacement = path.with_suffix(".new")
            replacement.write_bytes(b"first\n")
            replacement.replace(path)
            self.assertEqual(read_transcript(command, sessions)["offset"], 0)
            path.write_bytes(b"x" * (4 * 1024 * 1024 + 100))
            chunk = read_transcript({"session_id": "a"}, sessions)
            self.assertEqual(len(base64.b64decode(chunk["data"])), 4 * 1024 * 1024)
            self.assertTrue(chunk["has_more"])
            for invalid in [{"session_id": "missing", "path": str(path)},
                            {"session_id": "a", "offset": -1},
                            {"session_id": "a", "offset": "invalid"}]:
                self.assertIn("error", read_transcript(invalid, sessions))


class ProtocolTests(unittest.TestCase):
    def test_both_streams_start_refresh_coalesce_and_exit_on_owner_close(self):
        for provider, variable in [
            ("codex", "CODEX_HOME"),
            ("claude", "CLAUDE_CONFIG_DIR"),
        ]:
            with (
                self.subTest(provider=provider),
                tempfile.TemporaryDirectory() as temporary,
            ):
                env = {
                    **os.environ,
                    variable: temporary + "/missing",
                    "XDG_CACHE_HOME": temporary + "/cache",
                    "PYTHONDONTWRITEBYTECODE": "1",
                }
                child = subprocess.Popen(
                    [
                        str(ROOT / "dotfiles/.bin" / f"{provider}-sessions"),
                        "--stream-json",
                        "--interval",
                        "60",
                    ],
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    env=env,
                )
                try:

                    def read():
                        self.assertTrue(
                            select.select([child.stdout], [], [], 5)[0],
                            "stream timeout",
                        )
                        return json.loads(child.stdout.readline())

                    first = read()
                    self.assertEqual(
                        (first["version"], first["health"]), (1, "unavailable")
                    )
                    child.stdin.write(
                        b"bad command\n"
                        + b"".join(
                            line({"command": "refresh", "request_id": str(i)})
                            for i in range(10)
                        )
                    )
                    child.stdin.flush()
                    second = read()
                    self.assertEqual(
                        set(second["refresh_ids"]), set(map(str, range(10)))
                    )
                    self.assertEqual(second["sequence"], 2)
                    self.assertFalse(select.select([child.stdout], [], [], 0.2)[0])
                    child.stdin.close()
                    child.wait(timeout=3)
                    self.assertEqual(child.returncode, 0)
                    self.assertIn(b"invalid stdin command", child.stderr.read())
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()
                    child.stdout.close()
                    child.stderr.close()

    @unittest.skipUnless(hasattr(select, "kqueue"), "watches macOS processes")
    def test_watched_agents_are_read_again_when_they_write_or_end(self):
        # A look every minute would miss all of this; the app's file events don't tell it either.
        for provider in ("codex", "claude"):
            with self.subTest(provider=provider), tempfile.TemporaryDirectory() as temporary:
                home = Path(temporary).resolve()
                codex = home / "sessions/rollout-root.jsonl"
                claude = home / "projects/one/root.jsonl"
                rollout(codex)
                claude.parent.mkdir(parents=True)
                claude.write_bytes(line({"type": "user", "message": {"content": "hello"}}))
                # Codex keeps its transcript open. This parent doesn't collect the agent before the helper looks.
                with codex.open("ab", buffering=0) as transcript:
                    agent = subprocess.Popen(["codex", "60"], executable="/bin/sleep", stdin=transcript)
                    started = CLAUDE["process_contexts"]([agent.pid])[agent.pid][0]
                    (home / "sessions/1.json").write_text(json.dumps({"pid": agent.pid, "sessionId": "root", "procStart": started}))
                    helper = subprocess.Popen(
                        [str(ROOT / "dotfiles/.bin" / f"{provider}-sessions"), "--stream-json", "--interval", "60"],
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                        env={**os.environ, "CODEX_HOME": str(home), "CLAUDE_CONFIG_DIR": str(home), "CLAUDE_DESKTOP_HOME": str(home),
                             "XDG_CACHE_HOME": temporary + "/cache", "PYTHONDONTWRITEBYTECODE": "1"},
                    )
                    try:
                        def row():
                            while True:
                                self.assertTrue(select.select([helper.stdout], [], [], 10)[0], "stream timeout")
                                state = json.loads(helper.stdout.readline())
                                if state["health"] == "ok":
                                    return state["sessions"][0]

                        helper.stdin.write(line({"command": "watch", "least": 0.2}))
                        helper.stdin.flush()
                        first = row()
                        self.assertEqual(first["liveness"], "OPEN")
                        if provider == "codex":
                            transcript.write(line({"type": "event_msg", "payload": {"type": "user_message", "message": "more"}}))
                            self.assertGreater(row()["file_bytes"], first["file_bytes"])
                        agent.kill()
                        self.assertEqual(row()["liveness"], "CLOSED")
                    finally:
                        agent.kill()
                        agent.wait()
                        helper.stdin.close()
                        helper.wait(timeout=5)
                        helper.stdout.close()

    @unittest.skipUnless(hasattr(select, "kqueue"), "watches macOS processes")
    def test_a_watching_helper_says_that_it_runs_only_between_looks(self):
        module = CODEX["run_stream"].__globals__
        read_fd, write_fd = os.pipe()
        os.write(write_fd, line({"command": "watch", "least": 1}))
        lines = []

        def snapshot():
            lines.append("look")
            module["time"].sleep(0.3)
            lines.append("done")
            if lines.count("look") == 3:
                os.close(write_fd)
            return {"health": "ok", "sessions": [], "active_subagents": []}

        with (
            os.fdopen(read_fd) as stdin,
            mock.patch.dict(module, {"sys": mock.Mock(stdin=stdin, stderr=io.StringIO())}),
            mock.patch("builtins.print", side_effect=lambda text, **_: lines.append("state" if text else "alive")),
            mock.patch("os.setpgid"),
        ):
            CODEX["run_stream"]("claude", 0.1, snapshot)
        # A look that hangs must stay silent, or the app would never replace the helper.
        self.assertRegex(" ".join(lines), r"^(look done state( alive)+ ){2}look done")

    def test_stream_recovers_after_snapshot_exception(self):
        module = CODEX["run_stream"].__globals__
        # Real pipe allows select/os.read while the reducer fails once and then recovers.
        read_fd, write_fd = os.pipe()
        calls = 0

        def snapshot():
            nonlocal calls
            calls += 1
            if calls == 1:
                raise RuntimeError("fixture failure")
            os.close(write_fd)
            return {"health": "ok", "sessions": [], "active_subagents": []}

        with (
            os.fdopen(read_fd) as stdin,
            mock.patch.dict(
                module, {"sys": mock.Mock(stdin=stdin, stderr=io.StringIO())}
            ),
            mock.patch("builtins.print") as output,
            mock.patch("os.setpgid"),
        ):
            CODEX["run_stream"]("codex", 0.01, snapshot)
        frames = [
            json.loads(call.args[0])
            for call in output.call_args_list
            if isinstance(call.args[0], str) and call.args[0].startswith("{")
        ]
        self.assertEqual(frames[0]["health"], "error")
        self.assertEqual(calls, 2)

    def test_changes_only_names_the_rows_that_stayed_the_same(self):
        def row(name, **values):
            return {"session_id": name, "title": name, "state_elapsed_seconds": next(clock), "state_elapsed": "1s", **values}

        clock = iter(range(1000))
        long = "x" * 1000
        states = [
            # Queued before the first snapshot, the request applies to it, and that one is still whole.
            {"health": "ok", "sessions": [row("a", text=long), row("b")], "active_subagents": [row("c")], "subagents": [row("c"), row("d")]},
            {"health": "ok", "sessions": [row("b"), row("a", text=long)], "active_subagents": [], "subagents": [row("c"), row("d", title="new")]},
            {"health": "error", "sessions": [], "active_subagents": []},
            {"health": "ok", "sessions": [row("a", text=long), row("e")], "active_subagents": [row("c")], "subagents": [row("c")]},
        ]
        module = CODEX["run_stream"].__globals__
        for asked in (True, False):
            read_fd, write_fd = os.pipe()
            if asked:
                os.write(write_fd, line({"command": "changes_only"}))
            remaining = iter(states)

            def snapshot():
                module["time"].sleep(0.15)  # The request is read while the first one is collected.
                state = next(remaining, None)
                if state is None:
                    os.close(write_fd)
                return state or states[2]

            with (
                os.fdopen(read_fd) as stdin,
                mock.patch.dict(module, {"sys": mock.Mock(stdin=stdin, stderr=io.StringIO())}),
                mock.patch("builtins.print") as output,
                mock.patch("os.setpgid"),
            ):
                CODEX["run_stream"]("codex", 0.01, snapshot)
            frames = [json.loads(call.args[0]) for call in output.call_args_list]
            shape = [
                [[item if isinstance(item, str) else (item["session_id"], item["title"]) for item in frame.get(key, [])]
                 for key in ("sessions", "active_subagents", "subagents")]
                for frame in frames
            ]
            if not asked:
                self.assertTrue(all(isinstance(item, dict) for frame in frames for item in frame["sessions"]))
                continue
            self.assertEqual(shape[0], [[("a", "a"), ("b", "b")], [("c", "c")], [("c", "c"), ("d", "d")]])
            self.assertEqual(shape[1], [["b", "a"], [], ["c", ("d", "new")]])
            self.assertEqual(shape[2], [[], [], []])
            # An error in between forgets nothing; a row missing from the last list goes out whole again.
            self.assertEqual(shape[3], [["a", ("e", "e")], [("c", "c")], ["c"]])


if __name__ == "__main__":
    unittest.main()
