# Graph Report - llm-studio  (2026-12-01)

## Corpus Check
- 140 files · ~152,401 words
- Verdict: corpus is large enough that graph structure adds value.
- Unclassified: 15 file(s) not represented in the graph (top: (none) 3, .patch 3, .service 2)

## Summary
- 465 nodes · 691 edges · 61 communities (30 shown, 31 thin omitted)
- Extraction: 98% EXTRACTED · 2% INFERRED · 0% AMBIGUOUS · INFERRED: 12 edges (avg confidence: 0.85)
- Token cost: 0 input · 0 output

## Graph Freshness
- Built from commit: `15f56bf5`
- Run `git rev-parse HEAD` and compare to check if the graph is stale.
- Run `graphify update .` after code changes (no API cost).

## Community Hubs (Navigation)
- pki.tf
- 03-compute/variables.tf
- keycloak.tf
- 02-dns/main.tf
- kubernetes_manifest.gcp_secret_store
- 05-gcp/secrets.tf
- 04-platform/.terraform.lock.hcl
- 02-dns/.terraform.lock.hcl
- 05-gcp/.terraform.lock.hcl
- var.project_id
- provider.registry.opentofu.org/dmacvicar/libvirt
- provider.docker
- 03-compute/.terraform.lock.hcl
- provider.google
- build-image.sh
- apps.yml
- tasks
- Terraform layers
- ansible.builtin.file
- Platform OS
- block
- ansible.builtin.copy
- ansible.builtin.uri
- AGENTS.md
- ansible.builtin.systemd_service
- ansible.builtin.template
- google_secret_manager_secret.keycloak_db_credentials
- kubectl-keycloak-login.py
- merge-kubeconfig.py
- RuntimeError
- cloudflare_zero_trust_tunnel_cloudflared_config.this
- build-headlamp-oidc-image.sh
- module.trilium_ingress
- vault_generic_endpoint.cloudflare_metadata
- var.project_id
- 07-apps/.terraform.lock.hcl
- provider.registry.opentofu.org/hashicorp/vault
- provider.vault
- cloudflare_dns_record.this
- Agent workload identity in the homelab
- trilium.tf
- backup-trilium.py
- restore-trilium.py
- provider.registry.opentofu.org/hashicorp/google

## God Nodes (most connected - your core abstractions)
1. `tasks` - 22 edges
2. `var.project_id` - 18 edges
3. `Terraform layers` - 11 edges
4. `main()` - 11 edges
5. `var.project_id` - 11 edges
6. `OIDCError` - 10 edges
7. `local.platform_backups` - 10 edges
8. `_browser_login()` - 9 edges
9. `merge_kubeconfig()` - 9 edges
10. `vars` - 8 edges

## Surprising Connections (you probably didn't know these)
- `kubernetes_manifest.keycloak_certificate` --references--> `kubernetes_manifest.keycloak`  [EXTRACTED]
  terraform/layers/04-platform/pki.tf → terraform/layers/04-platform/keycloak.tf
- `output.keycloak_ca_certificate_pem` --references--> `local.private_ca_certificate_pem`  [EXTRACTED]
  terraform/layers/04-platform/outputs.tf → terraform/layers/04-platform/pki.tf
- `libvirt_cloudinit_disk.k8s_cloudinit` --references--> `var.k8s_api_hostname`  [EXTRACTED]
  terraform/layers/03-compute/main.tf → terraform/layers/03-compute/variables.tf
- `libvirt_cloudinit_disk.k8s_cloudinit` --references--> `var.ssh_public_key_path`  [EXTRACTED]
  terraform/layers/03-compute/main.tf → terraform/layers/03-compute/variables.tf
- `libvirt_domain.k8s_node` --references--> `var.network_name`  [EXTRACTED]
  terraform/layers/03-compute/main.tf → terraform/layers/03-compute/variables.tf

## Import Cycles
- None detected.

## Communities (61 total, 31 thin omitted)

### Community 0 - "pki.tf"
Cohesion: 0.19
Nodes (15): data.google_secret_manager_secret.private_ca, data.google_secret_manager_secret_version.private_ca, helm_release.cert_manager, helm_release.traefik, kubernetes_manifest.cert_manager, kubernetes_manifest.keycloak_certificate, kubernetes_manifest.private_ca_cluster_issuer, kubernetes_secret_v1.cert_manager_ca (+7 more)

### Community 1 - "03-compute/variables.tf"
Cohesion: 0.13
Nodes (20): libvirt_cloudinit_disk.k8s_cloudinit, libvirt_domain.k8s_node, libvirt_volume.k8s_node, libvirt_volume.mail_data, libvirt_volume.ubuntu_base, output.k8s_node_ip, output.k8s_node_mac, output.kubeconfig_path (+12 more)

### Community 2 - "keycloak.tf"
Cohesion: 0.28
Nodes (11): google_secret_manager_secret.keycloak_admin_recovery, google_secret_manager_secret_version.keycloak_admin_recovery_initial, kubernetes_manifest.keycloak, kubernetes_secret_v1.keycloak_admin, kubernetes_secret_v1.keycloak_crossplane_credentials, local.keycloak_admin_recovery_bundle, local.keycloak_admin_username, output.keycloak_admin_recovery_secret_name (+3 more)

### Community 3 - "02-dns/main.tf"
Cohesion: 0.24
Nodes (15): docker_container.adguardhome, docker_image.adguard, local.config_dir, local.config_file, local.default_dns_records, local.dns_records, local_file.adguard_config, local.managed_data_dir (+7 more)

### Community 4 - "kubernetes_manifest.gcp_secret_store"
Cohesion: 0.31
Nodes (7): helm_release.external_secrets, kubernetes_manifest.external_secrets, kubernetes_manifest.gcp_secret_store, provider.google, provider.helm, provider.kubernetes, var.gcp_project_id

### Community 5 - "05-gcp/secrets.tf"
Cohesion: 0.47
Nodes (5): google_secret_manager_secret.backup_credentials, google_secret_manager_secret.backup_encryption_key, google_secret_manager_secret.keycloak_google_oauth, google_secret_manager_secret_version.backup_encryption_key_version, random_password.backup_key

### Community 6 - "04-platform/.terraform.lock.hcl"
Cohesion: 0.40
Nodes (4): provider.registry.opentofu.org/hashicorp/google, provider.registry.opentofu.org/hashicorp/helm, provider.registry.opentofu.org/hashicorp/kubernetes, provider.registry.opentofu.org/hashicorp/random

### Community 9 - "var.project_id"
Cohesion: 0.12
Nodes (33): data.google_project.current, google_artifact_registry_repository.headlamp, google_artifact_registry_repository_iam_member.headlamp_public_pull, google_kms_crypto_key_iam_member.mail_backup_gcs_service_agent, google_kms_crypto_key_iam_member.openbao_unseal, google_kms_crypto_key_iam_member.platform_backup_gcs_agent, google_kms_crypto_key.mail_backups, google_kms_crypto_key.openbao_unseal (+25 more)

### Community 27 - "apps.yml"
Cohesion: 0.08
Nodes (24): connection, environment, WHISPER_ENCODER_BIN_SHA256, WHISPER_ENCODER_URL, WHISPER_ENCODER_XML_SHA256, WHISPER_GGML_SHA256, WHISPER_GGML_URL, WHISPER_MODEL_ID (+16 more)

### Community 28 - "tasks"
Cohesion: 0.13
Nodes (15): label, tasks, ansible.builtin.shell, become, changed_when, delay, failed_when, loop (+7 more)

### Community 29 - "Terraform layers"
Cohesion: 0.10
Nodes (20): Deploy AdGuard DNS, Deploy Headlamp, Deploy host applications: Trilium, GitOps role and user workflow, Homelab, Keycloak bootstrap and OIDC provisioning, Keycloak database credentials, Manual Google sign-in runbook (+12 more)

### Community 30 - "ansible.builtin.file"
Cohesion: 0.20
Nodes (11): ansible.builtin.file, name, no_log, when, group, mode, owner, path (+3 more)

### Community 31 - "Platform OS"
Cohesion: 0.40
Nodes (4): Benefits of this approach for Day 2 operations:, Building the Disk Image, Overview, Platform OS

### Community 32 - "block"
Cohesion: 0.25
Nodes (9): argv, chdir, creates, ansible.builtin.command, name, no_log, register, ansible.builtin.command (+1 more)

### Community 33 - "ansible.builtin.copy"
Cohesion: 0.29
Nodes (7): content, dest, group, mode, owner, src, ansible.builtin.copy

### Community 34 - "ansible.builtin.uri"
Cohesion: 0.29
Nodes (7): body, body_format, method, timeout, url, use_proxy, ansible.builtin.uri

### Community 36 - "ansible.builtin.systemd_service"
Cohesion: 0.33
Nodes (6): daemon_reload, enabled, name, scope, state, ansible.builtin.systemd_service

### Community 37 - "ansible.builtin.template"
Cohesion: 0.33
Nodes (6): dest, group, mode, owner, src, ansible.builtin.template

### Community 38 - "google_secret_manager_secret.keycloak_db_credentials"
Cohesion: 0.70
Nodes (4): google_secret_manager_secret_iam_member.keycloak_db_credentials_reader, google_secret_manager_secret.keycloak_db_credentials, google_secret_manager_secret_version.keycloak_db_credentials, random_password.keycloak_db_password

### Community 39 - "kubectl-keycloak-login.py"
Cohesion: 0.19
Nodes (18): _arguments(), _b64url(), _browser_login(), _CallbackHandler, _credential(), _expiration_timestamp(), _issuer(), _json_request() (+10 more)

### Community 40 - "merge-kubeconfig.py"
Cohesion: 0.28
Nodes (9): _atomic_dump(), _config(), _is_owned(), main(), _marker(), merge_kubeconfig(), _next_name(), _parser() (+1 more)

### Community 41 - "RuntimeError"
Cohesion: 0.15
Nodes (14): _json_object(), main(), _parser(), _request(), _required_string(), _secret(), _command(), _ensure_mounts() (+6 more)

### Community 42 - "cloudflare_zero_trust_tunnel_cloudflared_config.this"
Cohesion: 0.33
Nodes (9): cloudflare_zero_trust_tunnel_cloudflared_config.this, cloudflare_zero_trust_tunnel_cloudflared.this, data.cloudflare_zero_trust_tunnel_cloudflared_token.this, module.dns_record, output.tunnel_token, var.account_id, var.hostname, var.origin_service (+1 more)

### Community 44 - "module.trilium_ingress"
Cohesion: 0.20
Nodes (8): module.trilium_ingress, output.trilium_tunnel_token, provider.cloudflare, provider.vault, var.cloudflare_account_id, var.cloudflare_zone_id, var.trilium_hostname, var.vault_token_file

### Community 46 - "var.project_id"
Cohesion: 0.22
Nodes (15): data.google_project.current, google_iam_workload_identity_pool.agents, google_iam_workload_identity_pool_provider.spire, google_project_iam_custom_role.vertex_predict, google_project_iam_member.vertex_predict, google_project_service.aiplatform, google_project_service.iamcredentials, google_project_service.sts (+7 more)

### Community 52 - "cloudflare_dns_record.this"
Cohesion: 0.27
Nodes (8): cloudflare_dns_record.this, output.id, var.content, var.name, var.proxied, var.ttl, var.type, var.zone_id

### Community 53 - "Agent workload identity in the homelab"
Cohesion: 0.50
Nodes (3): Agent workload identity in the homelab, Bring up the trust, Unikraft VM boundary

### Community 54 - "trilium.tf"
Cohesion: 0.26
Nodes (13): data.google_project.current, google_kms_crypto_key_iam_member.trilium_backup_gcs_agent, google_kms_crypto_key.trilium_backups, google_kms_key_ring.trilium_backups, google_project_iam_custom_role.trilium_backup_writer, google_secret_manager_secret.trilium_backup_credentials, google_secret_manager_secret_version.trilium_backup_credentials, google_service_account_key.trilium_backup (+5 more)

### Community 55 - "backup-trilium.py"
Cohesion: 0.35
Nodes (7): add_file(), check_database(), checksum(), main(), make_archive(), raise_walk_error(), snapshot_database()

### Community 56 - "restore-trilium.py"
Cohesion: 0.42
Nodes (5): archive_members(), check_database(), empty_destination(), main(), unpack()

## Knowledge Gaps
- **31 thin communities (<3 nodes) omitted from report** — run `graphify query` to explore isolated nodes.

## Suggested Questions
_Questions this graph is uniquely positioned to answer:_

- **Why does `tasks` connect `tasks` to `block`, `ansible.builtin.copy`, `ansible.builtin.uri`, `ansible.builtin.systemd_service`, `ansible.builtin.template`, `apps.yml`, `ansible.builtin.file`?**
  _High betweenness centrality (0.029) - this node is a cross-community bridge._
- **Are the 11 inferred relationships involving `RuntimeError` (e.g. with `_json_object()` and `main()`) actually correct?**
  _`RuntimeError` has 11 INFERRED edges - model-reasoned connections that need verification._
- **Should `03-compute/variables.tf` be split into smaller, more focused modules?**
  _Cohesion score 0.12666666666666668 - nodes in this community are weakly interconnected._
- **Why does `var.project_id` connect `var.project_id` to `google_secret_manager_secret.keycloak_db_credentials`?**
  _High betweenness centrality (0.007) - this node is a cross-community bridge._
- **Should `var.project_id` be split into smaller, more focused modules?**
  _Cohesion score 0.12375533428165007 - nodes in this community are weakly interconnected._
- **Should `apps.yml` be split into smaller, more focused modules?**
  _Cohesion score 0.08 - nodes in this community are weakly interconnected._
- **Should `tasks` be split into smaller, more focused modules?**
  _Cohesion score 0.13333333333333333 - nodes in this community are weakly interconnected._