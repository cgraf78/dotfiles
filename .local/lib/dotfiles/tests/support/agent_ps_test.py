"""Exercise the public report with an isolated home, synthetic procfs and stub clients."""

import io
import itertools
import json
import os
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from agent_ps import main, mux, processes  # noqa: E402
from tmux_paths import short_temporary_parent  # noqa: E402

NOW = 2_000_000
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
        with patch("agent_ps.sys.platform", "darwin"):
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
        self.assertIn("Codex rollout unavailable", self.errors)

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


if __name__ == "__main__":
    unittest.main()
