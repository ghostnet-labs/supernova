#!/usr/bin/env python3
# setup-test: Local Atuin history
"""Use the installed CLI against temporary databases, never the user's history."""

from contextlib import closing
import fcntl
import os
from pathlib import Path
import re
import select
import shlex
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import termios
import time
import unittest
import uuid

ROOT = Path(__file__).resolve().parents[2]
ZSH = shutil.which("zsh")
ATUIN = shutil.which("atuin")


def take_terminal():
    """Make stdin, a pseudo-terminal, the new session's controlling terminal."""
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


class ShellFixture:
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="atuin history ")
        self.directory = Path(self.temporary.name)
        self.environment = {
            key: value for key, value in os.environ.items()
            if not key.startswith(("ATUIN_", "SETUP_ATUIN_", "XDG_"))
        }
        self.environment.update(HOME=str(self.directory),
                                XDG_CONFIG_HOME=str(self.directory / "config"),
                                XDG_DATA_HOME=str(self.directory / "data"),
                                WORK_ENV="false", JOB="", TERM="xterm-256color")

    def tearDown(self):
        # Atuin's generated init briefly prepares its search index in a detached
        # process. It may finish opening a file just as the shell exits.
        for attempt in range(20):
            try:
                self.temporary.cleanup()
                break
            except OSError:
                if attempt == 19:
                    raise
                time.sleep(0.05)

    def shell(self, script, interactive=True, terminal=False):
        functions = shlex.quote(str(ROOT / "dotfiles/functions"))
        # .zshrc loads fzf's key bindings only with a controlling terminal,
        # which CI does not have, so tests that check them get a
        # pseudo-terminal as stdin and controlling terminal.
        primary, secondary = os.openpty() if terminal else (None, None)
        try:
            result = subprocess.run(
                [ZSH, "-dfi" if interactive else "-df", "-c", f"source {functions}/cached_init.zsh; source {functions}/atuin.zsh; {script}"],
                env=self.environment, text=True, capture_output=True, timeout=15,
                stdin=secondary, start_new_session=terminal,
                preexec_fn=take_terminal if terminal else None,
            )
        finally:
            if terminal:
                os.close(primary)
                os.close(secondary)
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        self.assertNotIn("Error:", result.stderr)
        return result.stdout

    def require_cli(self):
        if not ATUIN:
            self.skipTest("Atuin required for actual CLI checks")


@unittest.skipUnless(ZSH, "Zsh required")
class AtuinTests(ShellFixture, unittest.TestCase):

    def test_noninteractive_and_disabled_do_not_create_files(self):
        self.shell("_setup_atuin_init", interactive=False)
        self.shell("SETUP_ATUIN_ENABLED=false; _setup_atuin_init")
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_missing_binary_preserves_bindings(self):
        output = self.shell("path=(/usr/bin /bin); rehash; bindkey '^R' backward-char; "
                            "_setup_atuin_init; bindkey '^R'")
        self.assertIn('"^R" backward-char', output)
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_dependency_and_readonly_template_contract(self):
        # Personal dependency selection does not load a Work environment.
        result = subprocess.run(
            ["/bin/bash", "-c", 'source "$1/setup/dependencies.sh"; '
             'setup_collect_dependencies macos false ""; '
             'printf "%s\\n" "${SETUP_SELECTED_DEPENDENCIES[@]}"', "bash", str(ROOT)],
            capture_output=True, text=True, check=True,
        )
        self.assertIn("base|all|brew|atuin|command|atuin", result.stdout)
        self.assertNotIn("work|", result.stdout)
        self.assertNotIn("work:", result.stdout)
        config = (ROOT / "dotfiles/atuin/config.toml").read_text()
        for setting in ("auto_sync = false", "update_check = false", "enter_accept = false"):
            self.assertIn(setting, config)

    def test_real_config_and_separate_data_paths(self):
        self.require_cli()
        output = self.shell("_setup_atuin_init; "
                            "for key in db_path record_store_path key_path auto_sync update_check "
                            "enter_accept daemon.enabled daemon.autostart pty_proxy.enabled; do "
                            "atuin config get --resolved $key || exit 1; done")
        data = self.directory / "data/atuin/scopes/personal"
        for name in ("history.db", "records.db", "key"):
            self.assertIn(str(data / name), output)
        self.assertEqual(output.count("false\n"), 6)
        self.assertTrue((self.directory / "config/atuin/scopes/personal/config.toml").is_file())
        self.assertFalse((self.directory / ".zsh_history").exists())

    def test_history_import_requires_an_explicit_file(self):
        self.require_cli()
        history = self.directory / "separated-history"
        history.write_text(": 1700000000:0;SCOPED_IMPORT_ONLY\n")
        output = self.shell(f"HISTFILE={shlex.quote(str(history))}; _setup_atuin_init; "
                            "atuin search --cmd-only; print BEFORE_IMPORT; "
                            "HISTFILE=$HISTFILE atuin import zsh >/dev/null; "
                            "atuin search --cmd-only")
        before, after = output.split("BEFORE_IMPORT\n")
        self.assertNotIn("SCOPED_IMPORT_ONLY", before)
        self.assertIn("SCOPED_IMPORT_ONLY", after)

    def test_reload_preserves_bindings_and_has_one_hook(self):
        self.require_cli()
        output = self.shell("bindkey -e; bindkey '^R' history-incremental-search-backward; "
                            "bindkey '^[[A' up-line-or-history; bindkey -M vicmd '/' vi-history-search-backward; "
                            "ZSH_AUTOSUGGEST_STRATEGY=(history completion); "
                            "_setup_atuin_init; _setup_atuin_init; _setup_atuin_init; "
                            "print -rl -- $preexec_functions $precmd_functions $zshaddhistory_functions; "
                            "bindkey '^R'; bindkey '^[[A'; bindkey -M vicmd '/'; "
                            "print -r -- STRATEGY:${(j:,:)ZSH_AUTOSUGGEST_STRATEGY}; "
                            "SETUP_ATUIN_ENABLED=false; _setup_atuin_init; bindkey '^R'; "
                            "print -r -- HOOKS:${(j:,:)preexec_functions}:${(j:,:)precmd_functions}")
        for hook in ("_atuin_preexec", "_atuin_precmd", "_atuin_zshaddhistory"):
            self.assertEqual(output.splitlines().count(hook), 1)
        for binding in ('"^R" atuin-search', '"^[[A" up-line-or-history',
                        '\'/\' vi-history-search-backward', "STRATEGY:history,completion",
                        '"^R" history-incremental-search-backward', "HOOKS::"):
            # Zsh quotes '/' with double quotes rather than single on some versions.
            self.assertIn(binding.replace("'/'", '\"/\"'), output)

    def test_uninstall_restores_fzf_binding(self):
        self.require_cli()
        output = self.shell("bindkey '^R' fzf-history-widget; _setup_atuin_init; "
                            "path=(/usr/bin /bin); rehash; _setup_atuin_init; bindkey '^R'; "
                            "print -r -- HOOKS:${(j:,:)preexec_functions}")
        self.assertIn('"^R" fzf-history-widget', output)
        self.assertIn("HOOKS:\n", output)

    def test_source_zsh_reloads_the_whole_managed_configuration(self):
        self.require_cli()
        if not shutil.which("fzf"):
            self.skipTest("fzf required for shell reload checks")
        (self.directory / ".cache").mkdir()
        (self.directory / ".zshrc").symlink_to(ROOT / "dotfiles/.zshrc")
        # Some CI images have group-writable completion directories, and
        # compinit would stop at its "insecure directories" question. A
        # fresh dump makes .zshrc run compinit -C, which skips that audit.
        subprocess.run([ZSH, "-fc", "autoload -Uz compinit; compinit -u -d "
                        + shlex.quote(str(self.directory / ".zcompdump"))],
                       check=True, env=self.environment)
        output = self.shell('source "$HOME/.zshrc"; source_zsh; source_zsh; '
                            'print -r -- HOOKS:${(j:,:)preexec_functions}; bindkey -M emacs "^R"; '
                            'SETUP_ATUIN_ENABLED=false; source_zsh; bindkey -M emacs "^R"',
                            terminal=True)
        hooks = next(line for line in output.splitlines() if line.startswith("HOOKS:"))
        self.assertEqual(hooks.count("_atuin_preexec"), 1)
        self.assertIn('"^R" atuin-search', output)
        self.assertIn('"^R" fzf-history-widget', output)

    def test_unmanaged_config_is_preserved_and_integration_disabled(self):
        self.require_cli()
        config = self.directory / "config/atuin/scopes/personal/config.toml"
        config.parent.mkdir(parents=True)
        original = 'inline_height = 7\nauto_sync = true\nenter_accept = true\n'
        config.write_text(original)
        output = self.shell("_setup_atuin_init; print -r -- ACTIVE:${_SETUP_ATUIN_ACTIVE}")
        self.assertEqual(output, "ACTIVE:\n")
        self.assertEqual(config.read_text(), original)


# "atuin history start" takes this long below, longer than most commands do.
DELAY = 0.1
# One program, because Ubuntu's sh can lose a Ctrl-C between two commands.
INTERRUPTED = b"""perl -e '$| = 1; print "G''O\\n"; sleep 30'"""
TYPED = (
    b"print G''O", b"print G''O", b"print G''O", INTERRUPTED,
    rb"""print -r -- "it's" 'a "b"' \$HOME \\ $((1 + 1)) %d """ + "é 日本".encode(),
    b"\x1b[200~print one\nprint two\x1b[201~", b"for i in 1 2; do\rprint $i\rdone",
    b"mkdir sub && cd sub", b"cd .. && rmdir sub", b"false", b"(exit 42)", b"", b"no-such-command",
    b" print excluded", b"# only a comment", b"sleep 0.2 &", b"wait", b"sleep 0.2",
)
NOT_SAVED = (b"", b" print excluded", b"print fail", b"print gone")


@unittest.skipUnless(ZSH and ATUIN, "Zsh and Atuin required")
class AtuinSavedRowsTests(ShellFixture, unittest.TestCase):
    """Commands don't wait for Atuin, and are saved as its own hooks save them."""

    def setUp(self):
        super().setUp()
        slow = self.directory / "bin/atuin"
        slow.parent.mkdir()
        # Its search picks the last command, and prints it where the real one does. Perl
        # leaves PWD as it is, while Ubuntu's sh empties it when the folder is gone.
        slow.write_text(f"""#!/usr/bin/perl
my @atuin = ('{ATUIN}', @ARGV);
select(undef, undef, undef, $ENV{{SLOW}} || {DELAY}) if "@ARGV[0, 1]" eq "history start";
exit 1 if ($ARGV[4] // "") eq "print fail";
if ($ARGV[0] eq "search") {{ @atuin = ('{ATUIN}', qw(search --limit 1 --cmd-only)); open STDOUT, ">&", STDERR }}
exec @atuin;
""")
        slow.chmod(0o755)
        (self.directory / "work").mkdir()
        self.environment.update(ZDOTDIR=str(self.directory), TERM="dumb",
                                PATH=f"{slow.parent}:{os.environ['PATH']}")

    def type(self, *commands, setup="", ends=True):
        """Type commands, of which the last ends the shell if it ends, into a new shell.

        Then close the terminal. Returns the saved rows, the exit codes that the
        prompts showed, and how long each GO took to appear, with the next prompt.
        """
        functions = shlex.quote(str(ROOT / "dotfiles/functions"))
        (self.directory / ".zshrc").write_text(
            f"source {functions}/cached_init.zsh; source {functions}/atuin.zsh\n"
            f"PS1='<%?> ' PS2=''; setopt interactive_comments\n{setup}\n_setup_atuin_init\n")
        data = tempfile.mkdtemp(dir=self.directory)
        # Atuin fails when two of its processes make the databases at the same time.
        subprocess.run([ATUIN, "history", "last"], check=True, capture_output=True,
                       env={**self.environment, "ATUIN_CONFIG_DIR": str(ROOT / "dotfiles/atuin"),
                            "ATUIN_DATA_DIR": f"{data}/atuin/scopes/personal"})
        shown, seen, waits = b"", 0, []

        def wait_for(pattern):
            nonlocal shown, seen
            while not (found := re.compile(pattern).search(shown, seen)):
                # On Linux, Zsh loses its prompt when a process ends just as it is
                # written. Enter shows it again, with the same exit code.
                if lost := re.compile(rb"\r \r\r\x1b\[\?2004h").search(shown, seen):
                    seen = lost.end()
                    os.write(primary, b"\r")
                self.assertTrue(select.select([primary], [], [], 15)[0], shown)
                try:
                    new = os.read(primary, 65536)
                except OSError:  # Linux reports a closed terminal this way.
                    new = b""
                if not new:
                    return
                shown += new
            seen = found.end()

        primary, secondary = os.openpty()
        with subprocess.Popen([ZSH, "-di"], stdin=secondary, stdout=secondary, stderr=secondary,
                              env={**self.environment, "XDG_DATA_HOME": data},
                              cwd=self.directory / "work", start_new_session=True,
                              preexec_fn=take_terminal):
            os.close(secondary)
            try:
                wait_for(rb"<0> ")
                for command in commands:
                    sent = time.monotonic()
                    os.write(primary, command + b"\r")
                    if b"G''O" in command:
                        wait_for(rb"GO\r?\n")
                    if command == INTERRUPTED:
                        os.write(primary, b"\x03")
                    wait_for(rb"<\d+> ")
                    if b"G''O" in command:
                        waits.append(time.monotonic() - sent)
                        time.sleep(DELAY)  # The next command would wait for this one.
            finally:
                os.close(primary)

        # Atuin saves the last command and finishes the others after the shell has ended.
        expected = sum(command not in NOT_SAVED for command in commands)
        for _ in range(100):
            with closing(sqlite3.connect(f"{data}/atuin/scopes/personal/history.db")) as database:
                database.row_factory = sqlite3.Row
                rows = [dict(row) for row in database.execute("SELECT * FROM history ORDER BY timestamp")]
            if len(rows) == expected and all(row["duration"] >= 0 for row in rows[:-1 if ends else None]):
                break
            time.sleep(0.05)
        return rows, re.findall(rb"<(\d+)> ", shown), waits

    def test_rows_match_the_ones_from_atuins_own_hooks(self):
        rows, codes, waits = self.type(*TYPED, b"exit 3")
        own_rows, own_codes, own_waits = self.type(*TYPED, b"exit 3",
                                                   setup="_setup_atuin_save_meanwhile() { }")
        self.assertGreaterEqual(min(own_waits), DELAY)
        self.assertLess(min(waits), DELAY)
        self.assertEqual(codes, own_codes)
        for saved in (rows, own_rows):
            self.assertEqual(len({row.pop("session") for row in saved}), 1)
            self.assertEqual(len({row.pop("id") for row in saved}), len(saved))
            durations = [(row["command"], row.pop("duration") / 1e9) for row in saved]
            self.assertGreaterEqual(dict(durations)["sleep 0.2"], 0.2)
            # The time Atuin took is not part of the command's.
            self.assertLess(min(seconds for command, seconds in durations if command == "print G''O"), DELAY)
            for row in saved:
                del row["timestamp"]
        self.assertEqual(rows, own_rows)
        self.assertEqual(rows[-1]["command"], "exit 3")

    def test_command_that_ends_the_shell_is_saved(self):
        # Without its safeguard, the row is lost in about a third of the shells.
        for last in ("exit", "exec true") * 4:
            rows, _, _ = self.type(b"true", last.encode())
            self.assertEqual([(row["command"], row["exit"]) for row in rows], [("true", 0), (last, -1)])

    def test_command_is_saved_when_the_terminal_closes_at_the_next_prompt(self):
        for _ in range(4):
            rows, _, _ = self.type(b"true", b"(exit 42)", ends=False)
            self.assertEqual([(row["command"], row["exit"]) for row in rows], [("true", 0), ("(exit 42)", 42)])

    def test_search_finds_the_command_before_it(self):
        # Without waiting, the search would be done long before the command is saved.
        rows, _, _ = self.type(b"print one", b"print two", b"\x12 G''O", b"exit", setup="export SLOW=0.6")
        self.assertEqual([row["command"] for row in rows], ["print one", "print two", "print two G''O", "exit"])

    def test_commands_run_when_atuin_fails_or_is_gone(self):
        rows, codes, _ = self.type(b"print kept", b"print fail", b"print after", b"path=()", b"print gone")
        self.assertEqual([(row["command"], row["exit"]) for row in rows],
                         [("print kept", 0), ("print after", 0), ("path=()", -1)])
        self.assertEqual(set(codes), {b"0"})

    def test_atuins_own_hooks_stay_when_they_changed_or_print_marks(self):
        show = "_setup_atuin_init; print -r -- $functions[_atuin_preexec]; print HOOKS:$precmd_functions"
        self.assertIn("HOOKS:_setup_atuin_saved _atuin_precmd\n", self.shell(show))
        for setup in ("__atuin_pty_proxy_owns_tty=1",
                      "functions[_real]=$functions[_setup_cached_init]; _setup_cached_init() { "
                      "_real $@; REPLY=${REPLY/__atuin_preexec_time=/__atuin_started=}; }"):
            with self.subTest(setup=setup):
                output = self.shell(f"{setup}; {show}")
                self.assertIn("id=$(ATUIN_SHELL=zsh atuin history start", output)
                self.assertIn("HOOKS:_atuin_precmd\n", output)

    def test_session_ids_are_new_uuids_of_the_current_time(self):
        before = time.time() - 1
        output = self.shell("atuin() { [[ $1 != uuid ]] || print -u2 Error: uuid; command atuin $@ }; "
                            "_setup_atuin_init; print $ATUIN_SESSION; "
                            "repeat 300 { _setup_atuin_session; print $ATUIN_SESSION }")
        sessions = output.split()
        self.assertEqual(len(set(sessions)), 301)
        for session in sessions:
            self.assertEqual(uuid.UUID(session).hex, session)
            self.assertEqual((uuid.UUID(session).version, uuid.UUID(session).variant), (7, uuid.RFC_4122))
            self.assertTrue(before <= int(session[:12], 16) / 1000 <= time.time() + 1, session)


if __name__ == "__main__":
    sys.path.insert(0, str(ROOT / "tests/lib"))
    import side_by_side
    side_by_side.main()
