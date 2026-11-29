# Terraform outputs exposed after deployment.
output "lb_ip" {
  description = "Static external IP address of ai-app-vm."
  value       = google_compute_address.lb_ip.address
}
