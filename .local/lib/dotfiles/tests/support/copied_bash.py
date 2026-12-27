"""A fake program for a test: a copy of bash under the program's name."""

from __future__ import annotations

import pathlib
import shutil
import sys


def copy_bash(program: pathlib.Path) -> None:
    """Put a bash at PROGRAM, which then reports as that name.

    On a Mac, Santa can allow Homebrew's bash only at its own path. It then
    refuses the copy, with a dialog on the user's screen. It knows Apple's bash
    by signature, wherever that is. _test_bash_to_copy in helpers.sh is the same
    for shell tests.
    """
    bash = "/bin/bash" if sys.platform == "darwin" else shutil.which("bash")
    if bash is None:
        raise RuntimeError("bash is required for fake programs")
    shutil.copy(bash, program)
    program.chmod(0o755)
