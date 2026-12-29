"""Linux process identities, agent discovery and metadata-only measurements."""

from __future__ import annotations

import json
import os
import re
import stat
from collections import defaultdict
from dataclasses import dataclass
from pathlib import Path

PROC = Path("/proc")
PROGRAMS = {
    "claude": "Claude",
    "codex": "Codex",
    "pi": "Pi",
    "gemini": "Gemini",
    "opencode": "OpenCode",
    "aider": "Aider",
    "copilot": "Copilot",
    "grok": "Grok",
    "muse": "Muse",
    "cursor-agent": "Cursor",
}
GONE = (FileNotFoundError, ProcessLookupError)


@dataclass(frozen=True)
class Process:
    """Only retain identity and classification, never arguments."""

    pid: int
    parent: int
    group: int
    tty: int
    start: int
    agent: str = ""
    server: bool = False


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


def _agent(path: Path) -> str:
    """Recognize native clients and common script launchers, excluding utility modes."""
    with (path / "cmdline").open("rb") as stream:
        data = stream.read(4096)
        if os.path.basename(data.partition(b"\0")[0]) == b"codex":
            # A long sequence of configuration overrides can precede the mode.
            data += stream.read(128 * 1024)
    words = data.split(b"\0")
    command = os.fsdecode(os.path.basename(words.pop(0)))
    if words and (command in ("bun", "node", "nodejs") or command.startswith("python")):
        script = Path(os.fsdecode(words.pop(0)))
        command = script.stem if script.suffix in (".js", ".mjs", ".py") else script.name
        if command == "cli" and "pi-coding-agent" in script.parts:
            command = "pi"
    first = 0
    while first < len(words) and words[first] in (b"-c", b"--config"):
        first += 2
    if first < len(words) and words[first] in (
        b"--version",
        b"--help",
        b"-h",
        b"app-server",
        b"mcp-server",
    ):
        return ""
    return PROGRAMS.get(command, "")


class Inventory:
    """One ancestry index shared by all terminal lookups and measurements."""

    def __init__(self) -> None:
        self.by_pid: dict[int, Process] = {}
        self.children: dict[int, list[int]] = defaultdict(list)
        self.errors: list[str] = []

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
                proc = Process(
                    pid,
                    int(fields[1]),
                    int(fields[2]),
                    int(fields[4]),
                    int(fields[19]),
                    _agent(path),
                    comm == b"tmux: server",
                )
                self.by_pid[pid] = proc
                self.children[proc.parent].append(pid)
            except GONE:
                continue
            except (ValueError, IndexError, OSError):
                self.errors.append(f"cannot inspect process {path.name}")

    def agents(self) -> list[Process]:
        """Collapse direct launcher pairs in the same foreground group."""
        roots = []
        for proc in self.by_pid.values():
            if not proc.agent:
                continue
            parent = self.by_pid.get(proc.parent)
            if parent and parent.agent == proc.agent and parent.group == proc.group:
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


def name(value: object) -> str:
    """Normalize optional labels for a single terminal line."""
    if not isinstance(value, str):
        return ""
    return " ".join("".join(c if c.isprintable() else " " for c in value).split())[:60].rstrip()


def _claude(home: Path, root: Process, tree: list[Process]) -> tuple[str, str, int, float]:
    """Only use a session whose start ticks still identify the running client."""
    config = Path(os.environ.get("CLAUDE_CONFIG_DIR") or home / ".claude")
    folder = config / "sessions"
    owner = root
    record = folder / f"{root.pid}.json"
    try:
        record.lstat()
    except FileNotFoundError:
        children = [
            p
            for p in tree
            if p.parent == root.pid and p.agent == "Claude" and p.group == root.group
        ]
        if len(children) != 1:
            raise ValueError("missing session") from None
        owner = children[0]
        record = folder / f"{owner.pid}.json"
    if not stat.S_ISREG(record.lstat().st_mode):
        raise ValueError("invalid session")
    data = json.loads(record.read_bytes())
    if (
        not isinstance(data, dict)
        or data.get("pid", owner.pid) != owner.pid
        or str(data.get("procStart")) != str(owner.start)
    ):
        raise ValueError("session identity changed")
    sid = data.get("sessionId")
    if not isinstance(sid, str) or not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", sid):
        raise ValueError("invalid session identifier")
    files = []
    with os.scandir(config / "projects") as projects:
        for project in projects:
            if not project.is_dir(follow_symlinks=False):
                continue
            base = Path(project.path)
            try:
                info = (base / (sid + ".jsonl")).lstat()
            except FileNotFoundError:
                continue
            if stat.S_ISREG(info.st_mode):
                files.append((base / sid, info))
    if len(files) != 1:
        raise ValueError("missing or ambiguous transcript")
    subagents, info = files[0]
    latest = info.st_mtime
    try:
        mode = subagents.lstat().st_mode
    except FileNotFoundError:
        mode = 0
    if stat.S_ISDIR(mode):
        latest = max(latest, _latest(subagents))
    if not current(owner):
        raise ValueError("session owner changed")
    return name(data.get("name")), name(data.get("status")).lower(), info.st_size, latest


def _latest(folder: Path) -> float:
    """Include nested activity without following links or reading transcripts."""
    latest = 0.0
    with os.scandir(folder) as entries:
        for entry in entries:
            if entry.is_dir(follow_symlinks=False):
                latest = max(latest, _latest(Path(entry.path)))
            elif entry.name.endswith(".jsonl") and entry.is_file(follow_symlinks=False):
                latest = max(latest, entry.stat(follow_symlinks=False).st_mtime)
    return latest


def _rollouts(folder: Path, sessions: Path) -> list[os.stat_result]:
    """Stat open files through their descriptors, skipping descriptors closed mid-scan."""
    found = []
    with os.scandir(folder / "fd") as entries:
        for entry in entries:
            try:
                target = Path(os.readlink(entry.path))
                if target.is_relative_to(sessions) and target.match("rollout-*.jsonl"):
                    info = os.stat(entry.path)
                    if stat.S_ISREG(info.st_mode) and Path(os.readlink(entry.path)) == target:
                        found.append(info)
            except GONE:
                continue
    return found


@dataclass
class Metrics:
    """Missing counters and unknown activity stay distinct from zero."""

    memory: int | None = 0
    size: int | None = None
    modified: float | None = None
    label: str = ""
    status: str = ""


def measure(root: Process, index: Inventory, home: Path) -> Metrics | None:
    """Keep partial measurements and report any unavailable expected data."""
    result = Metrics()
    tree = index.tree(root)
    store = Path(os.environ.get("CODEX_HOME") or home / ".codex")
    sessions = Path(os.path.realpath(store / "sessions")) if root.agent == "Codex" else None
    rollouts = []
    missing = False
    for proc in tree:
        path = PROC / str(proc.pid)
        try:
            fields = dict(
                re.findall(rb"^(VmRSS|VmSwap):\s+(\d+) kB$", (path / "status").read_bytes(), re.M)
            )
            amount = sum(map(int, fields.values())) * 1024 if len(fields) == 2 else None
        except (OSError, ValueError):
            amount = None
        try:
            opened = _rollouts(path, sessions) if sessions is not None else []
        except OSError:
            opened = None
        if not current(proc):
            continue
        if amount is None:
            result.memory = None
        elif result.memory is not None:
            result.memory += amount
        if opened is None:
            missing = True
        else:
            rollouts.extend(opened)
    if not current(root):
        return None
    if root.agent == "Claude":
        try:
            result.label, result.status, result.size, result.modified = _claude(home, root, tree)
        except (ValueError, OSError, RecursionError):
            if not current(root):
                return None
            index.errors.append(f"Claude session or transcript unavailable for PID {root.pid}")
    if root.agent == "Codex" and rollouts and not missing:
        result.size = max(f.st_size for f in rollouts)
        result.modified = max(f.st_mtime for f in rollouts)
    if not current(root):
        return None
    if root.agent == "Codex" and result.size is None:
        index.errors.append(f"Codex rollout unavailable for PID {root.pid}")
    if result.memory is None:
        index.errors.append(f"memory unavailable for PID {root.pid}")
    return result
