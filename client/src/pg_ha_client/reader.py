"""SELECT-Loop. Zeigt, welche Node antwortet und ob sie Recovery-Modus laeuft."""

from __future__ import annotations

import time
from collections import Counter

from rich.console import Console
from rich.live import Live
from rich.table import Table

from .connect import ConnectionBox


def run_reader(
    dsn: str,
    duration: float,
    interval_ms: int,
    console: Console | None = None,
) -> None:
    console = console or Console()
    interval_s = interval_ms / 1000.0
    box = ConnectionBox(dsn)
    if not box.connect(attempts=10, delay=1.0):
        console.print(f"[red]Konnte Verbindung nicht aufbauen: {box.last_error}[/red]")
        return

    deadline = time.monotonic() + duration if duration > 0 else float("inf")
    backend_counts: Counter[str] = Counter()
    total_reads = 0
    total_errors = 0
    last_report = time.monotonic()
    last_rows = 0

    with Live(
        _render(backend_counts, 0, 0, 0), console=console, refresh_per_second=2
    ) as live:
        while time.monotonic() < deadline:
            t0 = time.monotonic()
            try:
                if box.conn is None or box.conn.closed:
                    raise RuntimeError("connection closed")
                with box.conn.cursor() as cur:
                    cur.execute(
                        "select count(*), pg_is_in_recovery(), "
                        "inet_server_addr()::text, inet_server_port()"
                    )
                    row = cur.fetchone()
                count, in_rec, addr, port = row  # type: ignore[misc]
                backend = f"{addr}:{port} ({'replica' if in_rec else 'primary'})"
                backend_counts[backend] += 1
                total_reads += 1
            except Exception:
                total_errors += 1
                box.close()
                box.connect(attempts=1, delay=0)

            now = time.monotonic()
            if now - last_report >= 1.0:
                rps = (total_reads - last_rows) / (now - last_report)
                live.update(_render(backend_counts, total_reads, total_errors, rps))
                last_report = now
                last_rows = total_reads
            time.sleep(max(0.0, interval_s - (time.monotonic() - t0)))

    console.print(
        f"\n[bold]Fertig.[/bold] Reads: {total_reads}  Fehler: {total_errors}"
    )
    box.close()


def _render(backend_counts: Counter[str], total: int, errors: int, rps: float) -> Table:
    t = Table(title=f"Reader  ({total} reads, {errors} errors, {rps:.1f} rps)")
    t.add_column("Backend", style="cyan")
    t.add_column("Reads", justify="right")
    t.add_column("Anteil", justify="right")
    for backend, n in backend_counts.most_common():
        pct = (100.0 * n / total) if total else 0
        t.add_row(backend, str(n), f"{pct:.1f}%")
    return t
