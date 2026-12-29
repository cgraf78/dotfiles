"""List local coding agents by terminal, largest first within each group."""

from __future__ import annotations

import argparse
import json
import math
import sys
import time
from collections import Counter, defaultdict
from dataclasses import asdict, dataclass
from pathlib import Path

from . import mux, processes

GB = 10**9
MEMORY_GB = 8
TRANSCRIPT_GB = 1
IDLE_HOURS = 24


@dataclass
class Row:
    """The JSON contract. Unknown measurements are null, never zero."""

    pid: int
    mux: str | None
    session: str | None
    socket: str | None
    workspace: str | None
    place: str
    name: str | None
    agent: str
    status: str
    memory_bytes: int | None
    transcript_bytes: int | None
    activity_seconds: float | None
    reasons: list[str]

    def group(self) -> tuple:
        return self.mux, self.socket, self.session, self.workspace

    def check_line(self, memory_label: str = "memory") -> str:
        label = self.workspace or self.session or "standalone"
        target = f"{self.place} {self.name}" if self.name else self.place
        details = []
        for key in self.reasons:
            if key == "idle":
                details.append(f"last activity {self.activity_seconds / 3600:.1f}h ago")
            else:
                value = self.memory_bytes if key == "memory" else self.transcript_bytes
                unit = memory_label if key == "memory" else key
                details.append(f"{value / GB:.1f} GB {unit}")
        return f"{label}: {target}, {self.agent}, {self.status}: {', '.join(details)}"

    def cells(self) -> list[str]:
        """Keep exact identifiers visible without truncating other columns."""
        return [
            self.place,
            self.name or "-",
            self.agent,
            self.status,
            _size(self.memory_bytes),
            _size(self.transcript_bytes),
            "unknown"
            if self.activity_seconds is None
            else f"{self.activity_seconds / 3600:.1f}h ago",
        ]


def _size(value: int | None) -> str:
    return "unknown" if value is None else f"{value / GB:.1f} GB"


def _limit(text: str) -> float:
    value = float(text)
    if value < 0 or not math.isfinite(value):
        raise argparse.ArgumentTypeError("expected a finite non-negative number")
    return value


def _collect(options: argparse.Namespace, index: processes.Inventory) -> list[Row]:
    """Attribute before filtering, so a nested agent is never counted twice."""
    index.scan()
    panes = mux.discover(index, options.mux)
    rows = []
    now = time.time()
    roots = index.agents()
    group_sizes = Counter(proc.group for proc in roots)
    for proc in roots:
        pane = mux.locate(proc, index, panes)
        if options.mux and (not pane or pane.mux != options.mux):
            continue
        if options.session and (not pane or pane.session != options.session):
            continue
        try:
            metrics = processes.measure(proc, index, Path.home())
        except (ValueError, IndexError, OSError):
            index.errors.append(f"process {proc.pid} could not be measured")
            continue
        if metrics is None:
            continue
        native = pane and (
            pane.foreground == proc.pid
            or (pane.foreground == proc.group and group_sizes[proc.group] == 1)
        )
        label = (pane.label if native else "") or metrics.label
        status = (pane.status if native else "") or metrics.status or "unknown"
        age = None if metrics.modified is None else max(0.0, now - metrics.modified)
        reasons = []
        if metrics.memory is not None and metrics.memory > options.memory_gb * GB:
            reasons.append("memory")
        if metrics.size is not None and metrics.size > options.transcript_gb * GB:
            reasons.append("transcript")
        if status in ("idle", "done") and age is not None and age > options.idle_hours * 3600:
            reasons.append("idle")
        if not options.check or reasons:
            rows.append(
                Row(
                    proc.pid,
                    pane and pane.mux,
                    pane and pane.session,
                    (pane and pane.endpoint) or None,
                    (pane and pane.workspace) or None,
                    pane.place if pane else str(proc.pid),
                    label or None,
                    proc.agent,
                    status,
                    metrics.memory,
                    metrics.size,
                    age,
                    reasons,
                )
            )
    groups = defaultdict(list)
    for row in sorted(
        rows, key=lambda r: (r.memory_bytes or 0, r.transcript_bytes or 0, -r.pid), reverse=True
    ):
        groups[row.group()].append(row)
    return [r for group in groups.values() for r in group]


def _table(rows: list[Row], memory_label: str) -> None:
    """Order groups by their largest agent and display the socket for distinct servers."""
    headers = [
        "Place",
        "Name",
        "Agent",
        "Status",
        memory_label.capitalize(),
        "Transcript",
        "Last activity",
    ]
    cells = [r.cells() for r in rows]
    widths = [max(len(line[i]) for line in [headers] + cells) for i in range(len(headers))]

    def line(values: list[str]) -> str:
        return "  ".join(value.ljust(widths[i]) for i, value in enumerate(values)).rstrip()

    prior = None
    for i, row in enumerate(rows):
        if row.group() != prior:
            prior = row.group()
            heading = [row.mux or "standalone", row.session, row.workspace, row.socket]
            print(" / ".join(x for x in heading if x))
            print(line(headers))
        print(line(cells[i]))


def main(argv: list[str]) -> int:
    """Return 1 when a probe failed and keep every available measurement."""
    parser = argparse.ArgumentParser(
        description=__doc__, formatter_class=argparse.ArgumentDefaultsHelpFormatter
    )
    parser.add_argument("--mux", choices=["herdr", "tmux", "hc"], help="only this multiplexer")
    parser.add_argument("--session", help="only this named session")
    parser.add_argument("--json", action="store_true", help="emit structured data")
    parser.add_argument("--check", action="store_true", help="only agents exceeding a limit")
    parser.add_argument(
        "--memory-gb", type=_limit, default=MEMORY_GB, help="process tree memory limit"
    )
    parser.add_argument(
        "--transcript-gb", type=_limit, default=TRANSCRIPT_GB, help="transcript limit"
    )
    parser.add_argument(
        "--idle-hours",
        type=_limit,
        default=IDLE_HOURS,
        help="inactivity limit for idle or done agents",
    )
    options = parser.parse_args(argv)
    if sys.platform not in ("linux", "darwin"):
        print("agent-ps requires Linux or macOS.", file=sys.stderr)
        return 1
    try:
        index = processes.Inventory()
    except (OSError, AttributeError):
        print("agent-ps: process interface unavailable", file=sys.stderr)
        return 1
    memory_label = "footprint" if index.probe.darwin else "memory"
    try:
        rows = _collect(options, index)
    except OSError:
        index.errors.append("process inventory unavailable")
        rows = []
    if options.json:
        print(json.dumps(dict(agents=[asdict(row) for row in rows], errors=index.errors)))
    else:
        if options.check:
            for row in rows:
                print(row.check_line(memory_label))
        elif rows:
            _table(rows, memory_label)
        for error in index.errors:
            print(f"agent-ps: {error}", file=sys.stderr)
    return int(bool(index.errors))
