#!/usr/bin/env bash
# Idempotent VM boot script that configures LVM storage, syncs app code, writes secrets, and starts containers.
set -euo pipefail

METADATA_URL="http://metadata.google.internal/computeMetadata/v1"
APP_DIR="/opt/app"
COMPOSE_DIR="${APP_DIR}/compose"
COMPOSE_FILE="${COMPOSE_DIR}/docker-compose.yml"
SECRETS_FILE="/run/app-secrets.env"

log_doing() {
  printf '[%s] DOING: %s\n' "$(date -Is)" "$1"
}

log_skip() {
  printf '[%s] SKIP: %s already configured\n' "$(date -Is)" "$1"
}

resolve_gce_disk() {
  local disk_name="$1"
  local by_id_exact="/dev/disk/by-id/${disk_name}"
  local by_id_prefixed="/dev/disk/by-id/google-${disk_name}"
  local attempt
  for attempt in $(seq 1 30); do
    if [ -e "$by_id_exact" ]; then
      readlink -f "$by_id_exact"
      return 0
    elif [ -e "$by_id_prefixed" ]; then
      readlink -f "$by_id_prefixed"
      return 0
    fi
    sleep 1
  done
  printf '[%s] ERROR: disk %s not found under /dev/disk/by-id\n' "$(date -Is)" "$disk_name" >&2
  return 1
}

ensure_fstab_entry() {
  local dev="$1"
  local mount_point="$2"
  local uuid fstype

  uuid=$(blkid -s UUID -o value "$dev")
  fstype=$(blkid -s TYPE -o value "$dev")
  if [ -z "$fstype" ]; then
    fstype="ext4"
  fi

  if grep -qE "^UUID=${uuid}[[:space:]]" /etc/fstab; then
    log_skip "/etc/fstab entry for ${mount_point}"
  else
    log_doing "add ${mount_point} (UUID=${uuid}) to /etc/fstab"
    printf 'UUID=%s %s %s defaults,nofail 0 2\n' "$uuid" "$mount_point" "$fstype" >> /etc/fstab
  fi
}

ensure_secret_version() {
  local project_id="$1"
  local token="$2"
  local secret_id="$3"
  local http_code body_file random_pw b64_pw payload

  if command -v gcloud >/dev/null 2>&1; then
    if gcloud secrets versions access latest --secret="${secret_id}" --project="${project_id}" >/dev/null 2>&1; then
      log_skip "secret ${secret_id} version"
      return 0
    fi
    log_doing "generate and add version for secret ${secret_id}"
    random_pw=$(dd if=/dev/urandom bs=512 count=1 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-24)
    if [ "${#random_pw}" -ne 24 ]; then
      printf '[%s] ERROR: failed to generate 24-char secret for %s\n' "$(date -Is)" "$secret_id" >&2
      return 1
    fi
    printf '%s' "$random_pw" | gcloud secrets versions add "${secret_id}" --project="${project_id}" --data-file=- >/dev/null
    unset random_pw
    return 0
  fi

  body_file=$(mktemp /tmp/sm-resp.XXXXXX)
  http_code=$(curl -sS -o "$body_file" -w '%{http_code}' -H "Authorization: Bearer ${token}" \
    "https://secretmanager.googleapis.com/v1/projects/${project_id}/secrets/${secret_id}/versions/latest:access")

  if [ "$http_code" = "200" ]; then
    rm -f "$body_file"
    log_skip "secret ${secret_id} version"
  elif [ "$http_code" = "404" ] || [ "$http_code" = "400" ]; then
    rm -f "$body_file"
    log_doing "generate and add version for secret ${secret_id}"
    random_pw=$(dd if=/dev/urandom bs=512 count=1 2>/dev/null | tr -dc 'A-Za-z0-9' | cut -c1-24)
    if [ "${#random_pw}" -ne 24 ]; then
      printf '[%s] ERROR: failed to generate 24-char secret for %s\n' "$(date -Is)" "$secret_id" >&2
      return 1
    fi
    b64_pw=$(printf '%s' "$random_pw" | base64 -w0)
    payload=$(jq -n --arg data "$b64_pw" '{payload: {data: $data}}')
    body_file=$(mktemp /tmp/sm-add.XXXXXX)
    http_code=$(printf '%s' "$payload" | curl -sS -o "$body_file" -w '%{http_code}' -X POST \
      -H "Authorization: Bearer ${token}" \
      -H "Content-Type: application/json" \
      --data-binary @- \
      "https://secretmanager.googleapis.com/v1/projects/${project_id}/secrets/${secret_id}:addVersion")
    unset random_pw b64_pw payload
    if [ "$http_code" != "200" ]; then
      printf '[%s] ERROR: Secret Manager addVersion for %s failed (HTTP %s): %s\n' "$(date -Is)" "$secret_id" "$http_code" "$(cat "$body_file")" >&2
      rm -f "$body_file"
      return 1
    fi
    rm -f "$body_file"
  else
    printf '[%s] ERROR: Secret Manager access for %s failed (HTTP %s): %s\n' "$(date -Is)" "$secret_id" "$http_code" "$(cat "$body_file")" >&2
    rm -f "$body_file"
    return 1
  fi
}

fetch_secret_value() {
  local project_id="$1"
  local token="$2"
  local secret_id="$3"
  local access_json

  if command -v gcloud >/dev/null 2>&1; then
    gcloud secrets versions access latest --secret="${secret_id}" --project="${project_id}"
    return 0
  fi

  access_json=$(curl -fsS -H "Authorization: Bearer ${token}" \
    "https://secretmanager.googleapis.com/v1/projects/${project_id}/secrets/${secret_id}/versions/latest:access")
  printf '%s' "$access_json" | jq -r '.payload.data' | base64 -d
}

# Install base tools and Docker only when missing to keep boots idempotent.
need_base_pkgs=false
for bin in pvs jq curl unzip; do
  if ! command -v "$bin" >/dev/null 2>&1; then
    need_base_pkgs=true
    break
  fi
done

need_docker=false
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1; then
  need_docker=true
fi

if [ "$need_base_pkgs" = false ] && [ "$need_docker" = false ]; then
  log_skip "Docker Engine, Compose plugin, lvm2, jq, curl, and unzip"
else
  log_doing "install missing packages and Docker Engine"
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -y
  apt-get install -y ca-certificates curl gnupg jq lvm2 unzip

  if [ "$need_docker" = true ]; then
    install -m 0755 -d /etc/apt/keyrings
    if [ ! -f /etc/apt/keyrings/docker.asc ]; then
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc
      chmod a+r /etc/apt/keyrings/docker.asc
    fi
    # shellcheck disable=SC1091
    . /etc/os-release
    arch=$(dpkg --print-architecture)
    printf 'deb [arch=%s signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu %s stable\n' \
      "$arch" "$VERSION_CODENAME" > /etc/apt/sources.list.d/docker.list
    apt-get update -y
    apt-get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    systemctl enable --now docker
  fi
fi

# Provision vg_db/lv_db on data-disk, leaving remaining VG space free for LVM snapshots.
data_dev=$(resolve_gce_disk "google-data-disk")

if pvs "$data_dev" >/dev/null 2>&1; then
  log_skip "PV on ${data_dev}"
else
  log_doing "create PV on ${data_dev}"
  pvcreate "$data_dev"
fi

if vgs vg_db >/dev/null 2>&1; then
  log_skip "VG vg_db"
else
  log_doing "create VG vg_db on ${data_dev}"
  vgcreate vg_db "$data_dev"
fi

if lvs vg_db/lv_db >/dev/null 2>&1; then
  log_skip "LV vg_db/lv_db"
else
  log_doing "create 10G LV lv_db in vg_db (leaving remainder free for snapshots)"
  lvcreate -L 10G -n lv_db vg_db
fi

if [ -n "$(blkid -o value -s TYPE /dev/vg_db/lv_db 2>/dev/null || true)" ]; then
  log_skip "ext4 filesystem on /dev/vg_db/lv_db"
else
  log_doing "format /dev/vg_db/lv_db as ext4"
  mkfs.ext4 -F /dev/vg_db/lv_db
fi

mkdir -p /data/db
if mountpoint -q /data/db; then
  log_skip "/data/db mount"
else
  log_doing "mount /dev/vg_db/lv_db at /data/db"
  mount /dev/vg_db/lv_db /data/db
fi

if [ -d /data/db/pgdata ]; then
  log_skip "/data/db/pgdata directory"
else
  log_doing "create /data/db/pgdata"
  mkdir -p /data/db/pgdata
fi

# Activate pre-staged vg_models and mount /models.
resolve_gce_disk "google-models-disk" >/dev/null
udevadm settle || true
pvscan --cache >/dev/null 2>&1 || true

lv_active_state=$(lvs --noheadings -o lv_active vg_models/lv_models 2>/dev/null | tr -d '[:space:]' || true)
if [ "$lv_active_state" = "active" ]; then
  log_skip "VG vg_models activation"
else
  log_doing "activate VG vg_models"
  vgchange -ay vg_models
fi

mkdir -p /models
if mountpoint -q /models; then
  log_skip "/models mount"
else
  log_doing "mount /dev/vg_models/lv_models at /models"
  mount /dev/vg_models/lv_models /models
fi

# Persist both LVM mounts by UUID with nofail so missing disks never stall boot.
ensure_fstab_entry /dev/vg_db/lv_db /data/db
ensure_fstab_entry /dev/vg_models/lv_models /models

# Sync application archive to /opt/app via GCS REST API without requiring gcloud.
project_id=$(curl -fsS -H "Metadata-Flavor: Google" "${METADATA_URL}/project/project-id")
access_token=$(curl -fsS -H "Metadata-Flavor: Google" "${METADATA_URL}/instance/service-accounts/default/token" | jq -r '.access_token')
archive_bucket=$(curl -fsS -H "Metadata-Flavor: Google" "${METADATA_URL}/instance/attributes/app_archive_bucket")
archive_object=$(curl -fsS -H "Metadata-Flavor: Google" "${METADATA_URL}/instance/attributes/app_archive_object")
archive_md5=$(curl -fsS -H "Metadata-Flavor: Google" "${METADATA_URL}/instance/attributes/app_archive_md5")

mkdir -p "$APP_DIR"
code_updated=false
current_md5=""
if [ -f "${APP_DIR}/.archive_md5" ]; then
  current_md5=$(tr -d '[:space:]' < "${APP_DIR}/.archive_md5")
fi

if [ "$current_md5" = "$archive_md5" ]; then
  log_skip "application archive sync in ${APP_DIR}"
else
  log_doing "download and extract ${archive_object} to ${APP_DIR}"
  encoded_object=$(jq -rn --arg obj "$archive_object" '$obj | @uri')
  tmp_zip=$(mktemp /tmp/app-src.XXXXXX.zip)
  curl -fsS -H "Authorization: Bearer ${access_token}" \
    "https://storage.googleapis.com/storage/v1/b/${archive_bucket}/o/${encoded_object}?alt=media" \
    -o "$tmp_zip"
  unzip -oq "$tmp_zip" -d "$APP_DIR"
  rm -f "$tmp_zip"
  if [ -d "${APP_DIR}/scripts" ]; then
    chmod +x "${APP_DIR}/scripts/"*.sh 2>/dev/null || true
  fi
  printf '%s\n' "$archive_md5" > "${APP_DIR}/.archive_md5"
  code_updated=true
fi

# Generate missing Secret Manager versions and write root-only /run/app-secrets.env.
ensure_secret_version "$project_id" "$access_token" "db-password"
ensure_secret_version "$project_id" "$access_token" "grafana-password"

db_pw=$(fetch_secret_value "$project_id" "$access_token" "db-password")
grafana_pw=$(fetch_secret_value "$project_id" "$access_token" "grafana-password")

tmp_secrets=$(mktemp /run/app-secrets.env.XXXXXX)
chmod 600 "$tmp_secrets"
printf 'DB_PASSWORD=%s\nGRAFANA_PASSWORD=%s\n' "$db_pw" "$grafana_pw" > "$tmp_secrets"
unset db_pw grafana_pw

if [ -f "$SECRETS_FILE" ] && cmp -s "$tmp_secrets" "$SECRETS_FILE" && [ "$(stat -c '%a' "$SECRETS_FILE")" = "600" ]; then
  rm -f "$tmp_secrets"
  log_skip "${SECRETS_FILE}"
else
  log_doing "write ${SECRETS_FILE} (chmod 600)"
  mv -f "$tmp_secrets" "$SECRETS_FILE"
  chmod 600 "$SECRETS_FILE"
fi

# Start or update Compose stack; Docker build cache makes this a no-op when unchanged.
if [ ! -f "$COMPOSE_FILE" ]; then
  printf '[%s] ERROR: %s not found\n' "$(date -Is)" "$COMPOSE_FILE" >&2
  exit 1
fi

expected_services=$(docker compose --env-file "$SECRETS_FILE" -f "$COMPOSE_FILE" config --services | sort -u)
running_services=$(docker compose --env-file "$SECRETS_FILE" -f "$COMPOSE_FILE" ps --status running --services | sort -u || true)

if [ "$code_updated" = false ] && [ -n "$expected_services" ] && [ "$expected_services" = "$running_services" ]; then
  log_skip "docker compose stack"
else
  log_doing "start/update docker compose stack"
  (
    cd "$COMPOSE_DIR"
    docker compose --env-file "$SECRETS_FILE" up -d --build
  )
fi

# Wait for Postgres readiness, then run ingestion only if chunks is missing or empty.
pg_ready=false
for _ in $(seq 1 60); do
  if docker compose --env-file "$SECRETS_FILE" -f "$COMPOSE_FILE" exec -T db \
    pg_isready -U raguser -d ragdb >/dev/null 2>&1; then
    pg_ready=true
    break
  fi
  sleep 2
done

if [ "$pg_ready" = false ]; then
  printf '[%s] ERROR: Postgres did not become ready in time\n' "$(date -Is)" >&2
  exit 1
fi

chunk_count=$(docker compose --env-file "$SECRETS_FILE" -f "$COMPOSE_FILE" exec -T db \
  sh -c 'PGPASSWORD="$POSTGRES_PASSWORD" psql -U raguser -d ragdb -tAc "SELECT CASE WHEN to_regclass('\''public.chunks'\'') IS NULL THEN -1 ELSE (SELECT count(*) FROM public.chunks) END;"' 2>/dev/null || echo "-1")
chunk_count=$(printf '%s' "$chunk_count" | tr -d '[:space:]')

if [ -z "$chunk_count" ] || [ "$chunk_count" = "-1" ] || [ "$chunk_count" = "0" ]; then
  log_doing "run RAG ingestion container"
  docker compose --env-file "$SECRETS_FILE" -f "$COMPOSE_FILE" --profile ingest run --rm ingest
else
  log_skip "RAG ingestion (${chunk_count} rows in chunks)"
fi

# Install and enable the web autoscaler systemd service if not already active.
unit_src="${APP_DIR}/scripts/autoscaler.service"
unit_dst="/etc/systemd/system/autoscaler.service"

if [ -f "$unit_dst" ] && cmp -s "$unit_src" "$unit_dst" \
  && systemctl is-enabled --quiet autoscaler.service \
  && systemctl is-active --quiet autoscaler.service; then
  log_skip "autoscaler.service"
else
  log_doing "install and enable autoscaler.service"
  chmod +x "${APP_DIR}/scripts/autoscaler.sh"
  cp -f "$unit_src" "$unit_dst"
  systemctl daemon-reload
  systemctl enable --now autoscaler.service
fi
