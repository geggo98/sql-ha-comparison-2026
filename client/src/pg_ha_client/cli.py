"""click-CLI: PG-Kommandos (write/read/failover-test/sync-probe) plus
Galera-Kommandos (galera-write/galera-read/galera-failover-test/galera-bfa)."""

from __future__ import annotations

import click
from rich.console import Console

from .failover_test import run_failover_test
from .galera import bfa_cmd, failover_test_cmd, read_cmd, write_cmd
from .reader import run_reader
from .sync_probe import run_sync_probe
from .writer import run_writer

DEFAULT_DSN = (
    "postgresql://app:app@localhost:55400/appdb?target_session_attrs=read-write"
)


@click.group(help="HA Demo-Client (Postgres + MariaDB Galera)")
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


# Galera-Kommandos sind eigenstaendige click.Commands aus galera.py.
cli.add_command(write_cmd)
cli.add_command(read_cmd)
cli.add_command(failover_test_cmd)
cli.add_command(bfa_cmd)


if __name__ == "__main__":
    cli()
