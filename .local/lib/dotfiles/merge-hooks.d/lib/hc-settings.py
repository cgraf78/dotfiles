#!/usr/bin/env python3
"""Update managed HC scalar settings without reserializing user TOML."""

from __future__ import annotations

import copy
import math
import re
import sys
import tomllib
from collections.abc import Iterator
from pathlib import Path

ASSIGNMENT = re.compile(
    r"""(?P<key>"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*'|[A-Za-z0-9_-]+)"""
    r"[ \t]*=[ \t]*"
    r"""(?P<value>"(?:\\.|[^"\\\r\n])*"|'[^'\r\n]*'|[+-]?[a-zA-Z0-9_.+-]+)"""
    r"(?=[ \t\r\n,#}\]]|$)"
)
TABLE = re.compile(r"(?m)^[ \t]*\[(?!\[)[^\r\n]*\][ \t]*(?:#[^\r\n]*)?(?:\r?\n|$)")
INLINE_END = re.compile(r"[ \t]*}")
SCROLLBACK_ALIAS = ("advanced", "scrollback_lines")
SCROLLBACK = ("advanced", "scrollback_limit_bytes")


def equivalent(left: object, right: object) -> bool:
    """Compare parsed values and their types, including NaN and booleans."""
    if type(left) is not type(right):
        return False
    if isinstance(left, dict) and isinstance(right, dict):
        return left.keys() == right.keys() and all(equivalent(v, right[k]) for k, v in left.items())
    if isinstance(left, list) and isinstance(right, list):
        return len(left) == len(right) and all(
            equivalent(a, b) for a, b in zip(left, right, strict=True)
        )
    if isinstance(left, float) and isinstance(right, float) and math.isnan(left):
        return math.isnan(right)
    return left == right


def matches(candidate: str, wanted: dict) -> bool:
    """TOML parsing is the authority for every proposed textual edit."""
    try:
        return equivalent(tomllib.loads(candidate), wanted)
    except tomllib.TOMLDecodeError:
        return False


def replacements(text: str, leaf: str, name: str, value: str) -> Iterator[str]:
    """Propose scalar edits, including keys in a table or inline table."""
    for match in ASSIGNMENT.finditer(text):
        key = match.group("key")
        try:
            parsed = tomllib.loads(f"{key} = 0")
        except tomllib.TOMLDecodeError:
            continue
        if leaf not in parsed:
            continue
        # Preserve the original key spelling except when moving a legacy alias.
        replacement = key if name == leaf else name
        yield (
            text[: match.start("key")]
            + replacement
            + text[match.end("key") : match.start("value")]
            + value
            + text[match.end("value") :]
        )


def insertions(text: str, key: tuple[str, ...], value: str) -> Iterator[str]:
    """Try the legal TOML placements for a missing managed leaf."""
    newline = "\r\n" if "\r\n" in text else "\n"
    dotted = f"{'.'.join(key)} = {value}"
    yield dotted + newline + text
    if len(key) == 1:
        return
    bare = f"{key[-1]} = {value}"
    for header in TABLE.finditer(text):
        offset = header.end()
        separator = "" if text[:offset].endswith("\n") else newline
        yield text[:offset] + separator + bare + newline + text[offset:]
    for end in INLINE_END.finditer(text):
        offset = end.start()
        for separator in (", ", " "):
            yield text[:offset] + separator + bare + text[offset:]
    yield text + newline + f"[{'.'.join(key[:-1])}]" + newline + bare + newline


def set_key(text: str, key: tuple[str, ...], value: bool | int) -> str:
    """Edit just one managed setting, accepting an exact semantic match."""
    before = tomllib.loads(text)
    wanted = copy.deepcopy(before)
    parent = wanted
    for part in key[:-1]:
        parent = parent.setdefault(part, {})
        if not isinstance(parent, dict):
            raise ValueError("managed key has a non-table parent")
    leaf = key[-1]
    old_leaf = leaf
    if key == SCROLLBACK and SCROLLBACK_ALIAS[-1] in parent:
        if leaf in parent:
            raise ValueError("both scrollback aliases are present")
        old_leaf = SCROLLBACK_ALIAS[-1]
    had_key = old_leaf in parent
    if had_key and old_leaf == leaf and equivalent(parent[leaf], value):
        return text
    if old_leaf != leaf:
        del parent[old_leaf]
    parent[leaf] = value
    rendered = str(value).lower()
    candidates = (
        replacements(text, old_leaf, leaf, rendered) if had_key else insertions(text, key, rendered)
    )
    for candidate in candidates:
        if matches(candidate, wanted):
            return candidate
    raise ValueError(f"cannot safely edit {'.'.join(key)}")


def leaves(
    tree: dict, prefix: tuple[str, ...] = ()
) -> Iterator[tuple[tuple[str, ...], bool | int]]:
    """Read scalar settings in the order defined by the managed contribution."""
    for name, value in tree.items():
        key = (*prefix, name)
        if isinstance(value, dict):
            yield from leaves(value, key)
        elif type(value) in (bool, int):
            yield key, value
        else:
            raise ValueError("managed settings must be boolean or integer scalars")


def main() -> int:
    try:
        text = Path(sys.argv[1]).read_bytes().decode("utf-8")
        for key, value in reversed(list(leaves(tomllib.loads(sys.argv[2])))):
            text = set_key(text, key, value)
        sys.stdout.buffer.write(text.encode("utf-8"))
    except (OSError, UnicodeError, ValueError) as error:
        # Invalid local TOML can include arbitrary values; do not echo it.
        print(f"cannot safely converge HC config ({type(error).__name__})", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
