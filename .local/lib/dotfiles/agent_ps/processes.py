"""Local process identities and metadata-only measurements."""

from __future__ import annotations

import ctypes
import errno
import os
import re
import stat
import struct
import sys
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
    arguments_missing: bool = False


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


class Linux:
    """Process evidence from the caller's procfs."""

    darwin = False

    def __init__(self) -> None:
        self.boot = _boot()
        self.ticks = os.sysconf("SC_CLK_TCK")

    def pids(self) -> list[int]:
        return [int(path.name) for path in PROC.iterdir() if path.name.isdecimal()]

    def process(self, pid: int) -> Process | None:
        path = PROC / str(pid)
        if path.stat().st_uid != os.getuid():
            return None
        comm, fields = _stat(path)
        if fields[0] == b"Z":
            return None
        agent, options = _agent(path)
        return Process(
            pid,
            int(fields[1]),
            int(fields[2]),
            int(fields[4]),
            int(fields[19]),
            agent,
            comm == b"tmux: server",
            options,
        )

    def memory(self, pid: int) -> int | None:
        fields = dict(
            re.findall(
                rb"^(VmRSS|VmSwap):\s+(\d+) kB$", (PROC / str(pid) / "status").read_bytes(), re.M
            )
        )
        return sum(map(int, fields.values())) * 1024 if len(fields) == 2 else None

    def files(self, pid: int) -> Handles:
        return _files(PROC / str(pid))

    current = staticmethod(current)

    @staticmethod
    def storage(pid: int, keys: tuple[str, ...]) -> dict[str, str]:
        return _storage(pid, keys)


# Public 64-bit proc_info.h and resource.h layouts. The padding skips
# fields we do not use. Reject short records before inspecting any field.
_BSD = struct.Struct("=4xI4xIII24x16s36xI4xI8xQQ")
_USAGE = struct.Struct("=72xQ80x")
_FD = struct.Struct("=iI")
_PROC_UID_ONLY = 4
_PROC_PIDTBSDINFO = 3
_PROC_PIDLISTFDS = 1
_PROC_PIDFDVNODEPATHINFO = 2
_VNODE = 1
_SOCKET = 2


def _libproc():
    """Bind libproc only on macOS. In particular pidinfo's argument is 64 bits."""
    lib = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True)
    integer, ptr = ctypes.c_int, ctypes.c_void_p
    for fn, args in (
        (lib.proc_listpids, [ctypes.c_uint, ctypes.c_uint, ptr, integer]),
        (lib.proc_pidinfo, [integer, integer, ctypes.c_uint64, ptr, integer]),
        (lib.proc_pidfdinfo, [integer, integer, integer, ptr, integer]),
        (lib.proc_pidpath, [integer, ptr, ctypes.c_uint]),
        (lib.proc_pid_rusage, [integer, integer, ptr]),
    ):
        fn.argtypes = args
        fn.restype = integer
    return lib


def _error() -> OSError:
    code = ctypes.get_errno() or errno.EIO
    return OSError(code, os.strerror(code))


def _procargs(pid: int) -> bytes:
    """KERN_PROCARGS2 preserves argument boundaries unlike ps display text."""
    sysctl = ctypes.CDLL(None, use_errno=True).sysctl
    sysctl.restype = ctypes.c_int
    sysctl.argtypes = [
        ctypes.POINTER(ctypes.c_int),
        ctypes.c_uint,
        ctypes.c_void_p,
        ctypes.POINTER(ctypes.c_size_t),
        ctypes.c_void_p,
        ctypes.c_size_t,
    ]
    mib = (ctypes.c_int * 3)(1, 49, pid)
    size = ctypes.c_size_t(os.sysconf("SC_ARG_MAX"))
    buffer = ctypes.create_string_buffer(size.value)
    if sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0:
        raise _error()
    return buffer[: size.value]


def _arguments(raw: bytes, keys: tuple[str, ...]) -> tuple[list[str], dict[str, str]]:
    """Skip the executable and its NUL padding, then take exactly argc values."""
    if len(raw) < 4:
        raise ValueError("short process arguments")
    argc = struct.unpack_from("=i", raw)[0]
    offset = raw.index(b"\0", 4) + 1
    fields = raw[offset:].lstrip(b"\0").split(b"\0")
    if argc < 1 or argc >= len(fields):
        raise ValueError("incomplete process arguments")
    storage = {}
    if keys:
        for item in fields[argc:]:
            key, _, value = item.partition(b"=")
            if os.fsdecode(key) in keys:
                storage[os.fsdecode(key)] = os.fsdecode(value)
    return [os.fsdecode(word) for word in fields[:argc]], storage


def _records(read, width: int) -> bytes:
    """libproc sizes lists in bytes. Retry if the table grew between calls."""
    ctypes.set_errno(0)
    length = read(None, 0)
    if length < 0 or (not length and ctypes.get_errno()):
        raise _error()
    for _ in range(4):
        limit = length + 32 * width
        buf = ctypes.create_string_buffer(limit)
        ctypes.set_errno(0)
        length = read(buf, limit)
        if length < 0 or (not length and ctypes.get_errno()):
            raise _error()
        if length < limit:
            if length % width:
                raise OSError("truncated process list")
            return buf[:length]
        length *= 2
    raise OSError("unstable process list")


class Darwin:
    """Read only the current user's processes through libproc."""

    darwin = True
    boot = 0.0  # Start times are already relative to the Unix epoch.
    ticks = 1_000_000

    def __init__(self) -> None:
        self.lib = _libproc()

    def pids(self) -> list[int]:
        raw = _records(partial(self.lib.proc_listpids, _PROC_UID_ONLY, os.getuid()), 4)
        return [pid for (pid,) in struct.iter_unpack("=i", raw) if pid > 0]

    def _identity(self, pid: int) -> tuple[int, int, int, int, bytes] | None:
        """Verify effective owner and retain microsecond precision for PID reuse."""
        buf = ctypes.create_string_buffer(_BSD.size)
        size = self.lib.proc_pidinfo(pid, _PROC_PIDTBSDINFO, 0, buf, len(buf))
        if size <= 0:
            error = _error()
            if isinstance(error, (PermissionError, ProcessLookupError, FileNotFoundError)):
                return None
            raise error
        if size != len(buf):
            raise ValueError("short process identity")
        state, actual, parent, uid, comm, group, tty, seconds, micros = _BSD.unpack(buf)
        if uid != os.getuid() or actual != pid or state == 5:  # SZOMB
            return None
        return (
            parent,
            group,
            0 if tty == 0xFFFFFFFF else tty,
            seconds * self.ticks + micros,
            comm.rstrip(b"\0"),
        )

    def current(self, proc: Process) -> bool:
        identity = self._identity(proc.pid)
        return identity is not None and identity[3] == proc.start

    def process(self, pid: int) -> Process | None:
        identity = self._identity(pid)
        if identity is None:
            return None
        parent, group, tty, start, comm = identity
        executable = ctypes.create_string_buffer(4096)
        length = self.lib.proc_pidpath(pid, executable, len(executable))
        path = os.fsdecode(executable.value) if length > 0 else os.fsdecode(comm)
        missing = False
        try:
            args, _ = _arguments(_procargs(pid), ())
        except (OSError, ValueError):
            if self._identity(pid) != identity:
                return None
            # Protected applications can deny KERN_PROCARGS2 while still
            # exposing a usable executable name and memory measurement.
            args = [path]
            missing = True
        # Framework builds can report Python.app's executable as argv[0].
        if Path(args[0]).name == "Python":
            args[0] = "python"
        agent, options = identify(args, path)
        candidate = comm in (b"tmux", b"tmux: server") or Path(path).name == "tmux"
        return Process(pid, parent, group, tty, start, agent, candidate, options, missing)

    def memory(self, pid: int) -> int:
        """RUSAGE_INFO_V2 reports physical footprint in bytes, including compressed memory."""
        buf = ctypes.create_string_buffer(_USAGE.size)
        if self.lib.proc_pid_rusage(pid, 2, buf) != 0:
            raise _error()
        return _USAGE.unpack(buf)[0]

    def storage(self, pid: int, keys: tuple[str, ...]) -> dict[str, str]:
        return _arguments(_procargs(pid), keys)[1] if keys else {}

    def descriptors(self, pid: int, sockets: bool = False) -> list[int]:
        data = _records(partial(self.lib.proc_pidinfo, pid, _PROC_PIDLISTFDS, 0), _FD.size)
        kind = _SOCKET if sockets else _VNODE
        return [fd for fd, typ in _FD.iter_unpack(data) if typ == kind]

    def descriptor(self, pid: int, fd: int, flavor: int, size: int) -> bytes | None:
        """A descriptor can close or change types while its process stays alive."""
        buf = ctypes.create_string_buffer(size)
        count = self.lib.proc_pidfdinfo(pid, fd, flavor, buf, size)
        if count <= 0:
            if ctypes.get_errno() in (errno.EBADF, errno.ENOENT, errno.ENOTSOCK):
                return None
            raise _error()
        return buf[:count]

    def _vnode(self, pid: int, fd: int) -> tuple[Path, int, int] | None:
        """Read vnode path, device and inode from one descriptor snapshot."""
        raw = self.descriptor(pid, fd, _PROC_PIDFDVNODEPATHINFO, 1200)
        if raw is None:
            return None
        if len(raw) != 1200:
            raise ValueError("short vnode record")
        dev, mode, inode = struct.unpack_from("=IH2xQ", raw, 24)
        path = Path(os.fsdecode(raw[176:].partition(b"\0")[0]))
        if path.is_absolute() and stat.S_ISREG(mode):
            return path, dev, inode
        return None

    def _inspect(self, pid: int, fd: int, expected: tuple[Path, int, int]) -> os.stat_result | None:
        path, dev, inode = expected
        try:
            info = path.stat()
            if (info.st_dev & 0xFFFFFFFF, info.st_ino) == (dev, inode) and self._vnode(
                pid, fd
            ) == expected:
                return info
        except GONE:
            pass
        return None

    def files(self, pid: int) -> Handles:
        files = {}
        for fd in self.descriptors(pid):
            entry = self._vnode(pid, fd)
            if entry and entry[0].suffix in (".jsonl", ".db", ".lock", ".log"):
                files[entry[0]] = partial(self._inspect, pid, fd, entry)
        return files


class Inventory:
    """One ancestry index shared by all terminal lookups and measurements."""

    def __init__(self) -> None:
        self.by_pid: dict[int, Process] = {}
        self.children: dict[int, list[int]] = defaultdict(list)
        self.errors: list[str] = []
        self.probe = Darwin() if sys.platform == "darwin" else Linux()
        self.partners: dict[int, Path] = {}

    def scan(self) -> None:
        """Never inspect command lines belonging to another account."""
        for pid in self.probe.pids():
            try:
                proc = self.probe.process(pid)
                if proc is not None:
                    self.by_pid[pid] = proc
                    self.children[proc.parent].append(pid)
                    if proc.agent and proc.arguments_missing:
                        self.errors.append(f"arguments unavailable for PID {pid}")
            except GONE:
                continue
            except (ValueError, IndexError, OSError):
                self.errors.append(f"cannot inspect process {pid}")

    def _paired(self, parent: Process, child: Process) -> bool:
        """Join separate process groups only with an open log in the same directory."""
        if PROFILES[parent.agent].handles != "paired":
            return False
        try:
            logs = paired_logs(self.probe.files(child.pid))
            if len(logs) != 1:
                return False
            folder = next(iter(logs)).parent
            if any(p.parent == folder and p.suffix == ".log" for p in self.probe.files(parent.pid)):
                self.partners[child.pid] = folder
                return True
        except (OSError, ValueError):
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
    """Gather native evidence separately from the portable session readers."""
    spec = PROFILES[root.agent]
    result = Metrics()
    probe_os = index.probe
    files = {}
    owners = []
    missing = False
    for proc in index.tree(root):
        try:
            amount = probe_os.memory(proc.pid)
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
                opened = probe_os.files(proc.pid)
                if spec.handles == "paired":
                    opened = paired_logs(opened)
                    if proc.pid in index.partners:
                        opened = {
                            p: i for p, i in opened.items() if p.parent == index.partners[proc.pid]
                        }
        except (OSError, ValueError):
            opened = None
        if not probe_os.current(proc):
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
    if not owners or not probe_os.current(root):
        return None
    errors = []
    if result.memory is None:
        errors.append(f"memory unavailable for PID {root.pid}")
    if missing:
        errors.append(f"open files unavailable for PID {root.pid}")
    # The Claude binding uses Linux start ticks. Never compare those to a
    # wall-clock timestamp or infer an identity from a PID alone.
    elif spec.reader and not (probe_os.darwin and root.agent == "Claude"):
        clients = [Client(p.pid, p.start, p.options) for p in owners]
        probe = Probe(
            home,
            clients,
            files,
            probe_os.boot,
            probe_os.ticks,
        )
        try:
            probe.storage = probe_os.storage(root.pid, spec.storage_keys)
            agree = all(
                probe_os.storage(p.pid, spec.storage_keys) == probe.storage for p in owners[1:]
            )
            metadata = spec.reader(probe) if agree else None
            if metadata and not all(probe_os.current(p) for p in owners):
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
    if not probe_os.current(root):
        return None
    index.errors.extend(errors)
    return result
