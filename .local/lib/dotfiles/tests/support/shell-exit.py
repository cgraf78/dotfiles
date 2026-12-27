"""Check that `exit` ends an interactive zsh without waiting for Atuin, and is still saved.

usage: shell-exit.py WORK ZSH INTEGRATION-PART

Prints PASS, FAIL or SKIP, a tab and a description per check, and DONE at the
end. The stand-in for Atuin saves a command only once the gate is open. The gate
opens after the shell and its terminal are gone, so a record that depends on
them is lost every time.
"""

import contextlib
import os
import pathlib
import pty
import select
import shutil
import signal
import socket
import subprocess
import sys
import time

WORK, ZSH, PART = pathlib.Path(sys.argv[1]), sys.argv[2], sys.argv[3]
LIMIT = 20
LOG = WORK / "saved"
GATE = WORK / "gate"
SAVER = WORK / "saver"
FORM = WORK / "form"
PROMPT = b"READY> "
# Lines that leave a status other than 0 when the shell stays.
RESULTS = {"logout": 1}
# The same `sh` as the code under test. On Android, /bin/sh is another shell. It
# opens the terminal on its own, and when it does so before the zsh is gone, the
# terminal never ends while the stand-in waits for the gate.
SH = shutil.which("sh")

ATUIN = f"""#!{SH}
case "$1 $2" in
  "history start") ;;
  "history end") echo "end $4" >>'{LOG}'; exit ;;
  *) exit 0 ;;
esac
# A version saves only what its own hook passes.
form=$(cat '{FORM}')
case "$3 $ATUIN_SHELL" in $form) ;; *) exit 2 ;; esac
[ "$3" = -- ] || shift
echo $$ >'{SAVER}'
tries=0
while [ ! -e '{GATE}' ] && [ $tries -lt 300 ]; do sleep 0.1; tries=$((tries + 1)); done
shift 3
printf '%s\\n' "$*" >>'{LOG}'
echo an-id
"""
# How the hook of an Atuin version saves a command, and a pattern for what its
# program gets by that: the first option and ATUIN_SHELL.
OLD = ('atuin history start -- "$1"', "-- *")
QUIET = ('atuin history start -- "$1" 2>/dev/null', "-- *")
NEW = ('ATUIN_SHELL=zsh atuin history start --hook -- "$1" 2>/dev/null', "--hook zsh")
UNKNOWN = ('ATUIN_SHELL=zsh atuin history start --later -- "$1"', "--later zsh")
# What `atuin init zsh` prints, as far as saving a command goes.
# A login shell's system files may have set another PATH.
RC = """
path=('@BIN@' $path)
PS1='READY> '
unsetopt zle
autoload -Uz add-zsh-hook
_tool_init() {
  _atuin_preexec() {
    local id
    id=$(@SAVE@)
    export ATUIN_HISTORY_ID="$id"
  }
  _atuin_precmd() {
    local EXIT="$?"
    [[ -z "${ATUIN_HISTORY_ID:-}" ]] && return
    atuin history end --exit $EXIT -- $ATUIN_HISTORY_ID
    export ATUIN_HISTORY_ID=""
  }
  add-zsh-hook preexec _atuin_preexec
  add-zsh-hook precmd _atuin_precmd
}
. '@PART@'
# A reload of the shell reads the file again.
. '@PART@'
"""


def report(ok: bool, name: str, detail: object = "") -> None:
    print("PASS" if ok else "FAIL", f"{name}{'' if ok else f' ({detail!r})'}", sep="\t", flush=True)


def saved() -> list[str]:
    return LOG.read_text().splitlines() if LOG.exists() else []


def wait_for(count: int) -> list[str]:
    """Return the saved commands once there are `count`, or what there is at the limit."""
    deadline = time.monotonic() + LIMIT
    while len(saved()) < count and time.monotonic() < deadline:
        time.sleep(0.02)
    return saved()


class Terminal:
    """A command as the leader of its own terminal session."""

    def __init__(self, argv: list[str], env: dict[str, str]):
        LOG.unlink(missing_ok=True)
        self.output = b""
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            try:
                os.chdir(WORK)
                os.execve(argv[0], argv, env)
            finally:
                os._exit(127)

    def read(self) -> bool:
        """Read more output, or return false at the end of the terminal."""
        if not select.select([self.fd], [], [], LIMIT)[0]:
            raise TimeoutError(self.output)
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            return False
        self.output += data
        return bool(data)

    def prompt(self) -> None:
        """Wait for the next prompt."""
        while PROMPT not in self.output:
            if not self.read():
                raise EOFError(self.output)
        self.output = self.output.split(PROMPT, 1)[1]

    def type(self, line: str) -> None:
        os.write(self.fd, line.encode() + b"\n")

    def end(self) -> int:
        """Wait for the command, then take its terminal away at once, as a closing window does."""
        while self.read():
            pass
        status = os.waitpid(self.pid, 0)[1]
        os.close(self.fd)
        self.fd = -1
        with contextlib.suppress(ProcessLookupError):
            os.killpg(self.pid, signal.SIGHUP)
        return os.waitstatus_to_exitcode(status)

    def alive(self) -> bool:
        """Tell whether the command still runs, without reaping it."""
        flags = os.WEXITED | os.WNOHANG | os.WNOWAIT
        return os.waitid(os.P_PID, self.pid, flags) is None

    def discard(self) -> None:
        if self.fd < 0:
            return
        os.kill(self.pid, signal.SIGKILL)
        os.close(self.fd)
        os.waitpid(self.pid, 0)


def check(
    name: str,
    argv: list[str],
    env: dict[str, str],
    lines: list[str],
    status: int,
    waits: bool = False,
) -> None:
    """Type `lines`, the last of which ends the shell, and expect every one to be saved.

    With `waits`, the shell has to save the last one before it ends, as Atuin does.
    """
    GATE.touch()
    terminal = Terminal(argv, env)
    # The shell lives on after all but the last, so these also have a result.
    before = [entry for line in lines[:-1] for entry in (line, f"end {RESULTS.get(line, 0)}")]
    try:
        for line in lines[:-1]:
            terminal.prompt()
            terminal.type(line)
        terminal.prompt()
        report(saved() == before, f"{name}: earlier commands are saved with a result", saved())
        SAVER.unlink(missing_ok=True)
        GATE.unlink()
        terminal.type(lines[-1])
        if waits:
            # A shell that does not wait is gone long before this is over. One
            # that waits cannot fail here, however slow the machine is.
            time.sleep(0.5)
            alive = terminal.alive()
            GATE.touch()
        code = terminal.end()
        report(code == status, f"{name}: the shell ends with its own status", code)
        if waits:
            report(alive and saved() == [*before, lines[-1]], f"{name}: the shell waits", saved())
            return
        report(saved() == before, f"{name}: the shell does not wait", saved())
        # The process may still be on its way to the first line of the stand-in.
        deadline = time.monotonic() + LIMIT
        while not (SAVER.exists() and SAVER.read_text().strip()) and time.monotonic() < deadline:
            time.sleep(0.02)
        if SAVER.exists():
            with contextlib.suppress(ProcessLookupError):
                os.kill(int(SAVER.read_text()), signal.SIGHUP)
        GATE.touch()
        count = len(before) + 1
        report(wait_for(count) == [*before, lines[-1]], f"{name}: the exit is saved", saved())
    except (EOFError, TimeoutError) as error:
        report(False, f"{name}: the shell answers", error)
    finally:
        GATE.touch()
        terminal.discard()


def check_ssh(env: dict[str, str]) -> None:
    """The same through a real sshd, which closes the connection when the shell ends."""
    name = "atuin: exit over ssh"
    sshd = shutil.which("sshd", path="/usr/sbin:/usr/bin:/usr/local/sbin:/usr/local/bin")
    ssh, keygen = shutil.which("ssh"), shutil.which("ssh-keygen")
    if not (sshd and ssh and keygen):
        print("SKIP", f"{name} (no sshd)", sep="\t")
        return
    for key in ("host", "user"):
        subprocess.run([keygen, "-q", "-t", "ed25519", "-N", "", "-f", WORK / key], check=True)
    words = " ".join(f"{key}='{value}'" for key, value in env.items())
    (WORK / "keys").write_text(
        f'command="exec env -i {words} {ZSH} -d -l -i" {(WORK / "user.pub").read_text()}'
    )
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    options = {
        "Port": port,
        "ListenAddress": "127.0.0.1",
        "HostKey": WORK / "host",
        "AuthorizedKeysFile": WORK / "keys",
        "PidFile": "none",
        "StrictModes": "no",
        "PasswordAuthentication": "no",
        "KbdInteractiveAuthentication": "no",
        "PermitRootLogin": "yes",
        # The account's own ~/.ssh/rc has no part in this.
        "PermitUserRC": "no",
    }
    arguments = [f"-o{key}={value}" for key, value in options.items()]
    with open(WORK / "sshd.log", "wb") as log:
        server = subprocess.Popen(
            [sshd, "-D", "-e", "-f", "/dev/null", *arguments], stdout=log, stderr=log
        )
    client = [ssh, "-F", "none", "-tt", "-p", str(port), "-i", str(WORK / "user"), "-o"]
    client += ["IdentitiesOnly=yes", "-o", "BatchMode=yes", "-o", "LogLevel=ERROR"]
    client += ["-o", "StrictHostKeyChecking=no", "-o", f"UserKnownHostsFile={WORK / 'known'}"]
    client += ["127.0.0.1"]
    try:
        deadline = time.monotonic() + LIMIT
        while server.poll() is None and time.monotonic() < deadline:
            try:
                socket.create_connection(("127.0.0.1", port), 1).close()
                break
            except OSError:
                time.sleep(0.05)
        # A host that allows no login to this account, such as a container with
        # a locked one, says nothing about the shell.
        LOG.unlink(missing_ok=True)
        GATE.touch()
        login = subprocess.run(
            client, env=env, input=b"exit 0\n", capture_output=True, timeout=LIMIT, check=False
        )
        if PROMPT not in login.stdout:
            print("SKIP", f"{name} (this account cannot log in)", sep="\t")
            return
        wait_for(1)
        check(name, client, env, ["exit 4"], 4)
        check(f"{name} after a command", client, env, ["true", "logout"], 0)
    finally:
        server.terminate()
        server.wait()


def use(form: tuple[str, str]) -> None:
    """Install the hook of one Atuin version."""
    call, expected = form
    words = {"@BIN@": str(WORK / "bin"), "@PART@": PART, "@SAVE@": call}
    text = RC
    for word, value in words.items():
        text = text.replace(word, value)
    (WORK / ".zshrc").write_text(text)
    FORM.write_text(expected)


def main() -> None:
    (WORK / "bin").mkdir(parents=True)
    atuin = WORK / "bin" / "atuin"
    atuin.write_text(ATUIN)
    atuin.chmod(0o755)
    use(OLD)
    env = {
        "PATH": f"{WORK / 'bin'}:{os.environ['PATH']}",
        "HOME": str(WORK),
        "ZDOTDIR": str(WORK),
        "TERM": "dumb",
        "LANG": "C",
    }
    # -d: a system's own zshrc can ask a question or change the prompt.
    shell, login = [ZSH, "-d", "-i"], [ZSH, "-d", "-l", "-i"]
    check("atuin: exit", shell, env, ["exit"], 0)
    check("atuin: exit with a status", shell, env, ["true", "exit 3"], 3)
    check("atuin: logout", login, env, ["logout"], 0)
    # The shell can stay after these, or its end takes other processes along.
    check("atuin: logout without a login", shell, env, ["logout", "exit"], 1)
    check("atuin: exit in a longer line", shell, env, ["exit 6 | cat", "exit; true"], 0, True)
    check("atuin: exit without job control", shell, env, ["unsetopt monitor", "exit"], 0, True)
    stopped = WORK / "stopped"
    job = f"sleep 60 </dev/null >/dev/null 2>&1 & echo $! >{stopped}; kill -STOP $!"
    try:
        # zsh refuses the first exit, and the second one goes through.
        check("atuin: exit with a stopped job", shell, env, [job, "exit", "exit 5"], 5, True)
    finally:
        # The shell leaves it alone, so it is this test's to end.
        if stopped.exists():
            with contextlib.suppress(ProcessLookupError):
                os.kill(int(stopped.read_text()), signal.SIGKILL)
    check_ssh(env)

    use(QUIET)
    check("atuin 18.13: exit", shell, env, ["true", "exit 3"], 3)
    use(NEW)
    check("atuin 18.18: exit", shell, env, ["exit"], 0)
    check("atuin 18.18: exit with a status", shell, env, ["true", "exit 3"], 3)
    check("atuin 18.18: logout", login, env, ["logout"], 0)
    check("atuin 18.18: exit in a longer line", shell, env, ["exit; true"], 0, True)
    use(UNKNOWN)
    check("atuin with an unknown hook: exit", shell, env, ["true", "exit 3"], 3, True)


main()
print("DONE")
