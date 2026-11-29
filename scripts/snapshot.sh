#!/usr/bin/env bash
# Creates a crash-consistent LVM snapshot of vg_db/lv_db (/data/db).
set -euo pipefail

VG="vg_db"
LV="lv_db"
SNAP_NAME="lv_db_snap"
SNAP_SIZE="5G"
COMPOSE_FILE="/opt/app/compose/docker-compose.yml"
ENV_FILE="/run/app-secrets.env"

[[ "${EUID}" -eq 0 ]] || { echo "ERROR: Run as root (sudo)." >&2; exit 1; }
lvs "${VG}/${LV}" &>/dev/null || { echo "ERROR: ${VG}/${LV} not found." >&2; exit 1; }

if lvs "${VG}/${SNAP_NAME}" &>/dev/null; then
  lvremove -f "${VG}/${SNAP_NAME}"
fi

DB_CID=$(docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" ps -q db 2>/dev/null || true)
if [[ -n "${DB_CID}" ]]; then
  docker exec "${DB_CID}" psql -U raguser -d ragdb -c "CHECKPOINT;"
fi

lvcreate --snapshot --name "${SNAP_NAME}" --size "${SNAP_SIZE}" "${VG}/${LV}"
lvs "${VG}/${SNAP_NAME}"
