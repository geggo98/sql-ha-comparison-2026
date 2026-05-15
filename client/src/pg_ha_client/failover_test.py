"""Misst Failover-Zeit: schreibt im Loop und stoppt die Zeit zwischen erstem Fehler und naechstem erfolgreichem Write."""

from __future__ import annotations

import time

from rich.console import Console

from .connect import ConnectionBox, probe_server


def run_failover_test(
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

    with box.conn.cursor() as cur:  # type: ignore[union-attr]
        cur.execute(
            "create table if not exists failover_marker (id bigserial primary key, ts timestamptz default now())"
        )

    initial = probe_server(box.conn)  # type: ignore[arg-type]
    initial_backend = f"{initial.server_addr}:{initial.server_port}"
    console.print(
        f"[green]Start[/green] auf {initial_backend} (in_recovery={initial.in_recovery})"
    )

    deadline = time.monotonic() + duration if duration > 0 else float("inf")
    state: str = "ok"
    failure_start: float | None = None
    events: list[tuple[float, str]] = []
    successful_writes = 0
    failed_writes = 0

    start_t = time.monotonic()
    while time.monotonic() < deadline:
        t0 = time.monotonic()
        try:
            if box.conn is None or box.conn.closed:
                raise RuntimeError("connection closed")
            with box.conn.cursor() as cur:
                cur.execute("insert into failover_marker default values returning id")
                _ = cur.fetchone()
            successful_writes += 1
            if state == "down":
                downtime = time.monotonic() - failure_start  # type: ignore[operator]
                new = probe_server(box.conn)  # type: ignore[arg-type]
                new_backend = f"{new.server_addr}:{new.server_port}"
                msg = (
                    f"[bold green]Recovered[/bold green] nach {downtime:.2f}s "
                    f"-> jetzt {new_backend} (in_recovery={new.in_recovery})"
                )
                console.print(msg)
                events.append(
                    (
                        time.monotonic() - start_t,
                        f"recovered after {downtime:.2f}s on {new_backend}",
                    )
                )
                state = "ok"
                failure_start = None
        except Exception as exc:
            failed_writes += 1
            if state == "ok":
                failure_start = time.monotonic()
                state = "down"
                console.print(
                    f"[bold red]Failure[/bold red] erkannt: {exc.__class__.__name__}: {exc}"
                )
                events.append(
                    (time.monotonic() - start_t, f"failure: {exc.__class__.__name__}")
                )
            box.close()
            box.connect(attempts=1, delay=0)
        time.sleep(max(0.0, interval_s - (time.monotonic() - t0)))

    console.print(
        f"\n[bold]Zusammenfassung[/bold]  Writes ok: {successful_writes}  failed: {failed_writes}"
    )
    for t, msg in events:
        console.print(f"  +{t:6.2f}s  {msg}")
    if state == "down" and failure_start is not None:
        console.print(
            f"[red]Cluster lief am Ende noch nicht wieder. Letzte Down-Phase ungemessen: "
            f"{time.monotonic() - failure_start:.2f}s[/red]"
        )
    box.close()
