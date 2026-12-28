# Retain the immutable 0.45.0 image and pull access for Helm rollback only.
# Current deployments pull the official Headlamp image directly from GHCR.
resource "google_artifact_registry_repository" "headlamp" {
  project       = var.project_id
  location      = var.region
  repository_id = "homelab-headlamp"
  format        = "DOCKER"
  description   = "Headlamp with the upstream OIDC popup fix"

  docker_config {
    immutable_tags = true
  }
}

resource "google_artifact_registry_repository_iam_member" "headlamp_public_pull" {
  project    = var.project_id
  location   = google_artifact_registry_repository.headlamp.location
  repository = google_artifact_registry_repository.headlamp.repository_id
  role       = "roles/artifactregistry.reader"
  member     = "allUsers"
}
