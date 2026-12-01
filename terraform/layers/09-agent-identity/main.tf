data "google_project" "current" {
  project_id = var.project_id
}

resource "google_project_service" "sts" {
  project            = var.project_id
  service            = "sts.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "iamcredentials" {
  project            = var.project_id
  service            = "iamcredentials.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "aiplatform" {
  project            = var.project_id
  service            = "aiplatform.googleapis.com"
  disable_on_destroy = false
}

resource "google_iam_workload_identity_pool" "agents" {
  project                   = var.project_id
  workload_identity_pool_id = "agent-spiffe"
  display_name              = "Homelab agent SPIFFE identities"
}

resource "google_iam_workload_identity_pool_provider" "spire" {
  project                            = var.project_id
  workload_identity_pool_id          = google_iam_workload_identity_pool.agents.workload_identity_pool_id
  workload_identity_pool_provider_id = "spire-x509"
  display_name                       = "Homelab SPIRE X.509"
  attribute_mapping = {
    "google.subject" = "assertion.san.uri"
  }
  attribute_condition = "assertion.san.uri.startsWith('spiffe://agents.home.arpa/ns/')"
  x509 {
    trust_store {
      trust_anchors {
        pem_certificate = var.spire_trust_anchor_pem
      }
    }
  }
  depends_on = [google_project_service.sts]
}

resource "google_service_account" "agent_vertex" {
  project      = var.project_id
  account_id   = "agent-vertex-inference"
  display_name = "Agent Vertex AI inference"
}

resource "google_project_iam_custom_role" "vertex_predict" {
  project     = var.project_id
  role_id     = "agentVertexPredict"
  title       = "Agent Vertex AI prediction"
  permissions = ["aiplatform.endpoints.predict"]
  stage       = "GA"
}

resource "google_project_iam_member" "vertex_predict" {
  project = var.project_id
  role    = google_project_iam_custom_role.vertex_predict.id
  member  = "serviceAccount:${google_service_account.agent_vertex.email}"
  depends_on = [google_project_service.aiplatform]
}

# Only this exact Kubernetes service account may impersonate the model caller.
# Add separate bindings for future workloads after reviewing their SPIFFE IDs.
resource "google_service_account_iam_member" "agent_vertex" {
  service_account_id = google_service_account.agent_vertex.name
  role               = "roles/iam.workloadIdentityUser"
  member             = "principal://iam.googleapis.com/projects/${data.google_project.current.number}/locations/global/workloadIdentityPools/${google_iam_workload_identity_pool.agents.workload_identity_pool_id}/subject/spiffe://agents.home.arpa/ns/agent-workloads/sa/vertex-agent"
  depends_on         = [google_iam_workload_identity_pool_provider.spire, google_project_service.iamcredentials]
}
