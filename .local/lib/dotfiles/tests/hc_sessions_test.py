"""Exercise Dotfiles' private Core handoff against owned Unix sockets."""

from __future__ import annotations

import contextlib
import ctypes
import errno
import hashlib
import importlib.util
import io
import json
import os
import select
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from unittest.mock import patch

HELPER = Path(__file__).resolve().parents[1] / "hc-sessions.py"
SPEC = importlib.util.spec_from_file_location("hc_sessions", HELPER)
hc_sessions = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(hc_sessions)

OLD = "old.opaque"
NEW = "new+build"


class Core:
    """A named core fixture with the same identity and socket files as Core."""

    def __init__(
        self,
        root: Path,
        name: str,
        core_id: str | None = None,
        stall=False,
        *,
        version=OLD,
        pid=None,
        restart_ack=True,
        after_restart=None,
        generation=1,
        advertised_restart=True,
        reopen=False,
    ):
        self.state = root / name
        self.state.mkdir(parents=True, exist_ok=reopen)
        self.endpoint = root.parent / f"{name}.sock"
        self.identity = core_id or name
        self.stall = stall
        self.version = version
        self.pid = os.getpid() if pid is None else pid
        self.restart_ack = restart_ack
        self.after_restart = after_restart
        self.generation = generation
        self.advertised_restart = advertised_restart
        (self.state / "core.json").write_text(json.dumps({"id": name}))
        (self.state / "core.lock").write_text(str(self.endpoint))
        self.methods: list[str] = []
        self.listener = socket.socket(socket.AF_UNIX)
        self.listener.bind(str(self.endpoint))
        self.listener.listen()
        self.listener.settimeout(0.1)
        self.closed = threading.Event()
        self.worker = threading.Thread(target=self.serve)
        self.worker.start()

    def serve(self):
        """Answer line RPCs and end the listener on stop or a planned restart."""
        while not self.closed.is_set():
            try:
                connection, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                break
            with connection, connection.makefile("rb") as reader:
                connection.settimeout(1)
                try:
                    while line := reader.readline():
                        request = json.loads(line)
                        method = request["method"]
                        self.methods.append(method)
                        if method == "hello":
                            if self.stall:
                                self.closed.wait(2)
                            data = {
                                "core": {"id": self.identity, "name": "hostname"},
                                "version": self.version,
                                "generation": self.generation,
                                "methods": ["server.restart"] if self.advertised_restart else [],
                            }
                        elif method == "server.status":
                            data = {
                                "core": {"id": self.identity},
                                "version": self.version,
                                "pid": self.pid,
                            }
                        elif method == "server.restart":
                            data = {"stopped": self.restart_ack}
                        else:
                            raise AssertionError(method)
                        reply = {"jsonrpc": "2.0", "id": request["id"], "result": data}
                        if method != "server.restart" or self.restart_ack is not None:
                            connection.sendall(json.dumps(reply).encode() + b"\n")
                        if method == "server.restart":
                            if self.after_restart:
                                self.after_restart()
                            self.closed.set()
                            self.listener.close()
                            break
                except (TimeoutError, BrokenPipeError, ConnectionResetError):
                    pass

    def close(self):
        """End only the fixture's listener and join its thread."""
        self.closed.set()
        self.listener.close()
        self.worker.join(timeout=2)
        if self.worker.is_alive():
            raise RuntimeError("test Core listener did not terminate")


class CoreMaintenance(unittest.TestCase):
    def setUp(self):
        # Keep named Unix socket paths short. Termux has no system /tmp;
        # its prefix provides the short writable temporary directory instead.
        temporary = Path(os.environ.get("PREFIX", "/")) / "tmp"
        if not temporary.is_dir() or not os.access(temporary, os.W_OK):
            temporary = Path(tempfile.gettempdir())
        home = tempfile.TemporaryDirectory(prefix="hc-test-", dir=temporary)
        self.addCleanup(home.cleanup)
        self.home = Path(home.name).resolve()
        self.shell = shutil.which("sh")
        self.assertIsNotNone(self.shell, "test host must supply a shell")
        self.env = {
            "HOME": str(self.home),
            "PATH": os.environ["PATH"],
            **{
                f"XDG_{name}_HOME": str(self.home / name.lower())
                for name in ("STATE", "CACHE", "CONFIG", "DATA")
            },
            "XDG_RUNTIME_DIR": str(self.home / "run"),
        }
        # clean-env preserves only Termux's required exec compatibility library.
        if "LD_PRELOAD" in os.environ:
            self.env["LD_PRELOAD"] = os.environ["LD_PRELOAD"]
        self.env_patch = patch.dict(os.environ, self.env, clear=True)
        self.env_patch.start()
        self.addCleanup(self.env_patch.stop)
        self.root = hc_sessions.state_root()
        self.bin = self.home / "bin"
        self.bin.mkdir()
        self.binary = self.maintenance_binary()

    def maintenance_binary(self, version=NEW):
        binary = self.bin / "managed"
        binary.write_text(
            f"#!{self.shell}\n[ \"$1\" = --version ] || exit 1\nprintf '%s\\n' 'hc {version}'\n"
        )
        binary.chmod(0o700)
        return binary

    def core(self, name, **options):
        core = Core(self.root, name, **options)
        self.addCleanup(core.close)
        return core

    def restart_session(self, old, *, core_id=None, current=None, replacement=NEW, digest=None):
        hc_sessions.restart_exact(
            self.root,
            self.binary,
            old.state.name,
            core_id or old.identity,
            current or old.version,
            replacement,
            digest if digest is not None else hashlib.sha256(self.binary.read_bytes()).hexdigest(),
        )

    def inventory(self):
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            status = hc_sessions.main(["list-managed", str(self.binary)])
        return status, json.loads(stdout.getvalue()), stderr.getvalue()

    def test_empty_inventory_does_not_create_state(self):
        self.assertEqual(self.inventory(), (0, [], ""))
        self.assertFalse(self.root.exists())

    def test_inventory_reports_valid_managed_peers_and_partial_failure(self):
        active = self.core("active", version="valid+opaque")
        stopped = self.core("stopped")
        stopped.close()
        foreign = self.core("foreign")
        bad = self.core("bad", core_id="wrong")
        with patch.object(hc_sessions, "managed_process", side_effect=[True, False]):
            rc, rows, errors = self.inventory()
        self.assertEqual(rc, 1)
        self.assertEqual(rows, [{"name": "active", "core_id": "active", "version": "valid+opaque"}])
        self.assertIn("bad", errors)
        self.assertEqual(active.methods, ["hello", "server.status"])
        self.assertEqual(foreign.methods, ["hello", "server.status"])
        self.assertEqual(stopped.methods, [])
        self.assertEqual(bad.methods, ["hello"])

    def test_inventory_does_not_report_peer_pid_mismatch(self):
        self.core("bad", pid=os.getpid() + 1)
        rc, rows, errors = self.inventory()
        self.assertEqual((rc, rows), (1, []))
        self.assertIn("status does not match", errors)

    def test_invalid_inventory_binary_is_diagnostic(self):
        self.binary.unlink()
        rc, rows, errors = self.inventory()
        self.assertEqual((rc, rows), (1, []))
        self.assertTrue(errors)

    def test_symlink_session_is_ignored_by_inventory_and_refused_by_restart(self):
        old = self.core("active")
        (self.root / "alias").symlink_to(old.state, target_is_directory=True)
        with patch.object(hc_sessions, "managed_process", return_value=True):
            rc, rows, errors = self.inventory()
        self.assertEqual((rc, errors), (0, ""))
        self.assertEqual([row["name"] for row in rows], ["active"])
        with self.assertRaisesRegex(ValueError, "untrusted Core state"):
            hc_sessions.restart_exact(self.root, self.binary, "alias", "active", OLD, NEW, "0" * 64)
        self.assertEqual(old.methods, ["hello", "server.status"])

    def test_live_listener_without_identity_is_diagnostic(self):
        old = self.core("bad")
        (old.state / "core.json").unlink()
        rc, rows, errors = self.inventory()
        self.assertEqual((rc, rows), (1, []))
        self.assertIn("missing Core state identity", errors)
        self.assertEqual(old.methods, [])

    def test_symlink_state_root_is_rejected(self):
        self.root.parent.mkdir()
        self.root.symlink_to(self.home, target_is_directory=True)
        rc, rows, errors = self.inventory()
        self.assertEqual((rc, rows), (1, []))
        self.assertIn("untrusted Core state root", errors)

    def test_same_version_and_stopped_session_do_not_restart(self):
        stopped = self.core("stopped")
        stopped.close()
        active = self.core("active")
        with patch.object(hc_sessions, "start_replacement") as start:
            self.restart_session(active, replacement=OLD)
            self.restart_session(stopped)
        start.assert_not_called()
        self.assertEqual(active.methods, [])
        self.assertEqual(stopped.methods, [])

    def test_changed_identity_and_version_do_not_restart(self):
        old = self.core("active")
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            self.restart_session(old, core_id="different")
            self.restart_session(old, current="no-longer-current")
        start.assert_not_called()
        self.assertEqual(old.methods, ["hello", "server.status"] * 2)

    def test_another_installation_does_not_restart(self):
        old = self.core("foreign")
        with (
            patch.object(hc_sessions, "managed_process", return_value=False),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            self.restart_session(old)
        start.assert_not_called()
        self.assertEqual(old.methods, ["hello", "server.status"])

    def test_checksum_rejection_preserves_running_core(self):
        old = self.core("active")
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "checksum"):
                self.restart_session(old, digest="0" * 64)
        start.assert_not_called()
        self.assertEqual(old.methods, ["hello", "server.status"])

    def test_version_rejection_preserves_running_core(self):
        old = self.core("active")
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "version"):
                self.restart_session(old, replacement="wrong")
        start.assert_not_called()
        self.assertEqual(old.methods, ["hello", "server.status"])

    def test_binary_change_after_checksum_refuses_execution(self):
        identity = hc_sessions.executable_identity(self.binary)
        changed = (identity[0], identity[1], identity[2] + 1, identity[3])
        digest = hashlib.sha256(self.binary.read_bytes()).hexdigest()
        with (
            patch.object(hc_sessions, "executable_identity", side_effect=[identity, changed]),
            patch.object(hc_sessions.subprocess, "run") as run,
        ):
            with self.assertRaisesRegex(ValueError, "changed during checksum verification"):
                hc_sessions.verify_binary(self.binary, NEW, digest, identity)
        run.assert_not_called()

    def test_binary_change_during_version_probe_refuses_restart(self):
        identity = hc_sessions.executable_identity(self.binary)
        changed = (identity[0], identity[1], identity[2] + 1, identity[3])
        digest = hashlib.sha256(self.binary.read_bytes()).hexdigest()
        completed = subprocess.CompletedProcess([], 0, stdout=f"hc {NEW}\n")
        with (
            patch.object(
                hc_sessions, "executable_identity", side_effect=[identity, identity, changed]
            ),
            patch.object(hc_sessions.subprocess, "run", return_value=completed),
        ):
            with self.assertRaisesRegex(ValueError, "changed during version verification"):
                hc_sessions.verify_binary(self.binary, NEW, digest, identity)

    def test_exact_name_spelling_required(self):
        old = self.core("Active")
        hc_sessions.restart_exact(self.root, self.binary, "active", "Active", OLD, NEW, "0" * 64)
        self.assertEqual(old.methods, [])

    def test_exact_restart_checks_same_connection_and_replacement(self):
        old = self.core("active", pid=101)
        replacement = []

        def start(path, state, endpoint):
            self.assertEqual((path, state, endpoint), (self.binary, old.state, old.endpoint))
            old.close()
            endpoint.unlink()
            replacement.append(self.core("active", version=NEW, pid=102, reopen=True))

        with (
            patch.object(hc_sessions, "peer_pid", side_effect=[101, 102]),
            patch.object(hc_sessions, "managed_process", return_value=True) as managed,
            patch.object(hc_sessions, "start_replacement", side_effect=start),
        ):
            self.restart_session(old)
        self.assertEqual(old.methods, ["hello", "server.status", "server.restart"])
        self.assertEqual(replacement[0].methods, ["hello", "server.status"])
        self.assertEqual(managed.call_args_list[0].args, (101, self.binary))
        self.assertEqual(managed.call_args_list[1].args, (102, self.binary))
        self.assertEqual(managed.call_args_list[1].kwargs, {"installed": True})

    def test_invalid_name_is_rejected(self):
        with self.assertRaisesRegex(ValueError, "exact session identity"):
            hc_sessions.restart_exact(self.root, self.binary, "../bad", "bad", OLD, NEW, "0" * 64)

    def test_restart_refuses_claimed_pid_mismatch(self):
        old = self.core("active", pid=os.getpid() + 1)
        with patch.object(hc_sessions, "start_replacement") as start:
            with self.assertRaisesRegex(ValueError, "status does not match"):
                self.restart_session(old)
        start.assert_not_called()
        self.assertEqual(old.methods, ["hello", "server.status"])

    def test_restart_does_not_start_on_rejected_or_lost_acknowledgment(self):
        for ack in (False, None):
            old = self.core(f"ack-{ack}", restart_ack=ack)
            with (
                patch.object(hc_sessions, "managed_process", return_value=True),
                patch.object(hc_sessions, "start_replacement") as start,
            ):
                with self.assertRaises(ValueError):
                    self.restart_session(old)
            start.assert_not_called()
            self.assertEqual(old.methods, ["hello", "server.status", "server.restart"])

    def test_restart_does_not_start_if_persistent_identity_changes(self):
        old = self.core(
            "active",
            after_restart=lambda: (old.state / "core.json").write_text('{"id":"changed"}'),
        )
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "state changed during restart"):
                self.restart_session(old)
        start.assert_not_called()

    def test_restart_does_not_start_if_recorded_endpoint_changes(self):
        old = self.core(
            "active",
            after_restart=lambda: (old.state / "core.lock").write_text(
                str(self.home / "other.sock")
            ),
        )
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "state changed during restart"):
                self.restart_session(old)
        start.assert_not_called()

    def test_restart_does_not_start_if_binary_changes(self):
        binary = self.binary
        old = self.core("active", after_restart=lambda: binary.write_text("replaced again"))
        with (
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement") as start,
        ):
            with self.assertRaisesRegex(ValueError, "installed hc changed during the restart"):
                self.restart_session(old)
        start.assert_not_called()

    def test_restart_refuses_unsupported_protocol(self):
        for name, options in (
            ("generation", {"generation": 2}),
            ("method", {"advertised_restart": False}),
        ):
            old = self.core(name, **options)
            with patch.object(hc_sessions, "managed_process", return_value=True):
                with self.assertRaisesRegex(ValueError, "supported restart protocol"):
                    self.restart_session(old)
            self.assertEqual(old.methods, ["hello", "server.status"])

    def test_restart_reports_wrong_replacement_without_retry(self):
        old = self.core("active", pid=101)

        def start(path, state, endpoint):
            old.close()
            endpoint.unlink()
            self.core("active", version=OLD, pid=102, reopen=True)

        with (
            patch.object(hc_sessions, "peer_pid", side_effect=[101, 102]),
            patch.object(hc_sessions, "managed_process", return_value=True),
            patch.object(hc_sessions, "start_replacement", side_effect=start) as launch,
        ):
            with self.assertRaisesRegex(
                ValueError, "replacement Core identity, version or executable"
            ):
                self.restart_session(old)
        launch.assert_called_once()

    def test_replacement_start_uses_explicit_session_and_sanitizes_inherited_selectors(self):
        binary = self.binary
        old = self.core("active")
        selectors = ("HC_TERMINAL_ID", "HC_TERMINAL_SOCKET", "HC_SCOPE", "TMUX", "HERDR_ENV")
        with (
            patch.dict(os.environ, {key: "irrelevant" for key in selectors}),
            patch.object(
                hc_sessions.subprocess, "run", return_value=subprocess.CompletedProcess([], 0)
            ) as run,
        ):
            hc_sessions.start_replacement(binary, old.state, old.endpoint)
        self.assertEqual(run.call_args.args[0], [binary, "server", "status", "--json"])
        env = run.call_args.kwargs["env"]
        self.assertEqual((env["HC_SESSION"], env["HC_SOCKET"]), ("active", str(old.endpoint)))
        self.assertTrue(all(selector not in env for selector in selectors))

    def native_sleeper(self, binary: Path) -> subprocess.Popen:
        """Use a copied native ELF, including on BusyBox and multicall systems."""
        # `sleep` is not necessarily an ELF executable that works when
        # renamed. Copy the running interpreter itself and give it its usual
        # stdlib location, since the test's copy is outside its prefix.
        shutil.copy2("/proc/self/exe", binary)
        process = subprocess.Popen(
            [binary, "-S", "-c", "import time; print('ready', flush=True); time.sleep(60)"],
            env={**os.environ, "PYTHONHOME": f"{sys.base_prefix}:{sys.base_exec_prefix}"},
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
        )
        self.addCleanup(process.stdout.close)
        self.addCleanup(process.wait, timeout=10)
        self.addCleanup(process.terminate)
        ready, _, _ = select.select([process.stdout], [], [], 10)
        self.assertTrue(ready, "copied native executable did not become ready")
        self.assertEqual(process.stdout.readline(), b"ready\n")
        return process

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux executable inode evidence")
    def test_managed_process_accepts_deleted_old_image_but_rejects_it_as_replacement(self):
        binary = self.bin / "managed"
        process = self.native_sleeper(binary)
        self.assertTrue(hc_sessions.managed_process(process.pid, binary, installed=True))
        staged = self.bin / "staged"
        shutil.copy2(binary, staged)
        staged.replace(binary)
        self.assertTrue(hc_sessions.managed_process(process.pid, binary))
        self.assertFalse(hc_sessions.managed_process(process.pid, binary, installed=True))

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux executable inode evidence")
    def test_managed_process_does_not_confuse_literal_deleted_suffix(self):
        binary = self.bin / "managed"
        other = self.bin / "managed (deleted)"
        process = self.native_sleeper(other)
        shutil.copy2(other, binary)
        self.assertFalse(hc_sessions.managed_process(process.pid, binary))

    def test_darwin_deleted_image_uses_kernel_exec_path_for_old_core_only(self):
        binary = self.binary
        with (
            patch.object(hc_sessions.sys, "platform", "darwin"),
            patch.object(hc_sessions.ctypes, "CDLL") as lib,
            patch.object(hc_sessions.ctypes, "get_errno", return_value=errno.ENOENT),
            patch.object(hc_sessions, "darwin_exec_path", return_value=str(binary)) as recorded,
        ):
            lib.return_value.proc_pidpath.return_value = -1
            self.assertTrue(hc_sessions.managed_process(101, binary))
            recorded.assert_called_once_with(101)
            with self.assertRaises(OSError):
                hc_sessions.managed_process(102, binary, installed=True)
            self.assertEqual(recorded.call_count, 1)

    def test_darwin_exec_path_does_not_use_mutable_argv(self):
        record = struct.pack("=i", 1) + b"/other/hc\0\0/managed/hc\0"

        def sysctl(mib, count, buffer, size, *_):
            ctypes.memmove(buffer, record, len(record))
            ctypes.cast(size, ctypes.POINTER(ctypes.c_size_t)).contents.value = len(record)
            return 0

        with (
            patch.object(hc_sessions.ctypes, "CDLL") as lib,
            patch.object(hc_sessions.os, "sysconf", return_value=1024),
        ):
            lib.return_value.sysctl.side_effect = sysctl
            self.assertEqual(hc_sessions.darwin_exec_path(101), "/other/hc")


if __name__ == "__main__":
    unittest.main()
