locals {
  managed_data_dir = abspath("${path.module}/adguard-managed")
  config_file      = "${local.managed_data_dir}/AdGuardHome.yaml"
  config_dir       = "${local.managed_data_dir}/conf"
  work_dir         = "${local.managed_data_dir}/work"
  default_dns_records = {
    "adguard.${var.dns_domain}"   = "127.0.0.1"
    "keycloak.${var.dns_domain}"  = var.k8s_ingress_ip
    "openbao.${var.dns_domain}"   = var.k8s_ingress_ip
    "capacitor.${var.dns_domain}" = var.k8s_ingress_ip
    "traefik.${var.dns_domain}"   = var.k8s_ingress_ip
    "kube-api.${var.dns_domain}"  = var.k8s_ingress_ip
    "headlamp.${var.dns_domain}"  = var.k8s_ingress_ip
    "tekton.${var.dns_domain}"    = var.k8s_ingress_ip
    "ollama.${var.dns_domain}"    = var.k8s_ingress_ip
    "whisper.${var.dns_domain}"   = var.k8s_ingress_ip
  }
  dns_records = merge(local.default_dns_records, var.dns_records)
}

resource "local_file" "adguard_config" {
  content = yamlencode({
    http = {
      address     = "0.0.0.0:80"
      session_ttl = "720h"
    }
    users          = []
    auth_attempts  = 5
    block_auth_min = 15
    language       = ""
    theme          = "auto"
    dns = {
      bind_hosts    = ["0.0.0.0"]
      port          = 53
      upstream_dns  = []
      fallback_dns  = []
      enable_dnssec = true
    }
    filters           = []
    whitelist_filters = []
    user_rules        = []
    filtering = {
      rewrites_enabled = true
      rewrites = [
        for domain, answer in local.dns_records : {
          domain  = domain
          answer  = answer
          enabled = true
        }
      ]
      filtering_enabled = true
    }
    querylog = {
      enabled = true
    }
    statistics = {
      enabled = true
    }
    tls = {
      enabled = false
    }
    schema_version = 34
  })
  filename = local.config_file
}

output "adguard_runtime" {
  description = "Seed paths, LAN address, and pinned image for Podman AdGuard deployment."
  value = {
    image            = "docker.io/adguard/adguardhome:${var.image_tag}@${var.image_digest}"
    host_lan_ip      = var.host_lan_ip
    managed_data_dir = local.managed_data_dir
    config_file      = local.config_file
    config_dir       = local.config_dir
    work_dir         = local.work_dir
  }
}

