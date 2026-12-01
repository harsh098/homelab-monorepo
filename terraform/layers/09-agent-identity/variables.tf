variable "project_id" {
  type        = string
  description = "GCP project hosting the workload identity pool and Vertex AI."
}

variable "spire_trust_anchor_pem" {
  type        = string
  description = "PEM encoded public SPIRE intermediate CA certificate issued by the homelab-private-ca issuer. Supply at apply time; never a private key."
  validation {
    condition     = startswith(trimspace(var.spire_trust_anchor_pem), "-----BEGIN CERTIFICATE-----")
    error_message = "Supply a PEM encoded public CA certificate."
  }
}
