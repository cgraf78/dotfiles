"""Discover existing terminal locations without opening interactive clients."""

from __future__ import annotations

import json
import os
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path
from typing import BinaryIO

from . import processes
from .processes import Inventory, Process, name

TIMEOUT = 10
INVALID = (ValueError, KeyError, TypeError, AttributeError, IndexError, RecursionError, OSError)


@dataclass(frozen=True)
class Pane:
    """Associate terminal anchors with native foreground metadata."""

    mux: str
    session: str
    workspace: str
    place: str
    shell: int
    foreground: int = 0
    label: str = ""
    status: str = ""
    endpoint: str = ""


class Missing(Exception):
    """Unavailable executable, including a shim whose target is absent."""


def _run(exe: str, *args: str) -> str:
    """Bound each probe and reap only its private process group on cancellation."""
    env = {k: v for k, v in os.environ.items() if not k.startswith(("HERDR_", "HC_", "TMUX"))}
    try:
        child = subprocess.Popen(
            (exe, *args),
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
            start_new_session=True,
        )
    except (FileNotFoundError, PermissionError) as exc:
        raise Missing from exc
    with child:
        try:
            data, _ = child.communicate(timeout=TIMEOUT)
        except BaseException:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            raise
        if child.returncode in (126, 127) and args in (("-V",), ("--version",)):
            raise Missing
        if child.returncode:
            raise ValueError("query failed")
        return data.decode()


def _rows(obj: dict, key: str) -> list[dict]:
    rows = obj[key]
    if not isinstance(rows, list) or not all(isinstance(row, dict) for row in rows):
        raise ValueError("invalid listing")
    return rows


def _text(value: object) -> str:
    if not isinstance(value, str) or not value.strip() or not value.isprintable():
        raise ValueError("missing identifier")
    return value


def _pid(value: object) -> int:
    if type(value) is not int or value <= 0:
        raise ValueError("invalid terminal process")
    return value


def _herdr(exe: str, index: Inventory, panes: list[Pane]) -> None:
    """Read only running sessions, checking once for panes that closed mid-query."""
    sessions = _rows(json.loads(_run(exe, "session", "list", "--json")), "sessions")
    for row in sessions:
        if row["running"] is False:
            continue
        if row["running"] is not True:
            raise ValueError("invalid session state")
        session = _text(row["name"])

        def query(*args: str, target: str = session) -> dict:
            return json.loads(_run(exe, "--session", target, *args))["result"]

        try:
            workspaces = _rows(query("workspace", "list"), "workspaces")
            labels = {
                w["workspace_id"]: name(w.get("label")) or w["workspace_id"] for w in workspaces
            }
            agents = {a["pane_id"]: a for a in _rows(query("agent", "list"), "agents")}
            failed = set()
            for pane in _rows(query("pane", "list"), "panes"):
                place = _text(pane["pane_id"])
                try:
                    info = query("pane", "process-info", "--pane", place)["process_info"]
                    if info["pane_id"] != place:
                        raise ValueError("pane changed")
                    agent = agents.get(place, {})
                    panes.append(
                        Pane(
                            "herdr",
                            session,
                            labels[pane["workspace_id"]],
                            place,
                            _pid(info["shell_pid"]),
                            _pid(info["foreground_process_group_id"]),
                            name(agent.get("name")),
                            name(agent.get("agent_status")),
                        )
                    )
                except INVALID:
                    failed.add(place)
            if failed and failed.intersection(
                p["pane_id"] for p in _rows(query("pane", "list"), "panes")
            ):
                index.errors.append(f"herdr session {session} has unreadable panes")
        except subprocess.TimeoutExpired:
            index.errors.append(f"herdr session {session} timed out")
        except INVALID:
            index.errors.append(f"herdr session {session} unavailable")


def _owned(path: Path, check) -> bool:
    info = path.lstat()
    return info.st_uid == os.getuid() and check(info.st_mode)


def _rpc(client: socket.socket, stream: BinaryIO, method: str) -> dict:
    """Use the local line protocol on the already connected endpoint."""
    request = dict(jsonrpc="2.0", method=method, id=1 if method == "hello" else 2, params={})
    client.sendall(json.dumps(request).encode() + b"\n")
    # The same stream can carry notifications between replies. Do not
    # wait indefinitely if a peer keeps sending unrelated frames.
    for _ in range(16):
        reply = json.loads(stream.readline(4 * 1024 * 1024))
        if reply.get("id") == request["id"] and isinstance(reply.get("result"), dict):
            return reply["result"]
        if "method" not in reply:
            break
    raise ValueError("invalid reply")


def _verify_peer(client: socket.socket) -> None:
    """Check the connected peer separately from the recorded socket's owner."""
    if sys.platform == "darwin":
        # SOL_LOCAL / LOCAL_PEERCRED returns xucred (version followed by uid).
        peer = client.getsockopt(0, 1, 128)
        if len(peer) < 8 or struct.unpack_from("=II", peer) != (0, os.getuid()):
            raise ValueError("unexpected peer")
    elif hasattr(socket, "SO_PEERCRED"):
        peer = client.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12)
        if struct.unpack("3i", peer)[1] != os.getuid():
            raise ValueError("unexpected peer")


def _core(session: Path, panes: list[Pane]) -> None:
    """The CLI can start a stopped server. Never issue inventory commands through it."""
    lock = session / "core.lock"
    if not _owned(lock, stat.S_ISREG):
        raise ValueError("unsafe lock")
    path = Path(lock.read_text().rstrip("\n"))
    if not path.is_absolute() or not _owned(path, stat.S_ISSOCK):
        raise ValueError("unsafe endpoint")
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(TIMEOUT)
        client.connect(str(path))
        identity = session / "core.json"
        if not identity.exists() or not _owned(identity, stat.S_ISREG):
            raise ValueError("unsafe identity")
        expected = _text(json.loads(identity.read_bytes())["id"])
        _verify_peer(client)
        with client.makefile("rb") as stream:
            if _rpc(client, stream, "hello")["core"]["id"] != expected:
                raise ValueError("wrong server")
            terminals = _rows(_rpc(client, stream, "terminal.list"), "terminals")
        for item in terminals:
            if item["state"] != "live":
                continue
            address = _text(item["address"])
            if ":" in address or "/" in address:
                continue  # Remote PIDs have no meaning in this process table.
            status = item.get("status") or {}
            foreground = item.get("foreground") or {}
            shell = _pid(item["pid"])
            panes.append(
                Pane(
                    "hc",
                    session.name,
                    name((item.get("labels") or {}).get("workspace")),
                    address,
                    shell,
                    _pid(foreground.get("pid", shell)),
                    name(item.get("name")),
                    name(status.get("state")),
                )
            )


def _hc(index: Inventory, panes: list[Pane]) -> None:
    state = Path(os.environ.get("XDG_STATE_HOME") or Path.home() / ".local/state") / "herdr-core"
    if not state.is_dir():
        return
    for session in state.iterdir():
        try:
            if _owned(session, stat.S_ISDIR):
                _core(session, panes)
        except (FileNotFoundError, ConnectionRefusedError):
            continue  # A persistent session directory can outlive the server.
        except INVALID:
            index.errors.append("hc session unavailable")


def _listeners(table: Path) -> dict[str, Path]:
    """Map kernel socket descriptors to absolute listener paths."""
    listeners = {}
    for line in table.read_bytes().splitlines()[1:]:
        fields = line.split(None, 7)
        if len(fields) == 8 and fields[3] == b"00010000":
            listeners["socket:[" + fields[6].decode() + "]"] = Path(os.fsdecode(fields[7]))
    return listeners


def _mac_sockets(index: Inventory) -> dict[Path, int]:
    """Inspect listening Unix sockets, including servers outside the default directory."""
    result = {}
    for proc in index.by_pid.values():
        if not proc.server:
            continue
        try:
            for fd in index.probe.descriptors(proc.pid, sockets=True):
                # PROC_PIDFDSOCKETINFO. The protocol union begins at byte 264.
                raw = index.probe.descriptor(proc.pid, fd, 3, 1024)
                if raw is None:
                    continue
                if len(raw) < 386:
                    raise ValueError("short socket record")
                family, options = struct.unpack_from("=iH", raw, 184)
                if family != socket.AF_UNIX or not options & 2:  # SO_ACCEPTCONN
                    continue
                if struct.unpack_from("=i", raw, 256)[0] != 3:  # SOCKINFO_UN
                    raise ValueError("unexpected socket protocol")
                length, kind = raw[280:282]
                if kind != socket.AF_UNIX or not 2 < length <= 106:
                    raise ValueError("invalid Unix socket address")
                path = Path(os.fsdecode(raw[282 : 280 + length].partition(b"\0")[0]))
                if not path.is_absolute() or not _owned(path, stat.S_ISSOCK):
                    raise ValueError("unverified socket")
                if index.probe.current(proc):
                    result[path] = proc.pid
        except INVALID:
            if index.probe.current(proc):
                index.errors.append(f"tmux listener unavailable for PID {proc.pid}")
    return result


def _sockets(index: Inventory) -> dict[Path, int]:
    """Join server descriptors to listener inodes, including private namespaces."""
    if index.probe.darwin:
        return _mac_sockets(index)
    servers = [p for p in index.by_pid.values() if p.server]
    if not servers:
        return {}
    listeners = _listeners(processes.PROC / "net/unix")
    result = {}
    for proc in servers:
        directory = processes.PROC / str(proc.pid)
        try:
            descriptors = set()
            for fd in (directory / "fd").iterdir():
                try:
                    descriptors.add(os.readlink(fd))
                except FileNotFoundError:
                    continue
            table = listeners
            if descriptors.isdisjoint(table):
                table = _listeners(directory / "net/unix")
            matches = descriptors.intersection(table)
            if not index.probe.current(proc):
                continue
            if len(matches) != 1:
                raise ValueError("ambiguous server")
            path = table[matches.pop()]
            if not path.is_absolute() or ".." in path.parts:
                raise ValueError("invalid socket path")
            alias = directory / "root" / path.relative_to("/")
            if alias.exists() and (not path.exists() or not alias.samefile(path)):
                path = alias
            if not _owned(path, stat.S_ISSOCK) or path in result:
                raise ValueError("unverified socket")
            result[path] = proc.pid
        except INVALID:
            if index.probe.current(proc):
                index.errors.append(f"tmux listener unavailable for PID {proc.pid}")
    return result


def _pids(pid: int) -> list[int]:
    """Return PID values from the host through nested PID namespaces."""
    for line in (processes.PROC / str(pid) / "status").read_bytes().splitlines():
        if line.startswith(b"NSpid:"):
            return [int(value) for value in line.split()[1:]]
    return [pid]


def _pane_pids(index: Inventory, server: int, depth: int) -> dict[int, int]:
    """A pane PID inside a container can collide with an unrelated local PID."""
    result = {}
    for child in index.children.get(server, ()):
        try:
            identifiers = _pids(child)
            if index.probe.current(index.by_pid[child]):
                result[identifiers[depth]] = child
        except processes.GONE:
            continue
    return result


def _tmux(exe: str, index: Inventory, panes: list[Pane]) -> None:
    """List panes on each exact socket. list-panes never starts a server."""
    # Some clients replace tabs with underscores. Split only the three
    # fixed fields so session names can contain spaces.
    fmt = "#{pid} #{pane_id} #{pane_pid} #{session_name}"
    for path, pid in _sockets(index).items():
        try:
            data = _run(exe, "-S", str(path), "list-panes", "-a", "-F", fmt)
            ids = [pid] if index.probe.darwin else _pids(pid)
            if not index.probe.current(index.by_pid[pid]):
                continue
            children = _pane_pids(index, pid, len(ids) - 1) if len(ids) > 1 else None
            for line in data.splitlines():
                server, place, shell, session = line.split(" ", 3)
                if int(server) != ids[-1]:
                    raise ValueError("server changed")
                anchor = _pid(int(shell))
                if children is not None:
                    if anchor not in children:
                        continue  # Exited or launched after this snapshot.
                    anchor = children[anchor]
                panes.append(
                    Pane(
                        "tmux",
                        _text(session),
                        "",
                        _text(place),
                        anchor,
                        endpoint=str(path),
                    )
                )
        except subprocess.TimeoutExpired:
            index.errors.append(f"tmux server timed out for PID {pid}")
        except INVALID:
            if index.probe.current(index.by_pid[pid]):
                index.errors.append(f"tmux server unavailable for PID {pid}")


@contextmanager
def _interruptible():
    """Unwind active probes when the terminal closes or the caller cancels."""

    def cancel(signum, frame):
        raise SystemExit(128 + signum)

    previous = {}
    try:
        for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
            previous[sig] = signal.signal(sig, cancel)
        yield
    finally:
        for sig, handler in previous.items():
            signal.signal(sig, handler)


@_interruptible()
def discover(index: Inventory, selected: str | None) -> list[Pane]:
    """A missing optional program is silent unless specifically requested."""
    panes = []
    for tool in ("herdr", "hc", "tmux"):
        try:
            exe = shutil.which(tool)
            if not exe:
                raise Missing
            _run(exe, "-V" if tool == "tmux" else "--version")
            if tool == "herdr":
                _herdr(exe, index, panes)
            elif tool == "hc":
                _hc(index, panes)
            else:
                _tmux(exe, index, panes)
        except Missing:
            if selected == tool:
                index.errors.append(f"{tool} is not installed")
        except subprocess.TimeoutExpired:
            index.errors.append(f"{tool} timed out")
        except INVALID:
            index.errors.append(f"{tool} inventory failed")
    return panes


def locate(proc: Process, index: Inventory, panes: list[Pane]) -> Pane | None:
    """Nearest enclosing shell wins. A TTY can still identify a reparented agent."""
    anchors = {}
    terminals = {}
    for pane in panes:
        for pid in (pane.shell, pane.foreground):
            if pid in index.by_pid:
                anchors[pid] = pane
                tty = index.by_pid[pid].tty
                if tty:
                    terminals[tty] = pane
    seen = set()
    node = proc
    while node.pid not in seen:
        if node.pid in anchors:
            return anchors[node.pid]
        seen.add(node.pid)
        if node.parent not in index.by_pid:
            break
        node = index.by_pid[node.parent]
    return terminals.get(proc.tty)
