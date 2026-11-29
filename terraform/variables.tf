# Input variables for GCP project, region, and zone (no secrets).
variable "project_id" {
  description = "GCP project ID where all resources are deployed."
  type        = string
}

variable "region" {
  description = "GCP region for VPC subnet, static IP, and GCS bucket."
  type        = string
  default     = "us-central1"
}

variable "zone" {
  description = "GCP zone for the Compute Engine VM and persistent disks."
  type        = string
  default     = "us-central1-a"
}
