# GCP infrastructure for ai-app-vm: VPC, firewall rules, IAM, Secret Manager, GCS archive, disks, and instance.

terraform {
  required_version = ">= 1.5.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 6.0"
    }
    archive = {
      source  = "hashicorp/archive"
      version = "~> 2.4"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
  zone    = var.zone
}

resource "google_compute_network" "ai_vpc" {
  name                    = "ai-vpc"
  auto_create_subnetworks = false
}

resource "google_compute_subnetwork" "ai_subnet" {
  name          = "ai-subnet"
  ip_cidr_range = "10.10.0.0/24"
  region        = var.region
  network       = google_compute_network.ai_vpc.id
}

resource "google_compute_address" "lb_ip" {
  name   = "ai-lb-ip"
  region = var.region
}

resource "google_compute_firewall" "allow_web_lb" {
  name      = "ai-vpc-allow-web-lb"
  network   = google_compute_network.ai_vpc.name
  direction = "INGRESS"

  allow {
    protocol = "tcp"
    ports    = ["80", "443"]
  }

  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["web-lb"]
}

resource "google_compute_firewall" "allow_iap_ssh" {
  name      = "ai-vpc-allow-iap-ssh"
  network   = google_compute_network.ai_vpc.name
  direction = "INGRESS"

  allow {
    protocol = "tcp"
    ports    = ["22"]
  }

  # Restrict SSH strictly to Google Identity-Aware Proxy (IAP)
  source_ranges = ["35.235.240.0/20"]
  target_tags   = ["web-lb"]
}

resource "google_compute_firewall" "allow_internal" {
  name      = "ai-vpc-allow-internal"
  network   = google_compute_network.ai_vpc.name
  direction = "INGRESS"

  allow { protocol = "tcp" }
  allow { protocol = "udp" }
  allow { protocol = "icmp" }

  source_ranges = ["10.10.0.0/24"]
}

# Grant only Secret Manager roles needed by startup.sh (plus bucket objectViewer below).
locals {
  vm_sa_roles = toset([
    "roles/secretmanager.secretAccessor",
    "roles/secretmanager.secretVersionAdder",
  ])
}

resource "google_service_account" "vm_sa" {
  account_id   = "ai-app-vm-sa"
  display_name = "AI App VM Service Account"
}

resource "google_project_iam_member" "vm_sa_roles" {
  for_each = local.vm_sa_roles

  project = var.project_id
  role    = each.value
  member  = "serviceAccount:${google_service_account.vm_sa.email}"
}

# Create empty secrets; startup.sh generates initial random versions on first boot.
resource "google_secret_manager_secret" "db_password" {
  secret_id = "db-password"
  replication {
    auto {}
  }
}

resource "google_secret_manager_secret" "grafana_password" {
  secret_id = "grafana-password"
  replication {
    auto {}
  }
}

resource "google_storage_bucket" "app_src" {
  name                        = "${var.project_id}-app-src"
  location                    = var.region
  uniform_bucket_level_access = true
  force_destroy               = true
  public_access_prevention    = "enforced"
}

resource "google_storage_bucket_iam_member" "vm_src_viewer" {
  bucket = google_storage_bucket.app_src.name
  role   = "roles/storage.objectViewer"
  member = "serviceAccount:${google_service_account.vm_sa.email}"
}

data "archive_file" "app_zip" {
  type        = "zip"
  source_dir  = "${path.module}/.."
  output_path = "${path.module}/.terraform/app-src.zip"

  excludes = [
    ".git", ".git/**", "**/.git/**",
    ".terraform", ".terraform/**", "**/.terraform/**",
    "*.tfstate", "*.tfstate.*", "**/*.tfstate", "**/*.tfstate.*",
    "*.tfvars", "**/*.tfvars",
    ".env", "*.env", "**/*.env",
    "*.pem", "*.key",
    "*credentials*.json", "*service-account*.json",
    "data/db", "data/db/**",
    "**/__pycache__/**",
    "*.gguf", "*.bin", "*.safetensors",
  ]
}

resource "google_storage_bucket_object" "app_zip" {
  name   = "app-${data.archive_file.app_zip.output_md5}.zip"
  bucket = google_storage_bucket.app_src.name
  source = data.archive_file.app_zip.output_path
}

data "google_compute_image" "models_image" {
  name    = "models-image"
  project = var.project_id
}

resource "google_compute_disk" "data_disk" {
  name = "data-disk"
  type = "pd-balanced"
  size = 20
  zone = var.zone
}

resource "google_compute_disk" "models_disk" {
  name  = "models-disk"
  type  = "pd-balanced"
  image = data.google_compute_image.models_image.self_link
  zone  = var.zone
}

data "google_compute_image" "ubuntu_2404" {
  family  = "ubuntu-2404-lts-amd64"
  project = "ubuntu-os-cloud"
}

resource "google_compute_instance" "ai_app_vm" {
  name         = "ai-app-vm"
  machine_type = "e2-standard-8"
  zone         = var.zone
  tags         = ["web-lb"]

  boot_disk {
    initialize_params {
      image = data.google_compute_image.ubuntu_2404.self_link
      size  = 50
      type  = "pd-balanced"
    }
  }

  attached_disk {
    source      = google_compute_disk.data_disk.id
    device_name = "google-data-disk"
  }

  attached_disk {
    source      = google_compute_disk.models_disk.id
    device_name = "google-models-disk"
  }

  network_interface {
    subnetwork = google_compute_subnetwork.ai_subnet.id
    access_config {
      nat_ip = google_compute_address.lb_ip.address
    }
  }

  service_account {
    email  = google_service_account.vm_sa.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  metadata = {
    app_archive_bucket = google_storage_bucket.app_src.name
    app_archive_object = google_storage_bucket_object.app_zip.name
    app_archive_md5    = data.archive_file.app_zip.output_md5
  }

  metadata_startup_script = file("${path.module}/../scripts/startup.sh")
}
