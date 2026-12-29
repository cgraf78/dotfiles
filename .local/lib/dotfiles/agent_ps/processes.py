"""Linux process identities and metadata-only measurements."""

from __future__ import annotations

import os
import re
import stat
from collections import defaultdict
from dataclasses import dataclass, field
from functools import partial
from pathlib import Path

from .sessions import AGENTS, PROFILES, Client, Handles, Probe, identify, name, paired_logs

__all__ = ["AGENTS", "Inventory", "Process", "current", "measure", "name"]

PROC = Path("/proc")
GONE = (FileNotFoundError, ProcessLookupError)


@dataclass(frozen=True)
class Process:
    """Retain identity and relevant session selectors, never prompt or command text."""

    pid: int
    parent: int
    group: int
    tty: int
    start: int
    agent: str = ""
    server: bool = False
    options: dict[str, str] = field(default_factory=dict, repr=False, compare=False)


def _stat(path: Path) -> tuple[bytes, list[bytes]]:
    """A process name may contain spaces, newlines and closing parentheses."""
    name, fields = (path / "stat").read_bytes().rsplit(b")", 1)
    return name.partition(b"(")[2], fields.split()


def current(proc: Process) -> bool:
    """Reject vanished processes, zombies and reused PIDs."""
    try:
        _, fields = _stat(PROC / str(proc.pid))
        return fields[0] != b"Z" and int(fields[19]) == proc.start
    except GONE:
        return False


def _agent(path: Path) -> tuple[str, dict[str, str]]:
    """Recognize entry points, never program names mentioned later in a prompt."""
    with (path / "cmdline").open("rb") as stream:
        data = stream.read(4096)
        if os.path.basename(data.partition(b"\0")[0]) == b"codex":
            data += stream.read(128 * 1024)
    args = [os.fsdecode(word) for word in data.rstrip(b"\0").split(b"\0")]
    try:
        executable = os.readlink(path / "exe")
    except OSError:
        executable = ""
    return identify(args, executable)


class Inventory:
    """One ancestry index shared by all terminal lookups and measurements."""

    def __init__(self) -> None:
        self.by_pid: dict[int, Process] = {}
        self.children: dict[int, list[int]] = defaultdict(list)
        self.errors: list[str] = []
        self.boot = _boot()
        self.partners: dict[int, Path] = {}

    def scan(self) -> None:
        """Never inspect command lines belonging to another account."""
        uid = os.getuid()
        for path in PROC.iterdir():
            if not path.name.isdecimal():
                continue
            try:
                if path.stat().st_uid != uid:
                    continue
                comm, fields = _stat(path)
                if fields[0] == b"Z":
                    continue
                pid = int(path.name)
                agent, options = _agent(path)
                proc = Process(
                    pid,
                    int(fields[1]),
                    int(fields[2]),
                    int(fields[4]),
                    int(fields[19]),
                    agent,
                    comm == b"tmux: server",
                    options,
                )
                self.by_pid[pid] = proc
                self.children[proc.parent].append(pid)
            except GONE:
                continue
            except (ValueError, IndexError, OSError):
                self.errors.append(f"cannot inspect process {path.name}")

    def _paired(self, parent: Process, child: Process) -> bool:
        """Join separate process groups only with an open log in the same directory."""
        if PROFILES[parent.agent].handles != "paired":
            return False
        try:
            logs = paired_logs(_files(PROC / str(child.pid)))
            if len(logs) != 1:
                return False
            folder = next(iter(logs)).parent
            if any(
                p.parent == folder and p.suffix == ".log" for p in _files(PROC / str(parent.pid))
            ):
                self.partners[child.pid] = folder
                return True
        except OSError:
            return False
        return False

    def agents(self) -> list[Process]:
        """Collapse launcher pairs and processes sharing a verified session."""
        roots = []
        for proc in self.by_pid.values():
            if not proc.agent:
                continue
            parent = self.by_pid.get(proc.parent)
            if (
                parent
                and parent.agent == proc.agent
                and (parent.group == proc.group or self._paired(parent, proc))
            ):
                continue
            roots.append(proc)
        return roots

    def tree(self, root: Process) -> list[Process]:
        """Follow every generation once, including background child processes."""
        pending = [root.pid]
        seen = set()
        members = []
        while pending:
            pid = pending.pop()
            if pid not in seen:
                seen.add(pid)
                members.append(self.by_pid[pid])
                pending.extend(self.children.get(pid, ()))
        return members


def _inspect(fd: str, target: Path) -> os.stat_result | None:
    """Check for descriptor reuse around the metadata read."""
    try:
        if Path(os.readlink(fd)) == target:
            info = os.stat(fd)
            if stat.S_ISREG(info.st_mode) and Path(os.readlink(fd)) == target:
                return info
    except GONE:
        pass
    return None


def _files(folder: Path) -> Handles:
    """Defer stat until a reader selects a candidate, avoiding unrelated mounts."""
    found = {}
    with os.scandir(folder / "fd") as entries:
        for entry in entries:
            try:
                target = Path(os.readlink(entry.path))
                if target.is_absolute() and target.suffix in (".jsonl", ".db", ".lock", ".log"):
                    found[target] = partial(_inspect, entry.path, target)
            except GONE:
                continue
    return found


def _boot() -> float | None:
    """Map kernel start ticks to the clock used by UTC registration timestamps."""
    try:
        with (PROC / "stat").open() as stream:
            for line in stream:
                if line.startswith("btime "):
                    return float(line.split()[1])
    except (OSError, ValueError, IndexError):
        pass
    return None


@dataclass
class Metrics:
    """Missing counters and unknown activity stay distinct from zero."""

    memory: int | None = 0
    size: int | None = None
    modified: float | None = None
    label: str = ""
    status: str = ""


def _storage(pid: int, keys: tuple[str, ...]) -> dict[str, str]:
    """Use only the declared storage paths, never inherited session identifiers."""
    result = {}
    if keys:
        for item in (PROC / str(pid) / "environ").read_bytes().split(b"\0"):
            key, _, value = item.partition(b"=")
            if os.fsdecode(key) in keys:
                result[os.fsdecode(key)] = os.fsdecode(value)
    return result


def measure(root: Process, index: Inventory, home: Path) -> Metrics | None:
    """Gather Linux evidence separately from the portable session readers."""
    spec = PROFILES[root.agent]
    result = Metrics()
    files = {}
    owners = []
    missing = False
    for proc in index.tree(root):
        path = PROC / str(proc.pid)
        try:
            fields = dict(
                re.findall(rb"^(VmRSS|VmSwap):\s+(\d+) kB$", (path / "status").read_bytes(), re.M)
            )
            amount = sum(map(int, fields.values())) * 1024 if len(fields) == 2 else None
        except (OSError, ValueError):
            amount = None
        client = proc == root or (
            proc.parent == root.pid
            and proc.agent == root.agent
            and (proc.group == root.group or proc.pid in index.partners)
        )
        try:
            opened = {}
            if spec.handles == "tree" or (client and spec.handles):
                opened = _files(path)
                if spec.handles == "paired":
                    opened = paired_logs(opened)
                    if proc.pid in index.partners:
                        opened = {
                            p: i for p, i in opened.items() if p.parent == index.partners[proc.pid]
                        }
        except OSError:
            opened = None
        if not current(proc):
            continue
        if client:
            owners.append(proc)
        if amount is None:
            result.memory = None
        elif result.memory is not None:
            result.memory += amount
        if opened is None:
            missing = True
        else:
            files.update(opened)
    if not owners or not current(root):
        return None
    errors = []
    if result.memory is None:
        errors.append(f"memory unavailable for PID {root.pid}")
    if missing:
        errors.append(f"open files unavailable for PID {root.pid}")
    elif spec.reader:
        clients = [Client(p.pid, p.start, p.options) for p in owners]
        probe = Probe(
            home,
            clients,
            files,
            index.boot,
            os.sysconf("SC_CLK_TCK"),
        )
        try:
            probe.storage = _storage(root.pid, spec.storage_keys)
            agree = all(_storage(p.pid, spec.storage_keys) == probe.storage for p in owners[1:])
            metadata = spec.reader(probe) if agree else None
            if metadata and not all(current(p) for p in owners):
                raise ValueError("session owner changed")
            if metadata:
                result.size, result.modified = metadata.size, metadata.modified
                result.label, result.status = metadata.label, metadata.status
        except (
            ValueError,
            TypeError,
            OSError,
            KeyError,
            RecursionError,
            AttributeError,
            OverflowError,
        ):
            errors.append(f"{root.agent} session or transcript unavailable for PID {root.pid}")
    if not current(root):
        return None
    index.errors.extend(errors)
    return result
