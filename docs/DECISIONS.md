# Architecture & Implementation Decisions

Contract followed by Terraform, Docker Compose, scripts, application code, monitoring, and tests.

## 1. GCP Compute & Storage

- **VM:** `ai-app-vm` (`e2-standard-8`, `us-central1-a`, Ubuntu 24.04 LTS, 50 GB boot disk, tag `web-lb`), VPC `ai-vpc` (`10.10.0.0/24`), static external IP (`lb_ip`).
- **Firewall:** TCP `80`/`443` from `0.0.0.0/0` to `web-lb`; TCP `22` only from IAP (`35.235.240.0/20`) to `web-lb`; internal `10.10.0.0/24` allowed; nothing else inbound.
- **Service Account (`ai-app-vm-sa`):** `roles/secretmanager.secretAccessor`, `roles/secretmanager.secretVersionAdder`, plus `roles/storage.objectViewer` on `${project_id}-app-src`.
- **Disks & LVM:**
  - `data-disk` (`20 GB` `pd-balanced`, `device_name = "google-data-disk"`) → `vg_db/lv_db` (`10G`, `ext4`, `/data/db`; remaining VG free for snapshots).
  - `models-disk` (from `models-image`, `device_name = "google-models-disk"`) → `vg_models/lv_models` (`/models`).
  - Mounted by UUID in `/etc/fstab` with `defaults,nofail`.

## 2. Host Paths & Secrets

- App directory: `/opt/app` | DB data: `/data/db/pgdata` | Models: `/models/ollama` | Autoscaler log: `/var/log/autoscaler.log`
- Secrets: `/run/app-secrets.env` (`0600`, root-only) populated from GCP Secret Manager (`db-password`, `grafana-password`).

## 3. Services, Limits, and Networks

| Service | Image | Port(s) | Host Binding | CPU | Memory | Networks |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| `lb` | `nginx:1.27.3-alpine` | `80` | `80:80` | `1.0` | `128M` | `frontend_net` |
| `web` | `python:3.12.16-slim` (FastAPI) | `8000` | internal | `0.5` | `256M` | `frontend_net`, `backend_net` |
| `infer-lb` | `haproxy:3.0.31-alpine` | `11434`, `8404` | internal | `0.5` | `128M` | `backend_net` |
| `ollama1` | `ollama/ollama:0.5.7` | `11434` | internal | `3.0` | `4096M` | `backend_net` |
| `ollama2` | `ollama/ollama:0.5.7` | `11434` | internal | `3.0` | `4096M` | `backend_net` |
| `db` | `pgvector/pgvector:0.8.7-pg16` | `5432` | internal | `1.0` | `1536M` | `backend_net` |
| `ingest` | `python:3.12.16-slim` (one-shot) | none | none | `0.5` | `256M` | `backend_net` |
| `prometheus` | `prom/prometheus:v2.55.1` | `9090` | `127.0.0.1:9090` | `0.5` | `512M` | `monitor_net`, `frontend_net`, `backend_net` |
| `grafana` | `grafana/grafana:11.3.1` | `3000` | `127.0.0.1:3000` | `0.5` | `256M` | `monitor_net` |
| `node-exporter` | `prom/node-exporter:v1.13.1` | `9100` | `127.0.0.1:9100` | `0.1` | `64M` | `monitor_net` |

- `backend_net` is `internal: true`.
- Readiness healthchecks on `ollama1`/`ollama2` (1-token generation) and `db` (`pg_isready`).

## 4. AI Models, Rate Limiting & Autoscaling

- **Chat:** `qwen2.5:1.5b-instruct` (CPU only) | **Embeddings:** `nomic-embed-text` (`768`-d, CPU only)
- **Nginx (`/ask`):** `30r/m` per IP, `burst=5`, HTTP `429`, `proxy_buffering off`, `300s` timeouts.
- **Autoscaler:** polls `web` CPU every `15s`; scales `3..6` (`>60%` for 2 checks up, `<20%` for 4 checks down).

## 5. Deployment Order

1. Run `scripts/stage-models.sh` to create `models-image` before Terraform.
2. Run `terraform apply` (zips repo into private GCS bucket `${project_id}-app-src`; VM downloads via IAM service account).
