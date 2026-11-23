#!/usr/bin/env bash
set -euo pipefail

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
export HOMELAB_CA_FILE=${HOMELAB_CA_FILE:-$HOME/.config/homelab/keycloak-ca.crt}
bao=https://openbao.platform.home.arpa/v1

bao_token=$(
  kubectl -n ollama create token open-webui --audience=vault --duration=10m |
    jq -Rn '{role: "ollama-webui-reader", jwt: input}' |
    curl -fsS --cacert "$HOMELAB_CA_FILE" --json @- "$bao/auth/kubernetes/login" |
    jq -er '.auth.client_token | select(length > 0)'
)

read_secret() {
  printf 'header = "X-Vault-Token: %s"\n' "$bao_token" |
    curl -fsS --cacert "$HOMELAB_CA_FILE" --config - "$bao/platform/data/$1" |
    jq -er ".data.data.$2 | select(type == \"string\" and length > 0)"
}

OLLAMA_OIDC_CLIENT_SECRET=$(read_secret keycloak/clients/ollama client_secret)
OLLAMA_WEBUI_SECRET_KEY=$(read_secret apps/ollama webui_secret_key)
unset bao_token
export OLLAMA_OIDC_CLIENT_SECRET OLLAMA_WEBUI_SECRET_KEY
exec podman compose up -d
