-- Wird vom offiziellen mariadb:11.4-Entrypoint auf node1 beim Erst-Init
-- aus /docker-entrypoint-initdb.d/ ausgefuehrt. node2 bekommt die User
-- und Daten anschliessend via SST von node1.

-- SST-Account fuer mariabackup (Joiner authentifiziert sich damit am Donor).
CREATE USER IF NOT EXISTS 'sstuser'@'%' IDENTIFIED BY 'sstpass';
GRANT RELOAD, PROCESS, LOCK TABLES, BINLOG MONITOR ON *.* TO 'sstuser'@'%';

-- Account fuer das clustercheck-HTTP-Probe-Skript (lokal verwendet).
CREATE USER IF NOT EXISTS 'clustercheckuser'@'127.0.0.1' IDENTIFIED BY 'clustercheckpw!';
CREATE USER IF NOT EXISTS 'clustercheckuser'@'localhost' IDENTIFIED BY 'clustercheckpw!';
GRANT PROCESS ON *.* TO 'clustercheckuser'@'127.0.0.1';
GRANT PROCESS ON *.* TO 'clustercheckuser'@'localhost';

-- Demo-DB + App-User. MARIADB_DATABASE/MARIADB_USER aus dem env legen 'app' und
-- 'appdb' zwar selbst an, aber wir setzen die Tabelle und eine seed-Row hier.
CREATE DATABASE IF NOT EXISTS appdb;

CREATE TABLE IF NOT EXISTS appdb.demo (
    id      BIGINT NOT NULL AUTO_INCREMENT PRIMARY KEY,
    ts      TIMESTAMP(6) NOT NULL DEFAULT CURRENT_TIMESTAMP(6),
    payload TEXT
) ENGINE=InnoDB;

-- Seed-Row mit id=1 fuer die Hot-Row im BFA-Szenario J.
INSERT INTO appdb.demo (id, payload) VALUES (1, 'seed')
ON DUPLICATE KEY UPDATE payload = VALUES(payload);

FLUSH PRIVILEGES;
