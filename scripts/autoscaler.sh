#!/usr/bin/env bash
# Polls running web container CPU every 15s and scales between 3 and 6 replicas.
# Scales up after 2 checks >60% CPU and down after 4 checks <20% CPU.
set -euo pipefail

COMPOSE_FILE="/opt/app/compose/docker-compose.yml"
ENV_FILE="/run/app-secrets.env"
LOG_FILE="/var/log/autoscaler.log"

MIN_REPLICAS=3
MAX_REPLICAS=6
POLL_INTERVAL=15
HIGH_THRESHOLD=60
LOW_THRESHOLD=20
HIGH_CHECKS_NEEDED=2
LOW_CHECKS_NEEDED=4

high_count=0
low_count=0

mkdir -p "$(dirname "$LOG_FILE")"

log_msg() {
  printf '[%s] %s\n' "$(date -Is)" "$1" >> "$LOG_FILE"
}

trap 'log_msg "INFO: autoscaler shutting down"; exit 0' TERM INT

log_msg "INFO: autoscaler started (min=${MIN_REPLICAS}, max=${MAX_REPLICAS}, poll=${POLL_INTERVAL}s)"

while true; do
  if [ ! -f "$COMPOSE_FILE" ] || [ ! -f "$ENV_FILE" ]; then
    log_msg "WARN: waiting for compose file or secrets file"
    sleep "$POLL_INTERVAL"
    continue
  fi

  mapfile -t web_ids < <(docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" ps --status running -q web 2>/dev/null || true)
  current_replicas=${#web_ids[@]}

  if [ "$current_replicas" -eq 0 ]; then
    log_msg "WARN: 0 running web containers found; skipping scale check"
    high_count=0
    low_count=0
    sleep "$POLL_INTERVAL"
    continue
  fi

  # Normalize CPUPerc against the 0.5 vCPU container limit so 0.5 cores = 100%.
  avg_cpu=$(docker stats --no-stream --format '{{.CPUPerc}}' "${web_ids[@]}" 2>/dev/null \
    | tr -d '%' \
    | awk '{ sum += $1 * 2; n++ } END { if (n > 0) printf "%.2f", sum / n; else print "0.00" }')

  if awk -v cpu="$avg_cpu" -v hi="$HIGH_THRESHOLD" 'BEGIN { exit !(cpu > hi) }'; then
    high_count=$((high_count + 1))
    low_count=0
    if [ "$high_count" -ge "$HIGH_CHECKS_NEEDED" ] && [ "$current_replicas" -lt "$MAX_REPLICAS" ]; then
      target=$((current_replicas + 1))
      log_msg "SCALE_UP: avg_cpu=${avg_cpu}% (> ${HIGH_THRESHOLD}% for ${high_count} checks), scaling web ${current_replicas} -> ${target}"
      if docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --scale "web=${target}" --no-recreate >/dev/null 2>&1; then
        high_count=0
      else
        log_msg "ERROR: failed to scale web to ${target}"
      fi
    else
      log_msg "CHECK: replicas=${current_replicas} avg_cpu=${avg_cpu}% high=${high_count}/${HIGH_CHECKS_NEEDED} low=${low_count}/${LOW_CHECKS_NEEDED} decision=hold"
    fi
  elif awk -v cpu="$avg_cpu" -v lo="$LOW_THRESHOLD" 'BEGIN { exit !(cpu < lo) }'; then
    low_count=$((low_count + 1))
    high_count=0
    if [ "$low_count" -ge "$LOW_CHECKS_NEEDED" ] && [ "$current_replicas" -gt "$MIN_REPLICAS" ]; then
      target=$((current_replicas - 1))
      log_msg "SCALE_DOWN: avg_cpu=${avg_cpu}% (< ${LOW_THRESHOLD}% for ${low_count} checks), scaling web ${current_replicas} -> ${target}"
      if docker compose --env-file "$ENV_FILE" -f "$COMPOSE_FILE" up -d --scale "web=${target}" --no-recreate >/dev/null 2>&1; then
        low_count=0
      else
        log_msg "ERROR: failed to scale web to ${target}"
      fi
    else
      log_msg "CHECK: replicas=${current_replicas} avg_cpu=${avg_cpu}% high=${high_count}/${HIGH_CHECKS_NEEDED} low=${low_count}/${LOW_CHECKS_NEEDED} decision=hold"
    fi
  else
    high_count=0
    low_count=0
    log_msg "CHECK: replicas=${current_replicas} avg_cpu=${avg_cpu}% high=0/${HIGH_CHECKS_NEEDED} low=0/${LOW_CHECKS_NEEDED} decision=hold"
  fi

  sleep "$POLL_INTERVAL"
done
