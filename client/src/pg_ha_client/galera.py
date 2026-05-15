"""Galera-spezifische Subkommandos: write / read / failover-test / bfa.

Retry-Pattern fuer Brute-Force-Aborts (Errno 1213 / SQLSTATE 40001) und
Lock-Wait-Timeouts (Errno 1205) mit exponentiellem Backoff + Jitter, wie in
REPORT_HA_2026.md §VI/Retry-Patterns dokumentiert.

ProxySQL retryt diese Errors nicht (sysown/proxysql#1174, #1976) - die
Verantwortung liegt zwingend beim Client. Auch `wsrep_retry_autocommit`
hilft nur fuer Text-Protokoll-Autocommit, nicht fuer Prepared Statements.
"""

from __future__ import annotations

import random
import statistics
import threading
import time
from collections import Counter, deque
from collections.abc import Callable
from dataclasses import dataclass, field
from typing import TypeVar
from urllib.parse import unquote, urlsplit

import click
import pymysql
import pymysql.err
from rich.console import Console
from rich.live import Live
from rich.table import Table

# --- Galera-Fehlerklassifikation -----------------------------------------------------

# Retry-faehig (Cluster-interne Konflikte). Report §VI/Retry-Patterns.
ERR_DEADLOCK = 1213  # SQLSTATE 40001 — Brute-Force-Abort / Cert-Konflikt
ERR_LOCK_WAIT_TIMEOUT = 1205
RETRYABLE_ERRNOS: frozenset[int] = frozenset({ERR_DEADLOCK, ERR_LOCK_WAIT_TIMEOUT})

# Verbindungsverlust — reconnect, kein BFA-Retry.
CONNECTION_ERRNOS: frozenset[int] = frozenset({2003, 2006, 2013, 1317, 1047})


def _errno(exc: BaseException) -> int | None:
    if isinstance(exc, pymysql.err.MySQLError) and exc.args:
        first = exc.args[0]
        if isinstance(first, int):
            return first
    return None


def is_retryable_galera_error(exc: BaseException) -> bool:
    return _errno(exc) in RETRYABLE_ERRNOS


def is_connection_error(exc: BaseException) -> bool:
    if not isinstance(exc, pymysql.err.MySQLError):
        return False
    eno = _errno(exc)
    if eno in CONNECTION_ERRNOS:
        return True
    # Manche TCP-Resets surfacen als OperationalError ohne errno.
    return isinstance(exc, pymysql.err.OperationalError) and eno is None


T = TypeVar("T")


def retry_with_backoff(
    fn: Callable[[], T],
    *,
    max_attempts: int = 8,
    base: float = 0.05,
    cap: float = 2.0,
    jitter_max: float = 0.05,
    on_retry: Callable[[int, BaseException, float], None] | None = None,
) -> T:
    """Exponential Backoff + Jitter, nur fuer retry-faehige Galera-Errors.

    Pattern aus Report §VI: delay = min(base * 2**attempt, cap) + random(0, jitter_max).
    Andere Exceptions werden sofort weitergereicht.
    """
    last_exc: BaseException | None = None
    for attempt in range(max_attempts):
        try:
            return fn()
        except Exception as exc:
            if not is_retryable_galera_error(exc):
                raise
            last_exc = exc
            if attempt + 1 >= max_attempts:
                raise
            delay = min(base * (2**attempt), cap) + random.uniform(0, jitter_max)
            if on_retry is not None:
                on_retry(attempt + 1, exc, delay)
            time.sleep(delay)
    assert last_exc is not None
    raise last_exc


# --- DSN + Connection-Box ----------------------------------------------------------


@dataclass
class GaleraDSN:
    host: str
    port: int
    user: str
    password: str
    database: str
    connect_timeout: int = 5

    @classmethod
    def parse(cls, dsn: str) -> GaleraDSN:
        u = urlsplit(dsn)
        if u.scheme not in ("mysql", "mysql+pymysql", "mariadb"):
            raise ValueError(
                f"galera-Kommandos brauchen mysql://-DSN, bekam: {u.scheme}://"
            )
        timeout = 5
        if u.query:
            for kv in u.query.split("&"):
                if "=" not in kv:
                    continue
                k, v = kv.split("=", 1)
                if k in ("connect_timeout", "connect-timeout"):
                    timeout = int(v)
        return cls(
            host=u.hostname or "localhost",
            port=u.port or 3306,
            user=unquote(u.username or ""),
            password=unquote(u.password or ""),
            database=(u.path or "/").lstrip("/"),
            connect_timeout=timeout,
        )


class MySQLConnectionBox:
    """Drop-in analog zu connect.py:ConnectionBox, fuer PyMySQL.

    Identische Signatur: `connect(attempts, delay) -> bool`, `is_alive()`, `close()`.
    """

    def __init__(self, dsn: str, *, autocommit: bool = True) -> None:
        self._dsn = GaleraDSN.parse(dsn)
        self._autocommit = autocommit
        self.conn: pymysql.connections.Connection | None = None
        self.last_error: BaseException | None = None
        self.reconnect_attempts = 0

    def connect(self, *, attempts: int = 1, delay: float = 0.5) -> bool:
        for i in range(attempts):
            try:
                self.conn = pymysql.connect(
                    host=self._dsn.host,
                    port=self._dsn.port,
                    user=self._dsn.user,
                    password=self._dsn.password,
                    database=self._dsn.database,
                    connect_timeout=self._dsn.connect_timeout,
                    autocommit=self._autocommit,
                    charset="utf8mb4",
                )
                self.last_error = None
                return True
            except Exception as exc:
                self.last_error = exc
                self.reconnect_attempts += 1
                if i + 1 < attempts:
                    time.sleep(delay)
        return False

    def close(self) -> None:
        if self.conn is not None:
            try:
                self.conn.close()
            except Exception:
                pass
            self.conn = None

    def is_alive(self) -> bool:
        if self.conn is None:
            return False
        try:
            with self.conn.cursor() as cur:
                cur.execute("SELECT 1")
                cur.fetchone()
            return True
        except Exception as exc:
            self.last_error = exc
            return False


def _node_info(box: MySQLConnectionBox) -> tuple[str, str]:
    assert box.conn is not None
    with box.conn.cursor() as cur:
        cur.execute("SELECT @@wsrep_node_name, @@hostname")
        row = cur.fetchone()
    return (str(row[0]), str(row[1])) if row else ("?", "?")


def _ensure_demo_schema(box: MySQLConnectionBox) -> None:
    assert box.conn is not None
    with box.conn.cursor() as cur:
        cur.execute(
            """
            CREATE TABLE IF NOT EXISTS demo (
                id      BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
                ts      TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
                payload TEXT
            ) ENGINE=InnoDB
            """
        )
        cur.execute(
            "INSERT INTO demo (id, payload) VALUES (1, 'seed') "
            "ON DUPLICATE KEY UPDATE payload = VALUES(payload)"
        )


# --- galera-write ------------------------------------------------------------------


def run_galera_write(
    dsn: str,
    duration: float,
    interval_ms: int,
    payload_size: int,
    console: Console,
) -> None:
    payload = "x" * payload_size
    box = MySQLConnectionBox(dsn)
    if not box.connect(attempts=10, delay=1.0):
        console.print(f"[red]Konnte Verbindung nicht aufbauen: {box.last_error}[/red]")
        return
    _ensure_demo_schema(box)
    node_name, hostname = _node_info(box)
    backend = f"{node_name}/{hostname}"
    console.print(f"[green]Verbunden:[/green] {backend}")

    deadline = time.monotonic() + duration if duration > 0 else float("inf")
    latencies: deque[float] = deque(maxlen=1000)
    last_report = time.monotonic()
    last_rows = 0
    total_rows = 0
    bfa_retries = 0
    fatal_errors = 0
    reconnects = 0
    downtime_start: float | None = None
    total_downtime = 0.0
    interval_s = interval_ms / 1000.0
    start_t = time.monotonic()

    def do_insert() -> None:
        assert box.conn is not None
        with box.conn.cursor() as cur:
            cur.execute("INSERT INTO demo (payload) VALUES (%s)", (payload,))

    def on_retry(_attempt: int, _exc: BaseException, _delay: float) -> None:
        nonlocal bfa_retries
        bfa_retries += 1

    with Live(
        _render_write_table(
            0, 0, 0, 0, 0, fatal_errors, bfa_retries, reconnects, 0, backend
        ),
        console=console,
        refresh_per_second=2,
    ) as live:
        while time.monotonic() < deadline:
            t0 = time.monotonic()
            try:
                if box.conn is None:
                    raise pymysql.err.OperationalError(2013, "connection closed")
                retry_with_backoff(do_insert, on_retry=on_retry)
                latencies.append((time.monotonic() - t0) * 1000)
                total_rows += 1
                if downtime_start is not None:
                    total_downtime += time.monotonic() - downtime_start
                    downtime_start = None
            except Exception as exc:
                fatal_errors += 1
                if downtime_start is None:
                    downtime_start = time.monotonic()
                if is_connection_error(exc):
                    box.close()
                    if box.connect(attempts=1, delay=0):
                        reconnects += 1
                        try:
                            node_name, hostname = _node_info(box)
                            backend = f"{node_name}/{hostname}"
                        except Exception:
                            pass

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
                    _render_write_table(
                        now - start_t,
                        rps,
                        p50,
                        p95,
                        total_rows,
                        fatal_errors,
                        bfa_retries,
                        reconnects,
                        total_downtime
                        + (now - downtime_start if downtime_start else 0),
                        backend,
                    )
                )
                last_report = now
                last_rows = total_rows
            time.sleep(max(0.0, interval_s - (time.monotonic() - t0)))

    console.print(
        f"\n[bold]Fertig.[/bold] Rows: {total_rows}  BFA-Retries: {bfa_retries}  "
        f"Reconnects: {reconnects}  Downtime: {total_downtime:.2f}s"
    )
    box.close()


def _render_write_table(
    elapsed: float,
    rps: float,
    p50: float,
    p95: float,
    total_rows: int,
    fatal_errors: int,
    bfa_retries: int,
    reconnects: int,
    downtime: float,
    backend: str,
) -> Table:
    t = Table(show_header=True, header_style="bold cyan")
    t.add_column("Node", width=20)
    t.add_column("t (s)", justify="right")
    t.add_column("RPS", justify="right")
    t.add_column("p50 ms", justify="right")
    t.add_column("p95 ms", justify="right")
    t.add_column("rows", justify="right")
    t.add_column("fatal", justify="right", style="red")
    t.add_column("bfa-retry", justify="right", style="yellow")
    t.add_column("recon.", justify="right")
    t.add_column("downtime s", justify="right", style="yellow")
    t.add_row(
        backend,
        f"{elapsed:.0f}",
        f"{rps:.1f}",
        f"{p50:.1f}",
        f"{p95:.1f}",
        str(total_rows),
        str(fatal_errors),
        str(bfa_retries),
        str(reconnects),
        f"{downtime:.2f}",
    )
    return t


# --- galera-read -------------------------------------------------------------------


def run_galera_read(
    dsn: str,
    duration: float,
    interval_ms: int,
    wsrep_sync_wait: bool,
    console: Console,
) -> None:
    box = MySQLConnectionBox(dsn)
    if not box.connect(attempts=10, delay=1.0):
        console.print(f"[red]Konnte Verbindung nicht aufbauen: {box.last_error}[/red]")
        return
    assert box.conn is not None
    if wsrep_sync_wait:
        with box.conn.cursor() as cur:
            cur.execute("SET SESSION wsrep_sync_wait = 1")
        console.print(
            "[green]wsrep_sync_wait=1[/green] (Read-Causality, kostet Latenz)"
        )
    else:
        console.print(
            "[yellow]wsrep_sync_wait=0[/yellow] (Stale Reads moeglich, Report §IV/MDEV-38999)"
        )

    deadline = time.monotonic() + duration if duration > 0 else float("inf")
    interval_s = interval_ms / 1000.0
    last_print = 0.0
    while time.monotonic() < deadline:
        t0 = time.monotonic()
        try:
            with box.conn.cursor() as cur:
                cur.execute(
                    "SELECT @@wsrep_node_name, @@hostname, MAX(id), MAX(ts) FROM demo"
                )
                row = cur.fetchone()
            latency = (time.monotonic() - t0) * 1000
            if time.monotonic() - last_print >= 1.0:
                console.print(
                    f"[cyan]{row[0]}/{row[1]}[/cyan]  "
                    f"max_id={row[2]}  max_ts={row[3]}  "
                    f"lat={latency:.1f}ms"
                )
                last_print = time.monotonic()
        except Exception as exc:
            console.print(f"[red]read fail: {exc.__class__.__name__}: {exc}[/red]")
            box.close()
            box.connect(attempts=1, delay=0)
            if wsrep_sync_wait and box.conn is not None:
                try:
                    with box.conn.cursor() as cur:
                        cur.execute("SET SESSION wsrep_sync_wait = 1")
                except Exception:
                    pass
        time.sleep(max(0.0, interval_s - (time.monotonic() - t0)))
    box.close()


# --- galera-failover-test ----------------------------------------------------------


def run_galera_failover_test(
    dsn: str,
    duration: float,
    interval_ms: int,
    console: Console,
) -> None:
    interval_s = interval_ms / 1000.0
    box = MySQLConnectionBox(dsn)
    if not box.connect(attempts=10, delay=1.0):
        console.print(f"[red]Konnte Verbindung nicht aufbauen: {box.last_error}[/red]")
        return
    assert box.conn is not None
    with box.conn.cursor() as cur:
        cur.execute(
            """
            CREATE TABLE IF NOT EXISTS failover_marker (
                id BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
                ts TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6)
            ) ENGINE=InnoDB
            """
        )
    initial_node, initial_host = _node_info(box)
    console.print(f"[green]Start[/green] auf {initial_node}/{initial_host}")

    deadline = time.monotonic() + duration if duration > 0 else float("inf")
    state = "ok"
    failure_start: float | None = None
    events: list[tuple[float, str]] = []
    successful = 0
    failed = 0
    start_t = time.monotonic()

    while time.monotonic() < deadline:
        t0 = time.monotonic()
        try:
            if box.conn is None:
                raise pymysql.err.OperationalError(2013, "connection closed")
            with box.conn.cursor() as cur:
                cur.execute("INSERT INTO failover_marker () VALUES ()")
            successful += 1
            if state == "down" and failure_start is not None:
                downtime = time.monotonic() - failure_start
                node_name, hostname = _node_info(box)
                msg = f"[bold green]Recovered[/bold green] nach {downtime:.2f}s -> jetzt {node_name}/{hostname}"
                console.print(msg)
                events.append(
                    (
                        time.monotonic() - start_t,
                        f"recovered after {downtime:.2f}s on {node_name}/{hostname}",
                    )
                )
                state = "ok"
                failure_start = None
        except Exception as exc:
            failed += 1
            if state == "ok":
                failure_start = time.monotonic()
                state = "down"
                console.print(
                    f"[bold red]Failure[/bold red]: {exc.__class__.__name__}: {exc}"
                )
                events.append(
                    (time.monotonic() - start_t, f"failure: {exc.__class__.__name__}")
                )
            box.close()
            box.connect(attempts=1, delay=0)
        time.sleep(max(0.0, interval_s - (time.monotonic() - t0)))

    console.print(
        f"\n[bold]Zusammenfassung[/bold]  Writes ok: {successful}  failed: {failed}"
    )
    for t, msg in events:
        console.print(f"  +{t:6.2f}s  {msg}")
    if state == "down" and failure_start is not None:
        console.print(
            f"[red]Cluster lief am Ende noch nicht wieder. Letzte Down-Phase: "
            f"{time.monotonic() - failure_start:.2f}s[/red]"
        )
    box.close()


# --- galera-bfa --------------------------------------------------------------------


@dataclass
class BfaWorkerStats:
    worker_id: int
    node_dsn: str
    successes: int = 0
    deadlocks: int = 0  # Errno 1213
    lock_timeouts: int = 0  # Errno 1205
    other_errors: int = 0
    retry_counts: Counter[int] = field(default_factory=Counter)
    node_label: str = "?"


def _bfa_worker(
    stats: BfaWorkerStats,
    deadline: float,
    row_id: int,
    max_attempts: int,
    stop_event: threading.Event,
) -> None:
    box = MySQLConnectionBox(stats.node_dsn)
    if not box.connect(attempts=10, delay=0.5):
        stats.other_errors += 1
        return
    try:
        stats.node_label = "/".join(_node_info(box))
    except Exception:
        pass

    while not stop_event.is_set() and time.monotonic() < deadline:
        retries_this_op = 0
        try:
            assert box.conn is not None

            def update_hot_row() -> None:
                nonlocal retries_this_op  # noqa: B023
                assert box.conn is not None
                with box.conn.cursor() as cur:
                    cur.execute(
                        "UPDATE demo SET payload = %s, ts = CURRENT_TIMESTAMP(6) WHERE id = %s",
                        (f"w{stats.worker_id}-{time.monotonic_ns()}", row_id),
                    )

            def on_retry(_attempt: int, exc: BaseException, _delay: float) -> None:
                nonlocal retries_this_op
                retries_this_op += 1
                if _errno(exc) == ERR_DEADLOCK:
                    stats.deadlocks += 1
                elif _errno(exc) == ERR_LOCK_WAIT_TIMEOUT:
                    stats.lock_timeouts += 1

            retry_with_backoff(
                update_hot_row, max_attempts=max_attempts, on_retry=on_retry
            )
            stats.successes += 1
            stats.retry_counts[retries_this_op] += 1
        except Exception as exc:
            eno = _errno(exc)
            if eno == ERR_DEADLOCK:
                stats.deadlocks += 1
            elif eno == ERR_LOCK_WAIT_TIMEOUT:
                stats.lock_timeouts += 1
            else:
                stats.other_errors += 1
            if is_connection_error(exc):
                box.close()
                box.connect(attempts=2, delay=0.2)
    box.close()


def run_galera_bfa(
    node1_dsn: str,
    node2_dsn: str,
    duration: float,
    workers: int,
    row_id: int,
    max_attempts: int,
    console: Console,
) -> None:
    console.print(
        f"[bold]BFA-Demo[/bold]  workers={workers}  duration={duration}s  "
        f"hot-row id={row_id}  max_attempts={max_attempts}"
    )
    console.print(
        f"  node1: {node1_dsn}\n  node2: {node2_dsn}\n"
        "  Retry-Pattern: exp. Backoff + Jitter auf Errno 1213/1205 (Report §VI)."
    )

    # Schema + Hot-Row sicherstellen
    seed = MySQLConnectionBox(node1_dsn)
    if not seed.connect(attempts=10, delay=1.0):
        console.print(f"[red]node1 unerreichbar: {seed.last_error}[/red]")
        return
    _ensure_demo_schema(seed)
    seed.close()

    dsns = [node1_dsn, node2_dsn]
    stats_list: list[BfaWorkerStats] = [
        BfaWorkerStats(worker_id=i, node_dsn=dsns[i % 2]) for i in range(workers)
    ]
    stop_event = threading.Event()
    deadline = time.monotonic() + duration
    threads: list[threading.Thread] = []
    for s in stats_list:
        t = threading.Thread(
            target=_bfa_worker,
            args=(s, deadline, row_id, max_attempts, stop_event),
            daemon=True,
        )
        t.start()
        threads.append(t)

    last_render = 0.0
    with Live(
        _render_bfa_table(stats_list), console=console, refresh_per_second=2
    ) as live:
        while time.monotonic() < deadline:
            time.sleep(0.5)
            if time.monotonic() - last_render >= 0.5:
                live.update(_render_bfa_table(stats_list))
                last_render = time.monotonic()
        stop_event.set()

    for t in threads:
        t.join(timeout=5.0)

    console.print()
    console.print(_render_bfa_summary(stats_list, duration))


def _render_bfa_table(stats_list: list[BfaWorkerStats]) -> Table:
    t = Table(show_header=True, header_style="bold cyan", title="Galera BFA Live")
    t.add_column("worker", justify="right")
    t.add_column("node", width=20)
    t.add_column("commits", justify="right", style="green")
    t.add_column("1213 (BFA)", justify="right", style="yellow")
    t.add_column("1205 (LWT)", justify="right", style="yellow")
    t.add_column("other err", justify="right", style="red")
    t.add_column("max retries seen", justify="right")
    for s in stats_list:
        max_retries_seen = max(s.retry_counts.keys()) if s.retry_counts else 0
        t.add_row(
            str(s.worker_id),
            s.node_label,
            str(s.successes),
            str(s.deadlocks),
            str(s.lock_timeouts),
            str(s.other_errors),
            str(max_retries_seen),
        )
    return t


def _render_bfa_summary(stats_list: list[BfaWorkerStats], duration: float) -> Table:
    total_commits = sum(s.successes for s in stats_list)
    total_bfa = sum(s.deadlocks for s in stats_list)
    total_lwt = sum(s.lock_timeouts for s in stats_list)
    total_other = sum(s.other_errors for s in stats_list)
    throughput = total_commits / duration if duration > 0 else 0

    # Histogram aller Retry-Counts
    hist: Counter[int] = Counter()
    for s in stats_list:
        hist.update(s.retry_counts)

    t = Table(show_header=True, header_style="bold green", title="BFA-Zusammenfassung")
    t.add_column("Metrik")
    t.add_column("Wert", justify="right")
    t.add_row("Erfolgreiche Commits (nach Retry)", str(total_commits))
    t.add_row("Brute-Force-Aborts (1213)", str(total_bfa))
    t.add_row("Lock-Wait-Timeouts (1205)", str(total_lwt))
    t.add_row("Andere Fehler", str(total_other))
    t.add_row("Throughput", f"{throughput:.1f} updates/s")
    t.add_row("Retry-Histogramm (Versuche-bis-Erfolg)", _format_histogram(hist))
    t.add_row("Per-Node-Verteilung", _format_per_node(stats_list))
    return t


def _format_histogram(hist: Counter[int]) -> str:
    if not hist:
        return "(leer)"
    return ", ".join(f"{k}r={v}" for k, v in sorted(hist.items()) if v > 0)


def _format_per_node(stats_list: list[BfaWorkerStats]) -> str:
    by_node: Counter[str] = Counter()
    for s in stats_list:
        by_node[s.node_label] += s.successes
    return ", ".join(f"{k}={v}" for k, v in by_node.items() if k != "?")


# --- click-Wrapper -----------------------------------------------------------------


@click.command("galera-write")
@click.option(
    "--dsn",
    envvar="PG_HA_GALERA_DSN",
    default="mysql://app:app@localhost:33060/appdb",
    show_default=True,
)
@click.option(
    "--duration", default=0.0, show_default=True, help="Sekunden; 0 = endlos."
)
@click.option("--interval-ms", default=50, show_default=True)
@click.option("--payload-size", default=64, show_default=True)
def write_cmd(dsn: str, duration: float, interval_ms: int, payload_size: int) -> None:
    """INSERT-Loop gegen Galera. Retryt 1213/1205 mit Backoff + Jitter."""
    run_galera_write(dsn, duration, interval_ms, payload_size, console=Console())


@click.command("galera-read")
@click.option(
    "--dsn",
    envvar="PG_HA_GALERA_DSN",
    default="mysql://app:app@localhost:33070/appdb",
    show_default=True,
)
@click.option(
    "--duration", default=0.0, show_default=True, help="Sekunden; 0 = endlos."
)
@click.option("--interval-ms", default=500, show_default=True)
@click.option(
    "--wsrep-sync-wait/--no-wsrep-sync-wait",
    default=False,
    show_default=True,
    help="SET SESSION wsrep_sync_wait=1 (Read-Causality, verhindert Stale Reads).",
)
def read_cmd(
    dsn: str, duration: float, interval_ms: int, wsrep_sync_wait: bool
) -> None:
    """SELECT-Loop gegen Galera-Read-Pool, zeigt antwortenden Node."""
    run_galera_read(dsn, duration, interval_ms, wsrep_sync_wait, console=Console())


@click.command("galera-failover-test")
@click.option(
    "--dsn",
    envvar="PG_HA_GALERA_DSN",
    default="mysql://app:app@localhost:33060/appdb",
    show_default=True,
)
@click.option("--duration", default=120.0, show_default=True)
@click.option("--interval-ms", default=100, show_default=True)
def failover_test_cmd(dsn: str, duration: float, interval_ms: int) -> None:
    """Misst Galera-Failover-Zeit (HAProxy-clustercheck-Detection)."""
    run_galera_failover_test(dsn, duration, interval_ms, console=Console())


@click.command("galera-bfa")
@click.option(
    "--node1-dsn",
    default="mysql://app:app@localhost:33061/appdb",
    show_default=True,
    help="Direkter DSN auf node1 (HAProxy umgangen, damit Cross-Node-Konflikte entstehen).",
)
@click.option(
    "--node2-dsn",
    default="mysql://app:app@localhost:33062/appdb",
    show_default=True,
)
@click.option("--duration", default=30.0, show_default=True)
@click.option("--workers", default=8, show_default=True)
@click.option(
    "--row-id",
    default=1,
    show_default=True,
    help="Primary-Key der Hot-Row, die alle Worker updaten.",
)
@click.option(
    "--max-attempts",
    default=8,
    show_default=True,
    help="Max Retry-Versuche pro Update.",
)
def bfa_cmd(
    node1_dsn: str,
    node2_dsn: str,
    duration: float,
    workers: int,
    row_id: int,
    max_attempts: int,
) -> None:
    """Brute-Force-Abort-Stresstest: parallele Updates auf eine Hot-Row.

    Spawnt --workers Threads, jeder verbindet round-robin auf node1/node2
    und updated dieselbe Row. Misst BFAs (Errno 1213), Lock-Wait-Timeouts
    (1205) und das Retry-Histogramm. Report §IV/BFAs.
    """
    run_galera_bfa(
        node1_dsn,
        node2_dsn,
        duration,
        workers,
        row_id,
        max_attempts,
        console=Console(),
    )
