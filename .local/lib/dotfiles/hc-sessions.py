"""Inspect and restart installed Herdr Core sessions without starting stopped sessions.

Dotfiles selects the replacement release. This helper verifies exact artifact,
session and process identity and executes Core's native restart handoff.
"""

from __future__ import annotations

import ctypes
import errno
import hashlib
import json
import os
import re
import socket
import stat
import struct
import subprocess
import sys
import time
from pathlib import Path


def state_root() -> Path:
    """Use the Unix state location from Core's Paths::from_env."""
    home = Path(os.environ["HOME"])
    return Path(os.environ.get("XDG_STATE_HOME") or home / ".local/state") / "herdr-core"


def owned(path: Path, expected_type) -> bool:
    """Refuse aliases and filesystem objects that another account owns."""
    info = path.lstat()
    return expected_type(info.st_mode) and info.st_uid == os.getuid()


def rpc(connection: socket.socket, method: str, params: dict | None = None) -> dict:
    """Send one unframed JSON-RPC request on a connected core socket."""
    request = {"jsonrpc": "2.0", "id": 1, "method": method, "params": params or {}}
    connection.sendall(json.dumps(request).encode() + b"\n")
    with connection.makefile("rb") as reader:
        reply = json.loads(reader.readline(1024 * 1024))
    if (
        not isinstance(reply, dict)
        or reply.get("id") != 1
        or not isinstance(reply.get("result"), dict)
    ):
        raise ValueError("invalid or unsuccessful Core reply")
    return reply["result"]


def state_identity(state: Path) -> str:
    """Read a persistent Core identity from owned, regular state files."""
    identity = state / "core.json"
    if not all(
        owned(path, check)
        for path, check in (
            (state, stat.S_ISDIR),
            (identity, stat.S_ISREG),
        )
    ):
        raise ValueError("untrusted Core state")
    core_id = json.loads(identity.read_text())["id"]
    if not valid_token(core_id):
        raise ValueError("invalid Core identity")
    return core_id


def connect_session(state: Path) -> tuple[socket.socket, Path, dict]:
    """Return a socket, endpoint and hello reply after verifying Core identity."""
    endpoint = recorded_endpoint(state)
    if endpoint is None:
        raise FileNotFoundError("Core lock disappeared")
    if not owned(endpoint, stat.S_ISSOCK):
        raise ValueError("invalid Core endpoint")
    connection = socket.socket(socket.AF_UNIX)
    try:
        connection.settimeout(0.5)
        connection.connect(str(endpoint))
        try:
            core_id = state_identity(state)
        except FileNotFoundError as error:
            # A live listener without a persistent identity cannot be trusted.
            raise ValueError("missing Core state identity") from error
        result = rpc(connection, "hello")
        if result["core"]["id"] != core_id:
            raise ValueError("Core identity mismatch")
    except BaseException:
        connection.close()
        raise
    return connection, endpoint, result


def recorded_endpoint(state: Path) -> Path | None:
    """Read a potentially stopped core's endpoint without sending RPCs."""
    lock = state / "core.lock"
    if lock.is_symlink():
        raise ValueError("untrusted Core lock")
    if not lock.exists():
        return None
    if not owned(lock, stat.S_ISREG):
        raise ValueError("untrusted Core lock")
    endpoint = Path(lock.read_text())
    if not endpoint.is_absolute() or "\n" in str(endpoint):
        raise ValueError("invalid Core endpoint")
    return endpoint


def valid_name(name: str) -> bool:
    """Core trims names and disallows traversal and Windows reserved characters."""
    return (
        bool(name)
        and name == name.strip()
        and name not in (".", "..")
        and not any(ord(c) < 32 or ord(c) == 127 or c in '/\\:*?"<>|' for c in name)
    )


def valid_token(value: object) -> bool:
    """Versions and identities in the protocol are opaque, nonempty lines."""
    return (
        isinstance(value, str)
        and bool(value)
        and value == value.strip()
        and all(ord(character) >= 32 and ord(character) != 127 for character in value)
    )


def verify_binary(
    binary: Path, version: str, expected_sha256: str, identity: tuple[int, int, int, int]
) -> None:
    """Bind a requested handoff to the exact installed artifact and CLI version."""
    if executable_identity(binary) != identity:
        raise ValueError("installed hc changed during the update")
    digest = hashlib.sha256()
    with binary.open("rb") as artifact:
        while chunk := artifact.read(1024 * 1024):
            digest.update(chunk)
    if digest.hexdigest() != expected_sha256:
        raise ValueError("installed hc checksum does not match expected replacement")
    if executable_identity(binary) != identity:
        raise ValueError("installed hc changed during checksum verification")
    result = subprocess.run([binary, "--version"], capture_output=True, text=True, timeout=10)
    if result.returncode or result.stdout not in (f"hc {version}", f"hc {version}\n"):
        raise ValueError("installed hc version does not match expected replacement")
    if executable_identity(binary) != identity:
        raise ValueError("installed hc changed during version verification")


def peer_pid(connection: socket.socket) -> int:
    """Get the peer's process and user from the OS, independently of RPC."""
    integer = struct.Struct("=i")
    if sys.platform.startswith("linux"):
        credentials = struct.Struct("=iii")
        pid, uid, _ = credentials.unpack(
            connection.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, credentials.size)
        )
    elif sys.platform == "darwin":
        # macOS sys/un.h: SOL_LOCAL=0, LOCAL_PEERPID=2. getpeereid supplies the uid.
        (pid,) = integer.unpack(connection.getsockopt(0, 2, integer.size))
        getpeereid = ctypes.CDLL(None, use_errno=True).getpeereid
        getpeereid.argtypes = [
            ctypes.c_int,
            ctypes.POINTER(ctypes.c_uint),
            ctypes.POINTER(ctypes.c_uint),
        ]
        getpeereid.restype = ctypes.c_int
        user, group = ctypes.c_uint(), ctypes.c_uint()
        if getpeereid(connection.fileno(), ctypes.byref(user), ctypes.byref(group)) != 0:
            raise OSError("cannot verify Core peer credentials")
        uid = user.value
    else:
        raise ValueError("Core process verification is unavailable on this platform")
    if uid != os.getuid() or pid <= 1:
        raise ValueError("untrusted Core peer credentials")
    return pid


def managed_process(pid: int, binary: Path, *, installed: bool = False) -> bool:
    """Check the executable itself, including an old Linux image replaced on disk."""
    if sys.platform.startswith("linux"):
        executable = Path("/proc") / str(pid) / "exe"
        running = os.readlink(executable)
        if running == str(binary):
            return not installed or executable.samefile(binary)
        # Linux appends this marker to an unlinked executable. Check its
        # link count too, since a different live file could bear that name.
        return (
            not installed and running == f"{binary} (deleted)" and executable.stat().st_nlink == 0
        )
    if sys.platform == "darwin":
        # proc_pidpath exposes the executable's path, not argv[0]. A replaced
        # image may no longer have a vnode path; the kernel-recorded exec path
        # is an additional source of evidence for the old process only.
        proc_pidpath = ctypes.CDLL("/usr/lib/libproc.dylib", use_errno=True).proc_pidpath
        proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint]
        proc_pidpath.restype = ctypes.c_int
        buffer = ctypes.create_string_buffer(4096)
        if proc_pidpath(pid, buffer, len(buffer)) <= 0:
            if not installed and ctypes.get_errno() == errno.ENOENT:
                return darwin_exec_path(pid) == str(binary)
            raise OSError("cannot verify Core executable path")
        return os.fsdecode(buffer.value) == str(binary)
    raise ValueError("Core process verification is unavailable on this platform")


def darwin_exec_path(pid: int) -> str:
    """Read the exec path recorded by KERN_PROCARGS2, before the argv array."""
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
    mib = (ctypes.c_int * 3)(1, 49, pid)  # CTL_KERN, KERN_PROCARGS2
    size = ctypes.c_size_t(os.sysconf("SC_ARG_MAX"))
    buffer = ctypes.create_string_buffer(size.value)
    if sysctl(mib, 3, buffer, ctypes.byref(size), None, 0) != 0:
        raise OSError("cannot verify the recorded Core exec path")
    # The leading argc is followed by the exec path, NUL padding, then argv.
    # Do not treat any argv entry as the executable's identity.
    integer_size = struct.calcsize("=i")
    value, nul, _ = buffer[integer_size : size.value].partition(b"\0")
    if not nul or not value.startswith(b"/"):
        raise ValueError("invalid recorded Core exec path")
    return os.fsdecode(value)


def check_status(connection: socket.socket, hello: dict) -> int:
    """Require the status and hello replies to describe the actual local peer."""
    status = rpc(connection, "server.status")
    pid = peer_pid(connection)
    if (
        status["core"]["id"] != hello["core"]["id"]
        or status["version"] != hello["version"]
        or status["pid"] != pid
    ):
        raise ValueError("Core status does not match the verified peer")
    return pid


def executable_identity(binary: Path) -> tuple[int, int, int, int]:
    """Detect a conflicting installer replacing the managed binary during handoff."""
    info = binary.stat()
    return info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns


def resolve_binary(requested: Path) -> Path:
    """Resolve an executable path supplied by the owner of the installation."""
    if not requested.is_absolute():
        raise ValueError("expected an absolute hc executable path")
    binary = requested.resolve(strict=True)
    if not owned(binary, stat.S_ISREG) or not os.access(binary, os.X_OK):
        raise ValueError("expected an executable hc binary")
    return binary


def state_entries(root: Path) -> list[Path]:
    """Inventory exact state names without following a substituted root."""
    if root.is_symlink():
        raise ValueError("untrusted Core state root")
    if not root.exists():
        return []
    if not root.is_absolute() or not owned(root, stat.S_ISDIR):
        raise ValueError("untrusted Core state root")
    return sorted(root.iterdir())


def connect_running(state: Path) -> tuple[socket.socket, Path, dict] | None:
    """Connect only to a running Core; stale state must not cause startup."""
    if not owned(state, stat.S_ISDIR):
        raise ValueError("untrusted Core state")
    endpoint = recorded_endpoint(state)
    if endpoint is None or (not endpoint.exists() and not endpoint.is_symlink()):
        return None
    try:
        return connect_session(state)
    except (FileNotFoundError, ConnectionRefusedError):
        return None


def list_managed(root: Path, requested: Path) -> int:
    """Report verified live managed cores; independent probe failures are diagnostic."""
    binary = resolve_binary(requested)
    sessions = []
    failed = False
    for state in state_entries(root):
        if not valid_name(state.name) or state.is_symlink() or not state.is_dir():
            continue
        try:
            running = connect_running(state)
            if running is None:
                continue
            connection, _, hello = running
            with connection:
                if not managed_process(check_status(connection, hello), binary):
                    continue
                version = hello.get("version")
                if not valid_token(version):
                    raise ValueError("invalid Core version")
                sessions.append(
                    {"name": state.name, "core_id": hello["core"]["id"], "version": version}
                )
        except FileNotFoundError:
            # A session may disappear between enumeration and probing.
            continue
        except (OSError, ValueError, TypeError, KeyError) as error:
            print(
                f"hc activation: cannot inspect Core session {state.name!r}: {error}",
                file=sys.stderr,
            )
            failed = True
    print(json.dumps(sessions))
    return int(failed)


def wait_restart(connection: socket.socket) -> None:
    """Only an acknowledged Core restart followed by disconnect permits startup."""
    connection.settimeout(30)
    if rpc(connection, "server.restart").get("stopped") is not True:
        raise ValueError("Core did not acknowledge restart")
    deadline = time.monotonic() + 30
    while (remaining := deadline - time.monotonic()) > 0:
        connection.settimeout(remaining)
        if not connection.recv(1024):
            return
    raise TimeoutError("Core did not disconnect after acknowledging restart")


def start_replacement(binary: Path, state: Path, endpoint: Path) -> None:
    """Use the CLI's implicit startup path after a verified restart, like hc update."""
    env = os.environ.copy()
    for variable in (
        "HC_TERMINAL_ID",
        "HC_TERMINAL_SOCKET",
        "HC_SCOPE",
        "TMUX",
        "TMUX_PANE",
        "HERDR_ENV",
        "HERDR_PANE_ID",
        "HERDR_SESSION",
        "HERDR_SOCKET_PATH",
    ):
        env.pop(variable, None)
    env.update(HC_SESSION=state.name, HC_SOCKET=str(endpoint))
    result = subprocess.run(
        [binary, "server", "status", "--json"],
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        timeout=60,
    )
    if result.returncode:
        raise ValueError("replacement Core startup failed; use the installed hc to reconnect")


def restart_exact(
    root: Path,
    requested: Path,
    name: str,
    core_id: str,
    current: str,
    replacement: str,
    expected_sha256: str,
) -> None:
    """Restart a still-matching live Core with a verified caller-selected binary."""
    if (
        not valid_name(name)
        or not valid_token(core_id)
        or not valid_token(current)
        or not valid_token(replacement)
        or not re.fullmatch(r"[0-9a-f]{64}", expected_sha256)
    ):
        raise ValueError("expected an exact session identity, versions and SHA-256")
    if current == replacement:
        return
    binary = resolve_binary(requested)
    identity = executable_identity(binary)
    # Match the directory entry exactly on case-insensitive filesystems too.
    state = next((entry for entry in state_entries(root) if entry.name == name), None)
    if state is None:
        return
    try:
        running = connect_running(state)
    except FileNotFoundError:
        return
    if running is None:
        return
    connection, endpoint, hello = running
    with connection:
        old_pid = check_status(connection, hello)
        if not managed_process(old_pid, binary):
            return
        if hello["core"]["id"] != core_id or hello["version"] != current:
            return
        verify_binary(binary, replacement, expected_sha256, identity)
        handoff_restart(state, binary, replacement, identity, connection, endpoint, hello, old_pid)


def handoff_restart(
    state: Path,
    binary: Path,
    version: str,
    identity: tuple[int, int, int, int],
    connection: socket.socket,
    endpoint: Path,
    hello: dict,
    old_pid: int,
) -> None:
    """Execute the verified restart handoff without changing live terminal programs."""
    if hello.get("generation") != 1 or "server.restart" not in hello.get("methods", ()):
        raise ValueError("Core does not advertise a supported restart protocol")
    core_id = hello["core"]["id"]
    previous = hello["version"]
    if executable_identity(binary) != identity:
        raise ValueError("installed hc changed during the update")
    if state_identity(state) != core_id or recorded_endpoint(state) != endpoint:
        raise ValueError("Core state changed before restart")
    wait_restart(connection)
    connection.close()

    # The old connection acknowledged a planned handoff. Do not start a
    # different session if its persistent state or recorded endpoint changed.
    if state_identity(state) != core_id or recorded_endpoint(state) != endpoint:
        raise ValueError("Core state changed during restart")
    if executable_identity(binary) != identity:
        raise ValueError("installed hc changed during the restart")
    if endpoint.is_symlink() or (endpoint.exists() and not owned(endpoint, stat.S_ISSOCK)):
        raise ValueError("Core endpoint changed during restart")
    start_replacement(binary, state, endpoint)
    connection, replacement, hello = connect_session(state)
    with connection:
        new_pid = check_status(connection, hello)
        if (
            hello["core"]["id"] != core_id
            or replacement != endpoint
            or hello.get("version") != version
            or new_pid == old_pid
            or not managed_process(new_pid, binary, installed=True)
            or executable_identity(binary) != identity
        ):
            raise ValueError("replacement Core identity, version or executable did not match")
    print(f"restarted Herdr Core session {state.name!r}: {previous} -> {version}")


def main(args: list[str]) -> int:
    """Dispatch only the two private lifecycle operations used by the merge hook."""
    try:
        root = state_root()
        if len(args) == 2 and args[0] == "list-managed":
            return list_managed(root, Path(args[1]))
        if len(args) == 7 and args[0] == "restart-session":
            restart_exact(root, Path(args[1]), *args[2:])
            return 0
        raise ValueError(
            "expected list-managed BINARY or restart-session BINARY NAME ID OLD NEW SHA256"
        )
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as error:
        print(f"hc activation: {error}", file=sys.stderr)
        if args and args[0] == "list-managed":
            print("[]")
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
