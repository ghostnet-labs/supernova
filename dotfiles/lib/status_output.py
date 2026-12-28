"""The look of setup/status_output.sh for the Python tools."""

import argparse
import os
from pathlib import Path
import subprocess
import sys
import textwrap


def styled(code: str, text: str, stream) -> str:
    plain = not stream.isatty() or "NO_COLOR" in os.environ or os.environ.get("TERM") == "dumb"
    return text if plain else f"\033[{code}m{text}\033[0m"


def fail(name: str, text: object, stream=None) -> None:
    stream = stream or sys.stderr
    print(f"{styled('38;5;167', '✗', stream)}  {name}: {text}", file=stream)


def usage_error(name: str, text: object) -> None:
    fail(name, text)
    print(f"   Run '{name} --help' for usage.", file=sys.stderr)
    raise SystemExit(2)


def heading(text: str, stream) -> str:
    """The first row of a table."""
    return styled("2", text, stream)


def help_text(parser: argparse.ArgumentParser) -> str:
    """The parser's help in the layout of AGENTS.md. Its epilog has the Examples and Environment."""
    def wrap(text: str, first: str, rest: str) -> str:
        return textwrap.fill(text, 78, initial_indent=first, subsequent_indent=rest, break_on_hyphens=False)

    description = "\n\n".join(wrap(paragraph, "  ", "  ") for paragraph in parser.description.split("\n\n"))
    parts = [f"Usage:\n  {parser.usage}", f"Description:\n{description}"]
    formatter = argparse.HelpFormatter(parser.prog)
    for title, actions in (("Arguments", parser._positionals), ("Options", parser._optionals)):
        rows = [(formatter._format_action_invocation(action), action.help) for action in actions._group_actions]
        rows = [row for row in rows if row[0] != "-h, --help"]
        rows += [("-h, --help", "Show this help.")] if title == "Options" else []
        column = max((len(name) for name, _ in rows), default=0) + 4
        if rows:
            parts.append(f"{title}:\n" + "\n".join(
                wrap(text, f"  {name}".ljust(column), " " * column) for name, text in rows))
    return "\n\n".join([*parts, parser.epilog])


def show_help(parser: argparse.ArgumentParser, stream=None) -> None:
    stream = stream or sys.stdout
    text = help_text(parser)
    if not stream.isatty():
        print(text, file=stream)
        return
    stream.flush()
    library = Path(__file__).resolve().parents[2] / "setup/status_output.sh"
    subprocess.run(["bash", "-c", 'source "$1" && setup_status_help "$2"', "help", library, text], stdout=stream, check=True)


class Parser(argparse.ArgumentParser):
    def print_help(self, file=None) -> None:
        show_help(self, file)

    def error(self, message: str) -> None:
        usage_error(self.prog, message)
