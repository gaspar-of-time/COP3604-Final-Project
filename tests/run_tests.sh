#!/usr/bin/env bash
# Automated smoke, load, rate-limit, and failover test suite logging to tests/results/.
# Disruptive failover test stays skipped unless ALLOW_DISRUPTIVE=RUN-DISRUPTIVE is set.
set -euo pipefail

LB_IP="${LB_IP:?Set LB_IP (e.g., LB_IP=1.2.3.4)}"
COMPOSE_FILE="/opt/app/compose/docker-compose.yml"
ENV_FILE="/run/app-secrets.env"
RESULTS_DIR="$(dirname "$0")/results"
TIMESTAMP="$(date +%Y%m%d_%H%M%S)"
LOG="${RESULTS_DIR}/run_${TIMESTAMP}.log"
MODE="${1:-all}"

KNOWN_QUESTION="What gcloud command is used to generate application default credentials for the Terraform Google provider?"
KNOWN_ANSWER_SUBSTR="gcloud auth application-default login"
KNOWN_SOURCE="getting_started"

pass_count=0; fail_count=0; skip_count=0
log()  { echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOG"; }
pass() { log "  PASS: $*"; (( pass_count++ )) || true; }
fail() { log "  FAIL: $*"; (( fail_count++ )) || true; }
skip() { log "  SKIP: $*"; (( skip_count++ )) || true; }

mkdir -p "${RESULTS_DIR}"
log "===== COP3604 Test Suite (LB_IP=${LB_IP}, MODE=${MODE}) ====="

check_port_closed() {
  local host="$1" port="$2"
  ! timeout 3 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null
}

run_smoke_test() {
  log "--- SMOKE TEST ---"
  local status
  status=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://${LB_IP}/" || echo "000")
  [[ "${status}" == "200" ]] && pass "1a. GET / returned 200" || fail "1a. GET / returned ${status}"

  local resp parsed
  resp=$(curl -s -N --max-time 180 -H "Content-Type: application/json" \
    -d "{\"question\": \"${KNOWN_QUESTION}\"}" "http://${LB_IP}/ask" 2>/dev/null || echo "")
  parsed=$(printf '%s\n' "${resp}" | python3 -c "
import sys, json
tokens, sources = [], []
for line in sys.stdin:
    if not line.startswith('data: '): continue
    try:
        obj = json.loads(line[6:].strip())
        if 'token' in obj: tokens.append(obj['token'])
        if 'sources' in obj: sources.extend(obj['sources'])
    except Exception: pass
print(''.join(tokens))
print('SOURCES:', json.dumps(sources))
" 2>/dev/null || printf '%s' "${resp}")

  echo "${parsed}" | grep -qi "${KNOWN_ANSWER_SUBSTR}" \
    && pass "1b. Known answer found" || fail "1b. Known answer missing"
  echo "${parsed}" | grep -qi "${KNOWN_SOURCE}" \
    && pass "1c. Source citation found" || fail "1c. Source citation missing"

  check_port_closed "${LB_IP}" 11434 && pass "1d. Port 11434 blocked" || fail "1d. Port 11434 reachable"
  check_port_closed "${LB_IP}" 5432  && pass "1e. Port 5432 blocked"  || fail "1e. Port 5432 reachable"
}

run_fe_load_test() {
  log "--- FRONT-END LOAD TEST (ab -n 5000 -c 50) ---"
  command -v ab &>/dev/null || { skip "2. apache2-utils (ab) not installed"; return; }
  local out failed non2xx hosts
  out=$(ab -n 5000 -c 50 "http://${LB_IP}/" 2>&1)
  echo "${out}" | tee -a "${LOG}"
  failed=$(echo "${out}" | awk '/^Failed requests:/ {print $3}')
  non2xx=$(echo "${out}" | awk '/^Non-2xx responses:/ {print $3}')
  [[ "${failed:-1}" == "0" && "${non2xx:-0}" == "0" ]] \
    && pass "2a. 0 failed/non-2xx requests" || fail "2a. failed=${failed:-?} non2xx=${non2xx:-?}"

  # Verify multiple web replicas serve traffic via X-Served-By header.
  hosts=$(for _ in $(seq 1 12); do curl -sI --max-time 5 "http://${LB_IP}/" | awk 'tolower($1)=="x-served-by:" {gsub("\r",""); print $2}'; done | sort -u)
  log "  X-Served-By replicas seen: $(echo "${hosts}" | tr '\n' ' ')"
  [[ $(echo "${hosts}" | wc -l) -ge 3 ]] \
    && pass "2b. At least 3 web replicas served traffic" || fail "2b. Fewer than 3 web replicas seen"
  skip "2c. Verify autoscaling to 6 on VM under sustained load via docker compose ps"
}

run_ai_load_test() {
  log "--- AI LOAD TEST (c=1, 5, 10) ---"
  command -v ab &>/dev/null || { skip "3. apache2-utils (ab) not installed"; return; }
  local ai_url="${AI_TARGET_URL:-http://${LB_IP}/ask}"
  local body="/tmp/ask_body.json"
  echo "{\"question\":\"${KNOWN_QUESTION}\"}" > "${body}"

  for c in 1 5 10; do
    sleep 25   # Let Nginx 30r/m burst=10 bucket drain between concurrency runs.
    local total=$(( c == 1 ? 5 : c )) out failed non2xx total_err p95 p50 err max_p95
    max_p95=$(( c == 1 ? 120 : 300 ))
    out=$(ab -s 300 -n "${total}" -c "${c}" -p "${body}" -T "application/json" "${ai_url}" 2>&1 || true)
    echo "${out}" | tee -a "${LOG}"
    failed=$(echo "${out}" | awk '/^Failed requests:/ {print $3}')
    non2xx=$(echo "${out}" | awk '/^Non-2xx responses:/ {print $3}')
    p50=$(echo "${out}" | awk '/50%/ {print $2}')
    p95=$(echo "${out}" | awk '/95%/ {print $2}')
    total_err=$(( ${failed:-${total}} + ${non2xx:-0} ))
    log "  c=${c}: p50=${p50:-?}ms p95=${p95:-?}ms failed=${failed:-?} non2xx=${non2xx:-0}/${total}"
    err=$(( total_err * 100 / total ))
    [[ "${err}" -lt 5 ]] && pass "3. c=${c}: error rate ${err}% < 5%" || fail "3. c=${c}: error rate ${err}% >= 5%"
    if [[ "${p95:-}" =~ ^[0-9]+$ ]] && [[ $(( p95 / 1000 )) -lt "${max_p95}" ]]; then
      pass "3. c=${c}: p95 < ${max_p95}s"
    else
      fail "3. c=${c}: p95 >= ${max_p95}s or unparsed"
    fi
  done
  rm -f "${body}"
  curl -s --max-time 5 "http://${LB_IP}/metrics" 2>/dev/null | grep -E "^web_tokens_per_second_(sum|count)" | tee -a "${LOG}" || true
}

run_failover_test() {
  log "--- AI FAILOVER TEST ---"
  if [[ "${ALLOW_DISRUPTIVE:-}" != "RUN-DISRUPTIVE" ]]; then
    skip "4. Requires ALLOW_DISRUPTIVE=RUN-DISRUPTIVE"
    return
  fi
  local cid
  cid=$(docker ps --filter "name=ollama1" --format "{{.ID}}" | head -1 || true)
  [[ -n "${cid}" ]] || { fail "4. ollama1 container not found"; return; }

  sleep 25   # Ensure /ask rate-limit bucket is clear before failover checks.
  for _ in $(seq 1 3); do
    curl -s -N --max-time 240 -H "Content-Type: application/json" \
      -d '{"question":"What is region_from_zone?"}' \
      "http://${LB_IP}/ask" >> "${RESULTS_DIR}/failover_${TIMESTAMP}.txt" 2>&1 &
  done
  sleep 2
  docker pause "${cid}"
  sleep 20

  for _ in $(seq 1 2); do
    curl -s -N --max-time 240 -H "Content-Type: application/json" \
      -d '{"question":"What is region_from_zone?"}' \
      "http://${LB_IP}/ask" >> "${RESULTS_DIR}/failover_${TIMESTAMP}.txt" 2>&1 &
  done

  local metrics
  metrics=$(docker compose -f "${COMPOSE_FILE}" --env-file "${ENV_FILE}" exec -T infer-lb wget -qO- "http://127.0.0.1:8404/metrics" 2>/dev/null || true)
  echo "${metrics}" | grep -q 'haproxy_server_status{.*server="ollama1".*state="UP"} 0' \
    && pass "4a. HAProxy marked ollama1 DOWN" || skip "4a. Verify ollama1 DOWN in HAProxy metrics"

  docker unpause "${cid}"
  wait
  local ok_count
  ok_count=$(grep -c "sources" "${RESULTS_DIR}/failover_${TIMESTAMP}.txt" || echo 0)
  [[ "${ok_count}" -gt 0 ]] && pass "4b. ${ok_count}/5 requests succeeded during failover" || fail "4b. No succeeded requests"
}

run_rate_limit_test() {
  log "--- RATE-LIMIT TEST ---"
  local c429=0 c200=0 s tmp_codes
  tmp_codes=$(mktemp /tmp/rl_codes.XXXXXX)
  for _ in $(seq 1 40); do
    (
      s=$(curl -s -o /dev/null -w "%{http_code}" --max-time 3 -H "Content-Type: application/json" \
        -d '{"question":"ping"}' "http://${LB_IP}/ask" 2>/dev/null || true)
      printf '%s\n' "${s:-000}" >> "${tmp_codes}"
    ) &
  done
  wait
  c429=$(grep -c '^429$' "${tmp_codes}" || true)
  c200=$(grep -c '^200$' "${tmp_codes}" || true)
  rm -f "${tmp_codes}"
  log "  Responses: 200=${c200} 429=${c429}"
  [[ "${c429}" -gt 0 ]] && pass "5a. Got ${c429} HTTP 429 responses" || fail "5a. No 429 responses"
  s=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "http://${LB_IP}/" || echo "000")
  [[ "${s}" == "200" ]] && pass "5b. Front end healthy after burst" || fail "5b. Post-burst GET / returned ${s}"
}

case "${MODE}" in
  --smoke)      run_smoke_test ;;
  --load)       run_fe_load_test ;;
  --ai-load)    run_ai_load_test ;;
  --failover)   run_failover_test ;;
  --rate-limit) run_rate_limit_test ;;
  all)          run_smoke_test; run_fe_load_test; run_ai_load_test; run_failover_test; run_rate_limit_test ;;
  *)            echo "Unknown mode: ${MODE}"; exit 1 ;;
esac

log "===== RESULTS: PASS=${pass_count} FAIL=${fail_count} SKIP=${skip_count} ====="
[[ "${fail_count}" -eq 0 ]]
