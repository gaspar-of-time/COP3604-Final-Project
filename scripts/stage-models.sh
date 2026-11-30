#!/usr/bin/env bash
# Pre-stages Ollama models onto a GCE disk image ("models-image") before terraform apply.
# Idempotent: exits immediately with MODELS-IMAGE-READY if the image already exists.
set -euo pipefail

PROJECT_ID="${PROJECT_ID:?Set PROJECT_ID before running}"
ZONE="us-central1-a"
TMP_VM="models-stager-tmp"
TMP_DISK="models-stager-disk"
IMAGE_NAME="models-image"

if gcloud compute images describe "$IMAGE_NAME" --project="$PROJECT_ID" --quiet 2>/dev/null; then
  echo "MODELS-IMAGE-READY"
  exit 0
fi

trap '
  echo "ERROR: Staging failed. Clean up leftover resources:"
  echo "  gcloud compute instances delete ${TMP_VM} --zone=${ZONE} --project=${PROJECT_ID} --quiet"
  echo "  gcloud compute disks delete ${TMP_DISK} --zone=${ZONE} --project=${PROJECT_ID} --quiet"
' ERR

gcloud compute instances create "$TMP_VM" \
  --project="$PROJECT_ID" --zone="$ZONE" --machine-type=e2-standard-4 \
  --image-family=ubuntu-2404-lts-amd64 --image-project=ubuntu-os-cloud \
  --boot-disk-size=20GB --boot-disk-type=pd-balanced

gcloud compute disks create "$TMP_DISK" --project="$PROJECT_ID" --zone="$ZONE" --size=20GB --type=pd-balanced
gcloud compute instances attach-disk "$TMP_VM" --disk="$TMP_DISK" --zone="$ZONE" --project="$PROJECT_ID" --device-name=models-disk

# Wait for IAP SSH readiness
echo "Waiting for SSH"
SSH_READY=0
for i in $(seq 1 30); do
  echo $i
  if gcloud compute ssh "$TMP_VM" --zone="$ZONE" --project="$PROJECT_ID" --tunnel-through-iap --command="echo ok" 2>/dev/null | grep -q "ok"; then
    SSH_READY=1
    break
  fi
  echo "SSH FAILED, WAITING 10 SECONDS"
  sleep 10
done
[[ "$SSH_READY" -eq 1 ]] || { echo "ERROR: SSH timeout" >&2; exit 1; }
echo "SSH Ready"
mkdir -p docs
gcloud compute ssh "$TMP_VM" --zone="$ZONE" --project="$PROJECT_ID" --tunnel-through-iap --command="lscpu" > docs/cpu-check.txt

# Provision LVM /models, verify AVX2, pull/verify models, then detach cleanly.
gcloud compute ssh "$TMP_VM" --zone="$ZONE" --project="$PROJECT_ID" --tunnel-through-iap -- sudo bash << 'ENDSSH'
set -euo pipefail
grep -qi avx2 /proc/cpuinfo || { echo "ERROR: AVX2 required" >&2; exit 1; }

apt-get update -qq && apt-get install -y -qq lvm2 curl
DEV="/dev/disk/by-id/google-models-disk"
pvcreate "$DEV" && vgcreate vg_models "$DEV" && lvcreate -l 100%FREE -n lv_models vg_models
mkfs.ext4 -F /dev/vg_models/lv_models
mkdir -p /models && mount /dev/vg_models/lv_models /models
mkdir -p /models/ollama

curl -fsSL https://get.docker.com | sh
systemctl enable --now docker
docker run -d --name ollama -v /models/ollama:/root/.ollama -p 11434:11434 ollama/ollama:0.5.7

for _ in $(seq 1 30); do
  curl -sf localhost:11434/api/tags >/dev/null && break
  sleep 5
done

docker exec ollama ollama pull qwen2.5:1.5b-instruct
docker exec ollama ollama pull nomic-embed-text
docker exec ollama ollama run qwen2.5:1.5b-instruct "Reply with one word: OK" | grep -qi ok
curl -sf -X POST localhost:11434/api/embeddings -d '{"model":"nomic-embed-text","prompt":"test"}' \
  | python3 -c "import sys,json; assert len(json.load(sys.stdin)['embedding'])==768"

docker stop ollama
umount /models
vgchange -an vg_models
ENDSSH

gcloud compute instances detach-disk "$TMP_VM" --disk="$TMP_DISK" --zone="$ZONE" --project="$PROJECT_ID"
gcloud compute images create "$IMAGE_NAME" --project="$PROJECT_ID" --source-disk="$TMP_DISK" --source-disk-zone="$ZONE"
gcloud compute instances delete "$TMP_VM" --zone="$ZONE" --project="$PROJECT_ID" --quiet
gcloud compute disks delete "$TMP_DISK" --zone="$ZONE" --project="$PROJECT_ID" --quiet
echo "MODELS-IMAGE-READY"
