"""Synchronous-Replication-Probe: setzt synchronous_commit-Level und beobachtet Lag/State."""

from __future__ import annotations

import time

from rich.console import Console
from rich.table import Table

from .connect import ConnectionBox

SYNC_LEVELS = ("local", "remote_write", "on", "remote_apply")


def run_sync_probe(
    dsn: str,
    duration: float,
    interval_ms: int,
    console: Console | None = None,
) -> None:
    console = console or Console()
    box = ConnectionBox(dsn)
    if not box.connect(attempts=10, delay=1.0):
        console.print(f"[red]Konnte Verbindung nicht aufbauen: {box.last_error}[/red]")
        return

    with box.conn.cursor() as cur:  # type: ignore[union-attr]
        cur.execute(
            "create table if not exists sync_probe (id bigserial primary key, sync_level text, ts timestamptz default now(), latency_ms double precision)"
        )

    console.print(
        "[bold]Probe-Lauf[/bold]: schreibt mit verschiedenen synchronous_commit-Werten"
    )
    rows: list[tuple[str, float]] = []
    for level in SYNC_LEVELS:
        with box.conn.cursor() as cur:  # type: ignore[union-attr]
            cur.execute(f"set synchronous_commit = '{level}'")
            t0 = time.monotonic()
            try:
                cur.execute(
                    "insert into sync_probe (sync_level) values (%s) returning id",
                    (level,),
                )
                _ = cur.fetchone()
                elapsed_ms = (time.monotonic() - t0) * 1000
                cur.execute(
                    "update sync_probe set latency_ms = %s where sync_level = %s and latency_ms is null",
                    (elapsed_ms, level),
                )
                rows.append((level, elapsed_ms))
                console.print(f"  {level:14s}  commit-latency {elapsed_ms:7.2f} ms")
            except Exception as exc:
                console.print(f"  {level:14s}  [red]FAILED:[/red] {exc}")

    console.print("\n[bold]pg_stat_replication[/bold]")
    _show_replication(box, console)

    if duration > 0:
        console.print(
            f"\nMonitoring fuer {duration:.0f}s, alle {interval_ms} ms eine Probe ... (Ctrl-C zum Stoppen)"
        )
        deadline = time.monotonic() + duration
        interval_s = interval_ms / 1000.0
        while time.monotonic() < deadline:
            _show_replication(box, console)
            time.sleep(interval_s)
    box.close()


def _show_replication(box: ConnectionBox, console: Console) -> None:
    try:
        if box.conn is None or box.conn.closed:
            if not box.connect(attempts=1, delay=0):
                console.print("[red]keine Verbindung[/red]")
                return
        with box.conn.cursor() as cur:  # type: ignore[union-attr]
            cur.execute(
                """
                select application_name, client_addr::text, state, sync_state,
                       write_lag, flush_lag, replay_lag
                from pg_stat_replication
                order by application_name
                """
            )
            data = cur.fetchall()
    except Exception as exc:
        console.print(f"[red]pg_stat_replication-Read fehlgeschlagen: {exc}[/red]")
        return

    t = Table(
        show_header=True, header_style="bold cyan", title=time.strftime("%H:%M:%S")
    )
    for col in (
        "app",
        "client",
        "state",
        "sync_state",
        "write_lag",
        "flush_lag",
        "replay_lag",
    ):
        t.add_column(col)
    if not data:
        t.add_row("-", "-", "-", "-", "-", "-", "-")
    for row in data:
        t.add_row(*[str(c) if c is not None else "-" for c in row])
    console.print(t)
