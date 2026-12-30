#!/usr/bin/env python3
"""Verify tmux pane navigation across editor and nested layers through real PTYs."""

from __future__ import annotations

import argparse
import base64
import fcntl
import os
import pathlib
import pty
import re
import select
import shlex
import signal
import struct
import subprocess
import sys
import tempfile
import termios
import time
import unittest

import tmux_version
from copied_bash import copy_bash
from tmux_paths import short_temporary_parent
from tmux_workers import InterruptibleTest, stop_on_signals


def wait_until(predicate, description: str, timeout: float = 4.0) -> None:
    """Poll authoritative tmux state instead of sleeping for guessed timing."""
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.02)
    raise AssertionError(f"timed out waiting for {description}")


def run_tmux(
    socket: pathlib.Path,
    environment: dict[str, str],
    arguments: tuple[str, ...],
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    """Run one tmux command; a failure reports what tmux printed.

    CalledProcessError shows only the exit status, and tmux says why a
    command failed (a missing pane, a lost server) only on stderr.
    """
    completed = subprocess.run(
        ["tmux", "-S", str(socket), *arguments],
        env=environment,
        text=True,
        capture_output=True,
        check=False,
        timeout=10,
    )
    if check and completed.returncode != 0:
        raise AssertionError(
            f"tmux {shlex.join(arguments)} exited {completed.returncode}: "
            f"{completed.stderr.strip() or '(no stderr)'}"
        )
    return completed


class Client:
    """One controllable terminal attachment to the isolated tmux server."""

    def __init__(
        self,
        test: NavigationTest | AppRoutingFixture,
        session: str = "navigation",
        through: tuple[str, ...] = (),
    ):
        self.test = test
        self.pid, self.master = pty.fork()
        if self.pid == 0:
            os.environ.clear()
            os.environ.update(test.environment)
            os.environ["TERM"] = "xterm-256color"
            # A fixed size keeps click coordinates on the pane everywhere.
            fcntl.ioctl(0, termios.TIOCSWINSZ, struct.pack("HHHH", 30, 100, 0, 0))
            command = ["tmux", "-S", str(test.socket), "attach-session", "-t", session]
            if through:
                # A command that takes the socket and the session and attaches.
                command = [*through, str(test.socket), session]
            os.execvp(command[0], command)
        self.tty = ""
        wait_until(self._find_tty, "tmux client attachment")
        self.pump_until_quiet("initial tmux render")

    def _find_tty(self) -> bool:
        listing = self.test.tmux("list-clients", "-F", "#{client_pid} #{client_tty}", check=False)
        for line in listing.stdout.splitlines():
            fields = line.split(maxsplit=1)
            if len(fields) == 2 and fields[0] == str(self.pid):
                self.tty = fields[1]
                return True
        return False

    def pump(self, duration: float) -> bytes:
        """Drain terminal output while answering Termnav's context query."""
        output = bytearray()
        deadline = time.monotonic() + duration
        while time.monotonic() < deadline:
            ready, _, _ = select.select([self.master], [], [], 0.02)
            if not ready:
                continue
            payload = os.read(self.master, 65536)
            output.extend(payload)
            if b"\x1b[?996n" in payload:
                os.write(self.master, b"\x1b[?997;1n")
        return bytes(output)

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
                quiet_deadline = time.monotonic() + 0.1
                if b"\x1b[?996n" in payload:
                    os.write(self.master, b"\x1b[?997;1n")
                continue
            if output and quiet_deadline is not None and time.monotonic() >= quiet_deadline:
                return bytes(output)
        raise AssertionError(f"timed out waiting for {description}: {bytes(output)!r}")

    def send(self, payload: bytes) -> None:
        """Write raw terminal input without asking tmux to synthesize a key."""
        os.write(self.master, payload)

    def set_focus(self, focused: bool) -> None:
        """Send a focus transition and wait for tmux to observe it."""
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
        # Close the terminal first: on macOS a program cannot exit, even after
        # SIGKILL, while its terminal holds output that nobody reads.
        os.close(self.master)
        for action in (signal.SIGTERM, signal.SIGKILL):
            try:
                os.kill(self.pid, action)
            except ProcessLookupError:
                pass
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline:
                if os.waitpid(self.pid, os.WNOHANG)[0] == self.pid:
                    return
                time.sleep(0.02)
        raise AssertionError(f"tmux client {self.pid} did not exit after SIGKILL")


class NavigationTest(InterruptibleTest):
    """Check which layer receives navigation keys through real PTYs."""

    config: pathlib.Path
    # Keep the sibling pane alive even if a bad route sends it a VQUIT.
    idle_pane = "trap '' QUIT; exec sleep 30"

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(
            prefix="dot-navigation-", dir=short_temporary_parent()
        )
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.socket = self.root / "tmux socket.sock"
        self.environment = os.environ.copy()
        for variable in (
            "TMUX",
            "TMUX_PANE",
            "TERMNAV_PARENT_RELAY",
            "TERMNAV_TMUX_SESSION",
        ):
            self.environment.pop(variable, None)
        self.environment["XDG_RUNTIME_DIR"] = str(self.root)
        # Before the start, so that a signal in between leaves no server.
        self.addCleanup(self.tmux, "kill-server", check=False)
        self.tmux(
            "-f",
            "/dev/null",
            "new-session",
            "-d",
            "-s",
            "navigation",
            self.idle_pane,
        )
        self.tmux("source-file", str(self.config), check=False)
        self.active = self.active_pane()
        self.inactive = self.tmux(
            "split-window", "-d", "-P", "-F", "#{pane_id}", self.idle_pane
        ).stdout.strip()
        self.assertRegex(self.active, r"^%\d+$")
        self.assertRegex(self.inactive, r"^%\d+$")

    def tmux(self, *arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        return run_tmux(self.socket, self.environment, arguments, check)

    def client_is_focused(self, tty: str) -> bool | None:
        listing = self.tmux("list-clients", "-F", "#{client_tty} #{client_flags}", check=False)
        for line in listing.stdout.splitlines():
            fields = line.split(maxsplit=1)
            if len(fields) == 2 and fields[0] == tty:
                return "focused" in fields[1].split(",")
        return None

    def active_pane(self, socket: pathlib.Path | None = None) -> str:
        """Return the active pane from this server or a nested fixture."""
        target = socket or self.socket
        completed = run_tmux(target, self.environment, ("display-message", "-p", "#{pane_id}"))
        return completed.stdout.strip()

    @staticmethod
    def input_reader(log: pathlib.Path) -> str:
        """Record foreground input as bytes without converting Ctrl-backslash to VQUIT."""
        reader = """\
import os, sys, tty
tty.setraw(0)
with open(sys.argv[1], "wb", buffering=0) as log:
    while data := os.read(0, 4096):
        log.write(data)
"""
        return "exec " + shlex.join([sys.executable, "-c", reader, str(log)])

    def test_ctrl_backslash_reaches_the_active_pane(self) -> None:
        log = self.root / "input"
        self.tmux("respawn-pane", "-k", "-t", self.inactive, self.input_reader(log))
        wait_until(log.exists, "local pane ready for raw input")
        client = Client(self)
        self.addCleanup(client.close)
        client.set_focus(True)
        self.tmux("select-pane", "-t", self.active)
        self.tmux("select-pane", "-t", self.inactive)
        self.assertEqual(self.inactive, self.active_pane())
        client.send(b"\x1c")
        wait_until(lambda: b"\x1c" in log.read_bytes(), "Ctrl-backslash in the active pane")
        self.assertEqual(self.inactive, self.active_pane())
        client.send(b"\x0b")  # Ctrl-k still moves up to the original pane.
        wait_until(lambda: self.active_pane() == self.active, "Ctrl-k pane navigation")
        self.assertCountEqual(
            [self.active, self.inactive], self.tmux("list-panes", "-F", "#{pane_id}").stdout.split()
        )

    def test_ctrl_backslash_forwards_through_a_nested_tmux(self) -> None:
        attach_hook = "client-attached[999999]"
        attach_complete = "set-option -g @navigation_attached 1"
        self.tmux("set-hook", "-g", attach_hook, attach_complete)
        client = Client(self)
        self.addCleanup(client.close)

        def outer_attached() -> bool:
            client.pump(0.02)
            return self.tmux("show-options", "-gqv", "@navigation_attached").stdout.strip() == "1"

        wait_until(outer_attached, "outer tmux attach hooks complete")
        client.set_focus(True)

        inner_socket = self.root / "inner socket.sock"
        inner_environment = self.environment.copy()
        inner_environment.pop("TMUX", None)
        inner_environment.pop("TMUX_PANE", None)

        def inner(*arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
            return run_tmux(inner_socket, inner_environment, arguments, check)

        try:
            inner(
                "-f",
                "/dev/null",
                "new-session",
                "-d",
                "-s",
                "nested",
                self.idle_pane,
            )
            inner("source-file", str(self.config), check=False)
            log = self.root / "inner-input"
            inner_first = inner("display-message", "-p", "#{pane_id}").stdout.strip()
            inner_second = inner(
                "split-window", "-d", "-P", "-F", "#{pane_id}", self.input_reader(log)
            ).stdout.strip()
            self.assertRegex(inner_first, r"^%\d+$")
            self.assertRegex(inner_second, r"^%\d+$")
            wait_until(log.exists, "nested pane ready for raw input")
            inner("select-pane", "-t", inner_first)
            inner("select-pane", "-t", inner_second)
            inner("set-hook", "-g", attach_hook, attach_complete)

            # tmux runs pane commands through `default-shell -c`. Only some
            # shells (bash, zsh) exec a lone simple command; dash and mksh
            # keep the shell in the foreground, so exec explicitly to make the
            # nested client the pane's foreground process everywhere.
            command = "exec " + shlex.join(
                [
                    "env",
                    "TMUX=",
                    "TERM=tmux-256color",
                    "tmux",
                    "-S",
                    str(inner_socket),
                    "attach-session",
                    "-t",
                    "nested",
                ]
            )
            self.tmux("respawn-pane", "-k", "-t", self.active, command)
            self.tmux("select-pane", "-t", self.active)
            wait_until(
                lambda: (
                    self.tmux(
                        "display-message",
                        "-p",
                        "-t",
                        self.active,
                        "#{pane_current_command}",
                    ).stdout.strip()
                    == "tmux"
                ),
                "nested tmux foreground process",
            )

            # Initial mouse reporting can arrive before attach hooks finish.
            # Wait for both so the key is sent after the inner queue is ready.
            def nested_ready() -> bool:
                client.pump(0.02)
                return (
                    self.tmux(
                        "display-message",
                        "-p",
                        "-t",
                        self.active,
                        "#{mouse_any_flag}",
                    ).stdout.strip()
                    == "1"
                    and inner("show-options", "-gqv", "@navigation_attached").stdout.strip() == "1"
                )

            wait_until(nested_ready, "nested tmux mouse ownership and attach hooks")
            self.assertEqual(inner_second, self.active_pane(inner_socket))
            client.send(b"\x1c")

            def input_received() -> bool:
                # Keep draining the outer PTY while the inner redraw travels
                # through it. A blocked output stream can stall the fixture.
                client.pump(0.02)
                return b"\x1c" in log.read_bytes()

            try:
                wait_until(input_received, "Ctrl-backslash in the nested pane")
            except AssertionError as error:
                outer_pane = self.tmux("display-message", "-p", "#{pane_id}", check=False).stdout
                inner_pane = inner("display-message", "-p", "#{pane_id}", check=False).stdout
                clients = inner(
                    "list-clients", "-F", "#{client_name} #{client_key_table}", check=False
                ).stdout
                raise AssertionError(
                    f"{error}; outer pane={outer_pane.strip()!r}, "
                    f"inner pane={inner_pane.strip()!r}, inner clients={clients!r}"
                ) from error
            self.assertEqual(
                self.active,
                self.active_pane(),
                "the outer tmux must forward rather than consume the nested chord",
            )
            self.assertEqual(inner_second, self.active_pane(inner_socket))
            self.assertCountEqual(
                [inner_first, inner_second], inner("list-panes", "-F", "#{pane_id}").stdout.split()
            )
        finally:
            inner("kill-server", check=False)


# A fake terminal app: optional SGR mouse reporting (1 for button events, 2
# adds motion while a button is held), three link rows, then a raw-mode read
# loop logging every input byte. It runs under a copy of bash named after the
# app, so tmux reports that name as pane_current_command.
APP_SCRIPT = r"""
log=$1 mouse=$2
[ "$mouse" = 1 ] && printf '\033[?1000h\033[?1006h'
[ "$mouse" = 2 ] && printf '\033[?1002h\033[?1006h'
printf 'L1 \033]8;;https://example.com/osc8\033\\linked-text\033]8;;\033\\ end\n'
printf 'L2 \033]8;;file:///etc/hosts\033\\file-link\033]8;;\033\\ end\n'
printf 'L3 plain https://example.com/plain here\n'
stty raw -echo
while IFS= read -r -s -n 1 -d '' c; do printf '%s' "$c" >>"$log"; done
"""

# The bindings run ~/.local/bin/termnav; this one appends each click record
# follow-click would receive, and each image receiver's arguments, ended by a
# "--" line, and the start of each navigation request on a line of its own. It
# ignores every other command. One write per record keeps a
# reader from seeing half of one. The receiver then stays open (as the real
# popup does during a transfer) until the test releases it.
TERMNAV_STUB = r"""#!/bin/sh
if [ "$1 $2 $3" = "tmux follow-click --stdin" ]; then
  record=$(cat)
  printf '%s\n--\n' "$record" >>"$DOT_TEST_FOLLOW_LOG"
elif [ "$1 $2" = "paste-image receive" ]; then
  shift 2
  record=$(printf '%s\n' "$@")
  printf '%s\n--\n' "$record" >>"$DOT_TEST_PASTE_LOG"
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [ -e "$DOT_TEST_PASTE_RELEASE" ] && break
    sleep 0.25
  done
  : >"$DOT_TEST_PASTE_RELEASE.done"
  exit "${DOT_TEST_PASTE_STATUS:-0}"
elif [ "$1" = navigate ]; then
  printf '%s %s %s\n' "$2" "$3" "$4" >>"$DOT_TEST_NAVIGATE_LOG"
fi
"""

# tmux forwards mouse events in pane coordinates, so match any cell.
CTRL_PRESS = re.compile(rb"\x1b\[<16;\d+;\d+M")
CTRL_RELEASE = re.compile(rb"\x1b\[<16;\d+;\d+m")
CTRL_DRAG = re.compile(rb"\x1b\[<48;\d+;\d+M")

# The config makes zsh the default shell when one is on PATH. This one keeps
# host startup files (and their writes) out of the fixture: it runs commands
# with /bin/sh.
SHELL_STUB = """#!/bin/sh
[ "$1" = -l ] && shift
exec /bin/sh "$@"
"""


def tmux_at_least(major: int, minor: int) -> bool:
    """Whether this tmux is MAJOR.MINOR or newer, by the shared version rule."""
    text = subprocess.run(["tmux", "-V"], text=True, capture_output=True).stdout
    return tmux_version.at_least(text, (major, minor))


# The line that ends the record of a click.
CLICK_MARK = "__DOT_TMUX_CLICK__"


class AppRoutingFixture(InterruptibleTest):
    """An isolated real tmux server whose windows run fake terminal apps."""

    config: pathlib.Path
    session = "click"

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory(
            prefix=f"dot-{self.session}-", dir=short_temporary_parent()
        )
        self.addCleanup(self.temporary.cleanup)
        self.root = pathlib.Path(self.temporary.name)
        self.socket = self.root / f"{self.session}.sock"
        self.home = self.root / "home"
        self.bin = self.root / "bin"
        # Apps named after programs the fixture itself runs, such as tmux,
        # stay off PATH.
        self.apps = self.root / "apps"
        self.follow_log = self.root / "follow.log"
        self.paste_log = self.root / "paste.log"
        self.paste_release = self.root / "paste.release"
        self.navigate_log = self.root / "navigate.log"
        (self.home / ".local/bin").mkdir(parents=True)
        self.bin.mkdir()
        self.apps.mkdir()
        termnav = self.home / ".local/bin/termnav"
        termnav.write_text(TERMNAV_STUB)
        termnav.chmod(0o755)
        (self.bin / "zsh").write_text(SHELL_STUB)
        (self.bin / "zsh").chmod(0o755)
        for name in ("claude", "nvim", "ssh", "sh-shell"):
            copy_bash(self.bin / name)
        for name in ("et", "mosh-client", "tmux"):
            copy_bash(self.apps / name)
        self.environment = {
            key: value
            for key, value in os.environ.items()
            if key not in ("TMUX", "TMUX_PANE", "TERMNAV_PARENT_RELAY", "TERMNAV_TMUX_SESSION")
        }
        self.environment.update(
            HOME=str(self.home),
            XDG_RUNTIME_DIR=str(self.root),
            PATH=f"{self.bin}:{self.environment.get('PATH', '/usr/bin:/bin')}",
            DOT_TEST_FOLLOW_LOG=str(self.follow_log),
            DOT_TEST_PASTE_LOG=str(self.paste_log),
            DOT_TEST_PASTE_RELEASE=str(self.paste_release),
            DOT_TEST_NAVIGATE_LOG=str(self.navigate_log),
        )
        # Start without the config and then load it, as the shell suites do:
        # an option an older tmux lacks is then a load error, not a message
        # tmux shows in view mode over the first pane.
        # Before the start, so that a signal in between leaves no server.
        self.addCleanup(self.tmux, "kill-server", check=False)
        self.tmux(
            "-f",
            "/dev/null",
            "new-session",
            "-d",
            "-s",
            self.session,
            "-x",
            "100",
            "-y",
            "30",
            "sleep 60",
        )
        self.tmux("source-file", str(self.config), check=False)
        self.client: Client | None = None

    def tearDown(self) -> None:
        if self.client is not None:
            self.client.close()

    def tmux(self, *arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
        return run_tmux(self.socket, self.environment, arguments, check)

    def mode(self, pane: str) -> str:
        return self.tmux("display-message", "-p", "-t", pane, "#{pane_mode}").stdout.strip()

    def app(
        self, name: str, mouse: bool, motion: bool = False, before: str = ""
    ) -> tuple[str, pathlib.Path]:
        """Open a window running the fake app, after the shell code BEFORE, until it is drawn."""
        log = self.root / f"{name}-{len(list(self.root.glob('*.input')))}.input"
        log.touch()
        mode = "2" if mouse and motion else "1" if mouse else "0"
        program = self.bin / name
        if not program.exists():
            program = self.apps / name
        command = shlex.join([str(program), "-c", before + APP_SCRIPT, name, str(log), mode])
        pane = self.tmux(
            "new-window", "-P", "-F", "#{pane_id}", "-t", f"{self.session}:", f"exec {command}"
        ).stdout.strip()
        self.assertTrue(pane.startswith("%"), f"no pane id: {pane!r}")

        def drawn() -> bool:
            state = self.tmux(
                "display-message",
                "-p",
                "-t",
                pane,
                "#{pane_current_command} #{mouse_any_flag} #{pane_in_mode}",
            ).stdout.split()
            screen = self.tmux("capture-pane", "-p", "-t", pane).stdout
            return state == [name, "1" if mouse else "0", "0"] and "L3 plain" in screen

        wait_until(drawn, f"{name} drawn")
        if self.client is None:
            self.client = Client(self, session=self.session)
        self.client.pump(0.2)
        return pane, log

    def position(self, pane: str, needle: str) -> tuple[int, int]:
        """Return the 1-based client cell of the middle of needle's first row."""
        left, top, status, where = self.tmux(
            "display-message",
            "-p",
            "-t",
            pane,
            "#{pane_left} #{pane_top} #{status} #{status-position}",
        ).stdout.split()
        # pane_top counts from the window, which a top status line pushes down.
        status_lines = 0
        if where == "top":
            status_lines = 1 if status == "on" else int(status) if status.isdigit() else 0
        row_offset = int(top) + status_lines
        for row, line in enumerate(self.tmux("capture-pane", "-p", "-t", pane).stdout.splitlines()):
            # tmux keeps a tab as one character; the screen shows its columns.
            line = line.expandtabs()
            if needle in line:
                return int(left) + line.index(needle) + len(needle) // 2 + 1, row_offset + row + 1
        raise AssertionError(f"{needle!r} is not on the pane")


class ClickRoutingTest(AppRoutingFixture):
    """Check which layer receives a Ctrl-click in an isolated real tmux client."""

    def setUp(self) -> None:
        super().setUp()
        # Two presses at one cell within tmux's double-click time (300 ms by
        # default) make the second a SecondClick event, so each click waits
        # that long out first.
        self.double_click_wait = 0.35

    def assert_no_command_ran(self) -> None:
        """No name or text of these tests was run as a command."""
        # tmux runs the commands of a binding in the folder that its server began in.
        self.assertFalse(pathlib.Path("RAN").exists())
        self.assertEqual(list(self.root.rglob("RAN")), [])

    def records(self) -> list[list[str]]:
        """Every complete follow-click record so far, as its fields."""
        text = self.follow_log.read_text() if self.follow_log.exists() else ""
        return [chunk.split("\n") for chunk in text.split("\n--\n")[:-1]]

    def click(self, pane: str, needle: str, log: pathlib.Path) -> str:
        """Ctrl-click needle and return which layer took it: app or termnav."""
        assert self.client is not None
        x, y = self.position(pane, needle)
        before = len(self.records())
        app_before = len(log.read_bytes())
        time.sleep(self.double_click_wait)
        self.client.send(f"\x1b[<16;{x};{y}M\x1b[<16;{x};{y}m".encode())

        def taken() -> str | None:
            self.client.pump(0.02)
            if len(self.records()) > before:
                return "termnav"
            received = log.read_bytes()[app_before:]
            if CTRL_RELEASE.search(received):
                self.assertRegex(received, CTRL_PRESS, "the app must get the press too")
                return "app"
            return None

        result: list[str | None] = []
        wait_until(lambda: bool(result.append(taken()) or result[-1]), f"click on {needle}")
        layer = result[-1]
        if layer == "app":
            self.assertEqual(before, len(self.records()), "termnav must not also take the click")
        else:
            self.assertNotIn(
                b"\x1b[<", log.read_bytes()[app_before:], "the app must not see termnav's click"
            )
        return layer

    def test_an_agent_click_goes_to_termnav(self) -> None:
        pane, log = self.app("claude", mouse=True)
        self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
        self.assertIn("https://example.com/plain", self.records()[-1][2])

    def test_an_editor_keeps_a_plain_click(self) -> None:
        pane, log = self.app("nvim", mouse=True)
        self.assertEqual(self.click(pane, "example.com/plain", log), "app")

    def test_a_shell_click_goes_to_termnav(self) -> None:
        pane, log = self.app("sh-shell", mouse=False)
        self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")

    def test_a_click_names_the_folder_of_its_pane(self) -> None:
        command = "$(touch RAN) `touch RAN` #(touch RAN)"
        for name in ("plain", "two words", "日本", "a,b{c}#d", "it's 100%", command):
            with self.subTest(folder=name):
                # tmux reports the folder without symlinks.
                folder = self.root.resolve() / "folders" / name
                folder.mkdir(parents=True)
                before = f"cd {shlex.quote(str(folder))} || exit; "
                pane, log = self.app("sh-shell", mouse=False, before=before)
                self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
                self.assertEqual(self.records()[-1][4], str(folder))
        self.assert_no_command_ran()

    def test_a_click_leaves_out_a_folder_name_that_does_not_fit(self) -> None:
        lines = f"\n{CLICK_MARK}\ntouch RAN\nb"
        # The last name is no text.
        for name in ("two\nlines", f"a{lines}", os.fsdecode(b"\xff") + lines):
            with self.subTest(folder=name):
                folder = self.root / name
                try:
                    folder.mkdir()
                except OSError as error:
                    self.skipTest(f"no such name here: {error}")
                before = f"cd {shlex.quote(str(folder))} || exit; "
                pane, log = self.app("sh-shell", mouse=False, before=before)
                self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
                record = self.records()[-1]
                self.assertEqual((record[4], record[6]), ("", pane))
        self.assert_no_command_ran()

    def test_a_click_sends_the_text_of_the_pane_as_it_is(self) -> None:
        for text in (CLICK_MARK, f"={CLICK_MARK}", "touch $(touch RAN) `touch RAN` #(touch RAN)"):
            with self.subTest(text=text):
                before = f"printf '%s\\n' {shlex.quote(text)}; "
                pane, log = self.app("sh-shell", mouse=False, before=before)
                self.assertEqual(self.click(pane, text[:18], log), "termnav")
                record = self.records()[-1]
                self.assertEqual((record[2], record[6]), (text, pane))
        self.assert_no_command_ran()

    def test_a_copy_mode_click_goes_to_termnav(self) -> None:
        pane, log = self.app("nvim", mouse=True)
        self.tmux("copy-mode", "-t", pane)
        self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
        self.assertEqual(self.mode(pane), "copy-mode")

    def test_a_fast_second_click_never_reaches_an_agent(self) -> None:
        pane, log = self.app("claude", mouse=True)
        x, y = self.position(pane, "example.com/plain")
        click = f"\x1b[<16;{x};{y}M\x1b[<16;{x};{y}m".encode()
        assert self.client is not None
        time.sleep(self.double_click_wait)
        # The second press is a SecondClick event; which release events
        # follow varies by tmux release. A later click that reaches termnav
        # proves tmux has handled the pair.
        self.client.send(click + click)
        wait_until(lambda: len(self.records()) >= 1, "the first release through termnav")
        self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
        self.assertNotIn(b"\x1b[<", log.read_bytes())

    def test_a_ctrl_drag_reaches_an_editor_but_never_an_agent(self) -> None:
        for name, forwarded in (("nvim", True), ("claude", False)):
            with self.subTest(app=name):
                pane, log = self.app(name, mouse=True, motion=True)
                x, y = self.position(pane, "example.com/plain")
                assert self.client is not None
                time.sleep(self.double_click_wait)
                self.client.send(
                    f"\x1b[<16;{x};{y}M\x1b[<48;{x + 1};{y}M\x1b[<16;{x + 1};{y}m".encode()
                )
                if forwarded:
                    wait_until(
                        lambda log=log: CTRL_RELEASE.search(log.read_bytes()) is not None,
                        f"{name} release",
                    )
                    self.assertRegex(log.read_bytes(), CTRL_DRAG)
                else:
                    # A release after a drag is a drag end, which termnav
                    # swallows. A later click that reaches termnav proves tmux
                    # has handled the whole drag.
                    self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
                    self.assertNotIn(b"\x1b[<", log.read_bytes())
                self.assertEqual(self.mode(pane), "", "a drag must not open a view")

    def test_a_ctrl_drag_in_copy_mode_stays_in_copy_mode(self) -> None:
        # Neovim keeps drags outside a mode, so only the mode decides here.
        pane, log = self.app("nvim", mouse=True, motion=True)
        self.tmux("copy-mode", "-t", pane)
        x, y = self.position(pane, "example.com/plain")
        assert self.client is not None
        time.sleep(self.double_click_wait)
        self.client.send(f"\x1b[<16;{x};{y}M\x1b[<48;{x + 1};{y}M\x1b[<16;{x + 1};{y}m".encode())
        self.assertEqual(self.click(pane, "example.com/plain", log), "termnav")
        self.assertNotIn(b"\x1b[<", log.read_bytes())
        self.assertEqual(self.mode(pane), "copy-mode")

    def test_browser_links_go_to_termnav_and_file_links_stay(self) -> None:
        if not tmux_at_least(3, 4):
            self.skipTest("tmux before 3.4 has no mouse_hyperlink")
        for name in ("nvim", "ssh"):
            with self.subTest(app=name):
                pane, log = self.app(name, mouse=True)
                self.assertEqual(self.click(pane, "linked-text", log), "termnav")
                self.assertEqual(self.records()[-1][0], "https://example.com/osc8")
                self.assertEqual(self.click(pane, "file-link", log), "app")
                self.assertEqual(self.click(pane, "example.com/plain", log), "app")


# WezTerm's private image-paste trigger key (user-keys[14]).
IMAGE_PASTE_TRIGGER = b"\x1b[777010u"
CSI = re.compile(rb"\x1b\[[0-9;?]*[ -/]*[@-~]")


class PressedKeyTest(AppRoutingFixture):
    """Press the keys of daily use and look at what they do, not at their bindings."""

    session = "keys"

    def value(self, format: str, target: str = "") -> str:
        where = ("-t", target) if target else ()
        return self.tmux("display-message", "-p", *where, format).stdout.strip()

    def press(self, *keys: bytes) -> None:
        """Send keys one after another, each after tmux has had time to draw."""
        assert self.client is not None
        for key in keys:
            self.client.send(key)
            self.client.pump(0.08)

    def assert_becomes(self, expected: str, format: str, target: str = "") -> None:
        assert self.client is not None
        deadline = time.monotonic() + 4.0
        while (actual := self.value(format, target)) != expected and time.monotonic() < deadline:
            self.client.pump(0.02)
        self.assertEqual(expected, actual, format)

    def assert_gets(self, log: pathlib.Path, key: bytes) -> None:
        wait_until(lambda: len(log.read_bytes()) >= len(key), f"{key!r} in the program")
        self.assertEqual(key, log.read_bytes())

    def split(self, pane: str, flag: str) -> str:
        """Open a pane right of or below PANE and leave PANE active."""
        command = ("split-window", "-d", flag, "-t", pane, "-P", "-F", "#{pane_id}", "sleep 60")
        return self.tmux(*command).stdout.strip()

    def clipboard(self) -> str:
        """Return the next text that reaches the terminal's clipboard."""
        client = self.client
        assert client is not None
        output = bytearray()
        clipboard = re.compile(rb"\x1b\]52;[a-z]*;([A-Za-z0-9+/=]+)[\x07\x1b]")

        def arrived() -> bool:
            output.extend(client.pump(0.02))
            return clipboard.search(output) is not None

        wait_until(arrived, "copied text on its way to the terminal")
        return base64.b64decode(clipboard.findall(output)[-1]).decode()

    def copied(self) -> str:
        """Press Ctrl-C and return the text that reaches the terminal's clipboard."""
        assert self.client is not None
        self.client.send(b"\x03")
        return self.clipboard()

    def click(self, pane: str, text: str, times: int = 1) -> None:
        """Click TEXT in PANE, apart from the click before it.

        Presses within tmux's double-click time (300 ms) are one series, and the
        second and third of it run other bindings.
        """
        assert self.client is not None
        self.client.pump(0.35)
        column, row = self.position(pane, text)
        place = f"{column};{row}"
        self.press(*[f"\x1b[<0;{place}M\x1b[<0;{place}m".encode()] * times)

    def test_shift_and_arrows_select_in_copy_mode(self) -> None:
        left, right, up, down = (b"\x1b[1;2" + key for key in (b"D", b"C", b"A", b"B"))
        word_left, word_right = b"\x1b[1;6D", b"\x1b[1;6C"
        pane, _ = self.app("sh-shell", mouse=False)
        # The cursor starts on the "p" of "L3 plain https://example.com/plain here".
        for name, keys, copied in (
            ("left", (left, left), "3 p"),
            ("right", (right, right, right), "plai"),
            ("back again", (right, right, left), "pl"),
            ("word left", (word_left,), "L3 p"),
            ("word right", (word_right,), "plain"),
            ("up", (up,), "file-link end\nL3 p"),
            ("down", (up, up, down), "file-link end\nL3 p"),
        ):
            with self.subTest(name):
                self.tmux("copy-mode", "-t", pane)
                self.tmux("send-keys", "-t", pane, "-X", "history-top")
                self.tmux("send-keys", "-t", pane, "-N", "2", "-X", "cursor-down")
                self.tmux("send-keys", "-t", pane, "-N", "3", "-X", "cursor-right")
                self.press(*keys)
                self.assert_becomes("1", "#{selection_present}", pane)
                self.assertEqual(copied, self.copied())
                self.assert_becomes("0", "#{pane_in_mode}", pane)

    @unittest.skipUnless(tmux_at_least(3, 6), "tmux before 3.6 keeps its own double click")
    def test_a_double_click_copies_the_whole_word_or_path(self) -> None:
        words = (
            # First, because the next lines hold it too.
            ("...", "..."),
            ("beta-gamma", "beta-gamma"),
            ("/tmp/foo.txt:80", "/tmp/foo.txt:80"),
            ("(in-brackets)", "in-brackets"),
            ('"in-quotes"', "in-quotes"),
            ("first-one,b", "first-one"),
            ("`x-y`", "x-y"),
            ("abc-d;e", "abc-d"),
            ("{in-braces}", "in-braces"),
            ("<in-angles>", "in-angles"),
            ("abc-d|e", "abc-d"),
            ("key=one-two", "key=one-two"),
            ("the-end.", "the-end"),
            ("wait-for-it...", "wait-for-it"),
            ("foo.py:12:", "foo.py:12"),
            ("is-it?", "is-it"),
            ("(see-it.now).", "see-it.now"),
            ("do-it!", "do-it"),
            ("../..", "../.."),
            ("## in-title.", "in-title"),
        )
        # The rest of each line ends in the punctuation that is left out.
        lines = "".join(f"echo {shlex.quote(f'  {text} end b. c')}\n" for text, _ in words)
        lines += "printf '\\treturn-it x:\\n#[x] a-word is.\\n'\n"
        pane, _ = self.app("sh-shell", mouse=False, before=lines)
        for text, word in words:
            # Copy mode has a binding of its own with the same steps.
            for copy_mode in (False, True) if text in ("beta-gamma", "the-end.") else (False,):
                with self.subTest(text, copy_mode=copy_mode):
                    if copy_mode:
                        self.tmux("copy-mode", "-t", pane)
                    self.click(pane, text.split()[-1], times=2)
                    self.assertEqual(word, self.clipboard())
                    self.assert_becomes("0", "#{pane_in_mode}", pane)
                    self.assertEqual("", self.tmux("show-options", "word-separators").stdout)
        # Text that tmux does not count, or counts twice, when it measures a line.
        for word in ("return-it", "a-word"):
            with self.subTest(word):
                self.click(pane, word, times=2)
                self.assertEqual(word, self.clipboard())
        with self.subTest("the word keys keep their stops"):
            self.tmux("copy-mode", "-t", pane)
            self.tmux("send-keys", "-t", pane, "-X", "search-backward", "beta-gamma")
            start = int(self.value("#{copy_cursor_x}", pane))
            self.press(b"w")
            self.assert_becomes(str(start + len("beta")), "#{copy_cursor_x}", pane)
        # The order that keeps tmux from reading the old text of the option after
        # it is freed. A wrong order crashes only now and then.
        order = ("select-word", "selection-mode char", "set-option -u")
        for table in ("root", "copy-mode-vi"):
            with self.subTest("order", table=table):
                keys = self.tmux("list-keys", "-T", table).stdout.splitlines()
                (binding,) = [key for key in keys if " DoubleClick1Pane " in key]
                places = [binding.find(command) for command in order]
                self.assertNotIn(-1, places)
                self.assertEqual(sorted(places), places)
        with self.subTest("a program with the mouse gets the clicks"):
            pane, log = self.app("nvim", mouse=True)
            self.click(pane, "plain", times=2)
            wait_until(lambda: log.read_bytes().count(b"M") == 2, "both presses in the program")
            # tmux raises the double click only when no third press can follow.
            assert self.client is not None
            self.client.pump(0.5)
            self.assertEqual("", self.mode(pane))

    def test_tab_keys_switch_and_move_tabs(self) -> None:
        # A plain remote shell has no tabs of its own, so the keys stay here.
        for name in ("sh-shell", "ssh"):
            with self.subTest(pane=name):
                self.app("sh-shell", mouse=False)
                pane, log = self.app(name, mouse=False)
                here = int(self.value("#{window_index}"))
                for key, target, index in (
                    (b"\x1b[9;6u", "", here - 1),
                    (b"\x1b[9;5u", "", here),
                    (b"\x1b{", pane, here - 1),
                    (b"\x1b}", pane, here),
                ):
                    self.press(key)
                    self.assert_becomes(str(index), "#{window_index}", target)
                self.assertEqual(b"", log.read_bytes())

    def test_the_first_tab_does_not_move_further_left(self) -> None:
        pane, log = self.app("sh-shell", mouse=False)
        self.tmux("swap-window", "-d", "-s", pane, "-t", f"{self.session}:^")
        self.tmux("select-window", "-t", f"{self.session}:^")
        first = self.value("#{window_index}", pane)
        self.press(b"\x1b{")  # once: a second swap would undo a wrong one
        self.assertEqual(first, self.value("#{window_index}", pane))
        self.assertEqual(b"", log.read_bytes())

    def test_tab_keys_go_to_an_editor_behind_a_wrapper(self) -> None:
        log = self.root / "wrapped.input"
        log.touch()
        editor = shlex.join([str(self.bin / "nvim"), "-c", APP_SCRIPT, "nvim", str(log), "0"])
        # tmux sees the shell in front, so only the process list shows the editor.
        pane = self.app("sh-shell", mouse=False)[0]
        wrapper = shlex.join([str(self.bin / "sh-shell"), "-c", f"{editor}; :"])
        self.tmux("respawn-pane", "-k", "-t", pane, f"exec {wrapper}")
        wait_until(
            lambda: "L3 plain" in self.tmux("capture-pane", "-p", "-t", pane).stdout,
            "the wrapped editor",
        )
        self.assertEqual("sh-shell", self.value("#{pane_current_command}", pane))
        # On Termux a program copied into app data starts through the Android
        # linker, and ps lists that name instead of the copy's.
        listed = subprocess.run(
            ["ps", "-o", "ucomm=", "-t", self.value("#{pane_tty}", pane)],
            capture_output=True,
            text=True,
            check=False,
        ).stdout.split()
        if "nvim" not in listed:
            self.skipTest(f"ps does not see the copied editor (it lists {listed})")
        for key in (b"\x1b{", b"\x1b}"):
            with self.subTest(key=key):
                log.write_bytes(b"")
                self.press(key)
                self.assert_gets(log, key)

    def test_tab_keys_go_to_an_editor_and_a_remote_program(self) -> None:
        for name, mouse in (("nvim", False), ("ssh", True)):
            for key in (b"\x1b[9;5u", b"\x1b[9;6u", b"\x1b{", b"\x1b}"):
                with self.subTest(pane=name, key=key):
                    _, log = self.app(name, mouse=mouse)
                    here = self.value("#{window_index}")
                    self.press(key)
                    self.assert_gets(log, key)
                    self.assertEqual(here, self.value("#{window_index}"))

    def test_a_click_in_copy_mode_drops_the_selection_and_stays(self) -> None:
        pane, _ = self.app("sh-shell", mouse=False)
        for name, selected in (("with a selection", True), ("without one", False)):
            with self.subTest(name):
                self.tmux("copy-mode", "-t", pane)
                self.tmux("send-keys", "-t", pane, "-X", "history-top")
                if selected:
                    self.press(b"\x1b[1;2C", b"\x1b[1;2C")
                    self.assert_becomes("1", "#{selection_present}", pane)
                self.click(pane, "plain")
                self.assert_becomes("0", "#{selection_present}", pane)
                self.assertEqual("copy-mode", self.mode(pane))
        with self.subTest("from another pane"):
            other = self.split(pane, "-v")
            self.tmux("select-pane", "-t", other)
            self.click(pane, "plain")
            self.assert_becomes(pane, "#{pane_id}")
            self.assertEqual("copy-mode", self.mode(pane))

    def test_ctrl_hjkl_go_to_the_next_pane_and_past_the_edge(self) -> None:
        for flag, back, forth in (
            ("-h", ("left", b"\x08"), ("right", b"\x0c")),
            ("-v", ("up", b"\x0b"), ("down", b"\n")),
        ):
            first, _ = self.app("sh-shell", mouse=False)
            second = self.split(first, flag)
            for (direction, key), target in ((forth, second), (back, first)):
                with self.subTest(direction=direction):
                    self.press(key)
                    self.assert_becomes(target, "#{pane_id}")
            with self.subTest(past_the_edge=back[0]):
                self.navigate_log.write_text("")
                self.press(back[1])
                wait_until(self.navigate_log.read_text, "a request to the parent")
                self.assertEqual(f"pane-select {back[0]} --parent\n", self.navigate_log.read_text())

    def test_ctrl_hjkl_go_to_an_editor(self) -> None:
        for key in (b"\x08", b"\n", b"\x0b", b"\x0c"):
            with self.subTest(key=key):
                pane, log = self.app("nvim", mouse=False)
                self.split(pane, "-h")
                self.press(key)
                self.assert_gets(log, key)
                self.assertEqual(pane, self.value("#{pane_id}"))

    def test_new_panes_know_the_terminal_that_attached_last(self) -> None:
        display = ("DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY")
        remote = ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY")
        for name in display + remote:
            self.tmux("set-environment", "-g", name, "from the start")
        for name, present, absent in (
            ("at the desktop", display, remote),
            ("over ssh", remote, display),
        ):
            with self.subTest(name):
                self.environment = {
                    key: value
                    for key, value in self.environment.items()
                    if key not in display + remote
                }
                self.environment.update({key: f"{key} {name}" for key in present})
                client = Client(self, session=self.session)
                seen = self.root / f"{present[0]}.seen"
                self.tmux(
                    "new-window",
                    "-t",
                    f"{self.session}:",
                    f"env > {seen}.part; mv {seen}.part {seen}",
                )
                wait_until(seen.exists, "the environment of a new pane")
                values = dict(
                    line.split("=", 1) for line in seen.read_text().splitlines() if "=" in line
                )
                self.assertEqual(
                    {key: f"{key} {name}" for key in present},
                    {key: values[key] for key in present + absent if key in values},
                )
                client.close()

    def test_a_second_terminal_leaves_the_display_to_the_first(self) -> None:
        names = ("DISPLAY", "WAYLAND_DISPLAY", "XAUTHORITY", "SSH_CONNECTION", "SSH_CLIENT")
        plain = {key: value for key, value in self.environment.items() if key not in names}
        plain.pop("SSH_TTY", None)
        for name in (*names, "SSH_TTY"):
            self.tmux("set-environment", "-gu", name)
        self.tmux("set-environment", "-g", "DISPLAY", ":0")

        def seen() -> str:
            """What a job of tmux finds, such as the one that pastes."""
            answer = self.root / "job.seen"
            answer.unlink(missing_ok=True)
            job = f'echo "$DISPLAY/$SSH_CONNECTION" > {answer}.part; mv {answer}.part {answer}'
            assert self.client is not None
            self.tmux("bind-key", "-n", "F9", "run-shell", "-b", job)
            self.client.send(b"\x1b[20~")
            wait_until(answer.exists, "the answer of a job")
            return answer.read_text().strip()

        self.environment = {**plain, "DISPLAY": ":0"}
        self.client = Client(self, session=self.session)
        self.assertEqual(":0/", seen())
        # sshd names the terminal in SSH_TTY, so take the one of the client.
        script = 'SSH_TTY=$(tty) exec tmux -S "$1" attach-session -t "$2"'

        def remote(session: str, **values: str) -> Client:
            self.environment = {**plain, "SSH_CONNECTION": "remote", **values}
            return Client(self, session=session, through=("sh", "-c", script, "sh"))

        with self.subTest("over ssh"):
            second = remote(self.session)
            self.assertEqual(":0/remote", seen())
            second.close()
            self.assert_becomes("1", "#{session_attached}", self.session)
            self.assertEqual(":0/", seen())
        with self.subTest("with a display of its own"):
            second = remote(self.session, DISPLAY="localhost:10")
            self.assertEqual("localhost:10/remote", seen())
            second.close()
            self.assert_becomes("1", "#{session_attached}", self.session)
            self.assertEqual(":0/", seen())
        with self.subTest("from another session and back"):
            self.tmux("new-session", "-d", "-s", "other", "sleep 60")
            second = remote("other")
            for session, found in ((self.session, ":0/remote"), ("other", ":0/")):
                self.tmux("switch-client", "-c", second.tty, "-t", session)
                self.assertEqual(found, seen())
            second.close()

    def test_prefix_splits_and_moves_by_direction(self) -> None:
        for key, place in ((b"%", "0 1"), (b'"', "1 0")):
            with self.subTest(key=key):
                pane, _ = self.app("sh-shell", mouse=False)
                self.press(b"\x02", key)
                self.assert_becomes("2", "#{window_panes}")
                self.assertEqual(place, self.value("#{pane_at_right} #{pane_at_bottom}", pane))
                if key == b"%":
                    other = self.value("#{pane_id}")
                    self.press(b"\x02", b"\x1b[D")
                    self.assert_becomes(pane, "#{pane_id}")
                    self.press(b"\x02", b"\x1b[C")
                    self.assert_becomes(other, "#{pane_id}")

    def test_the_wheel_scrolls_a_full_screen_program_without_the_mouse(self) -> None:
        up, down = b"\x1b[<64;20;10M", b"\x1b[<65;20;10M"
        enter = "printf '\\033[?1049h'\n"
        for name, mouse, screen, keys in (
            ("sh-shell", False, enter, b"\x1b[A" * 3 + b"\x1b[B" * 3),
            ("claude", False, enter, b""),
            ("tmux", False, enter, b""),
            ("sh-shell", False, "", b""),
        ):
            with self.subTest(pane=name, full_screen=bool(screen)):
                pane, log = self.app(name, mouse=mouse, before=screen)
                self.press(up)
                in_copy_mode = "" if screen else "copy-mode"
                self.assert_becomes(in_copy_mode, "#{pane_mode}", pane)
                if screen:
                    self.press(down)
                if keys:
                    self.assert_gets(log, keys)
                self.assertEqual(keys, log.read_bytes())
        with self.subTest(pane="synchronized"):
            pane, log = self.app("sh-shell", mouse=False, before=enter)
            self.split(pane, "-h")
            self.tmux("set-option", "-w", "-t", pane, "synchronize-panes", "on")
            self.press(up, down)
            self.assertEqual(b"", log.read_bytes())
        with self.subTest(pane="with the mouse"):
            _, log = self.app("sh-shell", mouse=True, before=enter)
            self.press(up, down)
            wait_until(lambda: log.read_bytes().count(b"\x1b[<6") == 2, "the wheel itself")

    @unittest.skipUnless(tmux_at_least(3, 5), "tmux before 3.5 cannot name the key")
    def test_ctrl_backspace_deletes_the_word(self) -> None:
        wezterm, outer_tmux = b"\x1b[27;5;8~", b"\x1b[27;5;127~"
        extended, full_screen = "printf '\\033[>4;2m'\n", "printf '\\033[?1049h'\n"
        for name, before, received in (
            ("sh-shell", "", b"\x17"),
            ("ssh", "", b"\x17"),
            ("sh-shell", full_screen, b""),
            ("nvim", full_screen + extended, b"\x1b[27;5;127~"),
            ("claude", extended, b"\x1b[27;5;127~"),
            ("claude", "printf '\\033[>4;1m'\n", b"\x1b[27;5;127~"),
        ):
            for key in (wezterm, outer_tmux):
                with self.subTest(program=name, before=before, key=key):
                    pane, log = self.app(name, mouse=False, before=before)
                    self.press(key, b"z")
                    self.assert_gets(log, received + b"z")
                    self.assertEqual(pane, self.value("#{pane_id}"))
        with self.subTest("synchronized panes"):
            pane, log = self.app("sh-shell", mouse=False)
            self.split(pane, "-h")
            self.tmux("set-option", "-w", "-t", pane, "synchronize-panes", "on")
            self.press(wezterm, b"z")
            self.assert_gets(log, b"z")
        with self.subTest("Ctrl-h stays a move to the left"):
            pane, log = self.app("sh-shell", mouse=False)
            right = self.split(pane, "-h")
            self.tmux("select-pane", "-t", right)
            self.press(b"\x1b[27;5;104~")
            self.assert_becomes(pane, "#{pane_id}")
            self.assertEqual(b"", log.read_bytes())

    def test_shift_enter_reaches_a_program_that_asked_for_nothing(self) -> None:
        _, log = self.app("claude", mouse=False)
        self.press(b"\x1b[13;2u")
        self.assert_gets(log, b"\x1b[13;2u")


class ImagePasteRoutingTest(AppRoutingFixture):
    """Check where the Ctrl-V image-paste trigger goes in an isolated real tmux."""

    session = "paste"

    def setUp(self) -> None:
        super().setUp()
        self.screen = bytearray()

    def receivers(self) -> list[list[str]]:
        """Every receiver started so far, as its argument list."""
        text = self.paste_log.read_text() if self.paste_log.exists() else ""
        return [chunk.split("\n") for chunk in text.split("\n--\n")[:-1]]

    def shown(self, text: str) -> bool:
        """Whether the client has drawn text, ignoring control sequences."""
        assert self.client is not None
        self.screen.extend(self.client.pump(0.02))
        return text.encode() in CSI.sub(b"", bytes(self.screen))

    def trigger(self) -> None:
        assert self.client is not None
        self.screen.clear()
        self.client.send(IMAGE_PASTE_TRIGGER)

    def client_identity(self) -> tuple[str, str, str]:
        name, pid, tty = self.tmux(
            "list-clients", "-F", "#{client_name} #{client_pid} #{client_tty}"
        ).stdout.split()
        return name, pid, tty

    def assert_declined(self, pane: str, log: pathlib.Path, message: str) -> None:
        self.trigger()
        wait_until(lambda: self.shown(message), f"decline message {message!r}")
        self.assertEqual(self.receivers(), [], "a declined trigger must not start a receiver")
        self.assertNotIn(IMAGE_PASTE_TRIGGER, log.read_bytes(), "the app must not see it")

    def assert_received_here(self, pane: str, log: pathlib.Path) -> None:
        self.trigger()
        wait_until(lambda: bool(self.receivers()), "the receiver popup")
        name, pid, tty = self.client_identity()
        self.assertEqual(
            self.receivers(),
            [
                [
                    "--target-pane",
                    pane,
                    "--client-name",
                    name,
                    "--client-pid",
                    pid,
                    "--client-tty",
                    tty,
                ]
            ],
        )
        wait_until(lambda: self.shown("Pasting image"), "the popup title")
        self.paste_release.touch()
        self.assertNotIn(IMAGE_PASTE_TRIGGER, log.read_bytes(), "the app must not see it")

    def test_a_shell_pane_opens_the_receiver(self) -> None:
        pane, log = self.app("sh-shell", mouse=False)
        self.assert_received_here(pane, log)

    def test_an_editor_never_receives_the_trigger(self) -> None:
        # Unlike pane navigation, an editor is local: this tmux receives.
        pane, log = self.app("nvim", mouse=True)
        self.assert_received_here(pane, log)

    def test_copy_mode_declines(self) -> None:
        pane, log = self.app("claude", mouse=True)
        self.tmux("copy-mode", "-t", pane)
        self.assert_declined(pane, log, "Image paste is off in copy mode")
        self.assertEqual(self.mode(pane), "copy-mode")

    def test_synchronized_panes_decline(self) -> None:
        pane, log = self.app("claude", mouse=True)
        self.tmux("set-option", "-w", "-t", pane, "synchronize-panes", "on")
        self.assert_declined(pane, log, "Image paste is off in copy mode")

    def test_mouse_aware_transports_forward_the_trigger(self) -> None:
        for name in ("ssh", "et", "tmux"):
            with self.subTest(app=name):
                pane, log = self.app(name, mouse=True)
                self.trigger()
                wait_until(
                    lambda log=log: IMAGE_PASTE_TRIGGER in log.read_bytes(),
                    f"{name} receives the trigger",
                )
                self.assertEqual(log.read_bytes(), IMAGE_PASTE_TRIGGER)
                self.assertEqual(self.receivers(), [])

    def test_transports_without_a_remote_tmux_decline(self) -> None:
        for name in ("ssh", "et"):
            with self.subTest(app=name):
                pane, log = self.app(name, mouse=False)
                self.assert_declined(pane, log, "Image paste needs tmux on the remote host")

    def test_mosh_declines(self) -> None:
        pane, log = self.app("mosh-client", mouse=True)
        self.assert_declined(pane, log, "Image paste does not work over mosh")

    def test_a_missing_termnav_says_so(self) -> None:
        # Attach first: the attach hooks expect Termnav too.
        pane, log = self.app("sh-shell", mouse=False)
        (self.home / ".local/bin/termnav").unlink()
        self.assert_declined(pane, log, "Image paste needs termnav on this host")

    def test_only_unreported_receiver_failures_open_a_view(self) -> None:
        # Status 1 means the receiver already said why nothing was pasted.
        for status, view in (("1", ""), ("130", ""), ("2", "view-mode")):
            with self.subTest(status=status):
                self.tmux("set-environment", "-g", "DOT_TEST_PASTE_STATUS", status)
                self.paste_log.unlink(missing_ok=True)
                self.paste_release.unlink(missing_ok=True)
                pathlib.Path(f"{self.paste_release}.done").unlink(missing_ok=True)
                pane, log = self.app("sh-shell", mouse=False)
                self.assert_received_here(pane, log)
                done = pathlib.Path(f"{self.paste_release}.done")
                wait_until(done.exists, "the receiver exit")
                if view:
                    wait_until(
                        lambda pane=pane, view=view: self.mode(pane) == view,
                        f"status {status} view",
                    )
                else:
                    # run-shell reports a failure right after the popup closes.
                    assert self.client is not None
                    self.client.pump(1.0)
                    self.assertEqual(self.mode(pane), "")

    def test_a_nested_tmux_receives_the_trigger(self) -> None:
        inner_socket = self.root / "inner.sock"

        def inner(*arguments: str, check: bool = True) -> subprocess.CompletedProcess[str]:
            return run_tmux(inner_socket, self.environment, arguments, check)

        self.addCleanup(inner, "kill-server", check=False)
        inner("-f", "/dev/null", "new-session", "-d", "-s", "nested", "sleep 60")
        inner("source-file", str(self.config), check=False)
        # Receive in a window opened after the load, like the outer fixture's
        # apps: tmux 3.4 and older show a failure of the config in view mode
        # over the first pane, where the binding would rightly decline.
        inner_pane = inner(
            "new-window", "-P", "-F", "#{pane_id}", "-t", "nested:", "sleep 60"
        ).stdout.strip()
        self.assertTrue(inner_pane.startswith("%"), f"no pane id: {inner_pane!r}")
        self.assertEqual(
            inner("display-message", "-p", "-t", inner_pane, "#{pane_in_mode}").stdout.strip(),
            "0",
        )
        attach = "exec " + shlex.join(
            ["env", "TERM=tmux-256color", "tmux", "-S", str(inner_socket), "attach", "-t", "nested"]
        )
        pane = self.tmux(
            "new-window", "-P", "-F", "#{pane_id}", "-t", f"{self.session}:", attach
        ).stdout.strip()
        self.assertTrue(pane.startswith("%"), f"no pane id: {pane!r}")
        self.client = Client(self, session=self.session)

        def nested_owns_mouse() -> bool:
            assert self.client is not None
            self.client.pump(0.02)
            state = self.tmux(
                "display-message", "-p", "-t", pane, "#{pane_current_command} #{mouse_any_flag}"
            ).stdout.split()
            return state == ["tmux", "1"]

        wait_until(nested_owns_mouse, "nested tmux mouse ownership")
        self.trigger()
        wait_until(lambda: bool(self.receivers()), "the nested receiver popup")
        name, pid, tty = inner(
            "list-clients", "-F", "#{client_name} #{client_pid} #{client_tty}"
        ).stdout.split()
        self.paste_release.touch()
        self.assertEqual(
            self.receivers(),
            [
                [
                    "--target-pane",
                    inner_pane,
                    "--client-name",
                    name,
                    "--client-pid",
                    pid,
                    "--client-tty",
                    tty,
                ]
            ],
            "only the innermost tmux receives",
        )


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--config", required=True, type=pathlib.Path)
    arguments, unittest_arguments = parser.parse_known_args()
    NavigationTest.config = arguments.config
    AppRoutingFixture.config = arguments.config
    stop_on_signals()
    program = unittest.main(argv=[__file__, *unittest_arguments], verbosity=2, exit=False)
    return 0 if program.result.wasSuccessful() else 1


if __name__ == "__main__":
    raise SystemExit(main())
