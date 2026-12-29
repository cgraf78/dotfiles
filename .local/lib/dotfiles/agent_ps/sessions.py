"""Portable agent identification and transcript metadata readers."""

from __future__ import annotations

import json
import os
import re
import sqlite3
import stat
import time
from collections.abc import Callable
from dataclasses import dataclass, field
from datetime import datetime
from pathlib import Path
from urllib.parse import quote

Handles = dict[Path, Callable[[], "os.stat_result | None"]]


@dataclass(frozen=True)
class Client:
    """A process identity and only the launch options relevant to persistence."""

    pid: int
    start: int
    options: dict[str, str] = field(repr=False)


@dataclass
class Probe:
    """Evidence supplied by the platform for a single running agent."""

    home: Path
    clients: list[Client]
    files: Handles
    boot: float | None = None
    ticks_per_second: int = 1
    storage: dict[str, str] = field(default_factory=dict, repr=False)
    darwin: bool = False


@dataclass
class Transcript:
    """Only sizes, timestamps and optional native labels leave a reader."""

    size: int
    modified: float
    label: str = ""
    status: str = ""


@dataclass(frozen=True)
class Agent:
    """One public program family and its optional measurement strategy."""

    label: str
    programs: tuple[str, ...]
    reader: Callable[[Probe], Transcript | None] | None = None
    packages: tuple[str, ...] = ()
    handles: str = ""
    storage_keys: tuple[str, ...] = ()


def name(value: object) -> str:
    """Normalize optional labels for a single terminal line."""
    if not isinstance(value, str):
        return ""
    return " ".join("".join(c if c.isprintable() else " " for c in value).split())[:60].rstrip()


def _started(probe: Probe, client: Client, recorded: object) -> bool:
    """Compare Claude's record of a process start in the platform's own form.

    Linux records start ticks. macOS records UTC as C ctime text, such as
    "Fri Jan  2 03:04:05 1970". Formatting the live start in that form avoids
    parsing, and neither gmtime nor asctime depends on the time zone or locale.

    The text has whole seconds only. That is enough because the record's file
    is named after the PID. A stale one could match only if the PID were freed
    and given to another Claude within the same second. measure() then checks
    the start again in microseconds and rejects a client replaced meanwhile.
    """
    if not probe.darwin:
        return str(recorded) == str(client.start)
    text = time.asctime(time.gmtime(client.start // probe.ticks_per_second))
    # ctime pads a single-digit day with a space. Accept it unpadded too.
    return recorded in (text, text.replace("  ", " "))


def _claude(probe: Probe) -> Transcript | None:
    """Only use a session whose recorded start still identifies the running client."""
    root = probe.clients[0]
    config = Path(os.environ.get("CLAUDE_CONFIG_DIR") or probe.home / ".claude")
    folder = config / "sessions"
    owner = root
    record = folder / f"{root.pid}.json"
    try:
        record.lstat()
    except FileNotFoundError:
        children = probe.clients[1:]
        if len(children) != 1:
            raise ValueError("missing session") from None
        owner = children[0]
        record = folder / f"{owner.pid}.json"
    if not stat.S_ISREG(record.lstat().st_mode):
        raise ValueError("invalid session")
    data = json.loads(record.read_bytes())
    if not isinstance(data, dict) or data.get("pid", owner.pid) != owner.pid:
        raise ValueError("session identity changed")
    if not _started(probe, owner, data.get("procStart")):
        if probe.darwin:
            # The form is undocumented and may change. Unknown is not a failure.
            return None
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
    return Transcript(
        info.st_size, latest, name(data.get("name")), name(data.get("status")).lower()
    )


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


def _codex(probe: Probe) -> Transcript:
    """Rollouts can span several open files with independent size and activity."""
    store = Path(os.environ.get("CODEX_HOME") or probe.home / ".codex")
    sessions = Path(os.path.realpath(store / "sessions"))
    files = [
        info
        for path, inspect in probe.files.items()
        if path.is_relative_to(sessions) and path.match("rollout-*.jsonl") and (info := inspect())
    ]
    if not files:
        raise ValueError("Codex rollout unavailable")
    return Transcript(max(f.st_size for f in files), max(f.st_mtime for f in files))


def _unique(files: Handles) -> Transcript | None:
    if len(files) != 1:
        return None
    info = next(iter(files.values()))()
    if info is None:
        return None
    return Transcript(info.st_size, info.st_mtime)


def _options(probe: Probe) -> dict[str, str] | None:
    """A launcher and its child may repeat a selector but must not disagree."""
    options = probe.clients[0].options
    if "unbound" in options or any(child.options != options for child in probe.clients[1:]):
        return None
    return options


def _pi(probe: Probe) -> Transcript | None:
    """Interactive sessions can switch. Only a one-shot invocation pins a launch flag."""
    options = _options(probe)
    if options is None:
        return None
    base = Path(
        options.get("--agent-dir")
        or probe.storage.get("PI_CODING_AGENT_DIR")
        or probe.home / ".pi/agent"
    )
    folder = Path(
        options.get("--session-dir")
        or probe.storage.get("PI_CODING_AGENT_SESSION_DIR")
        or base / "sessions"
    )
    if not folder.is_absolute():
        return None
    files = {
        p: i for p, i in probe.files.items() if p.is_relative_to(folder) and p.suffix == ".jsonl"
    }
    if "--print" not in options:
        return _unique(files)
    selector = options.get("--session") or options.get("--session-id")
    if not selector:
        return _unique(files)
    path = Path(selector)
    if not path.is_absolute():
        if not re.fullmatch(r"[A-Za-z0-9_-]+", selector):
            return None
        # Use the complete ID, never a prefix or the newest sibling.
        pattern = f"*Z_{selector}.jsonl"
        matches = [p for mask in (pattern, "*/" + pattern) for p in folder.glob(mask)]
        if len(matches) != 1:
            return None
        path = matches[0]
    if path.suffix != ".jsonl" or (files and set(files) != {path}):
        return None
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if stat.S_ISREG(info.st_mode):
        return Transcript(info.st_size, info.st_mtime)
    return None


def paired_logs(files: Handles) -> Handles:
    """Require the same process to hold the log and a lock in its directory."""
    locked = {p.parent for p in files if p.suffix == ".lock"}
    return {p: i for p, i in files.items() if p.suffix == ".jsonl" and p.parent in locked}


def _muse(probe: Probe) -> Transcript | None:
    """Accept a single verified log without assuming a particular storage layout."""
    return _unique(probe.files)


def _grok(probe: Probe) -> Transcript | None:
    """The active list can survive crashes. Discard registrations older than the PID."""
    home = Path(probe.storage.get("GROK_HOME") or probe.home / ".grok")
    if not home.is_absolute():
        return None
    registry = home / "active_sessions.json"
    if probe.boot is None or not registry.is_file():
        return None
    entries = json.loads(registry.read_bytes())
    if not isinstance(entries, list):
        return None
    starts = {p.pid: probe.boot + p.start / probe.ticks_per_second for p in probe.clients}
    matches = []
    for entry in entries:
        if not isinstance(entry, dict) or entry.get("pid") not in starts:
            continue
        # Normalize fractional precision for Python 3.9.
        opened = re.sub(r"\.(\d+)", lambda m: "." + m[1][:6].ljust(6, "0"), entry["opened_at"])
        stamp = datetime.fromisoformat(opened.replace("Z", "+00:00"))
        if not stamp.tzinfo or not starts[entry["pid"]] <= stamp.timestamp() <= time.time():
            continue
        matches.append(entry)
    if len(matches) != 1:
        return None
    item = matches[0]
    folder = quote(item["cwd"], safe="")
    sid = item["session_id"]
    if (
        not folder.startswith("%2F")
        or len(folder) > 255
        or not re.fullmatch(r"[a-zA-Z0-9_-]+", sid)
    ):
        return None
    path = home / "sessions" / folder / sid / "updates.jsonl"
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if stat.S_ISREG(info.st_mode):
        return Transcript(info.st_size, info.st_mtime)
    return None


def _stable(path: Path) -> tuple[int, ...] | None:
    """Immutable SQLite reads must not omit updates in a journal or a WAL."""
    for suffix in ("-wal", "-journal"):
        try:
            if path.with_name(path.name + suffix).lstat().st_size:
                return None
        except FileNotFoundError:
            pass
    info = path.lstat()
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns


def _opencode(probe: Probe) -> Transcript | None:
    """Use only numeric aggregates from a pinned run in a stable database."""
    options = _options(probe)
    if options is None:
        return None
    sid = options.get("--session", "")
    if "run" not in options or not re.fullmatch("ses_[a-zA-Z0-9_-]+", sid):
        return None
    databases = [p for p in probe.files if p.name == "opencode.db"]
    if len(databases) != 1:
        return None
    db = databases[0]
    before = _stable(db)
    held = probe.files[db]()
    if not before or held is None or not os.path.samestat(db.lstat(), held):
        return None
    try:
        conn = sqlite3.connect(db.as_uri() + "?mode=ro&immutable=1", uri=True, timeout=0)
        try:
            deadline = time.monotonic() + 0.25
            conn.set_progress_handler(lambda: int(time.monotonic() > deadline), 1000)
            conn.execute("PRAGMA trusted_schema=OFF")
            tables = {
                r[0] for r in conn.execute("SELECT name FROM sqlite_master WHERE type='table'")
            }
            totals = []
            for pair in (("message", "part"), ("session_message", "session_part")):
                if not set(pair) <= tables:
                    continue
                size = latest = 0
                for table in pair:
                    count, stamp = conn.execute(
                        f"SELECT sum(length(CAST(data AS BLOB))), max(time_updated) FROM {table} "
                        "WHERE session_id=?",
                        (sid,),
                    ).fetchone()
                    size += count or 0
                    latest = max(latest, stamp or 0)
                if latest:
                    totals.append(Transcript(size, latest / 1000))
        finally:
            conn.close()
    except sqlite3.Error:
        return None
    if len(totals) != 1 or _stable(db) != before:
        return None
    return totals[0]


AGENTS = (
    Agent("Claude", ("claude",), _claude, ("claude-code",)),
    Agent("Codex", ("codex",), _codex, handles="tree"),
    Agent("Grok", ("grok", "xai-grok-pager"), _grok, storage_keys=("GROK_HOME",)),
    Agent("Muse", ("muse",), _muse, handles="paired"),
    Agent("OpenCode", ("opencode",), _opencode, ("opencode-ai",), "client"),
    Agent(
        "Pi",
        ("pi",),
        _pi,
        ("pi-coding-agent",),
        "client",
        storage_keys=("PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"),
    ),
    Agent("Gemini", ("gemini",)),
    Agent("Aider", ("aider",)),
    Agent("Copilot", ("copilot",)),
    Agent("Cursor", ("cursor-agent",)),
)

PROGRAMS = {program: spec for spec in AGENTS for program in spec.programs}
PROFILES = {spec.label: spec for spec in AGENTS}


def _selectors(args: list[str]) -> dict[str, str]:
    """Keep only explicit, unambiguous session options before any prompt or --."""
    # A fork flag can follow an option we do not parse. Never bind its source.
    if any(
        word.partition("=")[0] in ("--fork", "--no-session", "--continue", "--resume", "--attach")
        for word in args
    ):
        return {"unbound": "yes"}
    result = {}
    words = iter(args)
    for word in words:
        option, _, value = word.partition("=")
        if option in ("--session", "--session-id", "-s", "--session-dir", "--agent-dir", "--mode"):
            key = "--session" if option == "-s" else option
            if key in result:
                return {"unbound": "yes"}
            result[key] = value or next(words, "")
        elif option in ("--no-session", "--fork", "--continue", "-c", "--resume", "-r", "--attach"):
            return {"unbound": "yes"}
        elif option in ("-p", "--print"):
            result["--print"] = "yes"
        elif word == "run" and not result:
            result["run"] = "yes"
        else:
            break
    if result.get("--mode") == "json":
        result["--print"] = "yes"
    if "--session-id" in result and "--session" in result:
        return {"unbound": "yes"}
    return result


def identify(argv: list[str], executable: str) -> tuple[str, dict[str, str]]:
    """Identify an entry point from launcher arguments or a resolved executable."""
    if not argv:
        return "", {}
    command, *args = argv
    command = Path(command).name
    script = None
    if command in ("node", "nodejs", "bun", "bash", "sh", "zsh") or command.startswith("python"):
        if command == "bun" and args[:1] == ["run"]:
            args.pop(0)
        if not args or args[0].startswith("-"):
            return "", {}
        script = Path(args.pop(0))
        command = (
            script.stem
            if script.suffix in (".js", ".mjs", ".cjs", ".ts", ".py", ".sh")
            else script.name
        )
    spec = PROGRAMS.get(command)
    if not spec and script and command in ("cli", "index", "main"):
        spec = next((s for s in AGENTS if any(pkg in script.parts for pkg in s.packages)), None)
    if not spec and script is None:
        spec = PROGRAMS.get(Path(executable).name.removesuffix(" (deleted)"))
    if not spec:
        return "", {}
    first = 0
    while first < len(args) and args[first] in ("-c", "--config"):
        first += 2
    if first < len(args) and args[first] in (
        "--version",
        "--help",
        "-h",
        "app-server",
        "mcp-server",
    ):
        return "", {}
    return spec.label, _selectors(args)
