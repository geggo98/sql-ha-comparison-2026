FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates curl gnupg lsb-release procps tini cron rsync openssh-client iproute2 \
 && install -d /usr/share/postgresql-common/pgdg \
 && curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
        -o /usr/share/postgresql-common/pgdg/apt.postgresql.org.asc \
 && echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] \
        https://apt.postgresql.org/pub/repos/apt $(lsb_release -cs)-pgdg main" \
        > /etc/apt/sources.list.d/pgdg.list \
 && apt-get update \
 && apt-get install -y --no-install-recommends \
        barman barman-cli postgresql-client-17 \
 && rm -rf /var/lib/apt/lists/*

# Barman erwartet den Linux-User 'barman'; Paket legt ihn an. Wir nutzen ihn direkt.
RUN install -d -o barman -g barman -m 0750 /var/lib/barman /etc/barman.d /var/log/barman

# Eigener Entrypoint: render barman.conf, lege Slot an, starte cron + receive-wal als barman.
COPY entrypoint.sh /entrypoint.sh
RUN chmod 0755 /entrypoint.sh

ENTRYPOINT ["/usr/bin/tini", "--", "/entrypoint.sh"]
