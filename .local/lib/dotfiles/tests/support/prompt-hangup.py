"""Hang up on an interactive zsh while it prints, as a closing window or connection does.

usage: prompt-hangup.py ZSH PROMPT-FILE

Prints `ended` once the shell is gone, or `hangs` when it is still there at the
limit. The limit only ends a failed run; a good one does not wait for it.
"""

import os
import select
import signal
import subprocess
import sys

ZSH, PROMPT = sys.argv[1:]
LIMIT = 20
# Far more than any pipe holds: after the first byte, the shell stays inside this
# one `print`, with the lock on its output, until the hangup. It prints nothing
# if the prompt's cleanup is missing, since the check would then prove nothing.
SCRIPT = '. "$1" 2>/dev/null; (( $+functions[__git_prompt_pidfile_cleanup] )) || exit; '
SCRIPT += "print -r -- ${(l:4000000::x:)}"

reader, writer = os.pipe()
shell = subprocess.Popen(
    [ZSH, "-f", "-i", "-c", SCRIPT, "zsh", PROMPT],
    stdin=subprocess.DEVNULL,
    stdout=writer,
    stderr=subprocess.DEVNULL,
    # No terminal of the caller, and a group that can be ended as a whole.
    start_new_session=True,
)
os.close(writer)
try:
    if not select.select([reader], [], [], LIMIT)[0]:
        raise subprocess.TimeoutExpired(ZSH, LIMIT)
    if not os.read(reader, 1):
        sys.exit("the shell printed nothing")
    shell.send_signal(signal.SIGHUP)
    os.close(reader)
    shell.wait(LIMIT)
    print("ended")
except subprocess.TimeoutExpired:
    print("hangs")
    os.killpg(shell.pid, signal.SIGKILL)
    shell.wait()
