output "workload_identity_provider" {
  value = google_iam_workload_identity_pool_provider.spire.name
}

output "vertex_service_account" {
  value = google_service_account.agent_vertex.email
}
