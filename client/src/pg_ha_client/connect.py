"""Verbindungs-Helfer mit Retry und Rollen-Probe."""

from __future__ import annotations

import time
from collections.abc import Iterator
from contextlib import contextmanager
from dataclasses import dataclass

import psycopg
from psycopg import Connection


@dataclass
class ServerInfo:
    in_recovery: bool
    server_addr: str | None
    server_port: int | None
    pg_version: str


def probe_server(conn: Connection) -> ServerInfo:
    with conn.cursor() as cur:
        cur.execute(
            "select pg_is_in_recovery(), inet_server_addr()::text, inet_server_port(), version()"
        )
        row = cur.fetchone()
        assert row is not None
        return ServerInfo(
            in_recovery=bool(row[0]),
            server_addr=row[1],
            server_port=row[2],
            pg_version=str(row[3]).split(" on ")[0],
        )


def open_conn(
    dsn: str, *, autocommit: bool = True, connect_timeout: int = 5
) -> Connection:
    """Oeffnet eine Verbindung. Setzt connect_timeout, falls nicht im DSN."""
    if "connect_timeout" not in dsn:
        sep = "&" if "?" in dsn else "?"
        dsn = f"{dsn}{sep}connect_timeout={connect_timeout}"
    # prepare_threshold=None deaktiviert psycopg-Prepared-Statements, die mit
    # pgcat-Transaction-Pooling kollidieren (Server-Connection-Multiplexing).
    return psycopg.connect(dsn, autocommit=autocommit, prepare_threshold=None)


@contextmanager
def reconnecting(dsn: str, *, autocommit: bool = True) -> Iterator["ConnectionBox"]:
    """Context-Manager: liefert ein Box-Objekt mit .conn, das beim Verbindungsverlust automatisch neu aufgebaut wird."""
    box = ConnectionBox(dsn, autocommit=autocommit)
    try:
        box.connect()
        yield box
    finally:
        box.close()


class ConnectionBox:
    """Haelt eine Verbindung; reconnect() macht einen neuen Versuch mit Backoff."""

    def __init__(self, dsn: str, *, autocommit: bool = True) -> None:
        self.dsn = dsn
        self.autocommit = autocommit
        self.conn: Connection | None = None
        self.last_error: BaseException | None = None
        self.reconnect_attempts = 0

    def connect(self, *, attempts: int = 1, delay: float = 0.5) -> bool:
        for i in range(attempts):
            try:
                self.conn = open_conn(self.dsn, autocommit=self.autocommit)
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
        if self.conn is None or self.conn.closed:
            return False
        try:
            with self.conn.cursor() as cur:
                cur.execute("select 1")
                cur.fetchone()
            return True
        except Exception as exc:
            self.last_error = exc
            return False
