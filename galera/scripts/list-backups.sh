#!/usr/bin/env bash
# Listet alle Full-Backups im backup-data-Volume.

source "$(dirname "${BASH_SOURCE[0]}")/_common.sh"

dc exec -T node2 bash -c "ls -1 /backup/ 2>/dev/null | grep -E '^full-' | sort"
