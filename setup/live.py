#!/usr/bin/python3
"""What a Mac does right now, and sending it to a page of its owner. setup/live.sh starts this.

live.py show          Print one reading for people.
live.py once URL      Send one reading, and say why when the page doesn't take it.
live.py run URL FILE  Send readings for good, and keep how that goes in FILE.

Each reading is a POST of JSON to URL/api/reading. The page answers {"watched": true} while somebody looks, and
gets the next one a second later. Otherwise it may keep the question open for up to a minute, so one connection
does nothing until somebody looks. The names of programs only go along while somebody does.
"""
import ctypes
import http.client
import json
import os
import re
import shutil
import socket
import subprocess
import sys
import time
from pathlib import Path
from urllib.parse import urlsplit

LIB = ctypes.CDLL(None)
GB = 1 << 30
NAMES = {"com.apple.Virtualization.VirtualMachine": "Virtual machines", "WindowServer": "The screen", "mds": "Spotlight", "mds_stores": "Spotlight", "mdworker_shared": "Spotlight", "sysmond": "Activity Monitor", "claude": "Claude Code"}


def run(*command):
    return subprocess.run(command, capture_output=True, text=True, timeout=20, stdin=subprocess.DEVNULL).stdout


def ticks():
    """Time that each core spent since the start, as (busy, all)."""
    LIB.mach_host_self.restype = ctypes.c_uint32
    n, info, size = ctypes.c_uint32(), ctypes.POINTER(ctypes.c_uint32)(), ctypes.c_uint32()
    if LIB.host_processor_info(LIB.mach_host_self(), 2, ctypes.byref(n), ctypes.byref(info), ctypes.byref(size)):
        return []
    cores = [info[i * 4:i * 4 + 4] for i in range(n.value)]  # user, system, idle, nice
    LIB.vm_deallocate(ctypes.c_uint32.in_dll(LIB, "mach_task_self_"), ctypes.cast(info, ctypes.c_void_p), ctypes.c_size_t(size.value * 4))
    return [(user + system + nice, user + system + idle + nice) for user, system, idle, nice in cores]


def shares(before, now):
    """How busy each core was between two looks, from 0 to 1. The counters start over at 2 to the power of 32."""
    spent = [((b1 - b0) % 2 ** 32, (a1 - a0) % 2 ** 32) for (b0, a0), (b1, a1) in zip(before, now)]
    return [round(min(1, busy / every), 3) if every else 0 for busy, every in spent]


def traffic(text, port):
    """Bytes that came in and went out through a network port, from `netstat -ibn`."""
    for line in text.splitlines():
        part = line.split()
        if len(part) >= 10 and part[0] == port and part[2].startswith("<Link"):
            return int(part[-5]), int(part[-2])
    return None


def memory(text):
    """Bytes in use, counted as Activity Monitor does, from `vm_stat`."""
    pages = {name: int(count) for name, count in re.findall(r"^\"?([^:\"]+)\"?:\s+(\d+)\.", text, re.M)}
    used = pages["Anonymous pages"] - pages["Pages purgeable"] + pages["Pages wired down"] + pages["Pages occupied by compressor"]
    return used * int(re.search(r"page size of (\d+)", text)[1])


def battery(text):
    """Percent, whether it is plugged in, and the minutes left, from `pmset -g batt`. None without a battery."""
    found = re.search(r"(\d+)%; ([^;]+);(?: (\d+):(\d\d) remaining)?", text)
    if not found:
        return None
    left = int(found[3]) * 60 + int(found[4]) if found[3] else None
    return {"percent": int(found[1]), "plugged": "AC Power" in text, "charging": found[2] in ("charging", "finishing charge"), "left": left or None}


def busiest(text, cores):
    """What uses the processor most, in percent of the whole computer. Helpers count for their app, services for macOS."""
    sums = {}
    for line in text.splitlines():
        share, _, path = line.strip().partition(" ")
        path = path.strip()
        name, app = path.rsplit("/", 1)[-1], re.search(r"([^/]+)\.app/", path)
        system = path.startswith(("/System/", "/usr/", "/sbin/", "/Library/Apple/")) or name == "kernel_task"
        name = NAMES.get(name) or (app[1] if app else "macOS itself" if system else name)
        sums[name] = sums.get(name, 0) + float(share.replace(",", "."))
    top = sorted(((round(share / cores), name) for name, share in sums.items()), reverse=True)[:4]
    return [[name, share] for share, name in top if share >= 1]


class Computer:
    """Measures since the last look. What changes slowly is only read every third time while somebody watches."""

    def __init__(self):
        def value(name):
            return run("sysctl", "-n", name).strip()

        self.same = {"macos": run("sw_vers", "-productVersion").strip(), "model": value("hw.model"), "chip": value("machdep.cpu.brand_string"), "efficiency": int(value("hw.perflevel1.physicalcpu") or 0),
                     "memTotal": round(int(value("hw.memsize")) / GB), "boot": int(re.search(r"sec = (\d+)", value("kern.boottime"))[1])}
        self.ticks, self.at, self.port, self.sent, self.slow, self.looks, self.watched = ticks(), time.time(), None, None, {}, 0, False
        self.network()

    def network(self):
        """The bytes that went in and out each second, or None when the way to the internet changed."""
        port = re.search(r"interface: (\S+)", run("route", "-n", "get", "default")) if self.looks % 3 == 0 else None
        before, was, at = (self.port, self.sent), self.at, time.time()
        self.port = port[1] if port else self.port
        self.sent, self.at = traffic(run("netstat", "-ibn"), self.port), at
        if not before[1] or not self.sent or before[0] != self.port:
            return None
        return [max(0, round((now - old) / max(.001, at - was))) for old, now in zip(before[1], self.sent)]

    def look(self, watched):
        if not (watched and self.watched):
            self.looks = 0
        self.watched = watched
        now = ticks()
        cores, self.ticks = shares(self.ticks, now), now
        if self.looks % 3 == 0:
            disk, graphics = shutil.disk_usage("/System/Volumes/Data"), re.search(r'"Device Utilization %"=(\d+)', run("ioreg", "-rc", "IOAccelerator", "-d1", "-w0"))
            self.slow = {"gpu": int(graphics[1]) if graphics else None, "mem": round(memory(run("vm_stat")) / GB, 1), "battery": battery(run("pmset", "-g", "batt")), "diskFree": round(disk.free / GB), "diskTotal": round(disk.total / GB),
                         "busy": busiest(run("ps", "-Aeo", "pcpu=,comm="), os.cpu_count()) if watched else []}
        flow = self.network()
        self.looks += 1
        return {**self.same, **self.slow, "cpu": round(sum(cores) / max(1, len(cores)) * 100), "cores": cores, "net": flow}


class Page:
    """Where the readings go. One connection stays open, so that a reading each second costs little."""

    def __init__(self, url):
        parts = urlsplit(url)
        self.line = (http.client.HTTPSConnection if parts.scheme == "https" else http.client.HTTPConnection)(parts.hostname, parts.port, timeout=75)

    def send(self, reading, wait):
        """Whether somebody looks at the page."""
        try:
            if not self.line.sock:
                self.line.connect()
                # After sleep the other side has given up. Asking whether it is there finds that out in seconds.
                self.line.sock.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
                # 0x10 is the Mac's TCP_KEEPALIVE, which its Python doesn't name.
                self.line.sock.setsockopt(socket.IPPROTO_TCP, getattr(socket, "TCP_KEEPIDLE", 0x10), 15)
            self.line.request("POST", "/api/reading", json.dumps({**reading, "wait": wait}), {"Content-Type": "application/json"})
            answer = self.line.getresponse()
            said = answer.read(4096)
        except BaseException:
            self.line.close()
            raise
        try:
            told = json.loads(said)
        except ValueError:
            told = {}
        if answer.status != 200 or not isinstance(told, dict) or "watched" not in told:
            self.line.close()
            raise ValueError(told.get("error") if isinstance(told, dict) and told.get("error") else f"The page doesn't take readings (it answered {answer.status})")
        return told["watched"] is True


def reason(error):
    if isinstance(error, ValueError):
        return str(error)
    return "It can't be reached" + (f" ({error})" if str(error) else "")


PROBLEMS = (OSError, http.client.HTTPException, ValueError)


def keep_sending(url, file):
    """Until this file changes: launchd then starts the new one."""
    computer, page, watched, pause, noted = Computer(), Page(url), False, 5, ("", 0)

    def changed():
        return os.stat(__file__).st_mtime_ns

    mine = changed()

    def note(word, text):
        nonlocal noted
        if noted[0] != word or time.time() - noted[1] > 60:
            noted = word, time.time()
            Path(file).write_text(f"{word}\t{int(noted[1])}\t{text}\n")

    while changed() == mine:
        began = time.monotonic()
        try:
            watched = page.send(computer.look(watched), True)
        except PROBLEMS as error:
            note("failed", reason(error))
            watched = False
            time.sleep(pause)
            pause = min(60, pause * 2)
            continue
        note("ok", "")
        pause = 5
        # A page that doesn't keep the question open still gets only a few readings a minute.
        time.sleep(max(0, (1 if watched else 20) - (time.monotonic() - began)))


def show():
    computer = Computer()
    time.sleep(1)
    now = computer.look(True)
    power = now["battery"]
    print(f"Processor {now['cpu']}%" + ("" if now["gpu"] is None else f", graphics {now['gpu']}%") + f", memory {now['mem']} of {now['memTotal']} GB")
    print(f"Disk {now['diskFree']} of {now['diskTotal']} GB free" + (f", battery {power['percent']}%" if power else "") + (f", network {now['net'][0] // 1000} KB/s in and {now['net'][1] // 1000} KB/s out" if now["net"] else ""))
    print(f"macOS {now['macos']}, {now['chip']}, {now['model']}, and when it started")
    print("Only while you look: " + (", ".join(f"{name} {share}%" for name, share in now["busy"]) or "the programs that keep it busy"))


def main(action, *rest):
    if action == "show":
        show()
    elif action == "once":
        try:
            Page(rest[0]).send(Computer().look(False), False)
        except PROBLEMS as error:
            sys.exit(reason(error))
    elif action == "run":
        keep_sending(*rest)


if __name__ == "__main__":
    main(*sys.argv[1:])
