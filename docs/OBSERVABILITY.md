# Observability Guide

## Accessing Grafana & Prometheus via IAP Tunnel

Grafana (`127.0.0.1:3000`) and Prometheus (`127.0.0.1:9090`) bind only to localhost on the VM. Tunnel over IAP:

```bash
gcloud compute ssh ai-app-vm --zone=us-central1-a --tunnel-through-iap -- -L 3000:localhost:3000 -L 9090:localhost:9090
```

- **Grafana:** http://localhost:3000 (user `admin`; password from `gcloud secrets versions access latest --secret=grafana-password`)
- **Prometheus:** http://localhost:9090/alerts

## Alert Rule & Scrape Targets

- **Alert (`InferenceReplicaDown`, critical):** fires when `sum(haproxy_server_status{proxy="ollama_back",state="UP"}) < 2` for `1m`.
- **Scrape Jobs:**
  - `web` (`dns_sd_configs` `web:8000`): web & `/ask` request rate, error rate, p50/p95 latency, TTFT, tokens/sec.
  - `infer-lb` (`infer-lb:8404/metrics`): HAProxy Ollama backend responses and replica UP/DOWN state.
  - `node-exporter` (`node-exporter:9100`): host CPU, memory, and `/host/data/db` + `/host/models` LVM usage.
