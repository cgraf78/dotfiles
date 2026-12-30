#!/usr/bin/env python3
"""Verify client-scoped base tmux focus styling through real PTYs."""

from __future__ import annotations

import argparse
import base64
import errno
import fcntl
import json
import os
import pathlib
import pty
import re
import select
import shlex
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest
from collections.abc import Callable
from unittest.mock import Mock, patch

import tmux_version
from copied_bash import copy_bash
from tmux_paths import short_temporary_parent
from tmux_workers import InterruptibleTest, record_server, run_workers, stop_on_signals

RENDER_QUIET_SECONDS = 0.1


def termux_tmux_never_renames() -> bool:
    """Whether automatic rename is known not to run here.

    Under Termux, tmux 3.8 (as packaged in CI's emulator) never marks a task
    window's active pane changed, even after the pane prints output; its log
    reads "active pane not changed" on every check, so the rename that output
    should trigger never runs. The name format itself evaluates correctly, and
    the same case passes with tmux 3.8 on Linux, so no config change can fix
    it. Skip only the name wait there; the rest of the case still runs.
    """
    if "com.termux" not in os.environ.get("PREFIX", ""):
        return False
    version = subprocess.run(["tmux", "-V"], text=True, capture_output=True, check=False).stdout
    match = re.search(r"(\d+)\.(\d+)", version)
    return match is not None and (int(match[1]), int(match[2])) >= (3, 8)


def wait_until(predicate, description: str, timeout: float = 4.0) -> None:
    """Poll authoritative tmux state instead of sleeping for guessed timing."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {description}")


def wait_for_line(path: pathlib.Path, description: str) -> None:
    """Wait for the first whole line of ``path``, not only for the file.

    A shell creates the file of a redirection before the command writes to it.
    """
    wait_until(lambda: path.exists() and path.read_text().endswith("\n"), description)


def set_terminal_size(descriptor: int, rows: int, columns: int) -> None:
    """Set a terminal's size the way a terminal emulator does."""
    fcntl.ioctl(descriptor, termios.TIOCSWINSZ, struct.pack("HHHH", rows, columns, 0, 0))


class Client:
    """One controllable terminal attachment to the isolated tmux server."""

    def __init__(
        self,
        test: LeafStyleTest,
        session: str = "focus",
        size: tuple[int, int] | None = None,
        wait: bool = True,
    ):
        """Attach to session; size is (rows, columns) before tmux starts.

        With wait false the caller expects tmux to refuse the attachment, so
        there is no client entry or first render to wait for.
        """
        self.test = test
        self.status: int | None = None
        self.pid, self.master = pty.fork()
        if self.pid == 0:
            if size is not None:
                set_terminal_size(0, *size)
            os.environ.clear()
            os.environ.update(test.environment)
            os.environ["TERM"] = "xterm-256color"
            os.execvp(
                "tmux",
                ["tmux", "-S", str(test.socket), "attach-session", "-t", session],
            )
        self.tty = ""
        if wait:
            wait_until(self._find_tty, "tmux client attachment")
            self.pump_until_quiet("initial tmux render")

    def _find_tty(self) -> bool:
        listing = self.test.tmux("list-clients", "-F", "#{client_pid} #{client_tty}", check=False)
        for line in listing.stdout.splitlines():
            fields = line.split(maxsplit=1)
            if len(fields) == 2 and fields[0] == str(self.pid):
                tty = fields[1]
                self.tty = tty
                return True
        return False

    def pump(self, duration: float) -> bytes:
        """Drain terminal output while answering Termnav's context query."""
        output = bytearray()
        deadline = time.monotonic() + duration
        while (remaining := deadline - time.monotonic()) > 0:
            ready, _, _ = select.select([self.master], [], [], min(0.02, remaining))
            if not ready:
                continue
            payload = os.read(self.master, 65536)
            if not payload:
                raise EOFError("tmux client closed its terminal while receiving output")
            output.extend(payload)
            if b"\x1b[?996n" in payload:
                os.write(self.master, b"\x1b[?997;1n")
        return bytes(output)

    def drain(self) -> None:
        """Discard bytes already queued before requesting a new render."""
        while select.select([self.master], [], [], 0)[0]:
            try:
                payload = os.read(self.master, 65536)
                if not payload:
                    # macOS and the BSDs can report a closed terminal as EOF.
                    return
                if b"\x1b[?996n" in payload:
                    os.write(self.master, b"\x1b[?997;1n")
            except OSError as error:
                # The client can detach with a query still queued. Reading
                # the closed PTY or replying to that query can raise EIO.
                if error.errno == errno.EIO:
                    return
                raise

    def pump_until_quiet(self, description: str, timeout: float = 2.0) -> bytes:
        """Collect one terminal update until its output has settled."""
        output = bytearray()
        deadline = time.monotonic() + timeout
        quiet_deadline: float | None = None
        while time.monotonic() < deadline:
            ready, _, _ = select.select([self.master], [], [], 0.02)
            if ready:
                payload = os.read(self.master, 65536)
                output.extend(payload)
                quiet_deadline = time.monotonic() + RENDER_QUIET_SECONDS
                if b"\x1b[?996n" in payload:
                    os.write(self.master, b"\x1b[?997;1n")
                continue
            if output and quiet_deadline is not None and time.monotonic() >= quiet_deadline:
                return bytes(output)
        raise AssertionError(f"timed out waiting for {description}: {bytes(output)!r}")

    def redraw(self) -> bytes:
        """Return a fresh full-screen render for this exact tmux client."""
        self.drain()
        self.test.tmux("refresh-client", "-t", self.tty)
        return self.pump_until_quiet("full tmux redraw")

    def redraw_until(
        self,
        matches: Callable[[bytes], bool],
        description: str,
        timeout: float = 4.0,
        *,
        request_redraw: Callable[[], None] | None = None,
    ) -> bytes:
        """Poll real output for a render matching the given condition."""
        self.drain()
        deadline = time.monotonic() + timeout
        received = bytearray()
        receiving = False
        while (remaining := deadline - time.monotonic()) > 0:
            if not receiving:
                if request_redraw is None:
                    self.test.tmux("refresh-client", "-t", self.tty, timeout=remaining)
                else:
                    request_redraw()
            # A refresh can be silent, and a frame can arrive in pieces. Keep
            # the bytes across requests and only evaluate a frame after a
            # quiet window, when a later sequence cannot change its color.
            sample_time = min(RENDER_QUIET_SECONDS, deadline - time.monotonic())
            sample = self.pump(sample_time)
            if sample:
                received.extend(sample)
                receiving = True
                continue
            if receiving and sample_time == RENDER_QUIET_SECONDS:
                rendered = bytes(received)
                if matches(rendered):
                    return rendered
            receiving = False
        raise AssertionError(f"timed out waiting for {description}: {bytes(received)!r}")

    def resize_until_background(
        self,
        expected: tuple[int, int, int],
        description: str,
        timeout: float = 2.0,
    ) -> bytes:
        """Observe the expected pane color in a newly sized terminal.

        A refresh request can be acknowledged without a new terminal frame.
        Resizing invalidates tmux's cached terminal state. For this xterm
        client, the new full-height scroll region identifies bytes produced
        after that invalidation, even when old paint was still queued.
        """
        region = b""

        def resize() -> None:
            nonlocal region
            # Keep the current size as the target through an empty sample.
            # Advancing while its render is pending can leave us perpetually
            # one frame ahead of a slow client.
            if region:
                return
            columns, rows = os.get_terminal_size(self.master)
            rows += 1
            region = f"\x1b[1;{rows}r".encode("ascii")
            self.resize(rows, columns)

        def matches(rendered: bytes) -> bool:
            nonlocal region
            _, marker, frame = rendered.rpartition(region)
            color = self.test.rendered_background(frame) if marker else None
            if color is None:
                return False
            region = b""
            return color == expected

        return self.redraw_until(matches, description, timeout, request_redraw=resize)

    def settle(self, quiet: float = 0.2, timeout: float = 4.0) -> None:
        """Read this terminal until tmux has stopped writing to it."""
        deadline = time.monotonic() + timeout
        last = time.monotonic()
        while time.monotonic() < deadline:
            if select.select([self.master], [], [], 0.02)[0]:
                payload = os.read(self.master, 65536)
                if b"\x1b[?996n" in payload:
                    os.write(self.master, b"\x1b[?997;1n")
                last = time.monotonic()
            elif time.monotonic() - last >= quiet:
                return
        raise AssertionError("timed out waiting for the terminal to settle")

    def resize(self, rows: int, columns: int) -> None:
        """Change the terminal size; the kernel signals tmux as a terminal would."""
        set_terminal_size(self.master, rows, columns)

    def exited(self) -> bool:
        """Service the terminal and report whether the tmux client has exited.

        A client tmux has detached may still be writing its last output, so
        keep draining the terminal or that write could block its exit.
        """
        self.drain()
        if self.pid is None:
            return True
        waited, status = os.waitpid(self.pid, os.WNOHANG)
        if waited != self.pid:
            return False
        self.pid = None
        self.status = os.waitstatus_to_exitcode(status)
        return True

    def send(self, payload: bytes) -> None:
        """Write raw terminal input without asking tmux to synthesize a key."""
        os.write(self.master, payload)

    def set_focus(self, focused: bool) -> None:
        """Send a focus transition and wait for tmux to observe it.

        tmux may legitimately emit no terminal bytes when the requested state
        already matches the client flag.  Waiting for output first therefore
        makes a correct no-op transition look like a timeout.  Poll the
        authoritative flag while continuing to service terminal queries, then
        require a short quiet period so asynchronous hook output is drained
        before the caller performs its next assertion.
        """
        os.write(self.master, b"\x1b[I" if focused else b"\x1b[O")
        expected = "focused" if focused else "unfocused"
        deadline = time.monotonic() + 2.0
        quiet_deadline: float | None = None
        while time.monotonic() < deadline:
            ready, _, _ = select.select([self.master], [], [], 0.02)
            if ready:
                payload = os.read(self.master, 65536)
                quiet_deadline = time.monotonic() + 0.1
                if b"\x1b[?996n" in payload:
                    os.write(self.master, b"\x1b[?997;1n")

            if self.test.client_is_focused(self.tty) is not focused:
                quiet_deadline = None
                continue

            if quiet_deadline is None:
                quiet_deadline = time.monotonic() + 0.1
            elif time.monotonic() >= quiet_deadline:
                return

        raise AssertionError(f"timed out waiting for {expected} client flag")

    def close(self) -> None:
        """Release the terminal before bounded reaping of its owned child."""
        master, self.master = self.master, -1
        close_error = None
        if master >= 0:
            try:
                os.close(master)
            except OSError as error:
                if error.errno != errno.EBADF:
                    close_error = error
        # On macOS an exiting session leader can wait for tty output to drain.
        # A publisher may still hold the slave: keeping its undrained master
        # open while waitpid blocks creates a cleanup deadlock, even after KILL.
        pid = self.pid
        if pid is not None:

            def reaped() -> bool:
                try:
                    waited, _ = os.waitpid(pid, os.WNOHANG)
                except ChildProcessError:
                    waited = pid
                if waited == pid:
                    self.pid = None
                    return True
                return False

            for action in (signal.SIGTERM, signal.SIGKILL):
                if reaped():
                    break
                try:
                    os.kill(pid, action)
                except ProcessLookupError:
                    pass
                deadline = time.monotonic() + 2
                while time.monotonic() < deadline:
                    if reaped():
                        break
                    time.sleep(0.02)
                if self.pid is None:
                    break
            else:
                if not reaped():
                    raise AssertionError(f"owned terminal child {pid} did not exit after KILL")
        if close_error is not None:
            raise close_error


class ClientDrainTest(unittest.TestCase):
    """Cover a terminal disappearing between reading a query and answering it."""

    def test_exited_reaps_client_when_its_terminal_closes_before_the_reply(self) -> None:
        client = Client.__new__(Client)
        client.pid, client.master = 42, 3
        with (
            patch.object(select, "select", return_value=([client.master], [], [])),
            patch.object(os, "read", return_value=b"\x1b[?996n"),
            patch.object(os, "write", side_effect=OSError(errno.EIO, "terminal closed")) as reply,
            patch.object(os, "waitpid", return_value=(42, 0)),
        ):
            self.assertTrue(client.exited())
        reply.assert_called_once_with(client.master, b"\x1b[?997;1n")
        self.assertIsNone(client.pid)
        self.assertEqual(0, client.status)

    def test_drain_reports_unexpected_write_errors(self) -> None:
        client = Client.__new__(Client)
        client.master = 3
        with (
            patch.object(select, "select", return_value=([client.master], [], [])),
            patch.object(os, "read", return_value=b"\x1b[?996n"),
            patch.object(os, "write", side_effect=OSError(errno.EBADF, "invalid descriptor")),
        ):
            with self.assertRaises(OSError) as failure:
                client.drain()
        self.assertEqual(errno.EBADF, failure.exception.errno)


class ClientCloseTest(unittest.TestCase):
    """Keep teardown bounded even when a terminal's output queue is full."""

    def test_backpressured_pty_closes_before_reaping(self) -> None:
        ready_read, ready_write = os.pipe()
        pid, master = pty.fork()
        if pid == 0:
            os.close(ready_read)
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            os.set_blocking(1, False)
            try:
                while True:
                    os.write(1, b"x" * 65536)
            except BlockingIOError:
                os.write(ready_write, b"ready")
            os.close(ready_write)
            os.set_blocking(1, True)
            try:
                while True:
                    os.write(1, b"x" * 65536)
            except OSError:
                os._exit(0)
        os.close(ready_write)
        client = Client.__new__(Client)
        client.pid, client.master = pid, master
        waitpid = os.waitpid
        try:
            self.assertTrue(select.select([ready_read], [], [], 4)[0], "PTY never filled")
            self.assertEqual(b"ready", os.read(ready_read, 5))

            def checked_reap(child: int, options: int) -> tuple[int, int]:
                # The real saturated PTY reproduces the macOS exit-drain
                # boundary. Check ordering without hanging older cleanup code.
                with self.assertRaises(OSError) as closed:
                    os.fstat(master)
                self.assertEqual(errno.EBADF, closed.exception.errno)
                self.assertEqual(os.WNOHANG, options, "every reap must stay bounded")
                return waitpid(child, options)

            with patch.object(os, "waitpid", side_effect=checked_reap):
                client.close()
            self.assertIsNone(client.pid)
            self.assertEqual(-1, client.master)
            client.close()
        finally:
            os.close(ready_read)
            if client.master >= 0:
                os.close(client.master)
                client.master = -1
            try:
                waited, _ = waitpid(pid, os.WNOHANG)
            except ChildProcessError:
                waited = pid
            if waited == 0:
                os.kill(pid, signal.SIGKILL)
                wait_until(lambda: waitpid(pid, os.WNOHANG)[0] == pid, "owned PTY reaped")

    def test_already_closed_master_and_reaped_child_are_safe(self) -> None:
        master, writer = os.pipe()
        os.close(master)
        os.close(writer)
        client = Client.__new__(Client)
        client.pid, client.master = 42, master
        with (
            patch.object(os, "waitpid", side_effect=ChildProcessError),
            patch.object(os, "kill") as kill,
        ):
            client.close()
            client.close()
        kill.assert_not_called()

    def test_master_close_error_still_reaps_before_reporting(self) -> None:
        master, writer = os.pipe()
        os.close(writer)
        client = Client.__new__(Client)
        client.pid, client.master = 42, master
        try:
            with (
                patch.object(os, "close", side_effect=OSError(errno.EIO, "close failed")),
                patch.object(os, "waitpid", return_value=(42, 0)),
                patch.object(os, "kill") as kill,
            ):
                with self.assertRaises(OSError) as failure:
                    client.close()
            self.assertEqual(errno.EIO, failure.exception.errno)
            self.assertIsNone(client.pid)
            self.assertEqual(-1, client.master)
            kill.assert_not_called()
        finally:
            os.close(master)

    def test_final_reap_has_a_deadline(self) -> None:
        master, writer = os.pipe()
        os.close(writer)
        client = Client.__new__(Client)
        client.pid, client.master = 42, master
        ticks = iter(range(100))
        with (
            patch.object(os, "waitpid", return_value=(0, 0)) as reap,
            patch.object(os, "kill"),
            patch.object(time, "monotonic", side_effect=lambda: next(ticks)),
            patch.object(time, "sleep"),
        ):
            with self.assertRaisesRegex(AssertionError, "did not exit"):
                client.close()
        self.assertTrue(reap.call_args_list)
        self.assertTrue(all(call.args[1] == os.WNOHANG for call in reap.call_args_list))


class LeafStyleTest(InterruptibleTest):
    """Check rendering and key dispatch in an isolated real tmux client."""

    config: pathlib.Path
    focus: pathlib.Path | None
    clip: pathlib.Path | None
    prompt: pathlib.Path | None

    def setUp(self) -> None:
        # macOS limits Unix socket paths to roughly 104 bytes. `dot test`
        # intentionally nests TMPDIR below an isolated suite root, so adding a
        # descriptive fixture directory there can exceed the kernel limit
        # before tmux starts. Prefer the conventional short temporary root when
        # it exists; Termux and other platforms without /tmp keep their native
        # tempfile location.
        self.temporary = tempfile.TemporaryDirectory(
            prefix="dot-focus-",
            dir=os.environ.get("DOT_TEST_TMUX_WORKER_ROOT") or short_temporary_parent(),
        )
        self.root = pathlib.Path(self.temporary.name)
        # The production config interpolates this path into several run-shell
        # commands. Keeping whitespace in the fixture makes every real-client
        # test exercise tmux's q: quoting instead of only checking the common
        # whitespace-free /tmp path.
        self.socket = self.root / "tmux socket.sock"
        self.clients: list[Client] = []
        # unittest does not call tearDown when startup fails. Register cleanup
        # before the server/client launch so a timeout cannot leave fixtures.
        self.addCleanup(self.cleanup)
        self.environment = os.environ.copy()
        inherited_scope = (
            "TMUX",
            "TMUX_PANE",
            "TERMNAV_PARENT_RELAY",
            "TERMNAV_TMUX_SESSION",
        )
        for variable in inherited_scope:
            self.environment.pop(variable, None)
        self.environment["XDG_RUNTIME_DIR"] = str(self.root)
        self.tmux(
            "-f",
            str(self.config),
            "new-session",
            "-d",
            "-s",
            "focus",
            "sleep",
            "300",
        )
        self.server_pid = int(self.tmux("display-message", "-p", "#{pid}").stdout)
        record_server(self.socket, self.server_pid)
        self.active = self.tmux("display-message", "-p", "#{pane_id}").stdout.strip()
        self.inactive = self.tmux(
            "split-window", "-d", "-P", "-F", "#{pane_id}", "sleep", "300"
        ).stdout.strip()

    def cleanup(self) -> None:
        """Release all invocation-owned processes, including partial startup."""
        errors: list[Exception] = []
        for client in reversed(self.clients):
            try:
                client.close()
            except Exception as error:
                errors.append(error)
        try:
            self.tmux("kill-server", check=False)
        except Exception as error:
            errors.append(error)
        finally:
            # A server stuck in a regression answers no kill-server and would
            # outlive the suite at full CPU, so kill the process this test
            # started. The server daemonizes, so its pid can be reused once it
            # exits: kill it only while its command line names our socket.
            pid = getattr(self, "server_pid", None)
            if pid is not None and self.owns_server(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            self.temporary.cleanup()
        if errors:
            raise AssertionError(f"owned fixture cleanup failed: {errors}")

    def owns_server(self, pid: int) -> bool:
        """Return whether pid is still this test's tmux server."""
        try:
            result = subprocess.run(
                ["ps", "-o", "args=", "-p", str(pid)], text=True, capture_output=True, check=False
            )
        except OSError:
            # Without ps there is no way to tell, so leave the process alone.
            return False
        return str(self.socket) in result.stdout

    def tmux(
        self, *arguments: str, check: bool = True, timeout: float = 10
    ) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["tmux", "-S", str(self.socket), *arguments],
            env=self.environment,
            text=True,
            capture_output=True,
            check=check,
            timeout=timeout,
        )

    def client_is_focused(self, tty: str) -> bool | None:
        listing = self.tmux("list-clients", "-F", "#{client_tty} #{client_flags}", check=False)
        for line in listing.stdout.splitlines():
            fields = line.split(maxsplit=1)
            if len(fields) == 2 and fields[0] == tty:
                flags = fields[1]
                return "focused" in flags.split(",")
        return None

    def expand(self, tty: str, pane: str, option: str) -> str:
        # -u keeps UTF-8 labels intact where the suite runs without a UTF-8
        # locale, as some CI images do.
        return self.tmux(
            "-u",
            "display-message",
            "-c",
            tty,
            "-p",
            "-t",
            pane,
            f"#{{E:{option}}}",
        ).stdout.strip()

    def hook(self, name: str) -> str:
        """Return the parsed global hook exactly as tmux will execute it."""
        return self.tmux("show-hooks", "-g", name).stdout.strip()

    def claim_child(self) -> None:
        """Apply the pane state that Termnav publishes for a focused child."""
        if self.focus is not None:
            subprocess.run(
                [
                    str(self.focus),
                    "claim",
                    "--parent-tmux",
                    str(self.socket),
                    "--parent-pane",
                    self.active,
                    "--token",
                    "0123456789abcdef01234567",
                    "--lease-ms",
                    "30000",
                ],
                env=self.environment,
                check=True,
            )
            return
        inactive_style = self.tmux(
            "show-options",
            "-gqv",
            "@termnav_inactive_style",
        ).stdout.strip()
        self.tmux(
            "set-option",
            "-p",
            "-t",
            self.active,
            "window-active-style",
            inactive_style,
        )
        self.tmux(
            "set-option",
            "-p",
            "-t",
            self.active,
            "@termnav_child_focus",
            "0123456789abcdef01234567:9999999999999999",
        )

    def release_child(self) -> None:
        """Restore inherited pane styling after the simulated child releases."""
        if self.focus is not None:
            subprocess.run(
                [
                    str(self.focus),
                    "release",
                    "--parent-tmux",
                    str(self.socket),
                    "--parent-pane",
                    self.active,
                    "--token",
                    "0123456789abcdef01234567",
                ],
                env=self.environment,
                check=True,
            )
            return
        self.tmux("set-option", "-pu", "-t", self.active, "window-active-style")
        self.tmux("set-option", "-pu", "-t", self.active, "@termnav_child_focus")

    def sync_client(self, client: Client) -> None:
        """Reconcile client focus through Termnav or its documented contract."""
        if self.focus is not None:
            subprocess.run(
                [
                    str(self.focus),
                    "sync",
                    "--tmux-socket",
                    str(self.socket),
                    "--client-pid",
                    str(client.pid),
                    "--client-tty",
                    client.tty,
                ],
                env=self.environment,
                check=True,
            )
            return
        if self.client_is_focused(client.tty):
            self.tmux("set-option", "-pu", "-t", self.active, "window-active-style")
            self.tmux("set-option", "-pu", "-t", self.active, "@termnav_client_unfocused")
            return
        inactive_style = self.tmux(
            "show-options",
            "-gqv",
            "@termnav_inactive_style",
        ).stdout.strip()
        self.tmux(
            "set-option",
            "-p",
            "-t",
            self.active,
            "window-active-style",
            inactive_style,
        )
        self.tmux(
            "set-option",
            "-p",
            "-t",
            self.active,
            "@termnav_client_unfocused",
            "1",
        )

    def rendered_background(self, payload: bytes) -> tuple[int, int, int] | None:
        """Read the last true-color background painted during a full redraw."""
        pattern = re.compile(rb"\x1b\[48(?:(?:;2;(\d+);(\d+);(\d+))|(?::2::(\d+):(\d+):(\d+)))m")
        matches = list(pattern.finditer(payload))
        if not matches:
            return None
        groups = matches[-1].groups()
        components = groups[:3] if groups[0] is not None else groups[3:]
        red, green, blue = (int(component) for component in components)
        return red, green, blue

    def test_focus_hooks_are_client_scoped_and_ignore_control_mode(self) -> None:
        stop_hooks = self.hook("client-focus-out") + "\n" + self.hook("client-detached")
        sync_hooks = (
            self.hook("after-select-pane")
            + "\n"
            + self.hook("after-select-window")
            + "\n"
            + self.hook("client-session-changed")
        )
        # Notification hooks can expand #{client_*} for another client, so they
        # name the client that raised them, and do nothing when none is named.
        client = "--client-name #{q:hook_client}"
        guard = "#{!=:#{hook_client},}"
        for name in (
            "client-attached",
            "client-focus-in",
            "client-focus-out",
            "client-detached",
            "client-session-changed",
        ):
            # Check each hook on its own so one reverted hook cannot hide
            # behind another; client-attached[100] is the separate context hook.
            hook = "\n".join(line for line in self.hook(name).splitlines() if "tmux focus" in line)
            with self.subTest(hook=name):
                self.assertIn(f"--tmux-socket #{{q:socket_path}} {client}", hook)
                self.assertIn(guard, hook)
        # Command hooks run with the invoking client, so its identity is exact.
        command_hooks = self.hook("after-select-pane") + "\n" + self.hook("after-select-window")
        self.assertIn("#{==:#{client_control_mode},0}", command_hooks)
        self.assertIn("--client-pid #{client_pid}", command_hooks)
        self.assertIn("--client-tty #{q:client_tty}", command_hooks)
        # tmux reports a client that creates its session as changed, not attached.
        for name in ("client-attached", "client-focus-in", "client-session-changed"):
            with self.subTest(starts=name):
                self.assertIn("termnav tmux focus watch", self.hook(name))
        # A client that only switches has a publisher, or none while unfocused.
        self.assertIn("#{==:#{client_last_session},}", self.hook("client-session-changed"))
        self.assertIn("termnav tmux focus stop", stop_hooks)
        self.assertIn("termnav tmux focus sync", sync_hooks)
        self.assertIn("#{!=:#{@termnav_client_unfocused},}", sync_hooks)

    def test_styles_follow_each_client_and_child_claim(self) -> None:
        first = Client(self)
        self.clients.append(first)
        second = Client(self)
        self.clients.append(second)
        first.set_focus(True)
        second.set_focus(False)

        self.assertEqual(
            "bg=#021c30",
            self.expand(first.tty, self.active, "window-active-style"),
        )
        self.assertEqual(
            "fg=cyan,bold",
            self.expand(first.tty, self.active, "pane-active-border-style"),
        )
        self.assertNotIn(
            "#[fg=#898989]",
            self.expand(first.tty, self.active, "pane-border-format"),
        )

        self.assertEqual(
            "bg=#021c30",
            self.expand(second.tty, self.active, "window-active-style"),
        )
        self.assertEqual(
            "fg=#333333",
            self.expand(second.tty, self.active, "pane-active-border-style"),
        )
        self.assertIn(
            "#[fg=#898989]",
            self.expand(second.tty, self.active, "pane-border-format"),
        )

        self.claim_child()
        self.assertEqual(
            "bg=#010d17",
            self.expand(first.tty, self.active, "window-active-style"),
        )
        self.assertEqual(
            "fg=#333333",
            self.expand(first.tty, self.active, "pane-active-border-style"),
        )
        self.assertIn(
            "#[fg=#898989]",
            self.expand(first.tty, self.active, "pane-border-format"),
        )

        self.release_child()
        second.set_focus(True)
        self.assertEqual(
            "bg=#021c30",
            self.expand(second.tty, self.active, "window-active-style"),
        )
        self.assertEqual(
            "bg=#010d17",
            self.expand(second.tty, self.inactive, "window-style"),
        )

    def pending(self, pane: str) -> str:
        return self.tmux("show-options", "-pqv", "-t", pane, "@term_notify_pending").stdout.strip()

    def program_argv(self, name: str, script: str = "sleep 300; :") -> list[str]:
        """Return the arguments of a program that reports as NAME.

        SCRIPT must keep bash itself in the foreground: the default's trailing
        no-op stops bash from exec-ing sleep in its place.

        tmux runs separate arguments directly, but a single command string
        through a shell. Until that shell gives way the pane is one at a shell
        prompt, where a waiting, blocked or busy mark does not show. So a test
        that marks a new pane starts it with separate arguments.

        Fixture panes sleep 300 seconds, not 30: under a full parallel
        `dot test` on a loaded host, the dozens of tmux invocations between
        creating a marked session and asserting on it can outlast 30
        seconds, and the pane (with its mark) then vanishes mid-test.
        Cleanup kills the server, so the longer sleep only bounds orphans.
        """
        tools = self.root / "programs"
        tools.mkdir(exist_ok=True)
        program = tools / name
        if not program.exists():
            copy_bash(program)
        return [str(program), "-c", script]

    def program_command(self, name: str, script: str = "sleep 300; :") -> str:
        """Return program_argv as one command string, which tmux runs in a shell."""
        return shlex.join(self.program_argv(name, script))

    def program_pane(self, name: str, *, window: bool = False) -> str:
        """Start a pane whose foreground command reports as NAME.

        The program is a copy of bash, so pane_current_command reports the
        copy's name on every platform, and the trailing no-op keeps bash from
        exec-ing sleep in its place.
        """
        command = self.program_argv(name)
        if window:
            created = self.tmux("new-window", "-d", "-P", "-F", "#{pane_id}", *command)
        else:
            created = self.tmux(
                "split-window", "-d", "-t", self.active, "-P", "-F", "#{pane_id}", *command
            )
        pane = created.stdout.strip()
        self.assertRegex(pane, r"^%[0-9]+$", "tmux returned no pane id")
        wait_until(
            lambda: (
                self.tmux(
                    "display-message", "-p", "-t", pane, "#{pane_current_command}"
                ).stdout.strip()
                == name
            ),
            f"{name} becomes the pane's foreground command",
        )
        return pane

    def test_pending_panes_are_marked_until_visited(self) -> None:
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        tab = "window-status-current-format"

        # An agent beside the focused pane finished a turn: its border and the
        # current tab both show a green dot. The legacy value 1 means done.
        for value in ("done", "1"):
            with self.subTest(value=value):
                self.tmux("set-option", "-p", "-t", self.inactive, "@term_notify_pending", value)
                self.assertIn(
                    "#22da6e", self.expand(client.tty, self.inactive, "pane-border-format")
                )
                self.assertIn("#22da6e]●", self.expand(client.tty, self.active, tab))
                self.assertNotIn("●", self.expand(client.tty, self.active, "pane-border-format"))

        # Visiting the pane acknowledges it.
        self.tmux("select-pane", "-t", self.inactive)
        wait_until(lambda: self.pending(self.inactive) == "", "pending cleared on focus-in")
        self.assertNotIn("●", self.expand(client.tty, self.inactive, tab))

        # A pane that notified while focused is not advertised, and leaving
        # it does not light it up.
        self.tmux("set-option", "-p", "-t", self.inactive, "@term_notify_pending", "done")
        self.assertNotIn("●", self.expand(client.tty, self.inactive, tab))
        self.assertNotIn("●", self.expand(client.tty, self.inactive, "pane-border-format"))
        self.tmux("select-pane", "-t", self.active)
        wait_until(lambda: self.pending(self.inactive) == "", "pending cleared on focus-out")

        # While the terminal is unfocused the active pane is not being looked
        # at, so it shows as pending until the terminal regains focus.
        client.set_focus(False)
        self.tmux("set-option", "-p", "-t", self.active, "@term_notify_pending", "done")
        self.assertIn("●", self.expand(client.tty, self.active, "pane-border-format"))
        client.set_focus(True)
        wait_until(lambda: self.pending(self.active) == "", "pending cleared on refocus")

        # A failed command in the side pane carries a red dot and its exit
        # status until visited.
        self.tmux("set-option", "-p", "-t", self.inactive, "@term_notify_exit_status", "2")
        self.tmux("set-option", "-p", "-t", self.inactive, "@term_notify_pending", "done")
        self.assertIn(
            "#ff5370,bold]● exit 2", self.expand(client.tty, self.inactive, "pane-border-format")
        )
        self.assertIn("#ff5370]●", self.expand(client.tty, self.active, tab))
        self.assertNotIn("#22da6e", self.expand(client.tty, self.active, tab))
        # Check drawn colors, not just format strings: the dot sits on the bar
        # background inside the blue current tab, and the reset after it must
        # restore the tab's own style. pop-default alone does not reset the
        # drawing style, and nested pushes overwrite tmux's own.
        self.tmux(
            "set-window-option", "window-status-current-style", "fg=#123456,bg=#234567,underscore"
        )
        self.tmux("set-window-option", tab, "BEFORE#{E:@window_marker} AFTER")
        rendered = client.redraw()
        # A client without a UTF-8 locale (Alpine CI) draws the dot as tmux's
        # "_" placeholder; the colors around it are what this checks.
        drawn = re.search(rb"BEFORE(.*?)(?:\xe2\x97\x8f|_)(.*?) AFTER", rendered, re.DOTALL)
        self.assertIsNotNone(drawn, repr(rendered))
        self.assertRegex(drawn.group(1), rb"\x1b\[(?:[0-9;:]*;)?38(?:;2;255;83;112|:2::255:83:112)")
        self.assertRegex(drawn.group(1), rb"\x1b\[(?:[0-9;:]*;)?48(?:;2;11;41;66|:2::11:41:66)")
        self.assertRegex(drawn.group(2), rb"\x1b\[(?:[0-9;:]*;)?38(?:;2;18;52;86|:2::18:52:86)")
        self.assertRegex(drawn.group(2), rb"\x1b\[(?:[0-9;:]*;)?48(?:;2;35;69;103|:2::35:69:103)")
        # The current tab is underlined but its dots are not: the underline
        # stops before the dot and resumes for the rest of the tab.
        self.assertRegex(drawn.group(1), rb"\x1b\[(?:0|24)?m|\x1b\[[0-9;:]*;24m")
        self.assertRegex(drawn.group(2), rb"\x1b\[(?:[0-9;:]*;)?4(?:;|:|m)")
        self.tmux("select-pane", "-t", self.inactive)
        wait_until(lambda: self.pending(self.inactive) == "", "failed command acknowledged")
        wait_until(
            lambda: (
                not self.tmux(
                    "show-options", "-pqv", "-t", self.inactive, "@term_notify_exit_status"
                ).stdout.strip()
            ),
            "acknowledged failure status cleared",
        )
        self.assertNotIn("exit", self.expand(client.tty, self.inactive, "pane-border-format"))

    def test_attention_predicates_keep_the_publisher_invariants(self) -> None:
        """term-pane-state rejects a whole snapshot if a pane breaks these."""
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        shell = self.program_pane("zsh")
        predicates = "#{E:@pane_pending}#{E:@pane_waiting}#{E:@pane_failed}#{E:@pane_busy}"
        for pane, seen, at_shell in (
            (self.active, True, False),
            (self.inactive, False, False),
            (shell, False, True),
        ):
            for kind in ("", "1", "done", "waiting", "blocked", "later"):
                for exit_status in ("", "2"):
                    for busy in ("", "1"):
                        for option, value in (
                            ("@term_notify_pending", kind),
                            ("@term_notify_exit_status", exit_status),
                            ("@term_busy", busy),
                        ):
                            if value:
                                self.tmux("set-option", "-p", "-t", pane, option, value)
                            else:
                                self.tmux("set-option", "-pu", "-t", pane, option)
                        sticky = kind in ("waiting", "blocked")
                        marked = bool(kind) and not (sticky and at_shell) and not seen
                        failed = marked and (
                            kind == "blocked" or (not sticky and bool(exit_status))
                        )
                        waiting = marked and kind == "waiting"
                        expected = "".join(
                            "1" if flag else "0"
                            for flag in (marked, waiting, failed, busy and not at_shell)
                        )
                        context = (
                            f"{pane} seen={seen} shell={at_shell} {kind!r} {exit_status!r} {busy!r}"
                        )
                        with self.subTest(context=context):
                            # The publisher's two views: the client's own
                            # pane, and list-panes without client context.
                            self.assertEqual(
                                expected,
                                self.tmux(
                                    "display-message",
                                    "-c",
                                    client.tty,
                                    "-p",
                                    "-t",
                                    pane,
                                    predicates,
                                ).stdout.strip(),
                            )
                            if not seen:
                                listed = self.tmux(
                                    "list-panes", "-s", "-F", f"#{{pane_id}} {predicates}"
                                ).stdout.split()
                                self.assertEqual(expected, listed[listed.index(pane) + 1])
            for option in ("@term_notify_pending", "@term_notify_exit_status", "@term_busy"):
                self.tmux("set-option", "-pu", "-t", pane, option)

    def test_a_glance_keeps_attention_that_needs_an_action(self) -> None:
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        tab = "window-status-current-format"
        agent = self.program_pane("claude")
        sandboxed = self.program_pane("bwrap")

        # A waiting agent is yellow and a blocked one red, beside the pane you
        # are in. A visit hides the dot only while you look.
        for kind, color in (("waiting", "#ffcb6b"), ("blocked", "#ff5370")):
            with self.subTest(kind=kind):
                self.tmux("set-option", "-p", "-t", agent, "@term_notify_pending", kind)
                self.assertIn(
                    f"{color},bold]●", self.expand(client.tty, agent, "pane-border-format")
                )
                self.assertNotIn("exit", self.expand(client.tty, agent, "pane-border-format"))
                self.assertIn(f"{color}]●", self.expand(client.tty, self.active, tab))
                self.tmux("select-pane", "-t", agent)
                wait_until(
                    lambda: (
                        self.tmux(
                            "display-message", "-c", client.tty, "-p", "#{pane_id}"
                        ).stdout.strip()
                        == agent
                    ),
                    "the agent pane is selected",
                )
                client.pump(0.1)
                self.assertEqual(kind, self.pending(agent))
                self.assertNotIn("●", self.expand(client.tty, agent, tab))
                self.assertEqual("0", self.expand(client.tty, agent, "@pane_pending"))
                self.tmux("select-pane", "-t", self.active)
                client.pump(0.1)
                self.assertEqual(kind, self.pending(agent))
                self.assertIn(f"{color}]●", self.expand(client.tty, self.active, tab))

        # Focus-out acknowledges the pane losing focus, never the one gaining
        # it: a hook that resolved the wrong pane would leave the done mark
        # behind and clear the waiting agent instead.
        self.tmux("set-option", "-p", "-t", agent, "@term_notify_pending", "waiting")
        self.tmux("set-option", "-p", "-t", self.active, "@term_notify_pending", "done")
        self.tmux("set-option", "-p", "-t", self.active, "@term_notify_exit_status", "3")
        self.tmux("select-pane", "-t", agent)
        wait_until(lambda: self.pending(self.active) == "", "focus-out clears the pane it leaves")
        wait_until(
            lambda: (
                not self.tmux(
                    "show-options", "-pqv", "-t", self.active, "@term_notify_exit_status"
                ).stdout.strip()
            ),
            "focus-out clears the exit status it leaves",
        )
        self.assertEqual("waiting", self.pending(agent))
        # And focus-in on a done pane clears it while leaving a sticky one.
        self.tmux("set-option", "-p", "-t", self.active, "@term_notify_pending", "done")
        self.tmux("select-pane", "-t", self.active)
        wait_until(lambda: self.pending(self.active) == "", "focus-in clears a done pane")
        self.assertEqual("waiting", self.pending(agent))

        # A sandboxed agent reports its wrapper's name; its sticky mark stays.
        self.tmux("set-option", "-p", "-t", sandboxed, "@term_notify_pending", "waiting")
        self.tmux("select-pane", "-t", sandboxed)
        self.tmux("select-pane", "-t", self.active)
        client.pump(0.1)
        self.assertEqual("waiting", self.pending(sandboxed))

        # Another window's waiting agent survives selecting that window too.
        background = self.program_pane("codex", window=True)
        self.tmux("set-option", "-p", "-t", background, "@term_notify_pending", "blocked")
        self.assertIn("#ff5370]●", self.expand(client.tty, background, "window-status-format"))
        self.tmux("select-window", "-t", background)
        self.tmux("last-window")
        client.pump(0.1)
        self.assertEqual("blocked", self.pending(background))

    def test_sticky_attention_ends_with_its_agent(self) -> None:
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        tab = "window-status-current-format"

        # A pane back at its shell cannot still run the agent that is waiting
        # or blocked, so the mark shows nothing there, and a visit clears it.
        shell = self.program_pane("zsh")
        for kind in ("waiting", "blocked"):
            with self.subTest(kind=kind):
                self.tmux("set-option", "-p", "-t", shell, "@term_notify_pending", kind)
                self.assertNotIn("●", self.expand(client.tty, shell, "pane-border-format"))
                self.assertNotIn("●", self.expand(client.tty, self.active, tab))
                self.assertEqual("0", self.expand(client.tty, shell, "@pane_pending"))
                self.tmux("select-pane", "-t", shell)
                wait_until(lambda: self.pending(shell) == "", "a visit clears the agent's leftover")
                self.tmux("select-pane", "-t", self.active)

        # Another program that is not an agent shows a leftover until a visit
        # clears it; a later vim in that pane shows nothing.
        program = self.program_pane("vim")
        self.tmux("set-option", "-p", "-t", program, "@term_notify_pending", "waiting")
        self.assertIn("#ffcb6b]●", self.expand(client.tty, self.active, tab))
        self.tmux("select-pane", "-t", program)
        wait_until(lambda: self.pending(program) == "", "a visit clears a non-agent's mark")
        self.tmux("select-pane", "-t", self.active)
        self.assertNotIn("●", self.expand(client.tty, self.active, tab))
        self.assertNotIn("●", self.expand(client.tty, program, "pane-border-format"))

    def test_background_window_agents_mark_their_tab(self) -> None:
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        # An agent alone in a background window is that window's active pane,
        # which the focused-leaf predicate alone would treat as being looked at.
        background = self.tmux(
            "new-window", "-d", "-P", "-F", "#{pane_id}", "sleep", "30"
        ).stdout.strip()
        self.tmux("set-option", "-p", "-t", background, "@term_notify_pending", "1")
        self.assertEqual("1", self.expand(client.tty, background, "@pane_pending"))
        self.assertIn("#22da6e]●", self.expand(client.tty, background, "window-status-format"))
        # A busy agent there is blue only while it shows no attention.
        self.tmux("set-option", "-p", "-t", background, "@term_busy", "1")
        self.assertNotIn("#82aaff", self.expand(client.tty, background, "window-status-format"))
        self.tmux("set-option", "-p", "-t", background, "@term_notify_pending", "waiting")
        self.assertEqual("1", self.expand(client.tty, background, "@pane_waiting"))
        self.assertIn("#ffcb6b]●", self.expand(client.tty, background, "window-status-format"))
        self.tmux("set-option", "-p", "-t", background, "@term_notify_pending", "1")
        self.tmux("select-window", "-t", background)
        wait_until(lambda: self.pending(background) == "", "pending cleared on window visit")
        # The visited agent is still working: its own tab now shows blue.
        self.assertIn(
            "#82aaff]●", self.expand(client.tty, background, "window-status-current-format")
        )

    def test_another_focused_client_does_not_strand_a_mark(self) -> None:
        first = Client(self)
        self.clients.append(first)
        # The second client never reports focus, like an idle second machine,
        # so it keeps the active pane focused server-wide and the first
        # client's return fires no pane-focus transition.
        second = Client(self)
        self.clients.append(second)
        first.set_focus(False)
        self.tmux("set-option", "-p", "-t", self.active, "@term_notify_pending", "1")
        self.assertIn("●", self.expand(first.tty, self.active, "pane-border-format"))
        first.set_focus(True)
        wait_until(lambda: self.pending(self.active) == "", "pending cleared on client refocus")

    def stub_session_publisher(self):
        """Install a term-pane-state that records session publishes.

        The status job uses the --client form, so only hook publishes are
        recorded. The stub fails noisily: a background run-shell would print
        its output into a pane unless the hook discards it. Returns a reader
        of the recorded argument lists.
        """
        publisher = self.root / "publisher"
        publisher.mkdir()
        published = self.root / "published"
        stub = publisher / "term-pane-state"
        stub.write_text(
            "#!/bin/sh\n"
            'case " $* " in *" --session "*) printf "%s\\n" "$*" >>'
            + shlex.quote(str(published))
            + " ;; esac\necho noise\necho noise >&2\nexit 1\n"
        )
        stub.chmod(0o700)
        self.tmux("set-environment", "-g", "PATH", f"{publisher}:{self.environment['PATH']}")

        def runs() -> list[str]:
            try:
                return published.read_text().splitlines()
            except FileNotFoundError:
                return []

        return runs

    def attach_published(self, runs) -> Client:
        """Attach a client and wait for the publish that this starts.

        It runs in the background. On a busy machine it could end so late that
        it counts for the first change of a test.
        """
        before = len(runs())
        client = Client(self)
        self.clients.append(client)
        wait_until(lambda: len(runs()) > before, "publish on attach")
        return client

    def test_view_changes_publish_their_session_at_once(self) -> None:
        """The terminal's attention must not wait for the deduplicated status job."""
        runs = self.stub_session_publisher()

        def publishes(session: str, description: str, change) -> None:
            before = len(runs())
            change()
            wait_until(lambda: len(runs()) > before, description, timeout=2.0)
            self.assertEqual({f"--socket {self.socket} --session {session}"}, set(runs()[before:]))

        def stays_quiet(description: str, change) -> None:
            before = len(runs())
            change()
            time.sleep(0.5)
            self.assertEqual(before, len(runs()), description)

        client = self.attach_published(runs)

        def modes() -> list[str]:
            listing = self.tmux("list-panes", "-a", "-F", "#{pane_id} #{pane_mode}").stdout
            return [line.split()[0] for line in listing.splitlines() if len(line.split()) > 1]

        # The fixture HOME has none of the config's startup helpers, whose
        # load-time run-shell failures already opened view mode; start clean.
        for pane in modes():
            self.tmux("send-keys", "-t", pane, "-X", "cancel")
        self.assertEqual([], modes())
        session = self.tmux("display-message", "-p", "#{session_id}").stdout.strip()
        self.tmux("new-window", "-d", "-t", "focus:", "sleep 30")
        # Termnav switches tabs with next-window from its own tmux client.
        # Without a marked pane, focus cannot change any snapshot: no process.
        stays_quiet("unmarked next-window", lambda: self.tmux("next-window", "-t", "focus"))
        stays_quiet("unmarked select-window", lambda: self.tmux("select-window", "-t", "focus:^"))
        stays_quiet("unmarked select-pane", lambda: self.tmux("select-pane", "-t", self.inactive))
        # A mark in a window these switches never visit keeps the guard true.
        marked = self.tmux(
            "new-window", "-d", "-P", "-F", "#{pane_id}", "-t", "focus:", "sleep 30"
        ).stdout.strip()
        self.tmux("set-option", "-p", "-t", marked, "@term_notify_pending", "done")
        publishes(
            session, "publish on next-window", lambda: self.tmux("next-window", "-t", "focus")
        )
        publishes(
            session, "publish on select-window", lambda: self.tmux("select-window", "-t", "focus:^")
        )
        publishes(
            session, "publish on select-pane", lambda: self.tmux("select-pane", "-t", self.active)
        )
        publishes(session, "publish on focus-out", lambda: client.set_focus(False))
        publishes(session, "publish on focus-in", lambda: client.set_focus(True))
        # Visiting the only marked pane acknowledges it before the guard above
        # runs; the acknowledgement itself must publish the cleared mark.
        self.tmux("set-option", "-p", "-t", self.inactive, "@term_notify_pending", "done")
        self.tmux("set-option", "-pu", "-t", marked, "@term_notify_pending")
        publishes(
            session,
            "publish on visiting the only marked pane",
            lambda: self.tmux("select-pane", "-t", self.inactive),
        )
        self.assertEqual("", self.pending(self.inactive))
        self.tmux("set-option", "-p", "-t", marked, "@term_notify_pending", "done")
        publishes(
            session,
            "publish on visiting the only marked window",
            lambda: self.tmux("select-window", "-t", marked),
        )
        self.assertEqual("", self.pending(marked))
        self.tmux("select-window", "-t", "focus:^")
        self.tmux("set-option", "-p", "-t", marked, "@term_notify_pending", "done")
        # A new session needs its whole snapshot, marked or not.
        other = self.tmux(
            "new-session", "-d", "-P", "-F", "#{session_id}", "-s", "other", "sleep 30"
        ).stdout.strip()
        publishes(
            other,
            "publish on switch-client",
            lambda: self.tmux("switch-client", "-c", client.tty, "-t", other),
        )
        # The first session is now detached: its changes start no process.
        stays_quiet("detached next-window", lambda: self.tmux("next-window", "-t", session))
        self.assertEqual("done", self.pending(marked))
        self.assertEqual([], modes())

    def test_child_lease_changes_publish_their_session_at_once(self) -> None:
        """A nested layer's new counts must not wait for this layer's status job."""
        runs = self.stub_session_publisher()
        client = self.attach_published(runs)

        def modes() -> list[str]:
            listing = self.tmux("list-panes", "-a", "-F", "#{pane_id} #{pane_mode}").stdout
            return [line.split()[0] for line in listing.splitlines() if len(line.split()) > 1]

        # Load-time run-shell failures of absent startup helpers open view mode.
        for pane in modes():
            self.tmux("send-keys", "-t", pane, "-X", "cancel")
        session = self.tmux("display-message", "-p", "#{session_id}").stdout.strip()
        published = f"--socket {self.socket} --session {session}"
        expiry = int(time.time()) + 15

        def lease(pane: str, counts: str, waiting: int = 0, renewal: int = 0) -> None:
            """Send Termnav's exact command list: both options, from a client."""
            stamp = expiry + renewal
            extra = (
                ["set-option", "-p", "-t", pane, "@termnav_child_waiting", f"{stamp}:{waiting}"]
                if waiting
                else ["set-option", "-pu", "-t", pane, "@termnav_child_waiting"]
            )
            self.tmux(
                "set-option",
                "-p",
                "-t",
                pane,
                "@termnav_child_attention",
                f"{stamp}:{counts}",
                ";",
                *extra,
            )

        def publishes(description: str, change, both: bool = False) -> None:
            before = len(runs())
            change()
            wait_until(lambda: len(runs()) > before, description, timeout=2.0)
            time.sleep(0.3)
            # The hook runs after each of Termnav's two set-options, so a write
            # that changes both options may publish twice; one never does.
            new = runs()[before:]
            self.assertEqual({published}, set(new), description)
            self.assertLessEqual(len(new), 2 if both else 1, description)

        def stays_quiet(description: str, change) -> None:
            before = len(runs())
            change()
            time.sleep(0.5)
            self.assertEqual(before, len(runs()), description)

        # Only the lease options count: a hook that fired on any option would
        # see this pane's empty counts as new and publish.
        stays_quiet(
            "unrelated option before any lease",
            lambda: self.tmux("set-option", "-p", "-t", self.inactive, "@unrelated", "0"),
        )
        publishes("publish a new lease", lambda: lease(self.inactive, "1:1:0"))
        # The nested status job renews every few seconds; only the expiry moves.
        stays_quiet("renewal", lambda: lease(self.inactive, "1:1:0", renewal=1))
        stays_quiet("second renewal", lambda: lease(self.inactive, "1:1:0", renewal=2))
        publishes("publish new work counts", lambda: lease(self.inactive, "2:1:0"))
        publishes("publish a waiting count", lambda: lease(self.inactive, "2:1:0", 1))
        stays_quiet("waiting renewal", lambda: lease(self.inactive, "2:1:0", 1, renewal=1))
        stays_quiet(
            "unrelated option",
            lambda: self.tmux("set-option", "-p", "-t", self.inactive, "@unrelated", "1"),
        )
        # The same counts on another pane are new to that pane.
        publishes("publish another pane", lambda: lease(self.active, "2:1:0", 1), both=True)
        # term-pane-state retires an expired lease from an if-shell, which the
        # hook sees like any client set-option.
        publishes("publish a cleared waiting count", lambda: lease(self.inactive, "2:1:0"))
        retire = f"set-option -pu -t {self.inactive} @termnav_child_attention"
        publishes(
            "publish a retired lease",
            lambda: self.tmux("if-shell", "-F", "-t", self.inactive, "1", retire),
        )
        # Counts that change while the session is detached are still recorded,
        # so returning to the counts published before the detach publishes.
        returning = self.tmux(
            "new-window", "-d", "-P", "-F", "#{pane_id}", "-t", "focus:", "sleep 30"
        ).stdout.strip()
        self.assertTrue(returning.startswith("%"), returning)
        publishes("publish an idle lease", lambda: lease(returning, "0:0:0"))
        client.close()
        wait_until(
            lambda: not self.tmux("list-clients", "-t", "focus", "-F", "x").stdout.strip(),
            "client detach",
        )
        stays_quiet("detached work", lambda: lease(returning, "1:0:0"))
        stays_quiet("detached done", lambda: lease(returning, "0:1:0"))
        client = self.attach_published(runs)
        # Attaching publishes through its own hooks; let those settle first.
        # The fixture lacks the attach hook's helper, whose failure opens view
        # mode, as at startup.
        time.sleep(0.5)
        for pane in modes():
            self.tmux("send-keys", "-t", pane, "-X", "cancel")
        publishes(
            "publish the counts from before the detach",
            lambda: lease(returning, "0:0:0", renewal=1),
        )
        # A detached session has no terminal to publish to.
        other = self.tmux(
            "new-session", "-d", "-P", "-F", "#{pane_id}", "-s", "other", "sleep 30"
        ).stdout.strip()
        self.assertTrue(other.startswith("%"), other)
        stays_quiet("detached session", lambda: lease(other, "1:1:0"))
        self.assertEqual([], modes())

    def test_nested_attention_reaches_the_terminal_at_once(self) -> None:
        """Relay a mark from a nested tmux through this one to its terminal.

        This server's status job is removed, so only the lease hook can
        publish here: the frame arrives at once or not at all.
        """
        path = self.environment.get("PATH")
        termnav = shutil.which("termnav", path=path)
        publisher = shutil.which("term-pane-state", path=path)
        if termnav is None or publisher is None:
            self.skipTest("termnav and tmux-tools' term-pane-state are not installed")
        usage = subprocess.run(
            [publisher],
            env=self.environment,
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        if "--session" not in usage.stderr:
            self.skipTest("term-pane-state predates session publishing")
        inner = self.root / "inner.sock"

        def inner_tmux(*arguments: str) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["tmux", "-S", str(inner), *arguments],
                env=self.environment,
                text=True,
                capture_output=True,
                check=False,
                timeout=10,
            )

        self.addCleanup(inner_tmux, "kill-server")
        self.tmux("set-option", "-g", "status-right", "")
        terminal = Client(self)
        self.clients.append(terminal)
        script = self.root / "inner.sh"
        script.write_text(
            "#!/bin/sh\nexec tmux -S "
            + shlex.quote(str(inner))
            + " -f "
            + shlex.quote(str(self.config))
            + " new-session -s inner 'sleep 30'\n"
        )
        script.chmod(0o700)
        host = self.tmux(
            "new-window", "-d", "-P", "-F", "#{pane_id}", "-t", "focus:", str(script)
        ).stdout.strip()
        self.assertTrue(host.startswith("%"), host)
        wait_until(
            lambda: inner_tmux("list-clients", "-F", "#{client_pid}").stdout.strip(),
            "nested client attachment",
        )
        record_server(inner, int(inner_tmux("display-message", "-p", "#{pid}").stdout))
        # The inner layer publishes only from its mark, as term-pane-mark does.
        inner_tmux("set-option", "-g", "status-right", "")
        marked = inner_tmux(
            "new-window", "-d", "-P", "-F", "#{pane_id}", "-t", "inner:", "sleep", "30"
        ).stdout.strip()
        self.assertTrue(marked.startswith("%"), marked)
        frame = re.compile(rb"\x1b\]1337;SetUserVar=TERM_PANE_STATE=([A-Za-z0-9+/=]+)\x07")

        pane = ["-p", "-t", marked, "@term_notify_pending"]

        def reaches(change: list[str], field: str, value: int) -> None:
            terminal.drain()
            # term-pane-mark's command list with @term_pane_state_publish on.
            inner_tmux(
                *change,
                ";",
                "if-shell",
                "-F",
                "-t",
                marked,
                "#{&&:#{==:#{@term_pane_state_publish},on},#{session_attached}}",
                f"run-shell -b -t {marked} 'term-pane-state --socket #{{q:socket_path}}"
                " --session #{q:session_id} >/dev/null 2>&1 || true'",
            )
            output = bytearray()
            # With no status job, any arrival proves the hook path, so the
            # deadline only bounds a slow host: the frame crosses two tmux
            # servers and a relay, and a loaded macOS runner took over 2 s.
            deadline = time.monotonic() + 10.0
            while time.monotonic() < deadline:
                output.extend(terminal.pump(0.05))
                for match in frame.finditer(output):
                    if json.loads(base64.b64decode(match[1])).get(field) == value:
                        return
            # Say where the chain stopped: the inner mark, or the outer lease.
            inner_mark = inner_tmux("show-options", "-v", *pane).stdout.strip()
            outer_lease = self.tmux(
                "show-options", "-p", "-t", host, "-v", "@termnav_child_attention", check=False
            ).stdout.strip()
            outer_waiting = self.tmux(
                "show-options", "-p", "-t", host, "-v", "@termnav_child_waiting", check=False
            ).stdout.strip()
            # The hook records the counts it last published, so a seen value
            # that matches the lease means the hook fired and the publish
            # itself (term-pane-state to the terminal) is what failed.
            outer_seen = self.tmux(
                "show-options", "-p", "-t", host, "-v", "@child_lease_seen", check=False
            ).stdout.strip()
            # The hook's run-shell discards the publisher's output, so run
            # the same command for the outer session once more and keep what
            # it says. Diagnostics only: the test has already failed.
            outer_session = self.tmux(
                "display-message", "-p", "-t", host, "#{session_id}", check=False
            ).stdout.strip()
            rerun = self.rerun_publisher(publisher, outer_session, terminal, field, value)
            self.fail(
                f"terminal never saw {field}={value} (inner mark {inner_mark!r}, "
                f"outer lease {outer_lease!r}, outer waiting {outer_waiting!r}, "
                f"hook published {outer_seen!r}; {rerun}): {bytes(output)!r}"
            )

        reaches(["set-option", *pane, "done"], "pending", 1)
        reaches(["set-option", *pane, "waiting"], "waiting", 1)
        reaches(["set-option", "-u", *pane], "pending", 0)

    def rerun_publisher(
        self, publisher: str, session: str, terminal: Client, field: str, value: int
    ) -> str:
        """Say why a relay frame went missing, for the failure message only.

        The hook's run-shell discards the publisher's output, so run the same
        command again, traced, while this test keeps reading the terminal:
        whether its frame arrives now tells a dropped write from a publisher
        that sends nothing. Termnav writes each frame without blocking, within
        a short deadline, after proving the client owns its terminal, which on
        hosts without /proc is a ps run, so time that too. Every step reports
        its own failure inline so the caller's message survives.
        """
        frame = re.compile(rb"\x1b\]1337;SetUserVar=TERM_PANE_STATE=([A-Za-z0-9+/=]+)\x07")
        trace = self.root / "publisher-trace"
        started = time.monotonic()
        late = bytearray()
        with trace.open("wb") as stderr:
            try:
                # Its own session, so the Termnav processes it starts can be
                # killed with it rather than outliving this test.
                rerun = subprocess.Popen(
                    ["bash", "-x", publisher, "--socket", str(self.socket), "--session", session],
                    env=self.environment,
                    stdin=subprocess.DEVNULL,
                    stdout=subprocess.DEVNULL,
                    stderr=stderr,
                    start_new_session=True,
                )
            except OSError as error:
                rerun = None
                result = f"could not start ({error})"
            if rerun is not None:
                try:
                    while rerun.poll() is None and time.monotonic() - started < 10:
                        late.extend(terminal.pump(0.05))
                    if rerun.poll() is None:
                        result = "timed out after 10 s"
                    else:
                        result = f"exited {rerun.returncode} in {time.monotonic() - started:.2f} s"
                finally:
                    # Finished or not, whatever it left running is in its
                    # group.
                    try:
                        os.killpg(rerun.pid, signal.SIGKILL)
                    except (ProcessLookupError, PermissionError):
                        pass
                    rerun.wait()
        late.extend(terminal.pump(0.5))
        arrived = any(
            json.loads(base64.b64decode(match[1])).get(field) == value
            for match in frame.finditer(late)
        )
        steps = [
            line.strip()
            for line in trace.read_text(errors="replace").splitlines()
            if "termnav tmux attention" in line or "status=" in line
        ]
        timings = []
        ps = ""
        for _ in range(3):
            began = time.monotonic()
            try:
                subprocess.run(
                    ["ps", "-p", str(terminal.pid), "-o", "pgid=", "-o", "tpgid="],
                    capture_output=True,
                    timeout=10,
                    check=False,
                )
            except FileNotFoundError:
                ps = "ps unavailable"
                break
            except subprocess.TimeoutExpired:
                ps = "ps timed out after 10 s"
                break
            timings.append(time.monotonic() - began)
        if not ps:
            ps = f"ps for the client took {max(timings) * 1000:.0f} ms at most"
        return f"publisher rerun {result}, its frame arrived {arrived}, {ps}, trace {steps[-12:]!r}"

    def test_attaching_shows_no_error(self) -> None:
        """A client attach shows no failed command and no config error.

        tmux shows either in view mode over the pane as a client attaches: the
        attach hook's Termnav call failed with "returned 127" on hosts without
        Termnav, and tmux before 3.6 rejected the pane-scrollbars option.
        """
        home = pathlib.Path(self.environment.get("HOME", "/nonexistent"))
        if (home / ".local/bin/termnav").exists():
            self.skipTest("this HOME has ~/.local/bin/termnav")
        client = Client(self)
        self.clients.append(client)
        self.tmux("refresh-client", "-t", client.tty)
        shown = re.sub(
            r"\x1b(\[[0-9;?]*[A-Za-z]|[()][A-Z0-9]|[=>])",
            " ",
            client.pump(0.5).decode(errors="replace"),
        )
        shown = " ".join(shown.split())
        self.assertNotIn("returned", shown)
        pane = self.client_pane(client)
        self.assertEqual("", self.show(pane, "#{pane_mode}"), shown[-600:])

    def current_pane(self, client: Client) -> str:
        return self.tmux("display-message", "-c", client.tty, "-p", "#{pane_id}").stdout.strip()

    def window_of(self, pane: str) -> str:
        return self.tmux("display-message", "-p", "-t", pane, "#{window_id}").stdout.strip()

    def press(self, client: Client, keys: bytes) -> None:
        """Send keys after the default prefix and service the resulting redraw."""
        client.send(b"\x02" + keys)
        client.pump(0.1)

    def jump_to_attention(self, client: Client, expected: str, description: str) -> None:
        """Send one suffix after the attached client and target are ready."""
        readiness = "#{client_key_table} #{E:@attention_next_pane}"

        def ready() -> bool:
            client.pump(0.02)
            return self.client_format(client, readiness) == f"prefix {expected}"

        def arrived() -> bool:
            client.pump(0.02)
            return self.current_pane(client) == expected

        def snapshot(*args: str) -> str:
            try:
                result = self.tmux(*args, check=False, timeout=1)
            except (OSError, subprocess.SubprocessError) as error:
                return f"unavailable ({error})"
            return result.stdout.strip() or result.stderr.strip()

        # Focus and attention derive from server state, not from the earlier
        # raw marks. Wait for one read of both before the irreversible input:
        # retrying 'a' after a slow jump could skip past the expected pane.
        try:
            client.send(b"\x02")
            wait_until(ready, f"{description}: accepted prefix and next pane {expected}")
            client.send(b"a")
            wait_until(arrived, description)
        except (AssertionError, OSError, subprocess.SubprocessError) as error:
            clients = snapshot(
                "list-clients",
                "-F",
                f"#{{client_tty}} #{{pane_id}} {readiness} #{{E:@attention_panes}}",
            )
            panes = snapshot(
                "list-panes",
                "-a",
                "-F",
                "#{pane_id} #{pane_current_command} #{@term_notify_pending}",
            )
            # tmux lists newest messages first. Filter before truncating so
            # polling and other clients cannot bury this client's dispatch.
            prefix = f"{client.tty} key a: "
            messages = []
            dispatches = 0
            for line in snapshot("show-messages").splitlines():
                message = line.partition(": ")[2]
                if message.startswith(prefix):
                    command = message.removeprefix(prefix)
                    # Count entry into the binding separately from any
                    # recapture, generated commands, and hooks it queues.
                    if command.startswith('if-shell -F "#{pane_id}"'):
                        dispatches += 1
                    if len(messages) < 12:
                        messages.append(command[:240])
            raise AssertionError(
                f"{error}; expected {expected} for {client.tty}; "
                f"clients (tty, pane, key table, next, list)={clients!r}; "
                f"panes (id, command, mark)={panes!r}; recorded jump dispatches={dispatches}; "
                f"key a commands (newest first)={messages!r}"
            ) from error

    def tree_keys(self, client: Client, *keys: bytes) -> None:
        """Type into choose-tree one key at a time.

        A cursor-key sequence followed in the same write by another key can be
        split at the escape-time boundary on a busy host, so tmux sees a bare
        Escape that closes the tree. Servicing the redraw between keys keeps
        each sequence whole.
        """
        for key in keys:
            client.send(key)
            client.pump(0.15)

    def test_prefix_a_visits_pending_panes_in_order(self) -> None:
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        waiting = self.program_pane("claude")
        blocked = self.program_pane("codex", window=True)
        done = self.tmux(
            "split-window", "-d", "-t", blocked, "-P", "-F", "#{pane_id}", "sleep 30"
        ).stdout.strip()
        self.assertRegex(done, r"^%[0-9]+$", "tmux returned no pane id")
        self.tmux("set-option", "-p", "-t", waiting, "@term_notify_pending", "waiting")
        self.tmux("set-option", "-p", "-t", blocked, "@term_notify_pending", "blocked")
        self.tmux("set-option", "-p", "-t", done, "@term_notify_pending", "done")

        # Severity wins over tab order: red in window 2 comes before yellow
        # beside you in window 1, and green comes last.
        self.jump_to_attention(client, blocked, "jump to the red pane first")
        self.assertEqual("blocked", self.pending(blocked))
        self.jump_to_attention(client, waiting, "jump on to the yellow pane")
        self.assertEqual("waiting", self.pending(waiting))
        self.jump_to_attention(client, done, "jump on to the green pane")
        wait_until(lambda: self.pending(done) == "", "arrival acknowledges the green pane")
        # Sticky panes stay marked, so repeated presses cycle through them
        # rather than bouncing between the first two.
        self.jump_to_attention(client, blocked, "wrap around to the red pane")
        self.jump_to_attention(client, waiting, "cycle on to the yellow pane")
        self.jump_to_attention(client, blocked, "cycle back to the red pane")

        # With only the current pane left the key says so and stays put.
        self.tmux("set-option", "-pu", "-t", waiting, "@term_notify_pending")
        self.press(client, b"a")
        wait_until(
            lambda: "Nothing else is waiting" in self.shown_messages(),
            "empty-queue message",
        )
        self.assertEqual(blocked, self.current_pane(client))

    def test_prefix_a_rejects_a_partial_attention_destination(self) -> None:
        """A failed format expansion must not visit or acknowledge any pane."""
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        origin = self.current_pane(client)
        destination = self.program_pane("codex", window=True)
        self.tmux("set-option", "-p", "-t", destination, "@term_notify_pending", "done")
        wait_until(
            lambda: self.client_format(client, "#{E:@attention_next_pane}") == destination,
            "attention destination before injecting a partial expansion",
        )
        # A timed-out expansion can leave the remaining list where exactly
        # one destination was expected. Feed that same shape to the binding.
        partial = f":{self.window_of(destination)}.{destination} :{self.window_of(origin)}.{origin}"
        self.tmux("set-option", "-g", "@attention_elsewhere", partial)
        client.send(b"\x02")
        wait_until(
            lambda: self.client_format(client, "#{client_key_table}") == "prefix",
            "attention prefix before malformed snapshot",
        )
        client.send(b"a")
        self.wait_drawn(
            client,
            b"Attention jump timed out",
            "malformed target rejected without navigation",
        )
        self.assertEqual(origin, self.current_pane(client))
        self.assertEqual("done", self.pending(destination))
        self.assertEqual(
            "",
            self.tmux("show-options", "-pqv", "-t", origin, "@attention_jump_snapshot").stdout,
        )

    def test_prefix_a_recaptures_before_navigating(self) -> None:
        """An invalid first capture can recover from one keypress."""
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        origin = self.current_pane(client)
        destination = self.program_pane("codex", window=True)
        self.tmux("set-option", "-p", "-t", destination, "@term_notify_pending", "done")
        target = f":{self.window_of(destination)}.{destination}"
        # First return a malformed value. The recapture can see that
        # snapshot on the origin pane and returns the complete destination.
        self.tmux(
            "set-option",
            "-g",
            "@attention_elsewhere",
            f"#{{?#{{@attention_jump_snapshot}},{target},{target} {target}}}",
        )
        self.jump_to_attention(client, destination, "recaptured destination")
        wait_until(lambda: self.pending(destination) == "", "recaptured pane acknowledged")
        self.assertEqual(
            "",
            self.tmux("show-options", "-pqv", "-t", origin, "@attention_jump_snapshot").stdout,
        )

    def new_session(self, name: str, program: str = "sleep") -> str:
        """Start a detached session and return its pane id.

        A PROGRAM other than sleep runs as a fake agent (see program_pane),
        so a waiting mark survives a visit.
        """
        command = ["sleep", "300"]
        if program != "sleep":
            command = self.program_argv(program)
        pane = self.tmux(
            "new-session", "-d", "-s", name, "-P", "-F", "#{pane_id}", *command
        ).stdout.strip()
        self.assertRegex(pane, r"^%[0-9]+$", "tmux returned no pane id")
        return pane

    def client_format(self, client: Client, template: str) -> str:
        """Expand TEMPLATE for CLIENT, its session and its current pane.

        list-clients gives each client its own context; display-message -c
        answers for the most recently active client when the named one has no
        session target.
        """
        listing = self.tmux("-u", "list-clients", "-F", f"#{{client_tty}}\t{template}").stdout
        for line in listing.splitlines():
            tty, _, value = line.partition("\t")
            if tty == client.tty:
                return value
        raise AssertionError(f"client {client.tty} is not attached")

    def wait_client_format(
        self,
        client: Client,
        template: str,
        predicate: Callable[[str], bool],
        description: str,
    ) -> str:
        """Poll a format expansion until PREDICATE holds; return that expansion.

        tmux 3.8 caps one expansion at 100 ms of wall time, so on a loaded
        host a preempted server returns a clipped value -- empty, missing
        entries, or raw unprocessed tokens -- for a format as large as
        @other_sessions_attention, and the next expansion is whole again
        (the status bar likewise recovers on its next redraw). A single
        read therefore cannot tell a clipped expansion from a wrong one.
        Polling for the exact expected value can: a logic error never
        produces it, so the wait still fails, naming the last value seen.
        """
        shown = ""

        def matches() -> bool:
            nonlocal shown
            shown = self.client_format(client, template)
            return predicate(shown)

        try:
            wait_until(matches, description, timeout=20)
        except AssertionError as error:
            if not str(error).startswith("timed out waiting"):
                raise
            self.fail(f"timed out waiting for {description}; shown={shown!r}")
        return shown

    def client_view(self, client: Client) -> tuple[str, str]:
        return tuple(self.client_format(client, "#{client_session} #{pane_id}").split(" ", 1))

    def child_lease(self, pane: str, pending: int, failed: int) -> None:
        """Lease a nested layer's attention on PANE as Termnav would.

        The config accepts a lease expiring within 30 seconds; use nearly
        all of it, so a loaded host cannot expire the lease between
        setting it and asserting on it.
        """
        expiry = int(time.time()) + 29
        self.tmux(
            "set-option",
            "-p",
            "-t",
            pane,
            "@termnav_child_attention",
            f"{expiry}:0:{pending}:{failed}",
        )

    def test_prefix_a_jumps_across_sessions(self) -> None:
        """Every session's panes join one list, most severe first."""
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        here = self.program_pane("claude")
        # tmux lists sessions by name: build, focus (the client's), work.
        # Waiting marks stay through a visit only beside an agent.
        build = self.new_session("build", "codex")
        work = self.new_session("work")
        work_waiting = self.tmux(
            "split-window", "-d", "-t", work, "-P", "-F", "#{pane_id}", *self.program_argv("muse")
        ).stdout.strip()
        self.assertRegex(work_waiting, r"^%[0-9]+$", "tmux returned no pane id")
        self.tmux("set-option", "-p", "-t", here, "@term_notify_pending", "done")
        self.tmux("set-option", "-p", "-t", build, "@term_notify_pending", "waiting")
        self.tmux("set-option", "-p", "-t", work_waiting, "@term_notify_pending", "waiting")
        # A nested tmux's failed pane, leased on its host pane, counts as red.
        self.child_lease(work, pending=1, failed=1)

        def jump(expected: str, session: str, description: str) -> None:
            self.press(client, b"a")
            wait_until(lambda: self.client_view(client) == (session, expected), description)

        jump(work, "work", "jump to the other session's red pane first")
        jump(build, "build", "then to the first yellow pane, in an earlier session")
        jump(work_waiting, "work", "then to the next yellow pane")
        jump(here, "focus", "then to the green pane back in the first session")
        wait_until(lambda: self.pending(here) == "", "arrival acknowledges the green pane")
        jump(work, "work", "from a pane no longer listed, back to the first entry")

        # The pane menu's item runs the same command for the client that
        # opened it, so it switches sessions too.
        self.tmux("set-option", "-pu", "-t", work, "@termnav_child_attention")
        self.tmux("set-option", "-pu", "-t", work_waiting, "@term_notify_pending")
        client.send(b"\x02>")
        self.wait_drawn(client, b"Jump to the next pane", "the pane menu opens")
        client.send(b"a")
        wait_until(
            lambda: self.client_view(client) == ("build", build),
            "the pane menu jumps to the pane in the other session",
        )

        # Sessions sharing windows (a group) list each pane once, so the
        # successor of a pane is never itself.
        self.tmux("new-session", "-d", "-t", "build", "-s", "build-peer")
        self.tmux("set-option", "-p", "-t", work_waiting, "@term_notify_pending", "waiting")
        # work_waiting was listed earlier in this test, then dropped out of
        # a single immediate read right after the grouped session was
        # created; the cause is transient and unreproduced. Read the list
        # only once it shows both waiting panes: waiting tolerates the
        # transient and still fails loudly if the state never converges.
        wait_until(
            lambda: [build, work_waiting] == self.attention_panes(client),
            "the grouped session lists both waiting panes",
        )
        jump(work_waiting, "work", "a grouped session does not repeat the pane")
        jump(build, "build", "and the cycle returns to the grouped window")

        # Glob characters in a name match only that name: w[1] still counts
        # its shared window (a glob would not match it), and a* with a peer
        # a*b counts its window once (a glob would match both).
        self.tmux("set-option", "-pu", "-t", build, "@term_notify_pending")
        self.tmux("set-option", "-pu", "-t", work_waiting, "@term_notify_pending")
        bracket = self.new_session("w[1]", "codex")
        self.tmux("new-session", "-d", "-t", "w[1]", "-s", "w[1]-peer")
        star = self.new_session("a*", "codex")
        self.tmux("new-session", "-d", "-t", "a*", "-s", "a*b")
        self.tmux("set-option", "-p", "-t", bracket, "@term_notify_pending", "waiting")
        self.tmux("set-option", "-p", "-t", star, "@term_notify_pending", "waiting")
        self.assertEqual(sorted([bracket, star]), sorted(self.attention_panes(client)))
        # Both are reachable, in tmux's session order; tmux picks the most
        # recently active session of each group.
        groups = {star: ("a*", "a*b"), bracket: ("w[1]", "w[1]-peer")}
        visited = []
        for _ in groups:
            before = self.client_view(client)[1]
            self.press(client, b"a")
            wait_until(lambda b=before: self.client_view(client)[1] != b, "the jump moves on")
            session, pane = self.client_view(client)
            self.assertIn(pane, groups)
            self.assertIn(session, groups[pane])
            visited.append(pane)
        self.assertEqual(set(groups), set(visited))

    def attention_panes(self, client: Client) -> list[str]:
        """Return prefix a's list as pane ids; entries are :@window.%pane."""
        entries = self.client_format(client, "#{E:@attention_panes}").split()
        for entry in entries:
            self.assertRegex(entry, r"^:@[0-9]+\.%[0-9]+$")
        return [entry.rpartition(".")[2] for entry in entries]

    def test_prefix_a_leaves_other_clients_where_they_are(self) -> None:
        """A jump within a grouped session must not move a peer's client."""
        mine = Client(self)
        self.clients.append(mine)
        mine.set_focus(True)
        theirs = Client(self)
        self.clients.append(theirs)
        self.tmux("new-session", "-d", "-t", "focus", "-s", "peer")
        # The other client looks at a window of its own, so it never sees
        # this client's menu (tmux 3.8 draws a menu on its window).
        theirs_pane = self.tmux(
            "new-window", "-d", "-t", "peer:", "-P", "-F", "#{window_id}", "sleep 30"
        ).stdout.strip()
        self.assertRegex(theirs_pane, r"^@[0-9]+$", "tmux returned no window id")
        self.tmux("select-window", "-t", f"peer:{theirs_pane}")
        self.tmux("switch-client", "-c", theirs.tty, "-t", "peer")
        wait_until(lambda: self.client_view(theirs)[0] == "peer", "the other client on the peer")
        target = self.tmux(
            "new-window",
            "-d",
            "-t",
            "focus:",
            "-P",
            "-F",
            "#{pane_id}",
            *self.program_argv("codex"),
        ).stdout.strip()
        self.assertRegex(target, r"^%[0-9]+$", "tmux returned no pane id")
        their_window = self.client_format(theirs, "#{window_id}")
        self.tmux("set-option", "-p", "-t", target, "@term_notify_pending", "waiting")
        # Jump from the pane menu while the other client types: a key chosen in
        # a menu does not count as activity on tmux 3.4, so the peer is
        # then the most recently active session, the one tmux would pick for a
        # bare pane id.
        mine.send(b"\x02>")
        self.wait_drawn(mine, b"Jump to the next pane", "the pane menu opens")
        theirs.send(b"x")
        # Ask tmux itself: a bare pane id must now resolve to the peer, or the
        # jump below would prove nothing.
        wait_until(
            lambda: (
                self.tmux("display-message", "-p", "-t", target, "#{session_name}").stdout.strip()
                == "peer"
            ),
            "the peer is the session tmux picks for the target pane",
        )
        mine.send(b"a")
        wait_until(lambda: self.client_view(mine) == ("focus", target), "the jump lands here")
        self.assertEqual(
            ("peer", their_window),
            (self.client_view(theirs)[0], self.client_format(theirs, "#{window_id}")),
        )

    def test_status_names_other_sessions_needing_attention(self) -> None:
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)

        def indicator(expected: str, description: str) -> str:
            return self.wait_client_format(
                client,
                "#{E:@other_sessions_attention}",
                lambda shown: shown == expected,
                description,
            )

        build = self.new_session("build")
        indicator("", "nothing shows while no session needs attention")
        # The client's own session never appears: its tabs show its dots.
        self.tmux("set-option", "-p", "-t", self.inactive, "@term_notify_pending", "done")
        indicator("", "the client's own session never shows")
        self.tmux("set-option", "-p", "-t", build, "@term_notify_pending", "done")
        indicator("#[fg=#8badc1]build#[fg=#22da6e]● ", "a done session shows green")
        self.tmux("set-option", "-p", "-t", build, "@term_notify_pending", "waiting")
        indicator("#[fg=#8badc1]build#[fg=#ffcb6b]● ", "a waiting session shows yellow")
        # A session shows one dot, in its most severe color, including a
        # nested layer's leased failure.
        nested = self.tmux(
            "new-window", "-d", "-t", "build:", "-P", "-F", "#{pane_id}", "sleep 300"
        ).stdout.strip()
        self.assertRegex(nested, r"^%[0-9]+$", "tmux returned no pane id")
        self.child_lease(nested, pending=2, failed=1)
        indicator("#[fg=#8badc1]build#[fg=#ff5370]● ", "a leased failure shows red")
        # Each session gets its own entry, in the order tmux lists sessions
        # (by name before tmux 3.8); a # in a name cannot style the bar, and a
        # name wider than 12 columns is cut to 12 with its ellipsis.
        odd = self.new_session("x#y-and-a-long-tail")
        self.tmux("set-option", "-p", "-t", odd, "@term_notify_pending", "blocked")

        def parse_entries(shown: str) -> dict[str, str] | None:
            found = re.findall(r"#\[fg=#8badc1\](.*?)#\[fg=(#[0-9a-f]{6})\]● ", shown)
            if shown != "".join(f"#[fg=#8badc1]{n}#[fg={c}]● " for n, c in found):
                return None
            return dict(found)

        def entries(expected: dict[str, str], description: str) -> dict[str, str]:
            shown = self.wait_client_format(
                client,
                "#{E:@other_sessions_attention}",
                lambda value: parse_entries(value) == expected,
                description,
            )
            parsed = parse_entries(shown)
            assert parsed is not None
            return parsed

        entries(
            {"build": "#ff5370", "x##y-and-a-l…": "#ff5370"},
            "each marked session shows once, names escaped and cut",
        )
        # A grouped peer shares build's windows, so the group shows once, even
        # after a window opened from the peer lists the peer first...
        self.tmux("new-session", "-d", "-t", "build", "-s", "build-peer")
        self.tmux("new-window", "-d", "-t", "build-peer:", "sleep 300")
        shown = self.wait_client_format(
            client,
            "#{E:@other_sessions_attention}",
            lambda value: (
                (parsed := parse_entries(value)) is not None
                and len({name for name in parsed if name.startswith("build")}) == 1
                and parsed.get("x##y-and-a-l…") == "#ff5370"
            ),
            "a grouped peer shows its shared windows once",
        )
        parsed = parse_entries(shown)
        assert parsed is not None
        group = {name for name in parsed if name.startswith("build")}
        self.assertEqual(1, len(group), parsed)
        # ...and not at all while the client looks at those windows from
        # either session: its own tabs show them.
        for home in ("build-peer", "build"):
            self.tmux("switch-client", "-c", client.tty, "-t", home)
            wait_until(lambda h=home: self.client_view(client)[0] == h, f"client on {home}")
            # The client's first session is another session now, and shows.
            entries(
                {"focus": "#22da6e", "x##y-and-a-l…": "#ff5370"},
                f"a session grouped with {home} never shows its windows",
            )
        self.tmux("switch-client", "-c", client.tty, "-t", "focus")
        wait_until(lambda: self.client_view(client)[0] == "focus", "client back home")
        # The bar renders it before the date. -u: tmux stores the label's
        # ellipsis as given but shows it as _ without a UTF-8 locale.
        self.assertIn(
            "#{E:@other_sessions_attention} #[fg=#637777]%a",
            self.tmux("-u", "show-options", "-gv", "status-right").stdout,
        )
        self.assertIn(
            "#{=/11/…:session_name}",
            self.tmux("-u", "show-options", "-gv", "@session_attention_label").stdout,
        )
        # A clipped status expansion can also drop the name from one frame;
        # the bar recovers on the next redraw, so wait for a whole frame.
        client.redraw_until(
            lambda frame: b"build" in frame,
            "the status bar names the marked session",
            timeout=20,
        )
        self.tmux("set-option", "-pu", "-t", build, "@term_notify_pending")
        self.tmux("set-option", "-pu", "-t", nested, "@termnav_child_attention")
        self.tmux("set-option", "-pu", "-t", odd, "@term_notify_pending")
        indicator("", "the entry goes once nothing needs attention")

        # The client's own name can hold glob characters too: on w[1], a
        # marked window opened from its grouped peer (which lists the peer
        # first) is one of the client's own, so the peer never shows it.
        self.tmux("set-option", "-pu", "-t", self.inactive, "@term_notify_pending")
        self.new_session("w[1]")
        self.tmux("new-session", "-d", "-t", "=w[1]", "-s", "w[1]-peer")
        self.tmux("switch-client", "-c", client.tty, "-t", "=w[1]")
        wait_until(lambda: self.client_view(client)[0] == "w[1]", "client on w[1]")
        shared = self.tmux(
            "new-window", "-d", "-t", "=w[1]-peer:", "-P", "-F", "#{pane_id}", "sleep", "300"
        ).stdout.strip()
        self.assertRegex(shared, r"^%[0-9]+$", "tmux returned no pane id")
        self.assertEqual(
            "w[1]-peer,w[1]",
            self.tmux(
                "display-message", "-p", "-t", shared, "#{window_linked_sessions_list}"
            ).stdout.strip(),
            "the window lists the peer first",
        )
        self.tmux("set-option", "-p", "-t", shared, "@term_notify_pending", "waiting")
        entries({}, "a grouped peer of w[1] never shows w[1]'s windows")

    def test_status_keeps_the_most_severe_sessions(self) -> None:
        """Past three sessions the list keeps red, then yellow, and counts the rest."""
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        kinds = {
            "g1": "done",
            "g2": "done",
            "twelve-chars": "waiting",
            "r1": "blocked",
            "y2": "waiting",
        }
        for name, kind in kinds.items():
            pane = self.new_session(name, "codex")
            self.tmux("set-option", "-p", "-t", pane, "@term_notify_pending", kind)

        # Whole entries only: red first, then the first two yellows in
        # session order, and a 12-column name is not cut.
        def kept(shown: str) -> bool:
            found = re.findall(r"#\[fg=#8badc1\]([^#]*)#\[fg=(#[0-9a-f]{6})\]● ", shown)
            return (
                {name for name, _ in found} == {"r1", "twelve-chars", "y2"}
                and [color for _, color in found] == ["#ff5370", "#ffcb6b", "#ffcb6b"]
                and shown.endswith("#[fg=#8badc1]+2 ")
            )

        self.wait_client_format(
            client,
            "#{E:@other_sessions_attention}",
            kept,
            "the three most severe sessions show, the rest counted",
        )
        # With three or fewer there is no count.
        self.tmux("kill-session", "-t", "g1")
        self.tmux("kill-session", "-t", "g2")
        self.wait_client_format(
            client,
            "#{E:@other_sessions_attention}",
            lambda shown: "+" not in shown and shown.count("● ") == 3,
            "three sessions show with no count",
        )
        # +N counts exactly up to twelve hidden sessions, and +12+ means more.
        for index in range(12):
            pane = self.new_session(f"n{index:02d}")
            self.tmux("set-option", "-p", "-t", pane, "@term_notify_pending", "done")
        self.wait_client_format(
            client,
            "#{E:@other_sessions_attention}",
            lambda shown: shown.endswith("#[fg=#8badc1]+12 ") and shown.count("● ") == 3,
            "twelve hidden sessions count as +12",
        )
        pane = self.new_session("n12")
        self.tmux("set-option", "-p", "-t", pane, "@term_notify_pending", "done")
        self.wait_client_format(
            client,
            "#{E:@other_sessions_attention}",
            lambda shown: shown.endswith("#[fg=#8badc1]+12+ "),
            "more than twelve hidden sessions count as +12+",
        )
        # A session's color is its most severe pane's, whatever the pane order:
        # a green pane before a red one still makes the session red, and red
        # still leads past a run of green sessions.
        for name in ["twelve-chars", "r1", "y2"]:
            self.tmux("kill-session", "-t", f"={name}")
        mixed = self.new_session("zz-mixed")
        self.tmux("set-option", "-p", "-t", mixed, "@term_notify_pending", "done")
        red = self.tmux(
            "split-window",
            "-d",
            "-t",
            mixed,
            "-P",
            "-F",
            "#{pane_id}",
            *self.program_argv("codex"),
        ).stdout.strip()
        self.assertRegex(red, r"^%[0-9]+$", "tmux returned no pane id")
        self.tmux("set-option", "-p", "-t", red, "@term_notify_pending", "blocked")

        def mixed_leads(shown: str) -> bool:
            found = re.findall(r"#\[fg=#8badc1\]([^#]*)#\[fg=(#[0-9a-f]{6})\]● ", shown)
            return found[:1] == [("zz-mixed", "#ff5370")] and [color for _, color in found[1:]] == [
                "#22da6e",
                "#22da6e",
            ]

        self.wait_client_format(
            client,
            "#{E:@other_sessions_attention}",
            mixed_leads,
            "the mixed session leads the attention list",
        )

    def test_ctrl_shift_b_sends_the_prefix_inward(self) -> None:
        """Ctrl-Shift-B, as WezTerm and VS Code send it, is the inner prefix."""
        client = Client(self)
        self.clients.append(client)
        inner_socket = self.root / "inner.sock"

        def inner(*arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
            return subprocess.run(
                ["tmux", "-S", str(inner_socket), *arguments],
                env=self.environment,
                text=True,
                capture_output=True,
                check=check,
            )

        # The nested tmux asks for extended keys, as this config does, so a
        # chord this tmux left unbound would reach it as C-S-b, not C-b.
        inner_config = self.root / "inner.conf"
        inner_config.write_text(
            "set -s extended-keys on\n"
            "set -as terminal-features 'tmux*:extkeys'\n"
            "set -g default-command 'cat -v'\n"
        )
        self.addCleanup(lambda: inner("kill-server", check=False))
        inner("-f", str(inner_config), "new-session", "-d", "-s", "inner")
        attach = shlex.join(
            [
                "env",
                "-u",
                "TMUX",
                "-u",
                "TMUX_PANE",
                "tmux",
                "-S",
                str(inner_socket),
                "attach-session",
                "-t",
                "inner",
            ]
        )
        nested = self.tmux("new-window", "-P", "-F", "#{pane_id}", attach).stdout.strip()
        self.assertRegex(nested, r"^%[0-9]+$", "tmux returned no pane id")
        wait_until(lambda: inner("list-clients").stdout.strip() != "", "the nested client")
        wait_until(
            lambda: self.client_view(client) == ("focus", nested), "the nested pane is current"
        )
        outer_windows = self.tmux("display-message", "-p", "-t", nested, "#{session_windows}")

        def inner_windows() -> str:
            return inner(
                "display-message", "-p", "-t", "inner", "#{session_windows}"
            ).stdout.strip()

        # The CSI u form reaches this tmux as C-S-b; the nested tmux gets C-b
        # and opens a window on the next key, while this tmux opens none.
        client.send(b"\x1b[98;6u")
        client.pump(0.1)
        client.send(b"c")
        wait_until(lambda: inner_windows() == "2", "the nested tmux opens a window")
        self.assertEqual(
            outer_windows.stdout,
            self.tmux("display-message", "-p", "-t", nested, "#{session_windows}").stdout,
        )

        # In a mode such as copy mode the pane would take the C-b itself (page
        # up in copy-mode-vi), so the chord starts this tmux's prefix instead,
        # also with modes stacked, where pane_in_mode counts past one.
        def nested_modes():
            return self.tmux(
                "display-message", "-p", "-t", nested, "#{pane_in_mode}"
            ).stdout.strip()

        for mode in ["copy-mode", "choose-tree"]:
            self.tmux(mode, "-t", nested)
            depth = "1" if mode == "copy-mode" else "2"
            wait_until(
                lambda depth=depth: nested_modes() == depth, f"the nested pane enters {mode}"
            )
            client.send(b"\x1b[98;6u")
            wait_until(
                lambda: self.client_format(client, "#{client_prefix}") == "1",
                f"Ctrl-Shift-B starts this tmux's prefix at mode depth {depth}",
            )
            self.tmux("switch-client", "-c", client.tty, "-T", "root")
            self.assertEqual("2", inner_windows())
            self.assertEqual(depth, nested_modes())
        self.tmux("copy-mode", "-q", "-t", nested)
        wait_until(lambda: nested_modes() == "0", "the nested pane leaves its modes")
        # The xterm modifyOtherKeys form is the same key.
        client.send(b"\x1b[27;6;98~")
        client.pump(0.1)
        client.send(b"c")
        wait_until(lambda: inner_windows() == "3", "the nested tmux opens another window")
        # Plain C-b is still this tmux's own prefix.
        client.send(b"\x02")
        wait_until(
            lambda: self.client_format(client, "#{client_prefix}") == "1",
            "C-b turns this tmux's prefix on",
        )
        # Leave the prefix by command: tmux 3.8 holds a lone Escape until
        # more input arrives, which would swallow the next chord's ESC.
        self.tmux("switch-client", "-c", client.tty, "-T", "root")
        client.pump(0.1)
        # Over a pane that is neither a nested tmux nor a remote session, such
        # as an agent, the chord turns on this tmux's own prefix and the pane
        # receives no C-b.
        # The agent is a copy of bash (see program_command) that stays the
        # pane's foreground command while it reads; the terminal echoes a
        # received C-b as ^B. A copied cat would not do: multicall builds
        # (Ubuntu's Rust coreutils, BusyBox) exit when renamed.
        agent_command = self.program_command(
            "claude", "while IFS= read -r line; do printf 'got %s\\n' \"$line\"; done"
        )
        agent = self.tmux("new-window", "-P", "-F", "#{pane_id}", agent_command).stdout.strip()
        self.assertRegex(agent, r"^%[0-9]+$", "tmux returned no pane id")

        def agent_ready() -> bool:
            alive = self.tmux("list-panes", "-a", "-F", "#{pane_id} #{pane_current_command}")
            panes = dict(line.split(" ", 1) for line in alive.stdout.splitlines())
            self.assertIn(agent, panes, "the fake agent exited")
            return panes[agent] == "claude" and self.client_view(client) == ("focus", agent)

        wait_until(agent_ready, "the agent pane is current and runs the agent")
        client.send(b"\x1b[98;6u")
        wait_until(
            lambda: self.client_format(client, "#{client_prefix}") == "1",
            "Ctrl-Shift-B turns this tmux's prefix on over the agent",
        )
        # Leave the prefix by command: tmux 3.8 holds a lone Escape until
        # more input arrives, which would swallow the next chord's ESC.
        self.tmux("switch-client", "-c", client.tty, "-T", "root")
        client.pump(0.1)
        client.send(b"zq\r")
        # The agent read exactly the typed line, so no C-b came before it.
        wait_until(
            lambda: "got zq" in self.tmux("capture-pane", "-p", "-t", agent).stdout.splitlines(),
            "the agent reads the typed line and nothing else",
        )
        self.assertNotIn("^B", self.tmux("capture-pane", "-p", "-t", agent).stdout)
        # Under a wrapper such as termnav ssh the pane's command is the
        # wrapper, so the chord finds the tmux client in the pane's foreground
        # process group instead. The wrapper is a copy of bash named termnav,
        # and the trailing no-op keeps it from exec-ing the client.
        wrapper = self.program_command("termnav", attach + "; :")
        wrapped = self.tmux("new-window", "-P", "-F", "#{pane_id}", wrapper).stdout.strip()
        self.assertRegex(wrapped, r"^%[0-9]+$", "tmux returned no pane id")

        def wrapped_ready() -> bool:
            command = self.tmux("display-message", "-p", "-t", wrapped, "#{pane_current_command}")
            clients = inner("list-clients").stdout.splitlines()
            return command.stdout.strip() == "termnav" and len(clients) == 2

        wait_until(wrapped_ready, "the wrapper runs the nested client")
        wait_until(
            lambda: self.client_view(client) == ("focus", wrapped), "the wrapped pane is current"
        )
        client.send(b"\x1b[98;6u")
        client.pump(0.1)
        client.send(b"c")
        wait_until(lambda: inner_windows() == "4", "the wrapped nested tmux opens a window")
        self.assertEqual("0", self.client_format(client, "#{client_prefix}"))
        self.tmux("select-window", "-t", nested)
        wait_until(lambda: self.client_view(client) == ("focus", nested), "back on the nested pane")
        # Unbound, the chord would pass through as itself: the nested tmux
        # opens nothing, and the typed text reaches its pane.
        self.tmux("unbind-key", "-n", "C-S-b")
        client.send(b"\x1b[98;6u")
        client.pump(0.1)
        client.send(b"zq\r")
        wait_until(
            lambda: "zq" in inner("capture-pane", "-p", "-t", "inner:").stdout,
            "the text reaches the nested pane",
        )
        self.assertEqual("4", inner_windows())

    def test_prefix_j_and_J_move_panes_between_windows(self) -> None:
        client = Client(self)
        self.clients.append(client)
        other = self.tmux("new-window", "-d", "-P", "-F", "#{pane_id}", "sleep 30").stdout.strip()
        home = self.window_of(self.active)

        # Send the current pane into the last window in the tree (End).
        self.press(client, b"j")
        wait_until(
            lambda: (
                self.tmux("display-message", "-c", client.tty, "-p", "#{pane_mode}").stdout.strip()
                == "tree-mode"
            ),
            "window chooser",
        )
        self.tree_keys(client, b"\x1b[F", b"\r")
        wait_until(
            lambda: self.window_of(self.active) == self.window_of(other), "pane sent to the window"
        )
        self.assertEqual(home, self.window_of(self.inactive))

        # You go with the pane you sent, so you can keep working in it.
        wait_until(lambda: self.current_pane(client) == self.active, "client follows the sent pane")

        # Pull the pane left behind in the first window back in beside it.
        self.press(client, b"J")
        wait_until(
            lambda: (
                self.tmux("display-message", "-c", client.tty, "-p", "#{pane_mode}").stdout.strip()
                == "tree-mode"
            ),
            "pane chooser",
        )
        # Home is the session row; window 1 sits just below it.
        self.tree_keys(client, b"\x1bOH", b"\x1b[B", b"\r")
        wait_until(
            lambda: self.window_of(self.inactive) == self.window_of(self.active), "pane pulled in"
        )

    def test_prefix_A_pastes_the_last_output_into_the_agent(self) -> None:
        """Press prefix A from a shell pane and watch the agent receive it.

        The agent is a bash copy named codex, an agent name, so it stays the
        pane's foreground command while a builtin loop records each byte it
        receives; raw mode delivers the paste unbuffered. A stub output source
        names the pane it was asked to capture, and flag files make it report
        no block (status 3) or behave like an older tmux-copy-last-output
        without --print (64).
        """
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        stub = self.root / "bin"
        stub.mkdir()
        source = stub / "tmux-copy-last-output"
        source.write_text(
            "#!/bin/sh\n"
            '[ "$1" = --print ] || exit 2\n'
            "result=0\n"
            f'[ -e "{self.root}/empty" ] && result=3\n'
            f'[ -e "{self.root}/old" ] && result=64\n'
            f'printf "%s\\n" "$result" >>"{self.root}/calls"\n'
            '[ "$result" = 0 ] || exit "$result"\n'
            'printf "%s\\n" "% make test ($TMUX_PANE)" "FAIL: widget"\n'
        )
        source.chmod(0o755)
        agent_program = stub / "codex"
        copy_bash(agent_program)
        recorder = self.root / "recorder"
        recorder.write_text(
            "printf '\\033[?2004h'\n"
            "stty raw -echo\n"
            "while IFS= read -r -d '' -n 1 byte; do printf '%s' \"$byte\" >>\"$1\"; done\n"
        )
        received = self.root / "received"
        path = self.tmux("show-environment", "-g", "PATH", check=False).stdout.strip()
        base_path = path.partition("=")[2] if path.startswith("PATH=") else os.environ["PATH"]
        self.tmux("set-environment", "-g", "PATH", f"{stub}:{base_path}")

        agent = self.tmux(
            "new-window",
            "-P",
            "-F",
            "#{pane_id}",
            f"'{agent_program}' '{recorder}' '{received}'",
        ).stdout.strip()
        shell = self.tmux(
            "split-window", "-P", "-F", "#{pane_id}", "-t", agent, "sleep 30"
        ).stdout.strip()
        wait_until(
            lambda: (
                self.tmux(
                    "display-message", "-p", "-t", agent, "#{pane_current_command}"
                ).stdout.strip()
                == "codex"
            ),
            "fake agent running",
        )

        def pastes() -> str:
            return received.read_text(errors="replace") if received.exists() else ""

        def press_from(pane: str) -> None:
            self.tmux("select-window", "-t", pane)
            self.tmux("select-pane", "-t", pane)
            wait_until(lambda: self.current_pane(client) == pane, f"client on {pane}")
            calls = self.root / "calls"
            before = len(calls.read_text().splitlines()) if calls.exists() else 0
            self.press(client, b"A")
            if pane == shell:
                wait_until(
                    lambda: calls.exists() and len(calls.read_text().splitlines()) > before,
                    "output source observes this invocation before fixture flags change",
                )

        original_buffers = self.tmux("list-buffers", "-F", "#{buffer_name}").stdout
        expected = f"\x1b[200~% make test ({shell})\nFAIL: widget\x1b[201~"
        press_from(shell)
        wait_until(lambda: pastes().count("\x1b[201~") == 1, "first paste reaches the agent")
        # tmux's line-ending translation inside a paste varies by release.
        self.assertEqual(expected, pastes().replace("\r", "\n"))
        wait_until(lambda: self.current_pane(client) == agent, "prefix A focuses the agent")
        self.assertEqual(original_buffers, self.tmux("list-buffers", "-F", "#{buffer_name}").stdout)

        # No block pastes nothing and stays quiet; an older
        # tmux-copy-last-output without --print is reported; pressing in the
        # agent pane or a window without an agent only explains why.
        (self.root / "empty").touch()
        press_from(shell)
        (self.root / "empty").unlink()
        (self.root / "old").touch()
        press_from(shell)
        wait_until(
            lambda: "tmux-copy-last-output --print failed with status 64" in self.shown_messages(),
            "failure from an old output source is reported",
        )
        (self.root / "old").unlink()
        press_from(agent)
        wait_until(
            lambda: "Press prefix A in a shell pane" in self.shown_messages(),
            "agent-pane hint",
        )
        lone = self.tmux("new-window", "-P", "-F", "#{pane_id}", "sleep 30").stdout.strip()
        press_from(lone)
        wait_until(lambda: "No agent in this window" in self.shown_messages(), "no-agent hint")

        # An agent left in copy mode would take the paste as typed lines; the
        # binding leaves copy mode first. This press is also the sentinel: once
        # its paste lands, the presses above had their turn.
        self.tmux("copy-mode", "-t", agent)
        press_from(shell)
        wait_until(lambda: pastes().count("\x1b[201~") == 2, "second paste reaches the agent")
        self.assertEqual(expected + expected, pastes().replace("\r", "\n"))
        self.assertEqual(
            "0", self.tmux("display-message", "-p", "-t", agent, "#{pane_in_mode}").stdout.strip()
        )
        self.assertEqual(
            1,
            len(re.findall(r"message: .*--print failed with status [0-9]", self.shown_messages())),
            "only the real failure is reported",
        )

    def test_prefix_A_keeps_concurrent_pastes_in_their_own_panes(self) -> None:
        """Hold one real buffer after loading it while another client pastes."""
        tools = self.root / "bin"
        tools.mkdir()
        source = tools / "tmux-copy-last-output"
        source.write_text("#!/bin/sh\nprintf '%s' \"$TMUX_PANE\"\n")
        source.chmod(0o755)
        agent_program = tools / "codex"
        copy_bash(agent_program)
        recorder = self.root / "recorder"
        recorder.write_text(
            "printf '\\033[?2004h'\n"
            "stty raw -echo\n"
            'touch "$1.ready"\n'
            "while IFS= read -r -d '' -n 1 byte; do printf '%s' \"$byte\" >>\"$1\"; done\n"
        )

        def attach(session: str, output: pathlib.Path) -> tuple[Client, str, str]:
            """Open a raw paste receiver and a separate source pane."""
            agent = self.tmux(
                "new-session",
                "-d",
                "-s",
                session,
                "-P",
                "-F",
                "#{pane_id}",
                shlex.join([str(agent_program), str(recorder), str(output)]),
            ).stdout.strip()
            self.assertTrue(agent)
            shell = self.tmux(
                "split-window", "-t", agent, "-P", "-F", "#{pane_id}", "sleep 30"
            ).stdout.strip()
            self.assertTrue(shell)
            wait_until(output.with_suffix(".ready").exists, "agent's raw input loop is ready")
            client = Client(self, session)
            self.clients.append(client)
            wait_until(lambda: self.client_pane(client) == shell, "client on its source pane")
            return client, shell, agent

        first_output, second_output = self.root / "first", self.root / "second"
        first, first_shell, first_agent = attach("paste-first", first_output)
        second, second_shell, second_agent = attach("paste-second", second_output)

        # Pause only the first caller, between its successful load and its
        # attempt to paste. The second caller can finish on its own queue.
        loaded, release = self.root / "loaded", self.root / "release"
        self.addCleanup(release.touch)
        wrapper = tools / "tmux"
        real_tmux = shlex.quote(shutil.which("tmux") or "tmux")
        wrapper.write_text(
            "#!/bin/sh\n"
            f'if [ "$1" = load-buffer ] && [ "$TMUX_PANE" = "{first_shell}" ]; then\n'
            f'  {real_tmux} "$@" || exit $?\n'
            f"  : >{shlex.quote(str(loaded))}\n"
            "  tries=0\n"
            f'  while [ ! -e {shlex.quote(str(release))} ] && [ "$tries" -lt 200 ]; do\n'
            "    sleep .05\n"
            "    tries=$((tries + 1))\n"
            "  done\n"
            f"  test -e {shlex.quote(str(release))}\n"
            "else\n"
            f'  exec {real_tmux} "$@"\n'
            "fi\n"
        )
        wrapper.chmod(0o755)
        self.tmux("set-environment", "-g", "PATH", f"{tools}:{self.environment['PATH']}")
        original_buffers = self.tmux("list-buffers", "-F", "#{buffer_name}").stdout

        self.press(first, b"A")
        wait_until(loaded.exists, "first caller loads its buffer")
        self.press(second, b"A")
        expected_second = f"\x1b[200~{second_shell}\x1b[201~"
        wait_until(
            lambda: second_output.exists() and second_output.read_text() == expected_second,
            "second caller pastes in its own pane",
        )
        release.touch()
        expected_first = f"\x1b[200~{first_shell}\x1b[201~"
        wait_until(
            lambda: first_output.exists() and first_output.read_text() == expected_first,
            "first caller still has its original buffer",
        )
        wait_until(lambda: self.client_pane(first) == first_agent, "first agent is focused")
        wait_until(lambda: self.client_pane(second) == second_agent, "second agent is focused")
        self.assertEqual(original_buffers, self.tmux("list-buffers", "-F", "#{buffer_name}").stdout)

    def test_prefix_A_cleans_up_when_the_agent_pane_disappears(self) -> None:
        """Close the exact destination after loading and before pasting."""
        tools = self.root / "bin"
        tools.mkdir()
        source = tools / "tmux-copy-last-output"
        source.write_text("#!/bin/sh\nprintf '%s' output\n")
        source.chmod(0o755)
        agent_program = tools / "codex"
        copy_bash(agent_program)
        agent = self.tmux(
            "new-window",
            "-P",
            "-F",
            "#{pane_id}",
            shlex.join([str(agent_program), "-c", "sleep 30; :"]),
        ).stdout.strip()
        self.assertTrue(agent)
        shell = self.tmux(
            "split-window", "-t", agent, "-P", "-F", "#{pane_id}", "sleep 30"
        ).stdout.strip()
        self.assertTrue(shell)
        wait_until(lambda: self.show(agent, "#{pane_current_command}") == "codex", "agent starts")
        client = Client(self)
        self.clients.append(client)
        wait_until(lambda: self.client_pane(client) == shell, "client on the source pane")

        wrapper = tools / "tmux"
        real_tmux = shlex.quote(shutil.which("tmux") or "tmux")
        wrapper.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = paste-buffer ]; then\n'
            f"  {real_tmux} kill-pane -t {shlex.quote(agent)} || exit $?\n"
            "fi\n"
            f'exec {real_tmux} "$@"\n'
        )
        wrapper.chmod(0o755)
        self.tmux("set-environment", "-g", "PATH", f"{tools}:{self.environment['PATH']}")
        self.tmux("set-buffer", "-b", "keep-me", "other client")
        original_buffers = self.tmux("list-buffers", "-F", "#{buffer_name}").stdout

        self.press(client, b"A")
        wait_until(
            lambda: agent not in self.tmux("list-panes", "-a", "-F", "#{pane_id}").stdout.split(),
            "agent closes before paste",
        )
        wait_until(
            lambda: self.tmux("list-buffers", "-F", "#{buffer_name}").stdout == original_buffers,
            "failed paste cleans up only its own buffer",
        )
        self.assertEqual(shell, self.client_pane(client))
        self.assertEqual("other client", self.tmux("show-buffer", "-b", "keep-me").stdout)

    def test_signal_return_resets_busy_only_for_the_shells_own_pane(self) -> None:
        """Exercise the consumer's tty proof with a real foreground shell."""
        if self.prompt is None:
            self.skipTest("candidate prompt is not supplied")
        tools = self.root / "reset-bin"
        tools.mkdir()
        calls = self.root / "reset-calls"
        marker = tools / "term-pane-mark"
        marker.write_text("#!/bin/sh\nprintf '%s\\n' \"$*\" >>" + shlex.quote(str(calls)) + "\n")
        marker.chmod(0o700)
        self.tmux("set-environment", "-g", "PATH", f"{tools}:{self.environment['PATH']}")
        script = self.root / "signal-return"
        script.write_text(
            '. "$1"\n'
            '[ -z "$2" ] || export TMUX_PANE="$2"\n'
            '__term_restore 137\nprintf "RECOVERED\\n"\n'
            "while read -r ignored; do :; done\n"
        )
        # new-window takes PATH from its invoking command client, which can
        # override the server's global environment. Pin this fixture's marker
        # in the actual child invocation rather than accidentally testing the
        # installed real marker and waiting for a log it never writes.
        command_prefix = ["env", f"PATH={tools}:{self.environment['PATH']}", "bash"]
        command = shlex.join([*command_prefix, str(script), str(self.prompt), ""])
        own = self.tmux("new-window", "-d", "-P", "-F", "#{pane_id}", command).stdout.strip()
        wait_for_line(calls, "foreground shell requests a busy reset")
        self.assertRegex(calls.read_text(), r"^reset busy --owner [1-9][0-9]*\n$")
        before = calls.read_bytes()
        other_command = shlex.join([*command_prefix, str(script), str(self.prompt), self.active])
        other = self.tmux(
            "new-window", "-d", "-P", "-F", "#{pane_id}", other_command
        ).stdout.strip()
        wait_until(
            lambda: "RECOVERED" in self.tmux("capture-pane", "-p", "-t", other).stdout,
            "foreign-pane recovery finishes",
        )
        self.assertEqual(before, calls.read_bytes(), "inherited foreign pane cannot be reset")
        self.tmux("kill-pane", "-t", own)
        self.tmux("kill-pane", "-t", other)

    def test_clipboard_popup_pastes_into_its_explicit_underlying_pane(self) -> None:
        """Drive the real popup and fzf, preserving trailing newlines."""
        if self.clip is None or shutil.which("fzf") is None:
            self.skipTest("clipboard popup requires candidate clip and fzf")
        helper = shutil.which("tmux-clip-paste")
        if helper is None:
            self.skipTest("clipboard popup requires tmux-tools")
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        data = self.root / "data"
        environment = dict(self.environment, XDG_DATA_HOME=str(data))
        payload = b"popup-selected\nline-two\n\n"
        subprocess.run(
            [str(self.clip), "capture", "--history-only"],
            input=payload,
            env=environment,
            check=True,
            timeout=5,
        )
        tools = self.root / "clipboard-bin"
        tools.mkdir()
        finished = self.root / "picker-finished"
        wrapper = tools / "clip"
        wrapper.write_text(
            "#!/bin/sh\n"
            + shlex.quote(str(self.clip))
            + ' "$@"\nresult=$?\n'
            + 'if [ "$1" = pick ]; then printf "%s:%s\\n" "$$" "$result" >>'
            + shlex.quote(str(finished))
            + '; fi\nexit "$result"\n'
        )
        wrapper.chmod(0o700)
        (tools / "tmux-clip-paste").symlink_to(helper)
        inherited_path = self.environment["PATH"]
        self.tmux("set-environment", "-g", "PATH", f"{tools}:{inherited_path}")
        self.tmux("set-environment", "-g", "XDG_DATA_HOME", str(data))
        recorder = self.root / "clipboard-recorder"
        recorder.write_text(
            "stty raw -echo\n"
            "printf '\\033[?2004hREADY\\n'\n"
            "while IFS= read -r -d '' -n 1 byte; do printf '%s' \"$byte\" >>\"$1\"; done\n"
        )
        received = self.root / "clipboard-received"
        target = self.tmux(
            "new-window", "-P", "-F", "#{pane_id}", f"bash '{recorder}' '{received}'"
        ).stdout.strip()
        wait_until(
            lambda: "READY" in self.tmux("capture-pane", "-p", "-t", target).stdout,
            "clipboard destination ready",
        )
        modes_before = self.tmux(
            "list-panes", "-a", "-F", "#{pane_id}:#{pane_in_mode}"
        ).stdout.splitlines()
        self.press(client, b"P")

        def wait_for_picker(description: str) -> None:
            # The second identical popup may omit unchanged prompt text from
            # its terminal delta. Request a complete render until it is seen.
            try:
                client.redraw_until(lambda rendered: b"clip>" in rendered, description)
            except AssertionError as error:
                raise AssertionError(
                    f"{error}; messages={self.tmux('show-messages').stdout}"
                ) from error

        wait_for_picker("real clipboard picker visible")
        client.send(b"\r")
        wait_until(
            lambda: received.exists() and b"\x1b[201~" in received.read_bytes(),
            "popup selection reaches its underlying pane",
        )
        expected = b"\x1b[200~" + payload + b"\x1b[201~"
        self.assertEqual(expected, received.read_bytes().replace(b"\r", b"\n"))

        def picker_reaped(count: int) -> bool:
            if not finished.exists():
                return False
            rows = finished.read_text().splitlines()
            if len(rows) < count:
                return False
            pid = int(rows[count - 1].split(":")[0])
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return True
            return False

        wait_until(lambda: picker_reaped(1), "successful popup process reaped")
        client.pump_until_quiet("successful popup returns to its source pane")
        before = received.read_bytes()
        self.press(client, b"P")
        wait_for_picker("second picker visible")
        client.send(b"\x1b")
        wait_until(lambda: picker_reaped(2), "cancelled popup process reaped")
        client.pump_until_quiet("cancelled popup returns to its source pane")
        self.assertEqual(
            modes_before,
            self.tmux("list-panes", "-a", "-F", "#{pane_id}:#{pane_in_mode}").stdout.splitlines(),
            "cancellation preserves existing modes instead of opening an error view",
        )
        # A later sentinel proves the cancellation had its turn; it must not
        # consume an older handoff or inject any cancelled selection.
        client.send(b"CANCEL-SENTINEL")

        def sentinel_received() -> bool:
            # Keep servicing the actual terminal while tmux dispatches input;
            # a blocking send-keys CLI cannot drain this attached client's PTY.
            client.pump(0.02)
            return received.read_bytes().endswith(b"CANCEL-SENTINEL")

        wait_until(sentinel_received, "cancellation sentinel")
        self.assertEqual(before + b"CANCEL-SENTINEL", received.read_bytes())

        # Empty and absent histories are both normal no-selection outcomes.
        # Exercise each through the actual binding, not just clip's exit code:
        # run-shell must not turn them into a view that eats subsequent input.
        subprocess.run(
            [str(self.clip), "clear"], env=environment, check=True, capture_output=True, timeout=5
        )
        for index, history in enumerate(("empty", "absent"), start=3):
            with self.subTest(history=history):
                if history == "absent":
                    (data / "clip").rmdir()
                prior = received.read_bytes()
                self.press(client, b"P")

                def no_selection_finished(expected_count: int = index) -> bool:
                    client.pump(0.02)
                    return picker_reaped(expected_count)

                wait_until(no_selection_finished, f"{history} picker exits without a selection")
                self.assertEqual("3", finished.read_text().splitlines()[index - 1].split(":")[1])
                self.assertEqual(
                    modes_before,
                    self.tmux(
                        "list-panes", "-a", "-F", "#{pane_id}:#{pane_in_mode}"
                    ).stdout.splitlines(),
                )
                sentinel = f"{history.upper()}-SENTINEL".encode()
                client.send(sentinel)

                def typed_after_no_selection(expected: bytes = sentinel) -> bool:
                    client.pump(0.02)
                    return received.read_bytes().endswith(expected)

                wait_until(typed_after_no_selection, f"typing works after {history} history")
                self.assertEqual(prior + sentinel, received.read_bytes())

    def test_clip_copy_reaches_its_client_while_another_is_active(self) -> None:
        """clip copy --client checks the client it names, in any session.

        prefix o and the pane menu hand clip the pressing client. Asked by
        display-message -c, tmux answers for the most recently active client
        instead, so the copy failed whenever a client of another session had
        typed since.
        """
        if self.clip is None:
            self.skipTest("client copies require candidate clip")
        self.tmux("new-session", "-d", "-s", "other", "cat >/dev/null")
        pressing = Client(self)
        self.clients.append(pressing)
        other = Client(self, "other")
        self.clients.append(other)
        names = dict(
            line.split(maxsplit=1)
            for line in self.tmux(
                "list-clients", "-F", "#{client_pid} #{client_name}"
            ).stdout.splitlines()
        )
        name = names.get(str(pressing.pid), "")
        self.assertTrue(name, "the pressing client has a name")
        # The other session's client types last, so tmux's choice is it.
        other.send(b"x")
        other.pump(0.3)
        while self.tmux("delete-buffer", check=False).returncode == 0:
            pass
        environment = {
            **self.environment,
            "TMUX": f"{self.socket},0,0",
            "XDG_DATA_HOME": str(self.root / "client-data"),
        }
        copied = subprocess.run(
            [str(self.clip), "copy", "--client", name, "--pane", self.active],
            input="the last command's output\n",
            env=environment,
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(0, copied.returncode, copied.stderr)
        self.assertEqual("the last command's output\n", self.tmux("show-buffer").stdout)

    def test_prefix_g_and_G_open_popups_in_the_pane_directory(self) -> None:
        """Press prefix g and G and check what each popup ran, and where.

        The popup programs are stand-ins that record their working directory
        and TMUX_PANE, then exit, so each popup closes itself. tmux gives a
        popup no TMUX_PANE, while any pane (a split, a window) has one, so
        an empty TMUX_PANE proves a popup ran it.
        """
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        work = self.root / "work dir"
        work.mkdir()
        stub = self.root / "popup-bin"
        stub.mkdir()
        shell_marker = self.root / "shell-ran"
        git_marker = self.root / "lazygit-ran"
        shell = stub / "scratch-shell"
        record = 'printf "%s %s\\n" "$(pwd)" "${TMUX_PANE:-popup}"'
        shell.write_text(f'#!/bin/sh\n{record} > "{shell_marker}"\n')
        shell.chmod(0o755)
        pane = self.tmux(
            "new-window", "-P", "-F", "#{pane_id}", "-c", str(work), "sleep 30"
        ).stdout.strip()
        wait_until(lambda: self.current_pane(client) == pane, "client on the work pane")
        self.tmux("set-option", "-g", "default-command", str(shell))

        self.press(client, b"g")
        wait_for_line(shell_marker, "prefix g runs the default shell in a popup")
        # pwd prints the physical path: macOS puts /tmp under /private.
        self.assertEqual(f"{work.resolve()} popup", shell_marker.read_text().strip())

        # Without lazygit on the server's PATH, prefix G only says so.
        path = self.tmux("show-environment", "-g", "PATH", check=False).stdout.strip()
        base_path = path.partition("=")[2] if path.startswith("PATH=") else os.environ["PATH"]
        bare_path = ":".join(
            d for d in base_path.split(":") if d and not (pathlib.Path(d) / "lazygit").exists()
        )
        self.tmux("set-environment", "-g", "PATH", bare_path)
        self.press(client, b"G")
        wait_until(
            lambda: "lazygit is not installed" in self.shown_messages(),
            "prefix G reports a missing lazygit",
        )
        lazygit = stub / "lazygit"
        lazygit.write_text(f'#!/bin/sh\n{record} > "{git_marker}"\n')
        lazygit.chmod(0o755)
        self.tmux("set-environment", "-g", "PATH", f"{stub}:{bare_path}")
        self.press(client, b"G")
        wait_for_line(git_marker, "prefix G runs lazygit in a popup")
        self.assertEqual(f"{work.resolve()} popup", git_marker.read_text().strip())

    def test_prefix_n_opens_a_task_window(self) -> None:
        """Press prefix n, pick from the menu, check the layout and the name.

        Every pane runs a stand-in shell that records the keys it receives, so
        the test sees what was typed into each pane. The directory name holds a
        quote, which must reach tmux as data, as must the quotes in the typed
        command line. (The directory holds no $: tmux 3.4 itself escapes $ when
        it expands formats, as prefix c shows.)
        """
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        work = self.root / 'task "q" dir'
        work.mkdir()
        recorder = self.root / "task-recorder"
        recorder.write_text(
            "stty raw -echo\n"
            'log="$1/${TMUX_PANE#%}.keys"; : > "$log"\n'
            "while IFS= read -r -d '' -n 1 b; do printf '%s' \"$b\" >> \"$log\"; done\n"
        )
        stand_in = f"bash '{recorder}' '{self.root}'"
        self.tmux("set-option", "-g", "default-command", stand_in)
        start = self.tmux(
            "new-window", "-P", "-F", "#{pane_id}", "-c", str(work), stand_in
        ).stdout.strip()
        wait_until(lambda: self.current_pane(client) == start, "client on the start pane")

        def keys(pane: str) -> str:
            log = self.root / f"{pane.lstrip('%')}.keys"
            return log.read_text() if log.exists() else ""

        def entered(pane: str, line: str) -> bool:
            """Whether pane received line and then Enter, and nothing else."""
            # Enter arrives as \n instead of \r when it beats the stand-in's
            # stty raw, since the terminal then still maps CR to NL.
            return keys(pane) in (line + "\r", line + "\n")

        def show(window: str, fmt: str) -> str:
            return self.tmux("display-message", "-p", "-t", window, fmt).stdout.strip()

        def send_when_shown(needle: bytes, payload: bytes) -> None:
            """Wait until the client draws needle, then type payload."""
            seen = bytearray()

            def shown() -> bool:
                seen.extend(client.pump(0.1))
                return needle in seen

            wait_until(shown, f"{needle.decode()} is shown")
            client.send(payload)

        def open_task(menu_key: bytes, *answers: bytes) -> list[str]:
            """Pick menu_key, then submit each answer once its prompt shows."""
            before = set(self.tmux("list-windows", "-F", "#{window_id}").stdout.split())
            client.send(b"\x02n")
            send_when_shown(b"New task window", menu_key)
            prompts = [b"Command:"] if menu_key == b"o" else []
            self.assertEqual(len(prompts), len(answers), "one answer per prompt")
            # Indexed, not zip(strict=...), which needs Python 3.10.
            for index, prompt in enumerate(prompts):
                send_when_shown(prompt, answers[index])
            created: list[str] = []

            def new_window() -> bool:
                listed = self.tmux("list-windows", "-F", "#{window_id}").stdout.split()
                created[:] = [w for w in listed if w not in before]
                return bool(created)

            wait_until(new_window, "prefix n opens a window")
            panes = self.tmux("list-panes", "-t", created[0], "-F", "#{pane_id}").stdout.split()
            return [created[0], *panes]

        def named_automatically(window: str) -> None:
            """The window keeps tmux's automatic name: here, the directory's."""
            self.assertEqual("1", show(window, "#{automatic-rename}"))
            if termux_tmux_never_renames():
                print(f"note: {window} name wait skipped (Termux tmux 3.8+)", file=sys.stderr)
                return
            try:
                wait_until(
                    lambda: show(window, "#{window_name}") == work.name,
                    f"{window} is named after its directory",
                )
            except AssertionError:
                # Name what it settled on, and what its panes run, rather than
                # only timing out: a slow host and a wrong name read the same.
                panes = []
                for row in self.tmux(
                    "list-panes",
                    "-t",
                    window,
                    "-F",
                    "#{pane_pid}\t#{pane_current_command}\t#{pane_current_path}",
                ).stdout.splitlines():
                    pid, command, path = (row.split("\t") + ["", ""])[:3]
                    try:
                        cwd = os.readlink(f"/proc/{pid}/cwd")
                    except OSError as error:
                        cwd = f"unreadable ({error.strerror})"
                    panes.append(f"{command} path={path!r} /proc cwd={cwd!r}")
                # SIGUSR2 starts the server's log; prompt the pane for output
                # (automatic rename runs only after it changes) and keep the
                # log lines for this window, which name each rename decision.
                server = show(window, "#{pid}")
                server_cwd = os.readlink(f"/proc/{server}/cwd")
                os.kill(int(server), signal.SIGUSR2)
                self.tmux("send-keys", "-t", window, "echo renamed", "Enter")
                time.sleep(2)
                os.kill(int(server), signal.SIGUSR2)
                log_lines = []
                for log in pathlib.Path(server_cwd).glob(f"tmux-server-{server}.log"):
                    log_lines = [
                        line
                        for line in log.read_text(errors="replace").splitlines()
                        if f" {window} " in line
                    ][-15:]
                    log.unlink()
                version = self.tmux("-V").stdout.strip()
                evaluated = show(window, "#{E:automatic-rename-format}")
                apps = show(window, "#{E:@window_apps}")
                self.assertEqual(
                    work.name,
                    show(window, "#{window_name}"),
                    f"{window}'s name ({version}); format evaluates to {evaluated!r}, "
                    f"apps {apps!r}; panes: {panes}; after output the name is "
                    f"{show(window, '#{window_name}')!r}; server log: {log_lines}",
                )
                raise

        # codex
        window, agent, shell = open_task(b"x")
        named_automatically(window)

        def directory(pane: str) -> pathlib.Path:
            return pathlib.Path(show(pane, "#{pane_current_path}")).resolve()

        for pane in (agent, shell):
            # A new pane's directory can read empty, or the server's, until
            # its process has started, so wait for it to settle.
            try:
                wait_until(
                    lambda pane=pane: directory(pane) == work.resolve(),
                    f"{pane} starts in the current pane's directory",
                )
            except AssertionError:
                # Name the directory it settled on rather than only timing out.
                self.assertEqual(work.resolve(), directory(pane), f"{pane}'s directory")
                raise
        widths = [int(show(pane, "#{pane_width}")) for pane in (agent, shell)]
        share = widths[0] / (widths[0] + widths[1] + 1)
        self.assertLess(abs(share - 0.6), 0.05, f"the agent pane takes about 60%: {widths}")
        self.assertEqual(agent, self.current_pane(client), "the agent pane has focus")
        wait_until(lambda: entered(agent, "codex"), "codex and Enter are typed into the agent pane")
        self.assertEqual("", keys(shell), "nothing is typed into the shell pane")

        # claude
        window, agent, shell = open_task(b"c")
        named_automatically(window)
        wait_until(
            lambda: entered(agent, "claude"), "claude and Enter are typed into the agent pane"
        )
        self.assertEqual("", keys(shell))

        # pi
        window, agent, shell = open_task(b"p")
        named_automatically(window)
        wait_until(lambda: entered(agent, "pi"), "pi and Enter are typed into the agent pane")
        self.assertEqual("", keys(shell))

        # "shell only" types nothing.
        window, left, right = open_task(b"s")
        named_automatically(window)
        self.assertEqual(("", ""), (keys(left), keys(right)))

        # "other" types the command line it is given, quotes and command
        # syntax included.
        line = """codex resume --last 'x' "y;~" $HOME"""
        window, agent, shell = open_task(b"o", line.encode() + b"\r")
        named_automatically(window)
        wait_until(
            lambda: entered(agent, line),
            "other types its command line and Enter into the agent pane",
        )
        self.assertEqual("", keys(shell))

    # Oversized clients. A closing terminal can report garbage such as
    # 43690x43690; drawing a client that size takes the server minutes, during
    # which it answers no client. A regression shows up as one of the waits
    # below timing out.
    def client_sizes(self) -> dict[str, str]:
        rows = self.tmux("list-clients", "-F", "#{client_tty} #{client_width}x#{client_height}")
        return dict(row.split() for row in rows.stdout.splitlines())

    def window_size(self) -> str:
        return self.show(self.active, "#{window_width}x#{window_height}")

    def global_option(self, name: str) -> str:
        return self.tmux("show-options", "-gv", name, check=False).stdout.strip()

    def make_most_active(self, client: Client) -> None:
        """Type into client so tmux treats it as the current client.

        A command from outside any client, like this one, runs against the
        current client, which is what a bare command in a hook would hit.
        """
        # Corrupt the old client's size only after this client's attach queue
        # finishes (see wait_attached).
        self.wait_attached(client)
        client.send(b"x")
        wait_until(
            lambda: self.show(self.active, "#{client_name}") == client.tty,
            "the typing client to become the current client",
        )

    def wait_attached(self, client: Client) -> None:
        """Wait until every client-attached hook has run for client.

        The first render can precede attach-hook completion: base's attach
        hook waits on a run-shell, which a busy host can stretch well past
        the render. tmux suppresses resize hooks while another notification
        hook is running, so a client resized before then skips the guard and
        tmux draws it at the bad size, a gap 10-base.conf documents. That
        stalls the server (tmux 3.8) or crashes it (3.6b), and every wait
        after it times out. skip_without_guard records the last attach hook.
        """
        wait_until(
            lambda: self.global_option("@test_attached") == client.tty,
            f"{client.tty}'s attach hooks to finish",
        )
        # Output that still waits for this terminal opens the same gap: tmux
        # can write it in one server loop with the resize, and then draws the
        # client at the bad size before the guard's second step.
        client.settle()

    def assert_refused(self, victim: Client, healthy: Client | None, window: str) -> None:
        """The oversized client exits cleanly and nothing else changes.

        With no client left, the window keeps an ordinary size rather than
        the one it had.
        """
        wait_until(victim.exited, "the oversized client to exit")
        self.assertEqual(0, victim.status)
        self.assertEqual([healthy.tty] if healthy else [], list(self.client_sizes()))
        if healthy:
            self.assertEqual(window, self.window_size())
        else:
            width, height = map(int, self.window_size().split("x"))
            self.assertLessEqual(max(width, height), 4000)
        detached = self.global_option("@oversized_client_detached")
        if victim.tty:
            self.assertEqual(victim.tty, detached)
        else:
            # A client refused at attach is gone before its tty is known.
            self.assertNotEqual("", detached)
        self.assertNotEqual(healthy.tty if healthy else None, detached)
        self.assertLessEqual(int(self.global_option("@test_widest")), 4000)
        # The guard changes window-size only for one server loop.
        self.assertEqual("latest", self.global_option("window-size"))
        self.assertEqual("", self.global_option("@tmux_window_size_restore"))
        self.assertEqual("", self.global_option("@tmux_lone_window"))
        local = self.tmux("show-options", "-wv", "-t", self.active, "window-size", check=False)
        self.assertEqual("", local.stdout.strip())

    def skip_without_guard(self) -> None:
        if not self.tmux_at_least(3, 4):
            self.skipTest("the oversized-client guard needs tmux 3.4")
        self.tmux(
            "set-hook",
            "-g",
            "client-attached[999999]",
            "set-option -gF @test_attached '#{hook_client}'",
        )
        # Record the widest any window gets, so a window that grew toward the
        # bad client and shrank back still fails.
        self.tmux("set-option", "-g", "@test_widest", "0")
        self.tmux(
            "set-hook",
            "-g",
            "window-resized[999]",
            "set-option -gF @test_widest "
            "'#{?#{e|>:#{window_width},#{@test_widest}},#{window_width},#{@test_widest}}'",
        )

    def test_an_oversized_client_is_detached_before_it_is_drawn(self) -> None:
        self.skip_without_guard()
        healthy = Client(self)
        self.clients.append(healthy)
        window = self.window_size()
        victim = Client(self)
        self.clients.append(victim)
        self.wait_attached(victim)
        victim.resize(43690, 43690)
        self.assert_refused(victim, healthy, window)

    def test_the_guard_detaches_the_oversized_client_not_the_active_one(self) -> None:
        self.skip_without_guard()
        victim = Client(self)
        self.clients.append(victim)
        # Model a slow attach helper: without the completion marker above,
        # resizing the older client here drops its guard hook and stalls tmux.
        self.tmux("set-hook", "-g", "client-attached[50]", 'run-shell "sleep 1"')
        healthy = Client(self)
        self.clients.append(healthy)
        window = self.window_size()
        # In real use the terminal that breaks is not the one being typed in.
        self.make_most_active(healthy)
        # The old client has gone unread since its first render. A terminal
        # whose output is backed up can catch up in the same server loop as
        # its resize, and tmux then draws it at the bad size before the
        # guard's second step: catch it up first, as a terminal being read
        # would be.
        victim.settle()
        victim.resize(43690, 43690)
        self.assert_refused(victim, healthy, window)

    def test_an_oversized_only_client_leaves_its_window_ordinary(self) -> None:
        self.skip_without_guard()
        # Fill the pane: tmux reflows every written cell when it resizes.
        self.tmux("send-keys", "-t", self.active, "-l", "x" * 4000)
        window = self.window_size()
        victim = Client(self)
        self.clients.append(victim)
        self.wait_attached(victim)
        victim.resize(43690, 43690)
        self.assert_refused(victim, None, window)

    def test_a_client_attaching_with_an_oversized_terminal_is_detached(self) -> None:
        self.skip_without_guard()
        healthy = Client(self)
        self.clients.append(healthy)
        window = self.window_size()
        victim = Client(self, size=(43690, 43690), wait=False)
        self.clients.append(victim)
        self.assert_refused(victim, healthy, window)

    def test_the_size_limit_is_4000_cells_each_way(self) -> None:
        self.skip_without_guard()
        healthy = Client(self)
        self.clients.append(healthy)
        for rows, columns, kept in (
            (50, 4000, True),
            (4000, 80, True),
            (50, 4001, False),
            (4001, 80, False),
        ):
            with self.subTest(size=f"{columns}x{rows}"):
                self.tmux("set-option", "-gu", "@oversized_client_detached")
                # A closed client's tty can be the next one's, so clear the
                # marker rather than let it name the new client in advance.
                self.tmux("set-option", "-gu", "@test_attached")
                window = self.window_size()
                client = Client(self)
                self.clients.append(client)
                self.wait_attached(client)
                client.resize(rows, columns)
                if not kept:
                    self.assert_refused(client, healthy, window)
                    continue
                # tmux runs the hook before it reads the next command, so once
                # list-clients shows the new size the guard has already passed.
                size = f"{columns}x{rows}"
                tty = client.tty
                wait_until(
                    lambda tty=tty, size=size: self.client_sizes().get(tty) == size,
                    f"the client to report {size}",
                )
                self.assertEqual("", self.global_option("@oversized_client_detached"))
                client.close()
                wait_until(
                    lambda tty=tty: tty not in self.client_sizes(),
                    "the client to leave",
                )

    def test_the_guard_skips_a_connection_that_has_not_identified(self) -> None:
        self.skip_without_guard()
        client = Client(self)
        self.clients.append(client)
        # A tmux command that has connected but not yet identified itself is
        # a client with no name. Hold one open while the guard's hook runs.
        # The server accepts connections in order, so once a later command
        # has been answered it has accepted this one too.
        pending = socket.socket(socket.AF_UNIX)
        self.addCleanup(pending.close)
        pending.connect(str(self.socket))
        self.tmux("display-message", "-p", "")
        client.resize(40, 120)
        wait_until(
            lambda: self.client_sizes().get(client.tty) == "120x40",
            "the client to report 120x40",
        )
        self.assertEqual("", self.global_option("@oversized_client_detached"))

    def shown_messages(self, client: Client | None = None) -> str:
        """Return the log lines of the messages tmux really displayed.

        show-messages also logs every command a key runs, before it runs. Such a
        line holds the text of a message the binding may never show, so a search
        of the whole log can end before the binding has decided.
        """
        target = ("-t", client.tty) if client else ()
        log = self.tmux("show-messages", *target).stdout
        return "\n".join(re.findall(r"(?m)^[\d:]+ \S+ message: .*$", log))

    # Right-click menus and the command palette. These cases read client
    # state through list-clients, which answers for each client exactly.
    def client_pane(self, client: Client) -> str:
        rows = self.tmux("list-clients", "-F", "#{client_tty} #{pane_id}").stdout.splitlines()
        return next((row.split()[1] for row in rows if row.split()[0] == client.tty), "")

    def show(self, target: str, fmt: str) -> str:
        return self.tmux("display-message", "-p", "-t", target, fmt).stdout.strip()

    def wait_drawn(self, client: Client, needle: bytes, description: str) -> None:
        """Service the client until its terminal output contains needle."""
        seen = bytearray()

        def drawn() -> bool:
            seen.extend(client.pump(0.05))
            return needle in seen

        wait_until(drawn, description)

    def tmux_at_least(self, major: int, minor: int) -> bool:
        """Whether this tmux is MAJOR.MINOR or newer, by the shared version rule."""
        return tmux_version.at_least(self.tmux("-V").stdout, (major, minor))

    def right_click(
        self, client: Client, x: int, y: int, *, meta: bool = False, opens: bytes = b""
    ) -> None:
        """Press and release the right button at 1-based cell x, y (SGR).

        Earlier output is drained first, so a wait_drawn after the click sees
        only what the click draws, not an earlier menu. With opens, the
        release waits until the menu showing it is drawn, so the release
        reaches that menu rather than arriving before tmux opened it.
        """
        client.pump(0.2)
        button = 2 + (8 if meta else 0)
        client.send(f"\x1b[<{button};{x};{y}M".encode())
        if opens:
            self.wait_drawn(client, opens, f"the menu showing {opens.decode()}")
        else:
            time.sleep(0.05)
        client.send(f"\x1b[<{button};{x};{y}m".encode())

    def click_pane(
        self, client: Client, pane: str, *, meta: bool = False, row: int = 1, opens: bytes = b""
    ) -> None:
        """Right-click column 2 of pane row ROW (0-based), below the top status line."""
        left, top = (int(n) for n in self.show(pane, "#{pane_left} #{pane_top}").split())
        self.right_click(client, left + 3, top + row + 2, meta=meta, opens=opens)

    def recorder_pane(
        self, name: str, received: pathlib.Path, *, mouse: bool, wrapper: str = ""
    ) -> str:
        """Start a window whose program records every byte it receives.

        The program is a bash copy named NAME, so pane_current_command reports
        it; with mouse it turns on mouse reporting first, as Neovim or a nested
        tmux does. With WRAPPER it runs under a bash copy of that name, which
        pane_current_command reports instead, as for termnav ssh.
        """
        tools = self.root / "programs"
        tools.mkdir(exist_ok=True)
        program = tools / name
        if not program.exists():
            copy_bash(program)
        script = self.root / f"{name}-recorder"
        script.write_text(
            ("printf '\\033[?1000h\\033[?1006h'\n" if mouse else "")
            + "stty raw -echo\n"
            + "while IFS= read -r -d '' -n 1 byte; do printf '%s' \"$byte\" >>\"$1\"; done\n"
        )
        command = shlex.join([str(program), str(script), str(received)])
        if wrapper:
            # The trailing no-op keeps the wrapper from exec-ing the recorder.
            command = self.program_command(wrapper, command + "; :")
        pane = self.tmux("new-window", "-P", "-F", "#{pane_id}", command).stdout.strip()
        self.assertRegex(pane, r"^%[0-9]+$", "tmux returned no pane id")
        shown = wrapper or name
        wait_until(
            lambda: (
                self.show(pane, "#{pane_current_command} #{mouse_any_flag}")
                == f"{shown} {1 if mouse else 0}"
            ),
            f"{shown} runs with mouse reporting {'on' if mouse else 'off'}",
        )
        return pane

    def test_right_click_opens_the_pane_menu_on_the_pane_clicked(self) -> None:
        """Right-click an unfocused pane, then split it from its menu.

        The click selects the pane, the menu stays open after the button
        comes up, and its split starts in that pane's directory.
        """
        client = Client(self)
        self.clients.append(client)
        left_dir = self.root / "left dir"
        right_dir = self.root / "right 'dir"
        left_dir.mkdir()
        right_dir.mkdir()
        left = self.tmux(
            "new-window", "-P", "-F", "#{pane_id}", "-c", str(left_dir), "sleep 30"
        ).stdout.strip()
        right = self.tmux(
            "split-window",
            "-h",
            "-d",
            "-t",
            left,
            "-P",
            "-F",
            "#{pane_id}",
            "-c",
            str(right_dir),
            "sleep 30",
        ).stdout.strip()
        self.assertRegex(right, r"^%[0-9]+$", "tmux returned no pane id")
        wait_until(lambda: self.client_pane(client) == left, "client on the left pane")

        self.click_pane(client, right)
        wait_until(lambda: self.client_pane(client) == right, "right-click selects the pane")
        self.wait_drawn(client, b"Split side by side", "the pane menu opens and stays open")
        client.send(b"%")
        window = self.show(right, "#{window_id}")
        wait_until(lambda: self.show(window, "#{window_panes}") == "3", "the menu splits the pane")
        new = self.client_pane(client)
        self.assertNotIn(new, (left, right))
        wait_until(
            lambda: (
                pathlib.Path(self.show(new, "#{pane_current_path}")).resolve()
                == right_dir.resolve()
            ),
            "the split starts in the clicked pane's directory",
        )

        # Closing from the menu asks first, then closes the pane clicked,
        # named explicitly because the confirmation runs without the menu's
        # target before tmux 3.4. A second press within tmux's double-click
        # interval would arrive as a DoubleClick key, so let it pass.
        time.sleep(0.6)
        self.click_pane(client, left)
        wait_until(lambda: self.client_pane(client) == left, "right-click selects the left pane")
        self.wait_drawn(client, b"Close the pane...", "the pane menu offers to close the pane")
        client.send(b"x")
        self.wait_drawn(client, b"? (y/n)", "closing asks first")
        client.send(b"y")
        wait_until(lambda: self.show(window, "#{window_panes}") == "2", "the pane closes")
        panes = self.tmux("list-panes", "-t", window, "-F", "#{pane_id}").stdout.split()
        self.assertNotIn(left, panes)

        # The menu opens the task-window menu with its directory escapes
        # intact: "shell only" opens both panes in the quoted directory.
        self.tmux("select-pane", "-t", right)
        wait_until(lambda: self.client_pane(client) == right, "client on the right pane")
        before = set(self.tmux("list-windows", "-F", "#{window_id}").stdout.split())
        client.send(b"\x02>")
        self.wait_drawn(client, b"New task window...", "the pane menu offers a task window")
        client.send(b"n")
        self.wait_drawn(client, b"shell only", "the task-window menu opens")
        client.send(b"s")

        def task_window() -> str:
            after = self.tmux("list-windows", "-F", "#{window_id}").stdout.split()
            created = [w for w in after if w not in before]
            return created[0] if created else ""

        wait_until(lambda: task_window() != "", "the task window opens")
        task_panes = self.tmux("list-panes", "-t", task_window(), "-F", "#{pane_id}").stdout.split()
        self.assertEqual(2, len(task_panes))
        for task_pane in task_panes:
            wait_until(
                lambda task_pane=task_pane: (
                    pathlib.Path(self.show(task_pane, "#{pane_current_path}")).resolve()
                    == right_dir.resolve()
                ),
                f"{task_pane} starts in the menu pane's directory",
            )

        # Text under the pointer is copied as data, even when it starts with
        # - or ~ (a diff line, a path), or holds quotes and $. The lines sit
        # low in the pane, so the menu, too tall to fit below the pointer in
        # this terminal, opens above it.
        line = """-removed ~/x "q" $HOME"""
        home_line = "~/notes q"
        text = self.tmux(
            "new-window",
            "-P",
            "-F",
            "#{pane_id}",
            f"printf '%.0s\\n' $(seq 20); printf '%s\\n%s' '{line}' '{home_line}'; sleep 30",
        ).stdout.strip()
        wait_until(
            lambda: (
                self.tmux("capture-pane", "-p", "-t", text).stdout.splitlines()[20:22]
                == [line, home_line]
            ),
            "the lines show on pane rows 20 and 21",
        )
        wait_until(lambda: self.client_pane(client) == text, "client on the text pane")
        for row, expected in ((20, line), (21, home_line)):
            time.sleep(0.6)
            self.click_pane(client, text, row=row, opens=b"Copy the line")
            client.send(b"l")
            wait_until(
                lambda expected=expected: self.tmux("show-buffer", check=False).stdout == expected,
                f"pane row {row} is copied as it reads",
            )

        # Clicked low in the pane, the menu opens above the pointer rather
        # than over it, where the button coming up would close it or run the
        # item under the pointer: nothing has run when it comes up, and the
        # menu is still open for the split. Row 16 leaves room above for the
        # menu inside the window: since tmux 3.8 a menu cannot cover the
        # status line, which older versions let it borrow.
        time.sleep(0.6)
        self.click_pane(client, text, row=16, opens=b"Close the pane")
        client.pump(0.3)
        self.assertEqual("1", self.show(text, "#{window_panes}"))
        self.assertEqual(text, self.client_pane(client))
        client.send(b"%")
        wait_until(
            lambda: self.show(text, "#{window_panes}") == "2", "the menu stayed open for the split"
        )

    def test_a_program_using_the_mouse_keeps_the_right_click(self) -> None:
        """A mouse-reporting program gets the right-click; Option opens the menu."""
        client = Client(self)
        self.clients.append(client)
        received = self.root / "mouse-received"
        pane = self.recorder_pane("mouseapp", received, mouse=True)
        wait_until(lambda: self.client_pane(client) == pane, "client on the program's pane")

        self.click_pane(client, pane)
        wait_until(
            lambda: received.exists() and b"\x1b[<2;" in received.read_bytes(),
            "the program receives the right-click",
        )
        # The menu is not drawn over it: a following key reaches the program.
        client.send(b"q")
        wait_until(lambda: received.read_bytes().endswith(b"q"), "keys still go to the program")

        time.sleep(0.6)
        self.click_pane(client, pane, meta=True)
        self.wait_drawn(client, b"Split side by side", "Option-right-click opens the menu")
        # The menu takes C-c, which closes it, so only q reaches the program.
        # (A client's first Escape after attaching can be read as the start
        # of a terminal reply, so these cases close menus with C-c.)
        before = received.read_bytes()
        client.send(b"\x03")
        client.pump(0.2)
        client.send(b"q")
        wait_until(lambda: received.read_bytes() == before + b"q", "the menu has closed")

    def test_menu_items_grey_out_where_they_cannot_apply(self) -> None:
        """Greyed items ignore their key; the same items work when they apply.

        After each greyed key the menu must still be open, so a following key
        that applies proves the greyed one was ignored rather than chosen.
        """
        client = Client(self)
        self.clients.append(client)
        # One window holding one pane: zoom and moving the window cannot apply.
        self.tmux("kill-pane", "-t", self.inactive)
        window = self.show(self.active, "#{window_id}")

        def windows() -> list[str]:
            return self.tmux("list-windows", "-F", "#{window_id}").stdout.split()

        client.send(b"\x02>")
        self.wait_drawn(client, b"Zoom", "prefix > opens the pane menu")
        client.send(b"z")
        client.pump(0.3)
        client.send(b"%")
        wait_until(lambda: self.show(window, "#{window_panes}") == "2", "the menu stays open")
        self.assertEqual("0", self.show(window, "#{window_zoomed_flag}"), "zoom is greyed out")

        client.send(b"\x02<")
        self.wait_drawn(client, b"Move left", "prefix < opens the window menu")
        client.send(b"l")
        client.send(b"r")
        client.pump(0.3)
        self.assertEqual([window], windows(), "moving the only window is greyed out")
        client.send(b"c")
        wait_until(lambda: len(windows()) == 2, "the window menu stays open")
        self.assertEqual(window, windows()[0])

        # Back on the first window, which now has two panes, zoom applies.
        self.tmux("select-window", "-t", window)
        wait_until(
            lambda: self.tmux("list-clients", "-F", "#{window_id}").stdout.strip() == window,
            "client back on the first window",
        )
        client.send(b"\x02>")
        self.wait_drawn(client, b"Zoom", "prefix > opens the pane menu again")
        client.send(b"z")
        wait_until(lambda: self.show(window, "#{window_zoomed_flag}") == "1", "zoom applies")

    def test_the_window_menu_acts_on_the_tab_clicked(self) -> None:
        """Right-click background tabs to move, rename and close them."""
        client = Client(self)
        self.clients.append(client)
        # A fixed-width status-left lets the clicks aim at the tabs.
        self.tmux("set-option", "-g", "status-left", "[S] ")
        first = self.show(self.active, "#{window_id}")
        self.tmux("rename-window", "-t", first, "one")
        second = self.tmux(
            "new-window", "-d", "-n", "two", "-P", "-F", "#{window_id}", "sleep 30"
        ).stdout.strip()
        third = self.tmux(
            "new-window", "-d", "-n", "three", "-P", "-F", "#{window_id}", "sleep 30"
        ).stdout.strip()

        def order() -> list[str]:
            return self.tmux("list-windows", "-F", "#{window_id}").stdout.split()

        self.assertEqual([first, second, third], order())
        # "[S] " then " 1:one " then a space: tab two starts at cell 13.
        self.right_click(client, 15, 1)
        self.wait_drawn(client, b"Move right", "a right-click on a tab opens its window menu")
        client.send(b"r")
        wait_until(lambda: order() == [first, third, second], "the clicked window moves right")
        # A right-click selects the tab, as it selects a pane: since tmux 3.8
        # a background tab's menu would draw on that hidden window.
        self.assertEqual(second, self.tmux("list-clients", "-F", "#{window_id}").stdout.strip())

        # Renaming starts from the clicked window's name and renames it.
        time.sleep(0.6)
        self.right_click(client, 15, 1)
        self.wait_drawn(client, b"Rename...", "the moved tab's menu opens")
        client.send(b",")
        self.wait_drawn(client, b"three", "the prompt starts from the clicked window's name")
        # A quote in the answer stays data.
        client.send(b'!"\r')
        wait_until(
            lambda: self.show(third, "#{window_name}") == 'three!"', "the clicked window is renamed"
        )
        self.assertEqual("one", self.show(first, "#{window_name}"))
        self.assertEqual(third, self.tmux("list-clients", "-F", "#{window_id}").stdout.strip())

        # ' 2:three!" ' now sits where " 2:two " was; " 3:two " starts at cell 25.
        # Closing asks first, as prefix X does, then returns to the window
        # you were on.
        time.sleep(0.6)
        self.right_click(client, 27, 1)
        self.wait_drawn(client, b"Close the window...", "the last tab's menu opens")
        client.send(b"X")
        self.wait_drawn(client, b"kill-window two? (y/n)", "closing names the window and asks")
        client.send(b"y")
        wait_until(lambda: order() == [first, third], "the clicked window closes")
        self.assertEqual(third, self.tmux("list-clients", "-F", "#{window_id}").stdout.strip())

        # The session name opens the session menu, whose rename renames the
        # client's session.
        time.sleep(0.6)
        self.right_click(client, 2, 1)
        self.wait_drawn(client, b"Renumber windows", "the session menu opens")
        client.send(b"$")
        self.wait_drawn(client, b"focus", "the prompt starts from the session's name")
        client.send(b"!\r")
        wait_until(
            lambda: self.tmux("list-clients", "-F", "#{session_name}").stdout.strip() == "focus!",
            "the session is renamed",
        )

    def test_option_space_opens_the_command_palette(self) -> None:
        """Pick a binding in the palette and see it run on the pane left.

        A stand-in fzf picks the entry named by $PALETTE_PICK. The helper is
        tmux-tools' tmux-command-palette; without it, the key says so.
        """
        client = Client(self)
        self.clients.append(client)
        path = self.tmux("show-environment", "-g", "PATH", check=False).stdout.strip()
        base_path = path.partition("=")[2] if path.startswith("PATH=") else os.environ["PATH"]
        # Dropping the helper's directory may drop this tmux with it (both
        # install into ~/.local/bin), so keep the same tmux first on PATH.
        same_tmux = self.root / "tmux-bin"
        same_tmux.mkdir()
        (same_tmux / "tmux").symlink_to(shutil.which("tmux") or "tmux")
        without_helper = ":".join(
            [str(same_tmux)]
            + [
                d
                for d in base_path.split(":")
                if d and not (pathlib.Path(d) / "tmux-command-palette").exists()
            ]
        )
        self.tmux("set-environment", "-g", "PATH", without_helper)
        client.send(b"\x1b ")
        wait_until(
            lambda: "needs tmux-command-palette" in self.shown_messages(client),
            "Option-Space without the helper says what it needs",
        )
        helper = shutil.which("tmux-command-palette", path=base_path)
        if helper is None:
            self.skipTest("tmux-tools' tmux-command-palette is not installed")

        stub = self.root / "palette-bin"
        stub.mkdir()
        (stub / "tmux-command-palette").symlink_to(helper)
        offered = self.root / "offered"
        fzf = stub / "fzf"
        fzf.write_text(
            "#!/bin/sh\n"
            f"cat >'{offered}.tmp' && mv '{offered}.tmp' '{offered}'\n"
            '[ -n "$PALETTE_PICK" ] || exit 130\n'
            f"grep -F -m 1 -- \"$PALETTE_PICK\" '{offered}'\n"
        )
        fzf.chmod(0o755)
        self.tmux("set-environment", "-g", "PATH", f"{stub}:{without_helper}")
        record = self.root / "palette-record"
        self.tmux(
            "bind-key",
            "-N",
            "Record the pane for the palette test",
            "F12",
            "run-shell",
            f"echo #{{pane_id}} >>'{record}'",
        )
        version = self.tmux("-V").stdout
        match = re.search(r"(\d+)\.(\d+)", version)
        types_for_client = match is not None and (int(match[1]), int(match[2])) >= (3, 4)

        def palette(pick: str) -> None:
            offered.unlink(missing_ok=True)
            self.tmux("set-environment", "-g", "PALETTE_PICK", pick)
            client.send(b"\x1b ")
            wait_until(offered.exists, "the palette offers the noted bindings")

        pane = self.client_pane(client)
        palette("Record the pane for the palette test")
        entries = offered.read_text()
        self.assertRegex(entries, r"(?m)^Open the pane menu +prefix >\tprefix\t>$")
        self.assertRegex(entries, r"(?m)^Open the command palette +M-Space\troot\tM-Space$")
        self.assertNotIn("MouseDown3", entries, "mouse bindings are left out")
        if not types_for_client:
            wait_until(
                lambda: "Press F12" in self.shown_messages(client),
                "older tmux names the key to press",
            )
            client.send(b"\x1b[24~")
        wait_until(
            lambda: record.exists() and record.read_text() == f"{pane}\n",
            "the picked binding runs on the pane the palette came from",
        )

        # A nested tmux reporting mouse gets the key, so its own palette opens.
        received = self.root / "nested-received"
        nested = self.recorder_pane("tmux", received, mouse=True)
        offered.unlink(missing_ok=True)
        client.send(b"\x1b ")
        wait_until(
            lambda: received.exists() and received.read_bytes().endswith(b"\x1b "),
            "Option-Space goes to the nested tmux",
        )
        self.assertFalse(offered.exists(), "this layer opens no palette")
        # In copy mode the pane shows this layer's history, so it keeps the key.
        self.tmux("copy-mode", "-t", nested)
        palette("")
        self.assertEqual(b"\x1b ", received.read_bytes()[-2:])
        # Under a wrapper such as termnav ssh the pane's command is the
        # wrapper, so the palette finds the nested tmux in the pane's
        # foreground process group: with mouse reporting on it gets the key.
        wrapped_received = self.root / "wrapped-received"
        wrapped = self.recorder_pane("tmux", wrapped_received, mouse=True, wrapper="termnav")
        # ps must see the stand-in as tmux. Termux's termux-exec starts a
        # program copied into app data through the Android linker, which ps
        # then reports instead, though tmux shows the copy's name.
        listed = subprocess.run(
            ["ps", "-o", "ucomm=", "-t", self.show(wrapped, "#{pane_tty}")],
            capture_output=True,
            text=True,
            check=False,
        ).stdout.split()
        if "tmux" not in listed:
            print(f"note: wrapped palette checks skipped (ps lists {listed})", file=sys.stderr)
            return
        offered.unlink(missing_ok=True)
        client.send(b"\x1b ")
        wait_until(
            lambda: wrapped_received.exists() and wrapped_received.read_bytes().endswith(b"\x1b "),
            "Option-Space goes to the wrapped nested tmux",
        )
        self.assertFalse(offered.exists(), "this layer opens no palette over the wrapper")
        # Without mouse reporting the wrapped program keeps no palette of its
        # own in reach, so this layer opens its palette.
        quiet_received = self.root / "quiet-received"
        self.recorder_pane("tmux", quiet_received, mouse=False, wrapper="termnav")
        palette("")
        self.assertFalse(
            quiet_received.exists() and b"\x1b " in quiet_received.read_bytes(),
            "the wrapped program without mouse reporting gets no Option-Space",
        )

    def picker_paths(self) -> tuple[str, str]:
        """Return the server's PATH, and that PATH without tmux-agent-picker.

        Dropping the helper's directory may drop this tmux with it (both
        install into ~/.local/bin), so the same tmux stays first.
        """
        path = self.tmux("show-environment", "-g", "PATH", check=False).stdout.strip()
        base_path = path.partition("=")[2] if path.startswith("PATH=") else os.environ["PATH"]
        same_tmux = self.root / "picker-tmux-bin"
        if not same_tmux.exists():
            same_tmux.mkdir()
            (same_tmux / "tmux").symlink_to(shutil.which("tmux") or "tmux")
        without_helper = ":".join(
            [str(same_tmux)]
            + [
                d
                for d in base_path.split(":")
                if d and not (pathlib.Path(d) / "tmux-agent-picker").exists()
            ]
        )
        return base_path, without_helper

    def use_agent_picker(self) -> pathlib.Path:
        """Serve the picker from tmux-tools with a stand-in fzf on the server.

        Skips when tmux-tools' tmux-agent-picker is not installed. The
        stand-in, which the palette uses too, records the rows it is offered
        in the returned file, waits while $PICKER_HOLD names a missing file,
        then prints the first row containing $PICKER_PICK, or exits 130
        (fzf's cancel) when that is empty. It touches FILE.done as it exits.
        tmux-tools' palette, found on the same original PATH, is linked
        beside the picker when installed, since dropping the picker's
        directory drops the palette too.
        """
        base_path, without_helper = self.picker_paths()
        helper = shutil.which("tmux-agent-picker", path=base_path)
        if helper is None:
            self.skipTest("tmux-tools' tmux-agent-picker is not installed")
        stub = self.root / "picker-bin"
        stub.mkdir()
        (stub / "tmux-agent-picker").symlink_to(helper)
        palette = shutil.which("tmux-command-palette", path=base_path)
        if palette is not None:
            (stub / "tmux-command-palette").symlink_to(palette)
        offered = self.root / "picker-offered"
        fzf = stub / "fzf"
        fzf.write_text(
            "#!/bin/sh\n"
            f"cat >'{offered}.tmp' && mv '{offered}.tmp' '{offered}'\n"
            '[ -z "$PICKER_HOLD" ] || while [ ! -e "$PICKER_HOLD" ]; do sleep 0.05; done\n'
            f"trap ': >\"{offered}.done\"' EXIT\n"
            '[ -n "$PICKER_PICK" ] || exit 130\n'
            f"grep -F -m 1 -- \"$PICKER_PICK\" '{offered}'\n"
        )
        fzf.chmod(0o755)
        self.tmux("set-environment", "-g", "PATH", f"{stub}:{without_helper}")
        self.tmux("set-environment", "-g", "PICKER_HOLD", "")
        return offered

    def open_agent_picker(
        self,
        client: Client,
        offered: pathlib.Path,
        pick: str,
        keys: bytes = b"\x02\x01",
        hold: pathlib.Path | None = None,
    ) -> list[list[str]]:
        """Send KEYS, wait for the picker's popup, and return its rows' fields.

        PICK is a pane id (its row is chosen) or empty (the popup is
        cancelled). With HOLD the stand-in waits until that file exists.
        """
        offered.unlink(missing_ok=True)
        pathlib.Path(f"{offered}.done").unlink(missing_ok=True)
        self.tmux("set-environment", "-g", "PICKER_PICK", f"{pick}\t" if pick else "")
        self.tmux("set-environment", "-g", "PICKER_HOLD", str(hold) if hold else "")
        client.send(keys)
        wait_until(offered.exists, "the picker offers its rows")
        return [row.split("\t") for row in offered.read_text().splitlines()]

    def close_agent_picker(self, client: Client, offered: pathlib.Path) -> None:
        """Wait until the stand-in fzf has exited and the popup has closed."""
        wait_until(pathlib.Path(f"{offered}.done").exists, "the picker's fzf exits")
        client.pump(0.3)

    def picker_levels(self, rows: list[list[str]], *colors: int) -> list[str]:
        """Pane ids of the rows whose dot has one of the ANSI COLORS."""
        dots = tuple(f"\x1b[{color}m●" for color in colors)
        return [row[0] for row in rows if row[3].startswith(dots)]

    def test_prefix_C_a_picks_an_agent_pane_across_sessions(self) -> None:
        """prefix C-a lists marked and agent panes everywhere and jumps there.

        Every jump names the pane in each command, so no bystander pane is
        made current on the way and acknowledged by the select hooks.
        """
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        base_path, without_helper = self.picker_paths()
        self.tmux("set-environment", "-g", "PATH", without_helper)
        self.press(client, b"\x01")
        wait_until(
            lambda: "needs tmux-agent-picker" in self.shown_messages(client),
            "prefix C-a without the helper says what it needs",
        )
        self.tmux("set-environment", "-g", "PATH", base_path)
        offered = self.use_agent_picker()

        # The client's own session has a background window whose active pane
        # is done and whose other pane, an agent, is waiting.
        own_done = self.tmux(
            "new-window", "-d", "-t", "focus:", "-P", "-F", "#{pane_id}", "sleep 30"
        ).stdout.strip()
        self.assertRegex(own_done, r"^%[0-9]+$", "tmux returned no pane id")
        own_waiting = self.tmux(
            "split-window",
            "-d",
            "-t",
            own_done,
            "-P",
            "-F",
            "#{pane_id}",
            *self.program_argv("codex"),
        ).stdout.strip()
        self.assertRegex(own_waiting, r"^%[0-9]+$", "tmux returned no pane id")
        # Another session's current pane is done: a bystander for a jump to
        # its other panes.
        bystander = self.new_session("other")
        other_done = self.tmux(
            "split-window", "-d", "-t", bystander, "-P", "-F", "#{pane_id}", "sleep 30"
        ).stdout.strip()
        other_waiting = self.tmux(
            "split-window",
            "-d",
            "-t",
            bystander,
            "-P",
            "-F",
            "#{pane_id}",
            *self.program_argv("codex"),
        ).stdout.strip()
        for pane in (other_done, other_waiting):
            self.assertRegex(pane, r"^%[0-9]+$", "tmux returned no pane id")
        # A glob-named session with a grouped peer, and an idle agent.
        grouped = self.new_session("w[1]", "codex")
        self.tmux("new-session", "-d", "-t", "w[1]", "-s", "w[1]-peer")
        idle = self.new_session("idle", "codex")
        for pane, kind in (
            (own_done, "done"),
            (own_waiting, "waiting"),
            (bystander, "done"),
            (other_done, "done"),
            (other_waiting, "waiting"),
            (grouped, "waiting"),
        ):
            self.tmux("set-option", "-p", "-t", pane, "@term_notify_pending", kind)
        wait_until(
            lambda: self.show(idle, "#{pane_current_command}") == "codex",
            "the idle agent runs as codex",
        )

        # The red, yellow and green rows are prefix a's list, in its order.
        # Opening the popup acknowledges the current pane on tmux 3.6, so
        # read the list while the popup is open.
        release = self.root / "picker-release"
        rows = self.open_agent_picker(client, offered, "", hold=release)
        attention = self.attention_panes(client)
        release.touch()
        self.close_agent_picker(client, offered)
        self.assertEqual(attention, self.picker_levels(rows, 31, 33, 32))
        self.assertEqual(idle, rows[-1][0], "the idle agent comes last")
        self.assertTrue(rows[-1][3].startswith("\x1b[90m○"), rows[-1])

        # A done pane in another session: the client lands there and it is
        # acknowledged, while that session's previous current pane keeps
        # its mark.
        self.open_agent_picker(client, offered, other_done)
        wait_until(lambda: self.client_view(client) == ("other", other_done), "the jump to other")
        wait_until(lambda: self.pending(other_done) == "", "arrival acknowledges the done pane")
        self.assertEqual("done", self.pending(bystander), "the bystander keeps its mark")

        # A waiting agent keeps its mark through the visit.
        self.open_agent_picker(client, offered, other_waiting)
        wait_until(
            lambda: self.client_view(client) == ("other", other_waiting), "the jump to waiting"
        )
        self.assertEqual("waiting", self.pending(other_waiting))

        # A grouped peer: with another client in w[1], this client lands in
        # w[1]-peer, and the other client's session and window stay.
        theirs = Client(self, "w[1]")
        self.clients.append(theirs)
        # Attaching may print into the pane (the context hook without
        # termnav), which would leave it in view mode.
        if self.show(grouped, "#{pane_in_mode}") != "0":
            self.tmux("send-keys", "-X", "-t", grouped, "cancel")
        their_view = (self.client_view(theirs)[0], self.client_format(theirs, "#{window_id}"))
        self.open_agent_picker(client, offered, grouped)
        wait_until(
            lambda: self.client_view(client) == ("w[1]-peer", grouped), "the jump to the peer"
        )
        self.assertEqual(
            their_view, (self.client_view(theirs)[0], self.client_format(theirs, "#{window_id}"))
        )

        # Esc moves nothing and leaves other panes' marks. From tmux 3.6 the
        # popup's focus change acknowledges the current pane: done and its
        # exit status clear, waiting stays. tmux tracks pane focus across
        # clients, so the other client, which also shows that pane, leaves.
        theirs.close()
        self.clients.remove(theirs)
        wait_until(
            lambda: len(self.tmux("list-clients", "-F", "#{client_tty}").stdout.split()) == 1,
            "the other client detaches",
        )
        marks = {pane: self.pending(pane) for pane in (own_done, own_waiting, bystander)}
        view = self.client_view(client)
        self.open_agent_picker(client, offered, "")
        self.close_agent_picker(client, offered)
        self.assertEqual(view, self.client_view(client))
        self.assertEqual("waiting", self.pending(grouped))
        self.tmux("set-option", "-p", "-t", grouped, "@term_notify_pending", "done")
        self.tmux("set-option", "-p", "-t", grouped, "@term_notify_exit_status", "3")
        self.open_agent_picker(client, offered, "")
        self.close_agent_picker(client, offered)
        self.assertEqual(marks, {pane: self.pending(pane) for pane in marks})
        if self.tmux_at_least(3, 6):
            wait_until(lambda: self.pending(grouped) == "", "the popup acknowledges the pane")
            self.assertEqual(
                "",
                self.tmux(
                    "show-options", "-pqv", "-t", grouped, "@term_notify_exit_status"
                ).stdout.strip(),
            )
        else:
            self.assertEqual("done", self.pending(grouped), "older tmux sends no popup focus")
        self.assertNotEqual("view-mode", self.show(grouped, "#{pane_mode}"))

        # The client's own session: a waiting agent beside the done active
        # pane of a background window. The client lands on the agent, and
        # the window's old active pane is never current, so it stays done.
        self.tmux("switch-client", "-c", client.tty, "-t", f"focus:{self.window_of(self.active)}")
        wait_until(lambda: self.client_view(client)[0] == "focus", "back in focus")
        self.open_agent_picker(client, offered, own_waiting)
        wait_until(lambda: self.client_view(client) == ("focus", own_waiting), "the jump in focus")
        self.assertEqual("done", self.pending(own_done), "the old active pane keeps its mark")
        self.assertEqual("waiting", self.pending(own_waiting))

    def test_prefix_C_a_stays_on_this_layer_and_in_modes(self) -> None:
        """prefix C-a opens this layer's picker over a nested tmux and in modes."""
        client = Client(self)
        self.clients.append(client)
        offered = self.use_agent_picker()

        # Over a nested tmux reporting mouse, prefix C-a is this layer's: the
        # nested tmux receives nothing. C-S-b C-a types the prefix and C-a into
        # it.
        received = self.root / "nested-received"
        nested = self.recorder_pane("tmux", received, mouse=True)
        wait_until(lambda: self.client_pane(client) == nested, "the nested pane is current")
        target = self.new_session("work", "codex")
        self.tmux("set-option", "-p", "-t", target, "@term_notify_pending", "waiting")
        self.open_agent_picker(client, offered, "")
        self.close_agent_picker(client, offered)
        self.assertFalse(received.exists() and received.read_bytes(), "the nested tmux got keys")
        offered.unlink()
        client.send(b"\x1b[98;6u")
        client.pump(0.1)
        client.send(b"\x01")
        wait_until(
            lambda: received.exists() and received.read_bytes().endswith(b"\x02\x01"),
            "C-S-b C-a reaches the nested tmux",
        )
        self.assertFalse(offered.exists(), "this layer opens no picker for C-S-b C-a")

        # From a pane in copy mode the picker opens, and a target in copy mode
        # shows [COPY] and keeps its mode after the jump.
        self.tmux("copy-mode", "-t", self.client_pane(client))
        self.tmux("copy-mode", "-t", target)
        rows = self.open_agent_picker(client, offered, target)
        self.assertIn("[COPY]", next(row[3] for row in rows if row[0] == target))
        wait_until(lambda: self.client_view(client) == ("work", target), "the jump to work")
        self.assertEqual("copy-mode", self.show(target, "#{pane_mode}"))

    def test_prefix_C_a_from_the_pane_menu(self) -> None:
        """The pane menu's item opens the picker, with the socket path quoted."""
        client = Client(self)
        self.clients.append(client)
        offered = self.use_agent_picker()
        target = self.new_session("work", "codex")
        self.tmux("set-option", "-p", "-t", target, "@term_notify_pending", "waiting")

        # The menu runs the picker through @agent_picker, so the socket path's
        # space (this fixture's) reaches it quoted.
        client.send(b"\x02>")
        self.wait_drawn(client, b"Pick an agent pane", "the pane menu offers the picker")
        rows = self.open_agent_picker(client, offered, target, keys=b"\x01")
        self.assertIn(target, [row[0] for row in rows])
        wait_until(lambda: self.client_view(client) == ("work", target), "the menu's jump")

    def test_prefix_C_a_is_listed_in_the_palette(self) -> None:
        """The palette lists the picker under its note."""
        client = Client(self)
        self.clients.append(client)
        offered = self.use_agent_picker()
        if not (self.root / "picker-bin" / "tmux-command-palette").exists():
            self.skipTest("tmux-tools' tmux-command-palette is not installed")

        # The palette's stand-in is the same fzf: it cancels with no pick.
        offered.unlink(missing_ok=True)
        pathlib.Path(f"{offered}.done").unlink(missing_ok=True)
        self.tmux("set-environment", "-g", "PICKER_PICK", "")
        client.send(b"\x1b ")
        wait_until(offered.exists, "the palette offers the noted bindings")
        self.close_agent_picker(client, offered)
        self.assertRegex(
            offered.read_text(),
            r"(?m)^Pick an agent pane across sessions +prefix C-a\tprefix\tC-a$",
        )

    def test_prefix_a_in_the_same_session_keeps_a_bystanders_mark(self) -> None:
        """prefix a selects the pane before its window in the client's session.

        Selecting the window first would make the window's old active pane
        current, and the select hooks would acknowledge its mark.
        """
        client = Client(self)
        self.clients.append(client)
        client.set_focus(True)
        done = self.tmux(
            "new-window", "-d", "-t", "focus:", "-P", "-F", "#{pane_id}", "sleep 30"
        ).stdout.strip()
        self.assertRegex(done, r"^%[0-9]+$", "tmux returned no pane id")
        waiting = self.tmux(
            "split-window",
            "-d",
            "-t",
            done,
            "-P",
            "-F",
            "#{pane_id}",
            *self.program_argv("codex"),
        ).stdout.strip()
        self.assertRegex(waiting, r"^%[0-9]+$", "tmux returned no pane id")
        self.tmux("select-pane", "-t", done)
        self.tmux("set-option", "-p", "-t", done, "@term_notify_pending", "done")
        self.tmux("set-option", "-p", "-t", waiting, "@term_notify_pending", "waiting")
        self.assertEqual([waiting, done], self.attention_panes(client))
        self.press(client, b"a")
        wait_until(lambda: self.client_view(client) == ("focus", waiting), "prefix a lands")
        client.pump(0.2)
        self.assertEqual("done", self.pending(done), "the old active pane keeps its mark")

    def test_terminal_render_paints_the_focused_leaf_night_owl_blue(self) -> None:
        # Remove unrelated status-line and inactive-pane background sequences
        # so the captured SGR color is the pane body tmux actually painted.
        self.tmux("kill-pane", "-t", self.inactive)
        self.tmux("set-option", "-g", "status", "off")
        client = Client(self, size=(24, 80))
        self.clients.append(client)
        client.set_focus(True)
        # The focus hook is asynchronous. Reconcile explicitly before reading
        # pixels so slower CI hosts cannot capture the inactive style between
        # the client flag transition and the publisher's pane update.
        self.sync_client(client)

        leaf_render = client.resize_until_background(
            (2, 28, 48),
            "focused leaf background",
        )
        self.assertEqual(
            (2, 28, 48),
            self.rendered_background(leaf_render),
            repr(leaf_render),
        )

        client.set_focus(False)
        self.sync_client(client)
        # set_focus() drains the hook repaint while waiting for the focus
        # flag. Observe a new size so that paint cannot satisfy this check.
        blurred_render = client.resize_until_background(
            (1, 13, 23),
            "unfocused leaf background",
        )
        self.assertEqual(
            (1, 13, 23),
            self.rendered_background(blurred_render),
            repr(blurred_render),
        )

        client.set_focus(True)
        self.sync_client(client)
        refocused_render = client.resize_until_background(
            (2, 28, 48),
            "refocused leaf background",
        )
        self.assertEqual(
            (2, 28, 48),
            self.rendered_background(refocused_render),
            repr(refocused_render),
        )

        self.claim_child()
        container_render = client.resize_until_background(
            (1, 13, 23),
            "focused child container background",
        )
        self.assertEqual(
            (1, 13, 23),
            self.rendered_background(container_render),
            repr(container_render),
        )

        self.release_child()
        restored_render = client.resize_until_background(
            (2, 28, 48),
            "released child background",
        )
        self.assertEqual(
            (2, 28, 48),
            self.rendered_background(restored_render),
            repr(restored_render),
        )


class AttentionJumpObservationTest(unittest.TestCase):
    """Check when the PTY fixture sends its one-shot attention gesture."""

    def setUp(self) -> None:
        self.test = LeafStyleTest()
        self.client = Mock(spec=Client)
        self.client.tty = "/dev/pts/test"

    def test_waits_for_accepted_prefix_and_current_successor(self) -> None:
        trace = []
        self.client.send.side_effect = trace.append

        def observe(_client: Client, _format: str) -> str:
            state = states.pop(0)
            trace.append(state)
            return state

        # For the first accepted prefix read the expected pane is still
        # missing. Seeing it before the prefix was accepted is not enough.
        states = ["root %2", "prefix %3", "prefix %2"]
        with (
            patch.object(self.test, "client_format", side_effect=observe),
            patch.object(self.test, "current_pane", return_value="%2"),
        ):
            self.test.jump_to_attention(self.client, "%2", "jump to waiting pane")
        self.assertEqual([b"\x02", "root %2", "prefix %3", "prefix %2", b"a"], trace)

    def test_failed_jump_reports_state_without_resending_the_key(self) -> None:
        failure = self.timeout_with_messages("")
        self.assertRegex(failure, r"jump to waiting pane.*fixture snapshot")
        self.assertEqual(
            [b"\x02", b"a"], [sent.args[0] for sent in self.client.send.call_args_list]
        )

    def timeout_with_messages(self, messages: str) -> str:
        """Render the real failure diagnostic with a supplied tmux message log."""

        def observe_once(predicate: Callable[[], bool], description: str) -> None:
            if not predicate():
                raise AssertionError(f"timed out waiting for {description}")

        def tmux(*args: str, **_options) -> subprocess.CompletedProcess[str]:
            output = messages if args[0] == "show-messages" else "fixture snapshot\n"
            return subprocess.CompletedProcess(args, 0, stdout=output, stderr="")

        with (
            patch(f"{__name__}.wait_until", side_effect=observe_once),
            patch.object(self.test, "client_format", return_value="prefix %2"),
            patch.object(self.test, "current_pane", return_value="%3"),
            patch.object(self.test, "tmux", side_effect=tmux),
            self.assertRaises(AssertionError) as failure,
        ):
            self.test.jump_to_attention(self.client, "%2", "jump to waiting pane")
        return str(failure.exception)

    def test_timeout_retains_recent_dispatches_for_exact_client_and_key(self) -> None:
        messages = "\n".join(
            [
                "01:04: /dev/pts/test key a: display-message 'Nothing else is waiting'",
                "01:04: /dev/pts/testing key a: OTHER_CLIENT",
                "01:04: /dev/pts/test key A: OTHER_KEY",
                "01:04: client-42 command: display-message '/dev/pts/test key a: OTHER_COMMAND'",
                '01:04: /dev/pts/test key a: if-shell -F "#{pane_id}" RECENT',
                "01:04: /dev/pts/test key a: set-option -pF @attention_jump_snapshot RECAPTURE",
                "01:03: /dev/pts/test key a: select-window -t @3",
                "01:03: /dev/pts/test key a: if-shell " + "x" * 500 + "OVERSIZED_TAIL",
                *[f"01:02: /dev/pts/test key a: command #{i}" for i in range(24)],
                '01:01: /dev/pts/test key a: if-shell -F "#{pane_id}" OLD_DISPATCH',
                "01:00: client-12 command: STARTUP_NOISE",
            ]
        )
        failure = self.timeout_with_messages(messages)
        self.assertIn("Nothing else is waiting", failure)
        self.assertIn("recorded jump dispatches=2", failure)
        self.assertLess(failure.index("Nothing else is waiting"), failure.index("select-window"))
        for omitted in (
            "OTHER_CLIENT",
            "OTHER_KEY",
            "OTHER_COMMAND",
            "OLD_DISPATCH",
            "OVERSIZED_TAIL",
            "STARTUP_NOISE",
        ):
            self.assertNotIn(omitted, failure)

    def test_timeout_with_no_matching_dispatch_keeps_the_state(self) -> None:
        failure = self.timeout_with_messages("01:04: /dev/pts/testing key a: OTHER_CLIENT")
        self.assertIn("fixture snapshot", failure)
        self.assertIn("recorded jump dispatches=0", failure)
        self.assertIn("key a commands (newest first)=[]", failure)
        self.assertNotIn("OTHER_CLIENT", failure)


class RedrawObservationTest(unittest.TestCase):
    """Exercise bounded redraw polling through a private terminal stream."""

    def setUp(self) -> None:
        self.client = object.__new__(Client)
        self.client.test = LeafStyleTest()
        self.client.tty = "test-client"
        self.client.master, self.writer = os.pipe()
        self.addCleanup(os.close, self.writer)
        self.addCleanup(os.close, self.client.master)

    def is_focused_color(self, rendered: bytes) -> bool:
        """Recognize the final background used by the synthetic frames."""
        return self.client.test.rendered_background(rendered) == (2, 28, 48)

    def test_silent_refresh_does_not_prevent_later_render(self) -> None:
        pieces = iter((b"", b"\x1b[48;2;2;28", b";48m"))

        def refresh(*_arguments: str, **_options: float) -> None:
            os.write(self.writer, next(pieces, b""))

        with patch.object(self.client.test, "tmux", side_effect=refresh) as request:
            render = self.client.redraw_until(self.is_focused_color, "delayed render")
        self.assertEqual(request.call_count, 3)
        self.assertEqual(render, b"\x1b[48;2;2;28;48m")

    def test_render_waits_for_the_final_background_sequence(self) -> None:
        expected = b"\x1b[48;2;2;28;48m"
        later = b"\x1b[48;2;1;13;23m"
        original_pump = self.client.pump
        reads = 0

        def refresh(*_arguments: str, **_options: float) -> None:
            os.write(self.writer, expected)

        def pump(duration: float) -> bytes:
            nonlocal reads
            reads += 1
            if reads == 2:
                os.write(self.writer, later)
            return original_pump(duration)

        with (
            patch.object(self.client.test, "tmux", side_effect=refresh) as request,
            patch.object(self.client, "pump", side_effect=pump),
        ):
            render = self.client.redraw_until(self.is_focused_color, "render after settling")
        self.assertEqual(request.call_count, 2)
        self.assertEqual(render, expected + later + expected)

    def test_persistent_silence_reports_the_observation_that_timed_out(self) -> None:
        with (
            patch.object(self.client.test, "tmux"),
            self.assertRaisesRegex(AssertionError, r"timed out waiting for missing color: b''"),
        ):
            self.client.redraw_until(self.is_focused_color, "missing color", timeout=0.06)

    def test_resize_requires_new_terminal_size_before_color(self) -> None:
        expected = b"\x1b[48;2;2;28;48m"
        inactive = b"\x1b[48;2;1;13;23m"
        frames = iter((expected + b"\x1b[1;25r" + inactive, b"\x1b[1;26r" + expected))

        def resize(_rows: int, _columns: int) -> None:
            os.write(self.writer, next(frames))

        with (
            patch.object(os, "get_terminal_size", side_effect=[(80, 24), (80, 25)]),
            patch.object(self.client, "resize", side_effect=resize) as request,
        ):
            render = self.client.resize_until_background((2, 28, 48), "new terminal frame")
        self.assertEqual([args.args for args in request.call_args_list], [(25, 80), (26, 80)])
        self.assertTrue(render.endswith(b"\x1b[1;26r" + expected))

    def test_resize_waits_for_the_outstanding_frame(self) -> None:
        original_pump = self.client.pump
        frame = b"\x1b[1;25r\x1b[48;2;2;28;48m"
        reads = 0
        terminal_rows = 24

        def resize(rows: int, _columns: int) -> None:
            nonlocal terminal_rows
            terminal_rows = rows

        def pump(duration: float) -> bytes:
            nonlocal reads
            reads += 1
            if reads == 1:
                return b""
            if reads == 2:
                os.write(self.writer, frame)
            return original_pump(duration)

        with (
            patch.object(os, "get_terminal_size", side_effect=lambda _: (80, terminal_rows)),
            patch.object(self.client, "resize", side_effect=resize) as request,
            patch.object(self.client, "pump", side_effect=pump),
        ):
            render = self.client.resize_until_background((2, 28, 48), "delayed terminal frame")
        request.assert_called_once_with(25, 80)
        self.assertEqual(frame, render)


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True, type=pathlib.Path)
    parser.add_argument("--focus", type=pathlib.Path)
    parser.add_argument("--clip", type=pathlib.Path)
    parser.add_argument("--prompt", type=pathlib.Path)
    arguments, unittest_arguments = parser.parse_known_args()
    LeafStyleTest.config = arguments.config
    LeafStyleTest.focus = arguments.focus
    LeafStyleTest.clip = arguments.clip
    LeafStyleTest.prompt = arguments.prompt
    # Every case owns its own server and writable roots. Two processes overlap
    # the PTY observation windows without shortening negative assertions. Keep
    # phones and explicitly sequential dot runs within their requested budget;
    # an explicit unittest selection stays sequential for focused diagnostics.
    if (
        not unittest_arguments
        and os.environ.get("DOT_TEST_JOBS") != "1"
        and os.environ.get("DOT_TEST_PARALLEL") != "0"
        and "com.termux" not in os.environ.get("PREFIX", "")
    ):
        suite = unittest.defaultTestLoader.loadTestsFromModule(sys.modules[__name__])
        names = [case.id().removeprefix("__main__.") for group in suite for case in group]
        commands = [
            [sys.executable, __file__, *sys.argv[1:], *names[index::2]] for index in range(2)
        ]
        return run_workers(commands)

    stop_on_signals()
    program = unittest.main(argv=[__file__, *unittest_arguments], verbosity=2, exit=False)
    return 0 if program.result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
