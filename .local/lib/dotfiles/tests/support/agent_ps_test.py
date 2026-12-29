"""Exercise the public report with an isolated home, synthetic procfs and stub clients."""

import ctypes
import errno
import io
import itertools
import json
import locale
import os
import select
import shutil
import signal
import socket
import sqlite3
import struct
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from agent_ps import main, mux, processes  # noqa: E402
from tmux_paths import short_temporary_parent  # noqa: E402

NOW = 2_000_000
GUARD = shutil.which("agent-hook-session-start")
CLIENT = r"""
import json, os, sys, time
from pathlib import Path
home = Path.home()
cfg = json.loads((home / "scenario").read_text())
tool = Path(sys.argv[0]).name
args = sys.argv[1:]
assert not any(k.startswith(("TMUX", "HERDR_", "HC_")) for k in os.environ)
with (home / "calls").open("a") as log:
    print(json.dumps([tool] + args), file=log)
mode = cfg.get(tool)
if mode == "hang" or (len(args)>1 and args[1]==cfg.get("slow")):
    (home/"probe").write_text(str(os.getpid()))
    time.sleep(30)
if mode == "broken":
    sys.exit(1)
if mode == "invalid":
    print("{}")
    sys.exit()
if args in (["--version"], ["-V"]):
    print(tool, "3.5")
elif mode == "late-failure":
    sys.exit(127)
elif tool == "herdr":
    sessions = cfg["sessions"]
    if args == ["session","list","--json"]:
        rows = [dict(name=k, running=v is not None) for k,v in sessions.items()]
        print(json.dumps({"sessions": rows}))
    else:
        assert args[0] == "--session"
        data = sessions[args[1]]
        kind = args[2]
        if kind == "pane" and args[3] == "process-info":
            if cfg.get("vanish"):
                (home / "gone").touch()
                sys.exit(1)
            result = {"process_info": data["info"][args[5]]}
        else:
            items = data[kind+"s"]
            if (home / "gone").exists() and kind=="pane":
                items = []
            result = {kind+"s": items}
        print(json.dumps({"result":result}))
elif tool == "tmux":
    assert args[0] == "-S" and args[2:5] == ["list-panes","-a","-F"]
    print(cfg["sockets"][args[1]])
else:
    raise AssertionError("unexpected command")
"""


class ReportTest(unittest.TestCase):
    def setUp(self):
        # Unix socket path limits are shorter than some test runner roots.
        fixture = tempfile.TemporaryDirectory(dir=short_temporary_parent())
        self.addCleanup(fixture.cleanup)
        self.home = Path(fixture.name).resolve()
        self.bin = self.home / "bin"
        self.proc = self.home / "proc"
        self.bin.mkdir()
        (self.proc / "net").mkdir(parents=True)
        (self.proc / "net/unix").write_text("header\n")
        (self.proc / "stat").write_text("btime 1000000\n")
        self.cfg = {"sessions": {}, "sockets": {}}
        env = {
            "HOME": str(self.home),
            "PATH": str(self.bin),
            "HC_SESSION": "scratch",
            "HC_SOCKET": str(self.home / "ignored.sock"),
            "HERDR_PANE_ID": "wrong",
            "TMUX": "wrong",
            "PYTHONDONTWRITEBYTECODE": "1",
        }
        for key in ("CONFIG_HOME", "DATA_HOME", "STATE_HOME", "CACHE_HOME", "RUNTIME_DIR"):
            path = self.home / key
            path.mkdir(mode=0o700)
            env["XDG_" + key] = str(path)
        self.mock(patch.dict(os.environ, env, clear=True))
        self.mock(patch.object(processes, "PROC", self.proc))
        self.mock(patch("agent_ps.time.time", return_value=NOW))
        self.mock(patch("agent_ps.sys.platform", "linux"))

    def mock(self, p):
        self.addCleanup(p.stop)
        return p.start()

    def install(self, *tools):
        for tool in tools:
            path = self.bin / tool
            path.write_text("#!" + sys.executable + "\n" + CLIENT)
            path.chmod(0o700)

    def process(self, pid, program="pi", parent=1, rss=20, swap=0, tty=0, group=None, cmd=None):
        path = self.proc / str(pid)
        (path / "fd").mkdir(parents=True)
        fields = ["S", str(parent), str(group or pid), "1", str(tty)] + ["0"] * 14 + ["55", "0"]
        (path / "stat").write_text(f"{pid} ({program}) " + " ".join(fields))
        (path / "status").write_text(f"Name:\t{program}\nVmRSS: {rss} kB\nVmSwap: {swap} kB\n")
        (path / "cmdline").write_bytes((cmd or program).encode() + b"\0")
        (path / "comm").write_text(program + "\n")
        (path / "environ").touch()
        (path / "cwd").symlink_to(self.home)
        (path / "exe").symlink_to("/bin/" + program.split(":")[0])
        return path

    def file(self, path, size, age):
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("wb") as out:
            out.truncate(size)
        os.utime(path, (NOW - age,) * 2)
        return path

    def session(self, pid=20, size=100, age=0, start="55", status="idle", name="violet"):
        info = self.home / f".claude/sessions/{pid}.json"
        info.parent.mkdir(parents=True, exist_ok=True)
        info.write_text(
            json.dumps(
                dict(
                    sessionId="record-" + str(pid),
                    pid=pid,
                    procStart=start,
                    status=status,
                    name=name,
                )
            )
        )
        return self.file(self.home / f".claude/projects/demo/record-{pid}.jsonl", size, age)

    def pane(self, name, pid, pane="w1:p4", kind="pi", status="working"):
        ws = pane.split(":")[0]
        agent = dict(agent=kind, workspace_id=ws, pane_id=pane, agent_status=status, name="cello")
        self.cfg["sessions"][name] = dict(
            workspaces=[dict(workspace_id=ws, label="garden")],
            agents=[agent],
            panes=[dict(pane_id=pane, workspace_id=ws)],
            info={pane: dict(pane_id=pane, shell_pid=pid, foreground_process_group_id=pid)},
        )

    def tmux(self, pid, child, session):
        path = self.process(pid, "tmux: server", cmd="tmux")
        sock = self.home / f"sock-{pid}"
        handle = socket.socket(socket.AF_UNIX)
        self.addCleanup(handle.close)
        handle.bind(str(sock))
        self.cfg["sockets"][str(sock)] = f"{pid} %2 {child} {session}"
        (path / "fd/3").symlink_to(f"socket:[{pid}]")
        with (self.proc / "net/unix").open("a") as out:
            out.write(f"0: 2 0 00010000 0001 01 {pid} {sock}\n")

    def check(self, *args, code=0):
        (self.home / "scenario").write_text(json.dumps(self.cfg))
        stdout, stderr = io.StringIO(), io.StringIO()
        with redirect_stdout(stdout), redirect_stderr(stderr):
            rc = main(list(args))
        self.assertEqual(rc, code, stderr.getvalue() + stdout.getvalue())
        self.errors = stderr.getvalue()
        if not code:
            self.assertFalse(self.errors)
        return stdout.getvalue()

    def rows(self, *args, code=0):
        return json.loads(self.check("--json", *args, code=code))["agents"]

    def calls(self):
        file = self.home / "calls"
        return [json.loads(line) for line in file.read_text().splitlines()] if file.exists() else []

    def test_eight_installations(self):
        self.process(20)
        for bits in itertools.product((False, True), repeat=3):
            with self.subTest(bits=bits):
                for path in self.bin.iterdir():
                    path.unlink()
                self.install(*(tool for i, tool in enumerate(("tmux", "hc", "herdr")) if bits[i]))
                self.assertEqual(self.rows()[0]["pid"], 20)
        for call in self.calls():
            self.assertIn(
                call,
                [
                    ["herdr", "--version"],
                    ["tmux", "-V"],
                    ["hc", "--version"],
                    ["herdr", "session", "list", "--json"],
                ],
            )

    def test_unavailable_explicit_filter(self):
        self.process(20)
        for tool in ("hc", "tmux", "herdr"):
            with self.subTest(tool=tool):
                self.assertEqual(self.check("--mux", tool, code=1), "")
                self.assertIn("not installed", self.errors)

    def test_shims_and_broken_links(self):
        self.process(20)
        (self.bin / "tmux").symlink_to(self.bin / "gone")
        (self.bin / "herdr").touch()
        shim = self.bin / "hc"
        shim.write_text("#!" + sys.executable + "\nraise SystemExit(127)\n")
        shim.chmod(0o700)
        self.assertEqual(self.rows()[0]["pid"], 20)
        self.check("--mux", "hc", code=1)
        self.assertIn("not installed", self.errors)

    def test_stopped_sessions_never_start(self):
        self.install("herdr", "tmux", "hc")
        self.cfg["sessions"]["orchid"] = None
        self.process(20)
        folder = Path(os.environ["XDG_STATE_HOME"]) / "herdr-core/orchid"
        folder.mkdir(parents=True)
        (folder / "core.lock").write_text(str(self.home / "absent"))
        self.assertIsNone(self.rows()[0]["mux"])
        self.assertFalse(
            any(
                "--session" in call or "list-panes" in call or "ls" in call for call in self.calls()
            )
        )
        self.assertFalse((self.home / "absent").exists())

    def test_failures_keep_other_results(self):
        self.process(20, rss=9000000)
        self.install("herdr", "hc", "tmux")
        self.mock(patch.object(mux, "TIMEOUT", 0.6))
        for tool in ("herdr", "hc", "tmux"):
            for mode in ("broken", "hang"):
                with self.subTest(tool=tool, mode=mode):
                    self.cfg[tool] = mode
                    self.assertIn("9.2 GB", self.check("--check", code=1))
                    self.assertIn(tool, self.errors)
                    if mode == "hang":
                        probe = self.home / "probe"
                        with self.assertRaises(ProcessLookupError):
                            os.kill(int(probe.read_text()), 0)
                        probe.unlink()
                    del self.cfg[tool]

    def test_available_tool_failing_after_version(self):
        self.install("herdr")
        self.cfg["herdr"] = "late-failure"
        self.check(code=1)
        self.assertIn("herdr inventory failed", self.errors)

    def test_malformed_inventory(self):
        self.install("herdr")
        self.cfg["herdr"] = "invalid"
        self.check(code=1)
        self.assertIn("herdr", self.errors)

    def test_no_agents(self):
        self.assertEqual(self.check(), "")
        self.assertEqual(self.check("--check"), "")
        self.assertEqual(self.rows(), [])

    def test_other_platform(self):
        with patch("agent_ps.sys.platform", "other"):
            self.check(code=1)
        self.assertEqual(len(self.errors.splitlines()), 1)
        self.assertIn("Linux", self.errors)
        self.assertFalse(self.calls())

    def core(self):
        self.install("hc")
        folder = Path(os.environ["XDG_STATE_HOME"]) / "herdr-core/poppy"
        folder.mkdir(parents=True)
        (folder / "core.json").write_text('{"id":"mock-core"}')
        path = self.home / "terminal.sock"
        server = socket.socket(socket.AF_UNIX)
        self.addCleanup(server.close)
        server.bind(str(path))
        (folder / "core.lock").write_text(str(path) + "\n")
        return folder, server

    def test_core_protocol_ignores_notifications(self):
        client, server = socket.socketpair()
        with client, server, client.makefile("rb") as stream, server.makefile("rb") as requests:
            client.settimeout(1)
            server.settimeout(1)
            server.sendall(
                b'{"id":1,"result":{"ok":true}}\n{"method":"changed"}\n'
                b'{"id":2,"result":{"terminals":[]}}\n'
            )
            self.assertEqual(mux._rpc(client, stream, "hello"), {"ok": True})
            self.assertEqual(mux._rpc(client, stream, "terminal.list"), {"terminals": []})
            self.assertEqual(
                [json.loads(requests.readline())["method"] for _ in range(2)],
                ["hello", "terminal.list"],
            )

    def test_core_uses_existing_connection_only(self):
        self.process(20)
        folder, server = self.core()
        server.listen()
        terminal = dict(
            address="t9",
            pid=20,
            name="daisy",
            labels={"workspace": "art"},
            state="live",
            status={"state": "done"},
        )
        before = {p.name: p.read_bytes() for p in folder.iterdir()}
        with patch.object(
            mux, "_rpc", side_effect=[{"core": {"id": "mock-core"}}, {"terminals": [terminal]}]
        ) as rpc:
            (row,) = self.rows("--mux", "hc")
        self.assertEqual([c.args[2] for c in rpc.call_args_list], ["hello", "terminal.list"])
        self.assertIs(rpc.call_args_list[0].args[0], rpc.call_args_list[1].args[0])
        self.assertEqual(self.calls(), [["hc", "--version"]])
        self.assertEqual(
            (row["place"], row["workspace"], row["session"], row["status"]),
            ("t9", "art", "poppy", "done"),
        )
        self.assertEqual(before, {p.name: p.read_bytes() for p in folder.iterdir()})

    def test_refused_core_is_stopped(self):
        self.core()
        self.assertEqual(self.check(), "")
        self.assertEqual(self.calls(), [["hc", "--version"]])

    def test_mismatched_core_never_queried_further(self):
        folder, server = self.core()
        server.listen()
        with patch.object(mux, "_rpc", return_value={"core": {"id": "other"}}) as rpc:
            self.check(code=1)
        rpc.assert_called_once()
        self.assertEqual(rpc.call_args.args[2], "hello")
        self.assertEqual(self.calls(), [["hc", "--version"]])

    def test_private_listener_and_hidden_root(self):
        self.install("tmux")
        self.tmux(80, 10, "iris")
        self.process(10, "bash")
        self.process(20, parent=10)
        folder = self.proc / "80"
        (folder / "net").mkdir()
        table = folder / "net/unix"
        (self.proc / "net/unix").rename(table)
        (self.proc / "net/unix").touch()
        old = self.home / "sock-80"
        alias = folder / "root" / "private" / "sock"
        alias.parent.mkdir(parents=True)
        old.rename(alias)
        table.write_text(table.read_text().replace(str(old), "/private/sock"))
        self.cfg["sockets"][str(alias)] = self.cfg["sockets"].pop(str(old))
        self.assertEqual(self.rows()[0]["place"], "%2")

    def test_configured_helper_is_not_an_agent(self):
        self.process(
            20, "codex", cmd="codex\0" + ("-c\0option=true\0" * 400) + "app-server\0--listen"
        )
        self.assertEqual(self.rows(), [])

    def test_wrapped_foreground_agent(self):
        self.install("herdr")
        self.process(10, "bash")
        self.process(21, parent=10, group=10)
        self.pane("orchid", 10)
        self.assertEqual(self.rows()[0]["name"], "cello")
        self.process(22, parent=10, group=10)
        self.assertEqual([row["name"] for row in self.rows()], [None, None])

    def test_slow_socket_keeps_the_next_server(self):
        self.install("tmux")
        self.mock(patch.object(mux, "TIMEOUT", 0.6))
        for server in (80, 90):
            self.tmux(server, server + 1, "orchid")
            self.process(server + 1)
        self.cfg["slow"] = str(self.home / "sock-80")
        rows = self.rows("--mux", "tmux", code=1)
        self.assertEqual([r["pid"] for r in rows], [91])
        with self.assertRaises(ProcessLookupError):
            os.kill(int((self.home / "probe").read_text()), 0)

    def test_slow_session_keeps_other_sessions(self):
        self.install("herdr")
        self.mock(patch.object(mux, "TIMEOUT", 0.6))
        for pid, session in enumerate(("orchid", "iris"), 20):
            self.pane(session, pid)
            self.process(pid)
        self.cfg["slow"] = "orchid"
        rows = self.rows("--mux", "herdr", code=1)
        self.assertEqual([r["session"] for r in rows], ["iris"])

    def test_silent_core_times_out(self):
        _, server = self.core()
        server.listen()
        self.mock(patch.object(mux, "TIMEOUT", 0.5))
        self.check(code=1)
        self.assertIn("hc", self.errors)
        self.assertEqual(self.calls(), [["hc", "--version"]])

    def test_interrupted_listing_reaps_client(self):
        self.install("herdr")
        (self.home / "scenario").write_text(json.dumps({"herdr": "hang"}))
        library = Path(__file__).resolve().parents[2]
        script = (
            "import sys; from pathlib import Path; "
            f"sys.path.insert(0,{str(library)!r}); "
            "import agent_ps; sys.platform='linux'; "
            f"agent_ps.processes.PROC=Path({str(self.proc)!r}); "
            "agent_ps.main([])"
        )
        probe = self.home / "probe"
        for sig in (signal.SIGHUP, signal.SIGTERM, signal.SIGINT):
            with (
                self.subTest(sig=sig),
                subprocess.Popen(
                    [sys.executable, "-IB", "-c", script],
                    stderr=subprocess.DEVNULL,
                    start_new_session=True,
                ) as child,
            ):
                try:
                    deadline = time.monotonic() + 8
                    while not probe.exists() or not probe.read_text():
                        if child.poll() is not None or time.monotonic() > deadline:
                            self.fail(f"client did not start, report exit {child.poll()}")
                        time.sleep(0.02)
                    pid = int(probe.read_text())
                    child.send_signal(sig)
                    self.assertNotEqual(child.wait(timeout=5), 0)
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
                finally:
                    if child.poll() is None:
                        child.kill()
                        child.wait()
                    probe.unlink(missing_ok=True)

    def test_alternate_data_directories(self):
        self.process(20, "claude")
        self.session()
        self.process(30, "codex")
        (self.home / ".claude").rename(self.home / "notes")
        store = self.home / "history"
        (self.proc / "30/fd/3").symlink_to(self.file(store / "sessions/rollout-a.jsonl", 50, 30))
        with patch.dict(
            os.environ, CLAUDE_CONFIG_DIR=str(self.home / "notes"), CODEX_HOME=str(store)
        ):
            self.assertEqual(len(self.rows()), 2)

    def test_two_named_sessions(self):
        self.install("herdr")
        for pid, name in ((20, "orchid"), (30, "tulip")):
            self.process(pid)
            self.pane(name, pid)
        rows = self.rows()
        self.assertEqual({r["session"] for r in rows}, {"orchid", "tulip"})
        self.assertEqual([r["pid"] for r in self.rows("--session", "orchid")], [20])
        self.assertEqual(rows[0]["name"], "cello")
        self.assertEqual(rows[0]["status"], "working")
        self.assertEqual(rows[0]["place"], "w1:p4")
        for exe, *args in self.calls():
            self.assertEqual(exe, "herdr")
            if args[0] == "--session":
                args = args[2:]
            self.assertIn(
                args,
                [
                    ["--version"],
                    ["session", "list", "--json"],
                    ["workspace", "list"],
                    ["pane", "list"],
                    ["agent", "list"],
                    ["pane", "process-info", "--pane", "w1:p4"],
                ],
            )

    def test_pane_disappears(self):
        self.process(20)
        self.install("herdr")
        self.pane("orchid", 20)
        self.cfg["vanish"] = True
        self.assertIsNone(self.rows()[0]["mux"])

    def test_nested_pid_namespace(self):
        self.install("tmux")
        self.tmux(80, 90, "violet")
        self.process(90, "bash", parent=80)
        self.process(91, parent=90)
        self.process(12)
        (self.proc / "80/status").write_text("NSpid:\t80\t9\n")
        (self.proc / "90/status").write_text("NSpid:\t90\t12\n")
        self.cfg["sockets"][str(self.home / "sock-80")] = "9 %2 12 violet"
        (row,) = self.rows("--mux", "tmux")
        self.assertEqual(row["pid"], 91)

    def test_wrong_server_pid_refused(self):
        self.install("tmux")
        self.tmux(80, 90, "violet")
        self.process(90)
        self.cfg["sockets"][str(self.home / "sock-80")] = "9 %2 90 violet"
        self.assertIsNone(self.rows(code=1)[0]["mux"])

    def test_two_sockets_and_nested_tmux(self):
        self.install("herdr", "tmux")
        self.pane("orchid", 10)
        self.process(10, "bash")
        for pid, session in ((20, "fern leaf"), (30, "ivy")):
            self.tmux(pid + 1, pid, session)
            self.process(pid, "bash", parent=10)
            self.process(pid + 2, parent=pid)
        rows = self.rows()
        self.assertEqual([r["mux"] for r in rows], ["tmux", "tmux"])
        self.assertEqual({r["session"] for r in rows}, {"fern leaf", "ivy"})
        self.assertEqual(len({r["socket"] for r in rows}), 2)
        self.assertEqual(self.rows("--mux", "herdr"), [])
        self.assertEqual(self.rows("--session", "ivy")[0]["place"], "%2")

    def test_two_agents_in_one_pane(self):
        self.install("herdr")
        self.process(10, "bash")
        self.pane("iris", 20)
        self.cfg["sessions"]["iris"]["info"]["w1:p4"]["shell_pid"] = 10
        self.process(20, parent=10)
        self.process(30, parent=10, rss=200)
        rows = self.rows()
        self.assertEqual([r["pid"] for r in rows], [30, 20])
        self.assertEqual([r["workspace"] for r in rows], ["garden", "garden"])
        self.assertEqual([r["status"] for r in rows], ["unknown", "working"])

    def test_tty_only(self):
        self.install("tmux")
        self.tmux(80, 10, "iris")
        self.process(10, "bash", tty=17)
        self.process(20, tty=17)
        self.assertEqual(self.rows()[0]["place"], "%2")

    def test_standalone_and_unrecognized(self):
        self.process(20)
        self.process(30, program="python")
        self.process(40, program="codex", cmd="codex\0app-server")
        self.process(50, program="claude", cmd="claude\0--version")
        (row,) = self.rows()
        self.assertEqual(row["pid"], 20)
        self.assertIsNone(row["mux"])
        self.assertIsNone(row["activity_seconds"])
        self.assertIn("standalone", self.check())
        self.assertEqual(self.check("--check"), "")

    def test_installed_integrations(self):
        if not GUARD:
            self.skipTest("AgentGuard is not installed on PATH")
        integrations = Path(GUARD).resolve().parents[1] / "share/agentguard/integrations"
        actual = {
            d.name for d in integrations.iterdir() if d.is_dir() and not d.name.startswith("_")
        }
        self.assertEqual(actual, {s.programs[0] for s in processes.AGENTS if s.reader})

    def transcript_fixture(self, kind, pid, size, age):
        """Tie one synthetic transcript to one process using the program's public format."""
        process = self.proc / str(pid)
        sid = f"sample-{pid}"
        if kind == "claude":
            return self.session(pid, size, age)
        if kind == "codex":
            path = self.home / f".codex/sessions/rollout-{pid}.jsonl"
        if kind == "pi":
            path = self.home / f".pi/agent/sessions/--garden--/2026-03-02T10-00-00-000Z_{sid}.jsonl"
        if kind == "muse":
            path = self.home / f"garden/plot-{pid}/notes.jsonl"
            (process / "fd/6").symlink_to(self.file(path.with_suffix(".lock"), 0, 0))
        if kind == "grok":
            folder = self.home / ".grok"
            folder.mkdir(exist_ok=True)
            registry = folder / "active_sessions.json"
            rows = json.loads(registry.read_text()) if registry.exists() else []
            rows.append(
                dict(pid=pid, session_id=sid, cwd="/garden", opened_at="1970-01-14T12:00:00Z")
            )
            registry.write_text(json.dumps(rows))
            return self.file(folder / f"sessions/%2Fgarden/{sid}/updates.jsonl", size, age)
        if kind == "opencode":
            path = self.home / ".local/share/opencode/opencode.db"
            path.parent.mkdir(parents=True, exist_ok=True)
            with (process / "cmdline").open("ab") as stream:
                stream.write(f"run\0--session\0ses_{pid}\0".encode())
            connection = sqlite3.connect(path)
            try:
                with connection:
                    for table in ("message", "part"):
                        connection.execute(
                            f"CREATE TABLE IF NOT EXISTS {table} "
                            "(session_id TEXT, data TEXT,time_updated INTEGER)"
                        )
                        connection.execute(
                            f"INSERT INTO {table} VALUES (?,zeroblob(?),?)",
                            (f"ses_{pid}", size // 2, (NOW - age) * 1000),
                        )
            finally:
                connection.close()
            (process / "fd/4").symlink_to(path)
            return path
        (process / "fd/4").symlink_to(path)
        return self.file(path, size, age)

    def test_every_agent_by_node_two_at_once(self):
        """Other sessions must not affect byte counts, modification times or status."""
        self.install("herdr")
        for i, kind in enumerate(("claude", "codex", "grok", "muse", "opencode", "pi")):
            for offset in (0, 1):
                pid = 100 + 2 * i + offset
                self.process(pid, "node", cmd=f"node\0/apps/{kind}.js")
                self.pane(f"set-{pid}", pid, kind=kind, status="done")
                self.transcript_fixture(kind, pid, 2000 if offset else 200, 15 if offset else 90000)
        rows = self.rows("--check", "--transcript-gb", "0.000001")
        self.assertEqual(len(rows), 12)
        for row in rows:
            with self.subTest(agent=row["agent"], pid=row["pid"]):
                big = row["pid"] % 2
                self.assertEqual(row["transcript_bytes"], 2000 if big else 200)
                self.assertEqual(row["activity_seconds"], 15 if big else 90000)
                self.assertEqual(row["reasons"], ["transcript"] if big else ["idle"])

    def test_unbound_sessions_remain_unknown(self):
        self.install("herdr")
        for pid, kind in enumerate(("claude", "codex", "grok", "muse", "opencode", "pi"), 40):
            self.process(pid, kind)
            self.pane(f"wild-{pid}", pid, kind=kind, status="idle")
        rows = self.rows(code=1)  # The expected Claude and Codex metadata is missing.
        self.assertEqual(len(rows), 6)
        for row in rows:
            self.assertIsNone(row["activity_seconds"])
            self.assertIsNone(row["transcript_bytes"])
            self.assertEqual(row["reasons"], [])

    def test_pi_exact_flags_only_in_one_shot_mode(self):
        process = self.process(20, "pi")
        path = self.transcript_fixture("pi", 20, 200, 15)
        (process / "fd/4").unlink()
        self.file(path.with_name("newer.jsonl"), 500, 0)
        for args, expected in (
            (["--print", "--session", str(path)], 200),
            (["--session-id", "sample-20", "-p"], 200),
            (["--print", "--session-id", "sample"], None),
            (["--session", str(path)], None),
            (["--print", "--no-session", "--session-id", "sample-20"], None),
            (["--print", "--", "--session-id", "sample-20"], None),
            (["--print", "--fork", str(path)], None),
        ):
            with self.subTest(args=args):
                (process / "cmdline").write_bytes(b"pi\0" + "\0".join(args).encode())
                self.assertEqual(self.rows()[0]["transcript_bytes"], expected)

    def test_paired_clients_in_different_process_groups(self):
        parent = self.process(20, "muse")
        self.process(21, "muse", parent=20)
        transcript = self.transcript_fixture("muse", 21, 750, 700)
        self.assertEqual(len(self.rows()), 2)
        (parent / "fd/9").symlink_to(self.file(transcript.with_suffix(".log"), 25, 10))
        rows = self.rows()
        self.assertEqual([(row["pid"], row["transcript_bytes"]) for row in rows], [(20, 750)])

    def test_pi_uses_only_the_agents_storage_override(self):
        client = self.process(20, "pi", cmd="pi\0-p\0--session-id\0sample-20")
        self.transcript_fixture("pi", 20, 100, 30)
        (client / "fd/4").unlink()
        elsewhere = self.home / "custom"
        (client / "environ").write_bytes(
            os.fsencode(f"PI_CODING_AGENT_SESSION_DIR={elsewhere}") + b"\0"
        )
        self.assertIsNone(self.rows()[0]["transcript_bytes"])
        self.file(elsewhere / "2026-03-02T10-00-00-000Z_sample-20.jsonl", 600, 10)
        self.assertEqual(self.rows()[0]["transcript_bytes"], 600)

    def test_grok_fractional_registration_and_encoded_cwd(self):
        self.process(20, "grok")
        file = self.transcript_fixture("grok", 20, 200, 15)
        registry = self.home / ".grok/active_sessions.json"
        (entry,) = json.loads(registry.read_text())
        entry.update(cwd="/tiny garden", opened_at="1970-01-14T12:00:00.123456789Z")
        registry.write_text(json.dumps([entry]))
        file.parent.parent.rename(file.parent.parent.with_name("%2Ftiny%20garden"))
        self.assertEqual(self.rows()[0]["transcript_bytes"], 200)

    def test_late_fork_does_not_select_old_database_session(self):
        client = self.process(20, "opencode")
        self.transcript_fixture("opencode", 20, 200, 15)
        with (client / "cmdline").open("ab") as stream:
            stream.write(b"--model\0tiny\0--fork\0")
        self.assertIsNone(self.rows()[0]["transcript_bytes"])

    def test_changing_database_is_unknown(self):
        self.process(20, "opencode")
        self.transcript_fixture("opencode", 20, 200, 15)
        with patch("agent_ps.sessions._stable", side_effect=[(1,), (2,)]):
            self.assertIsNone(self.rows()[0]["activity_seconds"])

    def test_launcher_cannot_keep_a_vanished_child_binding(self):
        self.process(20, "claude")
        child = self.process(21, "claude", parent=20, group=20)
        self.session(21)
        original = Path.read_bytes

        def exit_after_record(path):
            data = original(path)
            if path.name == "21.json":
                child.rename(self.home / "gone")
            return data

        with patch.object(Path, "read_bytes", exit_after_record):
            self.assertIsNone(self.rows(code=1)[0]["activity_seconds"])

    def test_database_with_two_matching_layouts_is_ambiguous(self):
        self.process(20, "opencode")
        db = self.transcript_fixture("opencode", 20, 200, 15)
        connection = sqlite3.connect(db)
        try:
            with connection:
                for table in ("message", "part"):
                    connection.execute(f"CREATE TABLE session_{table} AS SELECT * FROM {table}")
        finally:
            connection.close()
        self.assertIsNone(self.rows()[0]["activity_seconds"])

    def test_jsonl_without_a_matching_lock_is_unknown(self):
        pid = self.process(20, "muse")
        self.transcript_fixture("muse", 20, 200, 100)
        (pid / "fd/6").unlink()
        self.assertIsNone(self.rows()[0]["transcript_bytes"])

    def test_child_fork_cannot_inherit_wrapper_selector(self):
        parent = self.process(20, "bash", cmd="bash\0/bin/pi\0-p\0--session-id\0sample-20")
        self.process(21, "pi", parent=20, group=20, cmd="pi\0-p\0--fork\0sample-20")
        self.transcript_fixture("pi", 20, 400, 100)
        (parent / "fd/4").unlink()
        self.assertIsNone(self.rows()[0]["transcript_bytes"])

    def test_wrapper_only_storage_flag_is_not_proof(self):
        folder = self.home / "copy"
        self.file(folder / "2026-03-02T10-00-00-000Z_copy.jsonl", 400, 100)
        self.process(
            20, "bash", cmd=f"bash\0/tools/pi\0-p\0--session-id\0copy\0--session-dir\0{folder}"
        )
        self.process(21, "pi", parent=20, group=20)
        self.assertIsNone(self.rows()[0]["activity_seconds"])

    def test_wrapper_and_child_disagree_on_session_storage(self):
        self.process(20, "bash", cmd="bash\0/tools/pi\0-p\0--session-id\0sample-20")
        child = self.process(21, "pi", parent=20, group=20, cmd="pi\0-p\0--session-id\0sample-20")
        self.transcript_fixture("pi", 20, 100, 30)
        (self.proc / "20/fd/4").unlink()
        (child / "environ").write_bytes(b"PI_CODING_AGENT_SESSION_DIR=/other\0")
        self.assertIsNone(self.rows()[0]["activity_seconds"])

    def test_unrelated_open_files_are_never_statted(self):
        proc = self.process(20, "codex")
        self.transcript_fixture("codex", 20, 200, 30)
        fd = proc / "fd/6"
        fd.symlink_to(self.home / "unrelated.jsonl")
        original = os.stat

        def guarded(path, *args, **kwargs):
            if path == str(fd):
                self.fail("unrelated file reached")
            return original(path, *args, **kwargs)

        with patch.object(os, "stat", guarded):
            self.assertEqual(self.rows()[0]["transcript_bytes"], 200)

    def test_wrapper_with_nonexec_child_counts_once(self):
        self.process(20, "bash", cmd="bash\0/tools/pi")
        self.process(21, "pi", parent=20, group=20)
        self.transcript_fixture("pi", 21, 320, 15)
        rows = self.rows()
        self.assertEqual(len(rows), 1)
        self.assertEqual(rows[0]["transcript_bytes"], 320)

    def test_pi_ambiguous_id_or_prefix(self):
        client = self.process(20, "pi", cmd="pi\0-p\0--session-id\0sample-20")
        log = self.transcript_fixture("pi", 20, 100, 30)
        (client / "fd/4").unlink()
        self.file(log.parent.with_name("second") / log.name, 400, 0)
        self.assertIsNone(self.rows()[0]["transcript_bytes"])

    def test_ambiguous_or_future_grok_registration(self):
        self.process(20, "grok")
        self.transcript_fixture("grok", 20, 200, 15)
        registry = self.home / ".grok/active_sessions.json"
        (entry,) = json.loads(registry.read_text())
        registry.write_text(json.dumps([entry, dict(entry, session_id="other")]))
        self.assertIsNone(self.rows()[0]["transcript_bytes"])
        registry.write_text(json.dumps([dict(entry, opened_at="2099-01-14T12:00:00Z")]))
        self.assertIsNone(self.rows()[0]["transcript_bytes"])

    def test_muse_two_open_files_are_ambiguous(self):
        process = self.process(20, "muse")
        self.transcript_fixture("muse", 20, 200, 15)
        self.process(21, "muse")
        other = self.transcript_fixture("muse", 21, 600, 10)
        (process / "fd/5").symlink_to(other)
        (process / "fd/7").symlink_to(other.with_suffix(".lock"))
        sizes = {r["pid"]: r["transcript_bytes"] for r in self.rows()}
        self.assertEqual(sizes, {20: None, 21: 600})

    def test_grok_registry_rejects_reused_pid(self):
        self.process(20, "grok")
        self.transcript_fixture("grok", 20, 200, 15)
        (self.proc / "stat").write_text("btime 1500000\n")
        self.assertIsNone(self.rows()[0]["activity_seconds"])

    def test_opencode_uses_only_matching_rows_without_writing(self):
        process = self.process(20, "opencode")
        db = self.transcript_fixture("opencode", 20, 200, 15)
        before = db.stat()
        self.assertEqual(self.rows()[0]["transcript_bytes"], 200)
        self.assertEqual(list(db.parent.iterdir()), [db])
        self.assertEqual(before.st_mtime_ns, db.stat().st_mtime_ns)
        (process / "cmdline").write_bytes(b"opencode\0--session\0ses_20")
        self.assertIsNone(self.rows()[0]["transcript_bytes"])
        (process / "cmdline").write_bytes(b"opencode\0run\0-s\0ses_20")
        for table in ("message", "part"):
            with sqlite3.connect(db) as connection:
                connection.execute(f"ALTER TABLE {table} RENAME TO session_{table}")
            connection.close()
        self.assertEqual(self.rows()[0]["transcript_bytes"], 200)
        db.with_name("opencode.db-wal").write_bytes(b"pending")
        self.assertIsNone(self.rows()[0]["activity_seconds"])

    def test_wrapper_and_renamed_processes(self):
        self.process(21, "bun", cmd="bun\0run\0/app/pi.ts")
        self.process(22, "bash", cmd="/bin/bash\0/app/grok")
        self.process(23, "helper", cmd="renamed")
        (self.proc / "23/exe").unlink()
        (self.proc / "23/exe").symlink_to("/opt/tools/opencode")
        self.process(24, "node", cmd="node\0/app/node_modules/pi-coding-agent/dist/cli.js")
        self.process(25, "node", cmd="node\0/app/tool.js\0pi")
        self.assertEqual([r["agent"] for r in self.rows()], ["Pi", "Grok", "OpenCode", "Pi"])

    def test_no_session_inference_from_child_tool(self):
        self.process(20, "pi")
        child = self.process(21, "cat", parent=20)
        other = self.file(self.home / ".pi/agent/sessions/demo/other.jsonl", 500, 600)
        (child / "fd/4").symlink_to(other)
        self.assertIsNone(self.rows()[0]["transcript_bytes"])

    def test_muse_reports_memory_without_guessing_activity(self):
        self.process(20, "muse", rss=9000000)
        (row,) = self.rows("--check")
        self.assertEqual(row["agent"], "Muse")
        self.assertEqual(row["reasons"], ["memory"])
        self.assertIsNone(row["activity_seconds"])

    def test_tree_memory_and_custom_limit(self):
        self.process(20, rss=7812498)
        self.process(21, "bash", 20, rss=1)
        leaf = self.process(22, "worker", 21, rss=0)
        self.assertEqual(self.check("--check"), "")
        (leaf / "status").write_text("VmRSS: 0 kB\nVmSwap: 1 kB\n")
        self.assertEqual(self.check("--check"), "")
        (leaf / "status").write_text("VmRSS: 0 kB\nVmSwap: 2 kB\n")
        self.assertIn("8.0 GB memory", self.check("--check"))
        self.assertEqual(self.check("--check", "--memory-gb", "9"), "")
        self.assertEqual(self.rows("--check")[0]["memory_bytes"], 8000001024)

    def test_claude_and_idle_limits(self):
        self.process(20, "claude")
        for size in (999999999, 1000000000, 1000000001):
            self.session(size=size)
            self.assertEqual(bool(self.check("--check")), size > 1000000000)
        self.assertEqual(self.check("--check", "--transcript-gb", "2"), "")
        for age in (86399, 86400, 86401):
            self.session(age=age, status="done")
            self.assertEqual(bool(self.check("--check")), age > 86400)
        self.assertEqual(self.check("--check", "--idle-hours", "25"), "")
        self.session(age=200000, status="working")
        self.assertEqual(self.check("--check"), "")

    def test_herdr_name_and_status_win(self):
        self.install("herdr")
        self.process(20, "claude", rss=9000000)
        self.session(size=1400000000, age=180000)
        self.pane("iris", 20, kind="claude")
        self.assertEqual(
            self.check("--check"),
            "garden: w1:p4 cello, Claude, working: 9.2 GB memory, 1.4 GB transcript\n",
        )
        self.cfg["sessions"]["iris"]["agents"][0]["name"] = None
        self.assertIn("w1:p4 violet,", self.check("--check"))

    def test_optional_bounded_name(self):
        self.process(20, "claude")
        self.session(name="x" * 70)
        self.assertEqual(self.rows()[0]["name"], "x" * 60)
        self.session(name=42, age=86401)
        self.assertIn("20, Claude,", self.check("--check"))

    def test_subagent_activity_and_no_content_reads(self):
        self.process(20, "claude")
        source = self.session(age=200000)
        self.file(source.with_suffix("") / "subagents/item.jsonl", 15, 50)
        original = Path.open

        def guarded(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                self.fail("opened transcript")
            return original(path, *args, **kwargs)

        with patch.object(Path, "open", guarded):
            self.assertEqual(self.check("--check"), "")
            self.assertEqual(self.rows()[0]["activity_seconds"], 50)

    def test_reused_session_pid(self):
        self.process(20, "claude", rss=10000000)
        self.session(start=56)
        line = self.check("--check", code=1)
        self.assertIn("10.2 GB", line)
        self.assertNotIn("violet", line)
        self.assertTrue(self.errors)

    def test_missing_and_broken_session(self):
        self.process(20, "claude")
        self.check(code=1)
        self.assertTrue(self.errors)
        self.session()
        (self.home / ".claude/sessions/20.json").write_text("bad")
        self.check(code=1)
        self.assertTrue(self.errors)

    def test_launcher_counts_once(self):
        self.process(20, "claude", rss=1000000)
        self.process(21, "native", parent=20, group=20, rss=2000000, cmd="claude")
        self.session(21, start=55)
        rows = self.rows()
        self.assertEqual(len(rows), 1)
        row = rows[0]
        self.assertEqual(row["memory_bytes"], 3072000000)
        self.assertEqual(row["name"], "violet")

    def test_codex_largest_and_latest(self):
        leader = self.process(20, "codex")
        child = self.process(21, "bash", 20)
        sessions = self.home / ".codex/sessions"
        (leader / "fd/1").symlink_to(self.file(sessions / "rollout-a.jsonl", 2100000000, 90000))
        (child / "fd/2").symlink_to(self.file(sessions / "rollout-b.jsonl", 500, 120))
        (child / "fd/3").symlink_to(self.file(self.home / "rollout-other.jsonl", 3100000000, 0))
        (row,) = self.rows()
        self.assertEqual(row["transcript_bytes"], 2100000000)
        self.assertEqual(row["activity_seconds"], 120)

    def test_missing_rollout(self):
        self.process(20, "codex")
        self.assertIn("0.0 GB", self.check(code=1))
        self.assertIn("Codex session or transcript unavailable", self.errors)

    def test_child_exits_during_measurement(self):
        self.process(20)
        child = self.process(21, "shell", 20, rss=9999999)
        original = Path.read_bytes

        def vanish(path):
            if path == child / "status":
                child.rename(self.home / "gone")
            return original(path)

        with patch.object(Path, "read_bytes", vanish):
            self.assertEqual(self.rows()[0]["memory_bytes"], 20 * 1024)

    def test_one_process_index(self):
        self.process(20)
        self.process(30)
        original = Path.iterdir
        count = []

        def track(path):
            if path == self.proc:
                count.append(path)
            return original(path)

        with patch.object(Path, "iterdir", track):
            self.assertEqual(len(self.rows()), 2)
        self.assertEqual(count, [self.proc])


class FakeMac:
    """Supply independent byte fixtures for the public 64-bit kernel interfaces."""

    def __init__(self, home):
        self.home = home
        self.rows = {11: ("codex", 1), 12: ("sh", 11)}
        self.handles = {}
        self.starts = {}
        self.seconds = {}
        self.groups = {}
        self.denied = set()
        self.short = False
        self.tty = 0xFFFFFFFF
        self.state = 2

    def proc_listpids(self, kind, uid, buffer, size):
        assert (kind, uid) == (4, os.getuid())
        if buffer is None:
            return len(self.rows) * 4
        data = struct.pack(f"={len(self.rows)}i", *self.rows)
        ctypes.memmove(buffer, data, min(size, len(data)))
        return min(size, len(data))

    def proc_pidinfo(self, pid, flavor, arg, buffer, size):
        if pid in self.denied:
            ctypes.set_errno(errno.EPERM)
            return 0
        if pid not in self.rows:
            ctypes.set_errno(errno.ESRCH)
            return 0
        if flavor == 1:
            files = self.handles.get(pid, [])
            if buffer is None:
                return 8 * len(files)
            for fd, kind, path in files:
                struct.pack_into("=iI", buffer, 8 * files.index((fd, kind, path)), fd, kind)
            return 8 * len(files)
        assert flavor == 3 and size >= 136
        if self.short:
            return 64
        command, parent = self.rows[pid]
        struct.pack_into("=I", buffer, 4, self.state)
        struct.pack_into("=III", buffer, 12, pid, parent, os.getuid())
        struct.pack_into("=16s", buffer, 48, command.encode())
        struct.pack_into("=I", buffer, 100, self.groups.get(pid, pid))
        struct.pack_into("=I", buffer, 108, self.tty)
        seconds = self.seconds.get(pid, 1000000)
        struct.pack_into("=QQ", buffer, 120, seconds, self.starts.get(pid, 456789))
        return 136

    def proc_pidpath(self, pid, buffer, size):
        executable = os.fsencode("/bin/" + self.rows[pid][0])
        ctypes.memmove(buffer, executable, len(executable))
        return len(executable)

    def arguments(self, pid):
        command = self.rows[pid][0].encode()
        return struct.pack("=i", 2) + b"/bin/tool\0\0\0" + command + b"\0-vv\0GROK_HOME=/orchard\0"

    def proc_pid_rusage(self, pid, version, buffer):
        assert version == 2
        struct.pack_into("=QQ", buffer, 64, 128, 5000000000 if pid == 11 else 4000000000)
        return 0

    def proc_pidfdinfo(self, pid, fd, flavor, buffer, size):
        _, kind, path = next(r for r in self.handles[pid] if r[0] == fd)
        raw = os.fsencode(path)
        if kind == 1:
            assert flavor == 2 and size >= 1200
            info = path.stat()
            struct.pack_into("=IH", buffer, 24, info.st_dev & 0xFFFFFFFF, info.st_mode)
            struct.pack_into("=Q", buffer, 32, info.st_ino)
            struct.pack_into("=1024s", buffer, 176, raw)
            return 1200
        assert flavor == 3
        struct.pack_into("=i", buffer, 184, socket.AF_UNIX)
        struct.pack_into("=H", buffer, 188, 2)
        struct.pack_into("=i", buffer, 256, 3)
        struct.pack_into("=BB104s", buffer, 280, len(raw) + 2, socket.AF_UNIX, raw)
        return 792


class DarwinTest(unittest.TestCase):
    def setUp(self):
        fixture = tempfile.TemporaryDirectory(dir=short_temporary_parent())
        self.addCleanup(fixture.cleanup)
        self.home = Path(fixture.name).resolve()
        self.lib = FakeMac(self.home)
        # Cleanups run in reverse, so this one sees the original TZ again.
        self.addCleanup(time.tzset)
        for mock in (
            patch.dict(
                os.environ,
                {"HOME": str(self.home), "PATH": str(self.home), "XDG_STATE_HOME": str(self.home)},
                clear=True,
            ),
            patch("agent_ps.sys.platform", "darwin"),
            patch.object(processes, "_libproc", return_value=self.lib),
            patch.object(processes, "_procargs", side_effect=self.lib.arguments),
            patch.object(processes, "PROC", self.home / "absent"),
        ):
            self.addCleanup(mock.stop)
            mock.start()

    def check(self, *args, code=0):
        out, err = io.StringIO(), io.StringIO()
        with redirect_stdout(out), redirect_stderr(err):
            self.assertEqual(main(list(args)), code)
        self.assertFalse(err.getvalue())
        return out.getvalue()

    def rollout(self):
        path = self.home / ".codex/sessions/rollout-lime.jsonl"
        path.parent.mkdir(parents=True)
        path.write_bytes(b"data")
        self.lib.handles[12] = [(75, 1, path)]
        return path

    def test_footprint_and_open_file_on_child(self):
        self.rollout()
        (row,) = json.loads(self.check("--json"))["agents"]
        self.assertEqual(row["memory_bytes"], 9000000000)
        self.assertEqual(row["transcript_bytes"], 4)
        self.assertIn("Footprint", self.check())
        self.assertIn("9.0 GB footprint", self.check("--check"))
        self.assertEqual(self.check("--check", "--memory-gb", "9"), "")

    # The start of every fake process, 1000000.456789 seconds after the epoch.
    START = "Mon Jan 12 13:46:40 1970"

    def claude(self, start=START, pid=11, **extra):
        """Record a session with a four-byte transcript for a running Claude."""
        if 11 not in self.lib.rows or self.lib.rows[11][0] != "claude":
            self.lib.rows = {11: ("claude", 1)}
        data = {"pid": pid, "procStart": start, "sessionId": "maple", "name": "violet", **extra}
        folder = self.home / ".claude/sessions"
        folder.mkdir(parents=True, exist_ok=True)
        (folder / f"{pid}.json").write_text(json.dumps(data))
        transcript = self.home / ".claude/projects/demo/maple.jsonl"
        transcript.parent.mkdir(parents=True, exist_ok=True)
        transcript.write_bytes(b"data")

    def size(self):
        """The report must succeed quietly whether or not the session is known."""
        (row,) = json.loads(self.check("--json"))["agents"]
        known = row["transcript_bytes"] is not None
        self.assertEqual(row["activity_seconds"] is not None, known)
        self.assertEqual(row["name"], "violet" if known else None)
        return row["transcript_bytes"]

    def zone(self, name):
        """Change the zone of this process, not only its environment."""
        mock = patch.dict(os.environ, {"TZ": name})
        self.addCleanup(mock.stop)
        mock.start()
        time.tzset()

    def test_claude_start_matches(self):
        self.claude()
        self.assertEqual(self.size(), 4)

    def test_claude_one_second_off(self):
        for start in ("Mon Jan 12 13:46:39 1970", "Mon Jan 12 13:46:41 1970"):
            with self.subTest(start=start):
                self.claude(start)
                self.assertIsNone(self.size())

    def test_claude_fraction_never_rounds_up(self):
        self.lib.starts[11] = 999999
        self.claude()
        self.assertEqual(self.size(), 4)

    def test_claude_local_time_is_not_utc(self):
        self.zone("XYZ+6")
        self.claude(time.asctime(time.localtime(1000000)))
        self.assertIsNone(self.size())

    def test_claude_ignores_zone(self):
        self.zone("XYZ-9")
        self.claude()
        self.assertEqual(self.size(), 4)

    def test_claude_ignores_locale(self):
        before = locale.setlocale(locale.LC_ALL)
        self.addCleanup(locale.setlocale, locale.LC_ALL, before)
        self.claude()
        for name in ("de_DE.UTF-8", "fr_FR.UTF-8", "es_ES.UTF-8", "ja_JP.UTF-8"):
            try:
                locale.setlocale(locale.LC_ALL, name)
            except locale.Error:
                continue
            if time.strftime("%a %b", time.gmtime(1000000)) != "Mon Jan":
                break
        else:
            self.skipTest("no locale with other day and month names")
        with patch.dict(os.environ, {"LC_ALL": name, "LC_TIME": name}):
            self.assertEqual(self.size(), 4)

    def test_claude_single_digit_day(self):
        self.lib.seconds[11] = 97445
        for start in ("Fri Jan  2 03:04:05 1970", "Fri Jan 2 03:04:05 1970"):
            with self.subTest(start=start):
                self.claude(start)
                self.assertEqual(self.size(), 4)
        self.claude("Fri Jan 02 03:04:05 1970")
        self.assertIsNone(self.size())

    def test_claude_unknown_start_forms(self):
        for start in (
            1000000,
            1000000456789,
            "1000000456789",
            "",
            None,
            True,
            [self.START],
            "soon",
            self.START + " UTC",
            "Tue Jan 12 13:46:40 1970",
            "Mon Jan 32 13:46:40 1970",
            "1970-01-12T13:46:40Z",
        ):
            with self.subTest(start=start):
                self.claude(start)
                self.assertIsNone(self.size())

    def test_claude_start_missing(self):
        self.claude()
        record = self.home / ".claude/sessions/11.json"
        data = json.loads(record.read_text())
        del data["procStart"]
        record.write_text(json.dumps(data))
        self.assertIsNone(self.size())

    def test_claude_reused_pid(self):
        """A record left by an earlier owner of the PID has an earlier start."""
        self.claude()
        self.assertEqual(self.size(), 4)
        self.lib.seconds[11] = 1003600
        self.assertIsNone(self.size())

    def test_claude_replaced_within_the_second(self):
        """The record still matches in seconds. Only the later check can tell."""
        self.claude()
        read = Path.read_bytes

        def replace_owner(path):
            data = read(path)
            if path.name == "11.json":
                self.lib.starts[11] = 456790
            return data

        with patch.object(Path, "read_bytes", replace_owner):
            self.assertEqual(json.loads(self.check("--json"))["agents"], [])

    def test_claude_child_replaced_within_the_second(self):
        """The launcher lives on, so its row stays, but without the session."""
        self.launcher()
        self.claude(pid=12)
        read = Path.read_bytes

        def replace_child(path):
            data = read(path)
            if path.name == "12.json":
                self.lib.starts[12] = 456790
            return data

        with patch.object(Path, "read_bytes", replace_child):
            self.incomplete()

    def test_claude_record_of_another_pid(self):
        self.claude()
        record = self.home / ".claude/sessions/11.json"
        record.write_text(json.dumps({**json.loads(record.read_text()), "pid": 12}))
        self.incomplete()

    def test_claude_without_record(self):
        """A missing record is reported on every platform."""
        self.lib.rows = {11: ("claude", 1)}
        self.incomplete()

    def incomplete(self):
        result = json.loads(self.check("--json", code=1))
        self.assertIsNone(result["agents"][0]["transcript_bytes"])
        self.assertEqual(result["errors"], ["Claude session or transcript unavailable for PID 11"])

    def launcher(self):
        """A launcher started ten seconds before the child in its group."""
        self.lib.rows = {11: ("claude", 1), 12: ("claude", 11)}
        self.lib.groups[12] = 11
        self.lib.seconds[11] = 999990

    def test_claude_launcher_with_child(self):
        self.launcher()
        self.claude(pid=12)
        self.assertEqual(self.size(), 4)
        self.claude("Mon Jan 12 13:46:30 1970", pid=12)  # The launcher's own start.
        self.assertIsNone(self.size())

    def test_framework_python_launcher(self):
        self.lib.rows = {11: ("Python", 1)}
        raw = struct.pack("=i", 2) + b"/bin/Python\0\0/bin/Python\0/tmp/pi.py\0"
        with patch.object(processes, "_procargs", return_value=raw):
            self.assertEqual(processes.Darwin().process(11).agent, "Pi")

    def test_no_terminal_and_microseconds(self):
        probe = processes.Darwin()
        proc = probe.process(11)
        self.assertEqual((proc.parent, proc.group, proc.tty, proc.start), (1, 11, 0, 1000000456789))
        self.lib.starts[11] = 456790
        self.assertFalse(probe.current(proc))

    def test_foreign_and_exited_processes(self):
        self.lib.denied.add(11)
        self.assertEqual(self.check(), "")
        self.assertIsNone(processes.Darwin().process(999))

    def test_pid_list_growth_and_alignment(self):
        calls = []

        def growing(buf, size):
            calls.append(size)
            if not size:
                return 4
            if len(calls) == 2:
                return size
            struct.pack_into("=ii", buf, 0, 11, 12)
            return 8

        self.assertEqual(processes._records(growing, 4), struct.pack("=ii", 11, 12))
        self.assertGreater(calls[2], calls[1])
        with self.assertRaises(OSError):
            processes._records(lambda buf, size: 3, 4)

    def test_open_files_beyond_first_forty_and_short_vnode(self):
        self.rollout()
        self.lib.proc_pidfdinfo = lambda *args: 120
        with self.assertRaises(ValueError):
            processes.Darwin().files(12)

    def test_missing_child_memory_does_not_lose_rollout(self):
        self.rollout()
        self.lib.proc_pid_rusage = lambda *args: -1
        result = json.loads(self.check("--json", code=1))
        self.assertIsNone(result["agents"][0]["memory_bytes"])
        self.assertEqual(result["agents"][0]["transcript_bytes"], 4)
        self.assertTrue(result["errors"])

    def test_unknown_claude_start_keeps_native_name_and_status(self):
        self.claude("later")
        pane = mux.Pane("herdr", "lilac", "meadow", "w2:p5", 11, 11, "evening", "idle")
        with patch.object(mux, "discover", return_value=[pane]):
            self.assertEqual(self.check("--check"), "")
            (data,) = json.loads(self.check("--json"))["agents"]
            self.assertEqual((data["name"], data["status"]), ("evening", "idle"))
            self.assertEqual(data["reasons"], [])

    def test_stopped_core_does_not_start_on_mac(self):
        directory = self.home / "herdr-core" / "spruce"
        directory.mkdir(parents=True)
        endpoint = self.home / "absent.sock"
        (directory / "core.lock").write_text(str(endpoint))
        with patch.object(mux, "_run", side_effect=AssertionError):
            panes = []
            index = processes.Inventory()
            mux._hc(index, panes)
        self.assertFalse(panes or index.errors or endpoint.exists())

    def test_short_read_fails(self):
        self.lib.short = True
        self.assertTrue(json.loads(self.check("--json", code=1))["errors"])

    def test_zombie_is_gone(self):
        self.lib.state = 5
        self.assertEqual(self.check(), "")

    def test_args_exclude_environment(self):
        argv, env = processes._arguments(self.lib.arguments(11), ("GROK_HOME",))
        self.assertEqual(argv, ["codex", "-vv"])
        self.assertEqual(env, {"GROK_HOME": "/orchard"})
        with self.assertRaises(ValueError):
            processes._arguments(b"bad", ())

    def test_tmux_custom_listener(self):
        self.lib.rows[30] = ("tmux", 1)
        self.lib.rows[31] = ("tmux", 1)
        path = self.home / "custom.sock"
        with socket.socket(socket.AF_UNIX) as handle:
            handle.bind(str(path))
            self.lib.handles[30] = [(7, 2, path)]
            index = processes.Inventory()
            index.scan()
            with patch.object(mux, "_run", return_value="30 %9 11 citrus\n") as query:
                panes = []
                mux._tmux("tmux", index, panes)
                self.assertEqual([p.place for p in panes], ["%9"])
                query.assert_called_once()
                self.assertIn(str(path), query.call_args.args)

    def test_peer_credentials(self):
        uid = os.getuid()
        client = unittest.mock.Mock()
        client.getsockopt.return_value = struct.pack("=II", 0, uid)
        mux._verify_peer(client)
        client.getsockopt.assert_called_once_with(0, 1, 128)
        for raw in (b"short", struct.pack("=II", 1, uid), struct.pack("=II", 0, uid + 1)):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                client.getsockopt.return_value = raw
                mux._verify_peer(client)

    def test_process_arguments_unavailable(self):
        with patch.object(processes, "_procargs", side_effect=OSError(errno.EINVAL, "invalid")):
            self.lib.rows = {11: ("shell", 1)}
            self.assertEqual(self.check(), "")
            self.lib.rows = {11: ("aider", 1)}
            data = json.loads(self.check("--json", code=1))
            self.assertEqual(data["agents"][0]["memory_bytes"], 5000000000)
            self.assertEqual(data["errors"], ["arguments unavailable for PID 11"])

    def test_storage_settings_and_boot_time(self):
        self.lib.rows = {11: ("grok", 1)}
        probe = processes.Darwin()
        self.assertEqual(probe.storage(11, ("GROK_HOME",)), {"GROK_HOME": "/orchard"})
        self.assertAlmostEqual(probe.boot + probe.process(11).start / probe.ticks, 1000000.456789)

    def test_file_replaced_before_stat(self):
        path = self.rollout()
        get = processes.Darwin().files(12)[path]
        path.rename(path.with_name("other"))
        path.touch()
        self.assertIsNone(get())


@unittest.skipUnless(sys.platform == "darwin", "requires native macOS libproc")
class NativeMacTest(unittest.TestCase):
    def test_owned_process_and_listener(self):
        """Cross-check a real child without inspecting existing terminals or agents."""
        with tempfile.TemporaryDirectory(dir=short_temporary_parent()) as scratch:
            home = Path(scratch).resolve()
            path = home / "notes.jsonl"
            path.write_bytes(b"test")
            endpoint = home / "test.sock"
            program = home / "pi.py"
            program.write_text(
                "import socket,sys\n"
                "data=bytearray(8*1024*1024)\n"
                "sock=socket.socket(socket.AF_UNIX)\n"
                "sock.bind(sys.argv[1])\n"
                "sock.listen()\n"
                "with open(sys.argv[2],'rb') as handle:\n"
                "    print('ready',flush=True)\n"
                "    sys.stdin.buffer.read()\n"
            )
            before = time.time()
            with subprocess.Popen(
                [sys.executable, str(program), str(endpoint), str(path)],
                env={"HOME": str(home), "PATH": str(home), "PYTHONDONTWRITEBYTECODE": "1"},
                cwd=home,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
            ) as child:
                try:
                    self.assertTrue(
                        select.select([child.stdout], [], [], 10)[0],
                        f"child startup timed out, exit={child.poll()}",
                    )
                    self.assertEqual(child.stdout.readline(), b"ready\n")
                    pid = child.pid
                    index = processes.Inventory()
                    probe = index.probe
                    self.assertIn(pid, probe.pids())
                    proc = probe.process(pid)
                    with self.subTest(probe="identity"):
                        self.assertEqual((proc.pid, proc.parent), (pid, os.getpid()))
                        self.assertEqual(proc.group, os.getpgid(pid))
                        self.assertTrue(before - 1 <= proc.start / 1e6 <= time.time() + 1)
                    with self.subTest(probe="arguments"):
                        args, _ = processes._arguments(processes._procargs(pid), ())
                        self.assertEqual(proc.agent, "Pi", [Path(a).name for a in args[:2]])
                    with self.subTest(probe="file"):
                        self.assertEqual(probe.files(pid)[path]().st_size, 4)
                    with self.subTest(probe="listener"):
                        index.by_pid[pid] = replace(proc, server=True)
                        self.assertEqual(mux._sockets(index), {endpoint: pid})
                    index.by_pid[pid] = proc
                    with self.subTest(probe="peer"), socket.socket(socket.AF_UNIX) as client:
                        client.settimeout(2)
                        client.connect(str(endpoint))
                        mux._verify_peer(client)
                    # Independent rusage_info_v2 read. The field follows
                    # the UUID and seven 64-bit counters.
                    raw = (ctypes.c_uint64 * 20)()
                    self.assertEqual(probe.lib.proc_pid_rusage(pid, 2, raw), 0)
                    self.assertGreater(raw[9], 0)
                    self.assertAlmostEqual(
                        processes.measure(proc, index, home).memory, raw[9], delta=2 * 1024 * 1024
                    )
                finally:
                    child.stdin.close()
                    try:
                        child.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()
            self.assertEqual(child.returncode, 0)
            self.assertFalse(probe.current(proc))

    def test_claude_start_agrees_with_ps(self):
        """A record in the system's own UTC start text binds a real process."""
        with tempfile.TemporaryDirectory(dir=short_temporary_parent()) as scratch:
            home = Path(scratch).resolve()
            program = home / "claude.py"
            program.write_text("import sys\nprint('ready', flush=True)\nsys.stdin.buffer.read()\n")
            with subprocess.Popen(
                [sys.executable, str(program)],
                env={"HOME": str(home), "PATH": str(home), "PYTHONDONTWRITEBYTECODE": "1"},
                cwd=home,
                stdin=subprocess.PIPE,
                stdout=subprocess.PIPE,
            ) as child:
                try:
                    self.assertTrue(
                        select.select([child.stdout], [], [], 10)[0],
                        f"child startup timed out, exit={child.poll()}",
                    )
                    start = subprocess.run(
                        ["/bin/ps", "-o", "lstart=", "-p", str(child.pid)],
                        env={"TZ": "UTC", "LC_ALL": "C"},
                        capture_output=True,
                        text=True,
                        check=True,
                        timeout=10,
                    ).stdout.strip()
                    record = home / f".claude/sessions/{child.pid}.json"
                    record.parent.mkdir(parents=True)
                    data = {"pid": child.pid, "procStart": start, "sessionId": "maple"}
                    record.write_text(json.dumps(data))
                    transcript = home / ".claude/projects/demo/maple.jsonl"
                    transcript.parent.mkdir(parents=True)
                    transcript.write_bytes(b"data")
                    index = processes.Inventory()
                    index.by_pid[child.pid] = proc = index.probe.process(child.pid)
                    self.assertEqual(proc.agent, "Claude")
                    with patch.dict(os.environ):
                        os.environ.pop("CLAUDE_CONFIG_DIR", None)
                        size = processes.measure(proc, index, home).size
                    self.assertEqual(size, 4, (start, proc.start, index.errors))
                finally:
                    child.stdin.close()
                    try:
                        child.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        child.kill()
                        child.wait()


if __name__ == "__main__":
    unittest.main()
