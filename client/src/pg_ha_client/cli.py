"""click-CLI: `app write`, `app read`, `app failover-test`, `app sync-probe`."""

from __future__ import annotations

import click
from rich.console import Console

from .failover_test import run_failover_test
from .reader import run_reader
from .sync_probe import run_sync_probe
from .writer import run_writer

DEFAULT_DSN = (
    "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"
)


@click.group(help="PostgreSQL HA Demo-Client")
def cli() -> None:
    pass


@cli.command()
@click.option(
    "--dsn",
    envvar="PG_HA_DSN",
    default=DEFAULT_DSN,
    show_default=True,
    help="libpq-DSN. Mehrere Hosts moeglich: host=h1,h2,h3 port=5432 ... target_session_attrs=read-write",
)
@click.option(
    "--duration", default=0.0, show_default=True, help="Sekunden; 0 = endlos."
)
@click.option(
    "--interval-ms", default=50, show_default=True, help="Pause zwischen Inserts."
)
@click.option("--payload-size", default=64, show_default=True, help="Bytes pro Insert.")
def write(dsn: str, duration: float, interval_ms: int, payload_size: int) -> None:
    """Schreibt fortlaufend in die `demo`-Tabelle."""
    run_writer(dsn, duration, interval_ms, payload_size, console=Console())


@cli.command()
@click.option(
    "--dsn",
    envvar="PG_HA_DSN",
    default="postgresql://app:app@localhost:55401/appdb?target_session_attrs=any",
    show_default=True,
)
@click.option(
    "--duration", default=0.0, show_default=True, help="Sekunden; 0 = endlos."
)
@click.option("--interval-ms", default=200, show_default=True)
def read(dsn: str, duration: float, interval_ms: int) -> None:
    """Liest fortlaufend; zeigt welche Backend-Node antwortet."""
    run_reader(dsn, duration, interval_ms, console=Console())


@cli.command("failover-test")
@click.option(
    "--dsn",
    envvar="PG_HA_DSN",
    default=DEFAULT_DSN,
    show_default=True,
)
@click.option("--duration", default=120.0, show_default=True)
@click.option("--interval-ms", default=100, show_default=True)
def failover_test(dsn: str, duration: float, interval_ms: int) -> None:
    """Misst Failover-Zeit zwischen erstem Fehler und erfolgreichem Recovery-Write."""
    run_failover_test(dsn, duration, interval_ms, console=Console())


@cli.command("sync-probe")
@click.option(
    "--dsn",
    envvar="PG_HA_DSN",
    default=DEFAULT_DSN,
    show_default=True,
)
@click.option(
    "--duration",
    default=0.0,
    show_default=True,
    help="Sekunden Monitoring nach Probe; 0 = nur Probe, dann beenden.",
)
@click.option("--interval-ms", default=2000, show_default=True)
def sync_probe(dsn: str, duration: float, interval_ms: int) -> None:
    """Testet synchronous_commit-Levels und zeigt pg_stat_replication."""
    run_sync_probe(dsn, duration, interval_ms, console=Console())


if __name__ == "__main__":
    cli()
