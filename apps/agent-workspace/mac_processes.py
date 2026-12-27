"""Read running processes on macOS with the system calls behind `ps` and `lsof`, without starting either."""

from __future__ import annotations

import ctypes
import os
import struct
import time
from typing import NamedTuple, Optional

# From <sys/proc_info.h> and <sys/sysctl.h>.
PROC_PIDLISTFDS = 1
PROC_PIDTBSDINFO = 3
PROC_PIDVNODEPATHINFO = 9
PROC_PIDFDVNODEPATHINFO = 2
PROX_FDTYPE_VNODE = 1
CTL_KERN, KERN_PROCARGS2 = 1, 49
PATH_BYTES = 1024
NO_TERMINAL = 0xFFFFFFFF

libc = ctypes.CDLL(None)
libc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
libc.proc_pidfdinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
buffer = ctypes.create_string_buffer(1024 * 1024)  # The most that a process's arguments and environment can take.
others: dict[tuple, float] = {}  # When `named` first saw each process that isn't the one it looks for.


class Process(NamedTuple):
    pid: int
    parent: int
    started: int
    in_terminal: bool
    arguments: list[str]
    environment: dict[str, str]


def pids() -> list[int]:
    count = libc.proc_listallpids(buffer, len(buffer))
    return list(struct.unpack_from(f"{max(0, count)}i", buffer))


def command(pid: int) -> Optional[tuple[list[str], bytes]]:
    """The arguments and the still encoded environment, or None for a process that ended or is another user's."""
    size = ctypes.c_size_t(len(buffer))
    if libc.sysctl((ctypes.c_int * 3)(CTL_KERN, KERN_PROCARGS2, pid), 3, buffer, ctypes.byref(size), None, ctypes.c_size_t(0)):
        return None
    data = ctypes.string_at(buffer, size.value)
    if len(data) < 4:
        return None
    # The number of arguments, the program's path padded with zeros, the arguments, then the environment.
    count = struct.unpack_from("i", data)[0]
    *arguments, environment = data[4:].partition(b"\0")[2].lstrip(b"\0").split(b"\0", count)
    return [os.fsdecode(argument) for argument in arguments], environment


def process(pid: int) -> Optional[Process]:
    found = command(pid)
    if not found or libc.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, buffer, 136) != 136:
        return None
    parent, terminal, started = (struct.unpack_from(kind, buffer, offset)[0] for kind, offset in (("I", 16), ("I", 108), ("Q", 120)))
    environment = dict(os.fsdecode(entry).split("=", 1) for entry in found[1].split(b"\0") if b"=" in entry)
    return Process(pid, parent, started, terminal != NO_TERMINAL, found[0], environment)


def named(name: str) -> list[Process]:
    """This user's processes whose command is `name`, by itself or with a path.

    Reading the arguments of every process takes most of a look, so those of another one are read for its first minute
    only: long enough for Node, which starts under its own name. Running another program changes the name in the key.
    """
    global others
    now, seen, matches = time.monotonic(), {}, []
    for pid in pids():
        if libc.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, buffer, 136) != 136:
            continue
        key = (name, pid, *struct.unpack_from("48x48s24x16s", buffer))  # Its names and when it started.
        since = others.get(key, now)
        if now - since < 60 and (found := command(pid)) and found[0] and os.path.basename(found[0][0]) == name:
            matches.append(pid)
        else:
            seen[key] = since
    others = seen
    return [match for pid in matches if (match := process(pid))]


def working_directory(pid: int) -> str:
    size = libc.proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, buffer, 2 * (152 + PATH_BYTES))
    return os.fsdecode(ctypes.string_at(ctypes.addressof(buffer) + 152)) if size > 0 else ""


def open_files(pid: int) -> list[str]:
    size = libc.proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer, len(buffer))
    descriptors = list(struct.iter_unpack("iI", ctypes.string_at(buffer, max(0, size))))
    files = []
    for descriptor, kind in descriptors:
        if kind == PROX_FDTYPE_VNODE:
            size = libc.proc_pidfdinfo(pid, descriptor, PROC_PIDFDVNODEPATHINFO, buffer, len(buffer))
            if size > 0:
                files.append(os.fsdecode(ctypes.string_at(ctypes.addressof(buffer) + size - PATH_BYTES)))
    return files
