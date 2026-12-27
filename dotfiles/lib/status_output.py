"""The look of setup/status_output.sh for the Python tools."""

import argparse
import os
import sys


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


class Parser(argparse.ArgumentParser):
    def error(self, message: str) -> None:
        usage_error(self.prog, message)
