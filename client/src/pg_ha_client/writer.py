"""INSERT-Loop mit Latenz-Reporting, robust gegen Verbindungsverluste."""

from __future__ import annotations

import statistics
import time
from collections import deque

from rich.console import Console
from rich.live import Live
from rich.table import Table

from .connect import ConnectionBox, probe_server

DDL = """
create table if not exists demo (
    id          bigserial primary key,
    ts          timestamptz not null default now(),
    payload     text        not null,
    written_by  text
);
"""


def ensure_schema(box: ConnectionBox) -> None:
    assert box.conn is not None
    with box.conn.cursor() as cur:
        cur.execute(DDL)


def run_writer(
    dsn: str,
    duration: float,
    interval_ms: int,
    payload_size: int,
    console: Console | None = None,
) -> None:
    """Schreibt im Loop. Trackt RPS, p50/p95, Reconnects und Downtime.

    duration <= 0 bedeutet endlos (bis Ctrl-C).
    """
    console = console or Console()
    payload = "x" * payload_size
    box = ConnectionBox(dsn)
    if not box.connect(attempts=10, delay=1.0):
        console.print(f"[red]Konnte Verbindung nicht aufbauen: {box.last_error}[/red]")
        return

    ensure_schema(box)
    info = probe_server(box.conn)  # type: ignore[arg-type]
    written_by = f"{info.server_addr}:{info.server_port}"
    console.print(
        f"[green]Verbunden:[/green] {info.pg_version}  "
        f"in_recovery={info.in_recovery}  addr={written_by}"
    )

    deadline = time.monotonic() + duration if duration > 0 else float("inf")
    latencies: deque[float] = deque(maxlen=1000)
    last_report = time.monotonic()
    last_rows = 0
    total_rows = 0
    errors_in_window = 0
    total_errors = 0
    downtime_start: float | None = None
    total_downtime = 0.0
    reconnects = 0
    interval_s = interval_ms / 1000.0

    with Live(
        _render_table(0, 0, 0, 0, 0, 0, 0, 0, written_by),
        console=console,
        refresh_per_second=2,
    ) as live:
        while time.monotonic() < deadline:
            t0 = time.monotonic()
            try:
                if box.conn is None or box.conn.closed:
                    raise psycopg_OperationalError("connection closed")
                with box.conn.cursor() as cur:
                    cur.execute(
                        "insert into demo (payload, written_by) values (%s, %s)",
                        (payload, written_by),
                    )
                latencies.append((time.monotonic() - t0) * 1000)
                total_rows += 1
                if downtime_start is not None:
                    total_downtime += time.monotonic() - downtime_start
                    downtime_start = None
            except Exception as exc:
                errors_in_window += 1
                total_errors += 1
                if downtime_start is None:
                    downtime_start = time.monotonic()
                box.close()
                if box.connect(attempts=1, delay=0):
                    reconnects += 1
                    try:
                        info = probe_server(box.conn)  # type: ignore[arg-type]
                        written_by = f"{info.server_addr}:{info.server_port}"
                    except Exception:
                        pass
                _ = exc

            # report ~ jede Sekunde
            now = time.monotonic()
            if now - last_report >= 1.0:
                window = now - last_report
                rps = (total_rows - last_rows) / window if window > 0 else 0
                p50 = statistics.median(latencies) if latencies else 0
                p95 = (
                    statistics.quantiles(list(latencies), n=20)[18]
                    if len(latencies) >= 20
                    else (max(latencies) if latencies else 0)
                )
                live.update(
                    _render_table(
                        elapsed=now - (deadline - duration)
                        if duration > 0
                        else now - last_report,
                        rps=rps,
                        p50=p50,
                        p95=p95,
                        total_rows=total_rows,
                        total_errors=total_errors,
                        reconnects=reconnects,
                        downtime=total_downtime
                        + (now - downtime_start if downtime_start else 0),
                        written_by=written_by,
                    )
                )
                last_report = now
                last_rows = total_rows
                errors_in_window = 0
            time.sleep(max(0.0, interval_s - (time.monotonic() - t0)))

    console.print(
        f"\n[bold]Fertig.[/bold] Rows: {total_rows}  Fehler: {total_errors}  "
        f"Reconnects: {reconnects}  Downtime: {total_downtime:.2f}s"
    )
    box.close()


def _render_table(
    elapsed: float,
    rps: float,
    p50: float,
    p95: float,
    total_rows: int,
    total_errors: int,
    reconnects: int,
    downtime: float,
    written_by: str,
) -> Table:
    t = Table(show_header=True, header_style="bold cyan")
    t.add_column("Backend", width=22)
    t.add_column("t (s)", justify="right")
    t.add_column("RPS", justify="right")
    t.add_column("p50 ms", justify="right")
    t.add_column("p95 ms", justify="right")
    t.add_column("rows", justify="right")
    t.add_column("err", justify="right", style="red")
    t.add_column("reconnects", justify="right")
    t.add_column("downtime s", justify="right", style="yellow")
    t.add_row(
        written_by,
        f"{elapsed:.0f}",
        f"{rps:.1f}",
        f"{p50:.1f}",
        f"{p95:.1f}",
        str(total_rows),
        str(total_errors),
        str(reconnects),
        f"{downtime:.2f}",
    )
    return t


# Defensive: psycopg < 3 hatte OperationalError als Top-Level Klasse;
# wir nutzen psycopg.OperationalError, brauchen aber einen Fallback wenn der Import
# zur Modullade-Zeit zu frueh ist (cyclic import in seltenen Faellen).
try:
    from psycopg import OperationalError as psycopg_OperationalError
except Exception:  # pragma: no cover

    class psycopg_OperationalError(Exception):  # type: ignore[no-redef]
        pass
