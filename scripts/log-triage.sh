#!/usr/bin/env bash
# Extra Credit: read-only local-LLM log triage (redacts secrets/IPs, never executes LLM output).
set -euo pipefail

LINES="${1:-40}"
MODEL="qwen2.5:1.5b-instruct"
COMPOSE_FILE="/opt/app/compose/docker-compose.yml"
ENV_FILE="/run/app-secrets.env"

redact() {
  sed -E \
    -e 's/(DB_PASSWORD|GRAFANA_PASSWORD|POSTGRES_PASSWORD|GF_SECURITY_ADMIN_PASSWORD)[^[:space:]]*/\1=REDACTED/g' \
    -e 's/(password|passwd|secret|token|key|credential)[[:space:]]*[=:][[:space:]]*[^[:space:]]{6,}/\1=REDACTED/gi' \
    -e 's/([0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.)[0-9]{1,3}/\1XXX/g'
}

LOGS=$(
  echo "=== journalctl ==="
  journalctl -k -n "${LINES}" --no-pager 2>/dev/null | redact || echo "(journalctl unavailable)"
  for svc in lb web infer-lb ollama1 ollama2 db; do
    echo "=== docker logs: ${svc} ==="
    docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
      logs --no-log-prefix --tail="${LINES}" "${svc}" 2>/dev/null | redact || true
  done
)

SYSTEM_PROMPT="Summarize these incident logs with: 1. WHAT FAILED, 2. WHEN, 3. LIKELY CAUSE, 4. SUGGESTED NEXT STEP. Do not output executable commands."
PAYLOAD=$(jq -n --arg model "${MODEL}" --arg sys "${SYSTEM_PROMPT}" --arg usr "${LOGS}" \
  '{model: $model, stream: false, options: {num_ctx: 8192}, messages: [{role: "system", content: $sys}, {role: "user", content: $usr}]}')

# Port 11434 is internal-only on backend_net; query infer-lb via the running web container.
RESPONSE=$(printf '%s' "${PAYLOAD}" | docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" \
  exec -T web python3 -c "import sys, httpx; print(httpx.post('http://infer-lb:11434/api/chat', content=sys.stdin.buffer.read(), headers={'Content-Type':'application/json'}, timeout=120.0).text)")

echo "=== LOCAL LLM INCIDENT SUMMARY (READ-ONLY) ==="
printf '%s' "${RESPONSE}" | jq -r '.message.content // .error // "No response"'
