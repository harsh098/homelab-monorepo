# Homelab

This repository provisions a small, single-node Ubuntu K3s homelab. Ansible owns the host/libvirt setup; OpenTofu manages the Terraform layers after the compute node is available.

## Prerequisites

- Access to libvirt/KVM on the host
- Ansible with the `community.libvirt` collection
- OpenTofu (`tofu`)
- An SSH key usable for the Ubuntu node
- GCS authentication for the configured Terraform backend

## Bluefin storage migration

`ansible/storage.yml` migrates the **existing** single-node lab. It is not a
fresh-install playbook. It expects the Corsair EUI and three empty LVM groups
in `ansible/storage/volumes.sh`, an initialized `03-compute` backend, the
existing SSH host key for `ubuntu@192.168.10.220`, and desktop polkit approval.
Take verified off-device backups first. Run as the desktop user, **not** root.

```bash
ansible-playbook -i ansible/inventory.ini ansible/storage.yml --tags volumes
ansible-playbook -i ansible/inventory.ini ansible/storage.yml --tags vm
ansible-playbook -i ansible/inventory.ini ansible/storage.yml --tags db
ansible-playbook -i ansible/inventory.ini ansible/storage.yml --tags docker
ansible-playbook -i ansible/inventory.ini ansible/storage.yml --tags assets
```

The first phase creates LUKS2/ext4 on new LVs only. **Back up the three
`/etc/cryptsetup-keys.d/homelab_*.key` files separately in secure offline
storage before cutover.** The encrypted system disk holds the only local
unlock keys. Do not put them in Git or OpenTofu state. `crypttab` and `fstab`
unlock and mount the volumes; service dependencies prevent fallback to the
system disk. Verify the mounts with `findmnt` after a host restart.

| Group | VG / LV (GiB) | Mount and contents |
| --- | ---: | --- |
| `vg_k3s` | 100 / 99 | `/var/lib/homelab-db`: `node` → `homelab-dir` (40 GiB root, seed, base and detached mail archive); `pool` → `homelab-db` (32 GiB PVC disk) |
| `vg_mgmt` | 16 / 15 | `/var/lib/homelab-mgmt`: Docker, containerd, Trilium and AdGuard data |
| `vg_vm` | 40 / 39 | `/var/lib/homelab-vm`: router images, image downloads and isolated rootless model store |

Keep the rest of the Corsair **unpartitioned**. Check `sudo sfdisk --list-free
/dev/disk/by-id/nvme-eui.6479a7abdac0063f` before provisioning. There are
three gaps, not a single contiguous extent. For a new VM, allocate a new
partition and VG in a gap, or grow an existing partition into its adjacent
gap before growing its PV. Create a separate encrypted LV and libvirt pool
and a **new** guest disk. Never attach either K3s volume to another VM.
The `homelab_db` mapper name is retained to preserve the existing paths.

`ansible/compact.yml` is a one-time **offline** transition from the original
80/240/480 GiB LVs on this specific Corsair. It is not a general resize tool.
It needs the original GPT identifiers, stopped model services, at least 80 GB
free under `/var/lib`, and an approved maintenance window. It saves GPT, VG,
LUKS headers, and verified filesystem copies in `/var/lib/homelab-compact-backup`.
Inspect `journalctl -t homelab-compact` and the checkpoint files
before recovery. Do not restore old partition/LV sizes in isolation or start
services against partially migrated trees. After cutover, run the `reconcile`
tag of `storage.yml` to refresh the PVC disk size without recreating it.

During the `vm` phase of `storage.yml`, the VM stays running. Two full
QEMU mirror/pivot operations move `vda` via
`bridge.qcow2` so the final bind mount preserves OpenTofu volume IDs. During a
transfer, monitor `virsh -c qemu:///system blockjob k3s-node vda --info`.
If interrupted, check `domblklist` and the active job before doing anything:
the bridge may be the **only current disk**. Never start the stale original.
Autostart is disabled during the pivots. The old pool and domain XML remain in
`/var/lib/homelab-vm-rollback`.

Run `db` before a normal compute apply. The pinned provider treats disk changes
as replacements. The playbook provisions only the new volume, attaches it to
both live and persistent XML, requires a no-change plan and refreshes state.
K3s workloads stop for the checksum-verified local-path transfer. `vdb` mounts
at `/var/lib/rancher/k3s/storage` by UUID; the original is the adjacent
`storage.pre-homelab-pvc`. The K3s control-plane database stays on `vda`.
The `docker` phase separately interrupts DNS and Trilium for final sync.
Bind mounts preserve original host paths, including the checkout paths for
AdGuard and compute images. Do not move or delete the checkout while mounted.
Original Docker trees use `.pre-homelab-mgmt`; the AdGuard and image copies
are `~/.adguard-managed.pre-homelab-mgmt` and `~/.homelab-images-rollback`.
Rollback copies are stale after cutover. Reconcile any subsequent writes
before restoring them. Retire copies only after verifying backups and reboot.

## Provision the compute node

Ansible checks the encrypted mounts, reconciles the `homelab-dir` libvirt
pool at `/var/tmp/homelab-libvirt` and manages the desired routed network
`192.168.10.0/24`. An existing live NAT `mgmt` network remains in place unless
the explicit routed-network migration is enabled. It creates or reconciles the
single Ubuntu K3s node and retains a private bootstrap kubeconfig at
`terraform/layers/03-compute/kubeconfig`.

```bash
ansible-playbook -i ansible/inventory.ini ansible/site.yml
```

The compute layer must complete successfully before applying the platform
layer. The bootstrap kubeconfig is used only by Ansible and the Kubernetes and
`~/.kube/config`, preserving other clusters, users, contexts, and the current
context. The `homelab-oidc` context contains only the API server CA metadata and
an exec-plugin reference; it contains no bootstrap client certificate or key.
The generated `client.authentication.k8s.io/v1` exec stanza sets
`interactiveMode: Never` because the helper opens a browser and uses a loopback
callback without reading stdin. kubectl obtains a short-lived Keycloak token
through the browser helper.

## Terraform layers

Terraform state is stored in the configured GCS backend. Layers are applied
individually from their directories:

- **01-infra** is intentionally empty.
- **02-dns** manages a rootful Docker AdGuard Home container on the host LAN
  address `192.168.1.4`. The image is pinned to
  `adguard/adguardhome:v0.107.79@sha256:aba9e3bf0613be3ba3755e1fc311b126e2c24bec25e18b6483894a88283074f0`.
  Terraform manages the persistent paths under
  `terraform/layers/02-dns/adguard-managed/`. Default rewrites include
  `adguard.platform.home.arpa` -> `127.0.0.1`; and
  `headlamp.platform.home.arpa`, `keycloak.platform.home.arpa`,
  `openbao.platform.home.arpa`, `capacitor.platform.home.arpa`,
  `traefik.platform.home.arpa`, and `kube-api.platform.home.arpa` ->
  `192.168.10.220`. The `dns_records` variable maps hostnames to IPs,
  merged over these defaults so caller-supplied entries override them.
  For example, add Grafana with:

  ```bash
  -var='dns_records={"grafana.platform.home.arpa"="192.168.10.220"}'
  ```

  Applying record changes recreates the managed AdGuard container to reload the
  generated configuration; the persistent `work/` directory is retained.

  The `.local` suffix is reserved for mDNS and should not be used for homelab
  DNS names; use `.platform.home.arpa` instead.
- **03-compute** contains the compute resources reconciled by the Ansible
  workflow above.
- **04-platform** bootstraps the platform prerequisites after compute and K3s
  API readiness succeed. Terraform owns the `keycloak` and operator
  prerequisite namespaces, cert-manager/CA material, ingress certificates,
  and External Secrets installation. Flux owns the CNPG operator, CNPG
  `Cluster`, Keycloak Operator, Keycloak CR, and create-only
  `KeycloakRealmImport`.
- The platform Flux Kustomization reconciles controllers, identity, platform
  tooling, ingress, and safeguards. `ansible/infra.yml` only provisions host
  infrastructure. Run `ansible-playbook -i ansible/inventory.ini ansible/apps.yml
  --ask-become-pass` to deploy OpenBao, Whisper, and Trilium in that
  order. Tags are optional and only narrow the deployment to selected apps.
  Traefik is exposed through the K3s `LoadBalancer` service at
  `192.168.10.220`. Keycloak 26.7.3 uses a CloudNativePG-managed PostgreSQL
  cluster and receives its TLS certificate from the retained private CA.
- **06-app-secrets** creates the KV v2 metadata entry for
  `platform/apps/cloudflare` after OpenBao is ready. It does not write a
  secret version; the operator adds the Cloudflare credentials manually.
- **07-apps** reads those credentials from OpenBao and creates the Trilium
  Cloudflare tunnel, published hostname, and DNS record. It has a separate
  GCS state from the platform and supplies the connector token to the
  standalone app deployment playbook. `public_ingress` uses the reusable
  `terraform/modules/dns_record` module for its DNS CNAME; other callers can
  use the same module for independent Cloudflare records.
- **08-app-backups** owns the dedicated Trilium GCS bucket, CMEK key,
  scoped service account and its Secret Manager credential. It has its
  own state, separate from both platform and public-ingress resources.

### Retired mail archive

The mail server VM, SMTP/IMAP endpoints, DNS record, and backup writer identity
were removed. The detached `mail-data.qcow2` volume remains in the
`homelab-dir` libvirt pool; encrypted restic snapshots remain in
`gs://hmx-mail-backups-in/mail/`. Terraform retains the bucket and its
`mail-backups-in` KMS key in `05-gcp`, and keeps the original restic decryption
password as the sensitive `mail_backup_password` output in `03-compute`.
Keep the password, disk, and KMS key until the archived mailbox is no longer
needed. The former mail VM service account and its GCP key have been revoked;
an authorized recovery operator must use their own GCS read access.

Mail decommission used a mail-only targeted plan to protect the live K3s
volume. The separate compute drift has since been reconciled: `disk_size` now
matches the existing 40GiB root volume, and the cloud-init ISO was regenerated
from the current template without replacing the root volume or restarting the
VM. The existing guest's `systemd-resolved` drop-in was updated to use
`192.168.1.4`; K3s already uses `/run/systemd/resolve/resolv.conf` through
its on-node `config.yaml`. Cloud-init first-boot commands do not rerun when an
ISO is replaced. A full `03-compute` plan now has no changes. Review future
plans before applying: changing `disk_size` replaces the K3s root volume.

### Deploy AdGuard DNS

Run the following from the DNS layer directory:

```bash
cd terraform/layers/02-dns
tofu init
tofu plan -input=false \
  -var='host_lan_ip=192.168.1.4' \
  -var='k8s_ingress_ip=192.168.10.220' \
  -var='dns_domain=platform.home.arpa'
tofu apply -auto-approve -input=false \
  -var='host_lan_ip=192.168.1.4' \
  -var='k8s_ingress_ip=192.168.10.220' \
  -var='dns_domain=platform.home.arpa'
```

The home router's DHCP/LAN DNS setting must advertise `192.168.1.4` to LAN
clients for them to use AdGuard. Terraform cannot change a router whose
configuration and management interface are not specified here. Firewalld must
also allow inbound `53/tcp` and `53/udp` from external LAN clients. Current
DNS verification was host-side only; second-client reachability has not been
claimed or verified.

The `192.168.10.220` ingress address is on the current libvirt management
network; it is not automatically routable from home-LAN clients on
`192.168.1.0/24`. AdGuard itself binds on `192.168.1.4`; the Keycloak
hostname requires one of the following before it can be reached from other
LAN devices: a home-router static route to `192.168.10.0/24` via
`192.168.1.4`, host/firewall DNAT or a reverse proxy, or a LAN-reachable VM
NIC. DNS answers alone do not establish application reachability from LAN
devices.
For the current router's **Static Route** form, enter:

| Field | Value |
| --- | --- |
| Destination IP | `192.168.10.0` |
| Subnet Mask | `255.255.255.0` |
| Gateway | `192.168.1.4` |
| Interface | `LAN` |
| Metric | `1` (or the lowest value accepted) |

The K3s ingress/node address is `192.168.10.220`, not `192.168.10.20`.
The `/24` route covers that address; the narrower alternative is destination
`192.168.10.220` with mask `255.255.255.255`. A router route alone is still
insufficient: the host must also have its forwarding policy active. The
Ansible infrastructure playbook manages the narrow `lan-k3s-ingress` firewalld
policy, but it is not active until the privileged playbook run completes:

```bash
ansible-playbook -i ansible/inventory.ini ansible/infra.yml --ask-become-pass
```
After activation, the policy permits LAN TCP `80`, `443`, and `6443` from
`192.168.1.0/24` to `192.168.10.220` on the libvirt network. TCP 6443 is the
Kubernetes API and is not proxied through Traefik. Both the router route and
this host policy are required; the policy does not enable masquerading.
 
### Routed libvirt management network

The desired Terraform/Ansible configuration uses a **routed** `mgmt` network,
not NAT. An existing live NAT network is preserved until the migration is
explicitly opted into. When applied, the migration changes `mgmt` from NAT to
routed mode. In the current NAT configuration, libvirt rejects unsolicited
LAN-to-guest forwarding before the firewalld forwarding policy can evaluate it.
After migration, the intended LAN path is:

```text
LAN client -> 192.168.1.4/eno2 -> virbr3 -> 192.168.10.220
```

Install this exact static route on the home router before testing:

| Field | Value |
| --- | --- |
| Destination | `192.168.10.0/24` |
| Gateway | `192.168.1.4` |
| Interface | `LAN` |

No masquerading is used. Consequently, guest outbound traffic depends on the
home router having a return route for `192.168.10.0/24` via `192.168.1.4` (and
on upstream networks having appropriate return routing). Changing `mgmt` from
NAT to routed mode can interrupt the VM and its network while libvirt
reconfigures the bridge; plan a maintenance window and expect existing
connections to reset.

To migrate from NAT to routed mode, configure the router route above first and
schedule a maintenance window. The explicit extra variable is required; the
single recovery workflow performs the migration and subsequent reconciliation:

```bash
ansible-playbook -i ansible/inventory.ini ansible/site.yml \
  --ask-become-pass -e migrate_mgmt_network_to_routed=true
```

Verify the host and libvirt state:

```bash
virsh -c qemu:///system net-dumpxml mgmt
ip -4 route get 192.168.10.220
firewall-cmd --policy=lan-k3s-ingress --list-all
firewall-cmd --get-zone-of-interface=eno2
firewall-cmd --get-zone-of-interface=virbr3
```

From a LAN client, verify the route and only the intended web ports:

```bash
curl -v --connect-timeout 5 http://192.168.10.220/
curl -vk --connect-timeout 5 https://192.168.10.220/
```

The narrow `lan-k3s-ingress` policy must remain active: it permits only TCP
`80` and `443` from `192.168.1.0/24` to `192.168.10.220`. Do not replace it
with a broad zone `ACCEPT` or enable masquerading as a substitute for the
router route.

### Power outage recovery

The home router must have this static route before using the routed management
network. The route is an external prerequisite and is not changed by this
repository:

| Field | Value |
| --- | --- |
| Destination | `192.168.10.0/24` |
| Gateway | `192.168.1.4` |
| Interface | `LAN` |

From the repository root, run the single recovery workflow:

```bash
ansible-playbook -i ansible/inventory.ini ansible/site.yml --ask-become-pass
```

The workflow starts and enables the host services needed after an outage
(`firewalld`, Docker, and the libvirt `virtqemud` socket), reconciles and
autostarts the management network and compute domain, starts `k3s-node` if its
`/readyz` response is available. It then reconciles
`terraform/layers/02-dns` (AdGuard) and
`terraform/layers/04-platform` (Traefik and Keycloak) in that order.
OpenTofu is run locally by the Ansible localhost play; backend authentication
must already be available in the environment. The bootstrap kubeconfig remains
at `terraform/layers/03-compute/kubeconfig` with mode `0600` for automation
only; Ansible does not copy that cluster-admin credential to `~/.kube/config`.
It merges the `homelab-oidc` cluster, user, and context into
`~/.kube/config` and installs the helper and public Keycloak CA under
`~/.local/bin/` and `~/.config/homelab/`. The generated OIDC user entry
contains no bootstrap client certificate or private key; its v1 exec plugin is
declared non-interactive because authentication happens through the browser
callback. Entries carrying the merge utility's management marker are replaced
on each run. If an unmanaged entry already uses `homelab-oidc`, the generated
entries use the next available deterministic suffix (`homelab-oidc-2`, then
`-3`, and so on), leaving the collision untouched. The merge is written
atomically with mode `0600` and does not create a backup, avoiding extra copies
of credentials.

Use browser-authenticated kubectl access (the merge preserves your existing
current context, so select this context explicitly):

```bash
kubectl config use-context homelab-oidc
kubectl get nodes
```

The first kubectl call opens Keycloak in a browser, listens only on
`127.0.0.1:18000`, and caches only short-lived OIDC credentials with mode
`0600`. The old bootstrap config can be used by a break-glass operator with
`KUBECONFIG=terraform/layers/03-compute/kubeconfig`, but must not be shared.

The node address is discovered from its libvirt DHCP lease for SSH, while the
DNS and ingress configuration intentionally retain `192.168.10.220`. The
current workflow does not create a DHCP reservation; ensure the existing
libvirt lease remains stable (or add a reservation for the compute node's
configured MAC) before relying on LAN application reachability. If the lease
changes, the API wait can still succeed at the discovered address while the
fixed DNS rewrites and router route target no longer match.

An existing live NAT `mgmt` network is preserved by default. If the network
still needs to be migrated to routed mode, install the router route above
first, schedule the maintenance window, and explicitly opt in:

```bash
ansible-playbook -i ansible/inventory.ini ansible/site.yml \
  --ask-become-pass -e migrate_mgmt_network_to_routed=true
```

Only that explicit flag permits stopping and undefining an existing NAT
definition. Without it, the workflow does not perform NAT-to-routed
migration. A routed network provides no masquerading, so return routing
through `192.168.1.4` remains required.

The workflow does not apply the DNS or platform layers until the K3s API
readiness check succeeds. To inspect the resulting state:

```bash
virsh -c qemu:///system net-info mgmt
docker ps --filter name=adguardhome
KUBECONFIG=terraform/layers/03-compute/kubeconfig kubectl get nodes,pods,svc -A
```

Do not run a separate OpenTofu apply concurrently with the recovery workflow.
The platform layer installs cert-manager and loads the retained
`homelab-private-ca` Google Cloud Secret Manager bundle into the cluster for
the Keycloak ingress certificate.

### Keycloak bootstrap and OIDC provisioning

The platform layer stores the fresh operator bootstrap admin credential as one
initial, immutable JSON bundle in Google Cloud Secret Manager for recovery only.
The bundle contains `schema_version`, `username`, and `password`; protect
Terraform state, GCP access, and Secret Manager IAM. The Kubernetes Secret
`keycloak-operator-bootstrap` is consumed only during initial operator
reconciliation. Rotating it does not rotate an initialized Keycloak instance;
use a break-glass Admin Console/API session for rotation.

Keycloak is a fresh deployment managed by the official Keycloak Operator
26.7.3. Flux applies the official create-only `KeycloakRealmImport` for the
`Platform` realm, including the `kubernetes` public client, loopback
authorization-code + PKCE redirect URI, protocol mappers, and the initial
access-role names. Realm imports do not update or delete an existing realm.

Crossplane 2.4.1 and `provider-keycloak` 3.0.1 own ongoing `Platform` identity
state in `clusters/platform/identity/keycloak-gitops/identities.yaml`: realm roles,
groups, group-role mappings, users, and group memberships. Terraform supplies
`crossplane-system/keycloak-crossplane-credentials` from the Keycloak bootstrap
admin password; Flux installs the provider and its ProviderConfig. Apply the
platform Terraform layer before Flux. Rotate the admin password through the
Keycloak API and Terraform credential source together when replacing it.

Do not store user passwords in this repository or in the recovery secret.
Google remains the interactive authentication source. The operator does not
define an export CR; exports remain an explicit Keycloak CLI/API operation and
must not be treated as declarative user data.

#### Manual Google sign-in runbook

Google sign-in is an explicit day-two operation because
`KeycloakRealmImport` creates realms but does not update an existing realm.
This runbook uses the Keycloak Admin REST API directly and does not require a
Kubernetes kubeconfig.

1. In Google Cloud, create a **Web application** OAuth client and configure
   this exact authorized redirect URI:

   ```text
   https://keycloak.platform.home.arpa/realms/Platform/broker/google/endpoint
   ```

2. Store the OAuth credential as the latest
   `keycloak-google-oauth` Google Secret Manager version:

   ```json
   {
     "client_id": "<google-oauth-client-id>",
     "client_secret": "<google-oauth-client-secret>"
   }
   ```

3. Authenticate `gcloud`, install the homelab CA at
   `~/.config/homelab/keycloak-ca.crt`, and run:

   ```bash
   tools/configure-keycloak-google-idp.py
   ```

   Pass `--project <gcp-project-id>` when the required project is not the
   active `gcloud` project. To restrict sign-in to one Google Workspace
   organization, also pass `--hosted-domain example.com`.

The utility reads `keycloak-admin-recovery` and `keycloak-google-oauth`
directly from Secret Manager, keeps credentials in process memory, and
creates or updates the `google` identity provider idempotently. It never
prints or writes those credentials. Use `--dry-run` to authenticate and
report whether the provider would be created or updated without modifying
Keycloak.

#### GitOps role and user workflow

Edit `clusters/platform/identity/keycloak-gitops/identities.yaml` and push to `main`.
Each person has one `user.keycloak.crossplane.io/User`; access is the
authoritative `members` list on a
`group.keycloak.crossplane.io/Memberships` resource. Capacitor access is the
`platform-capacitor-members` list; Kubernetes administrator access is the
`platform-kubectl-admin-members` list. Add a corresponding
`platform-kubectl-readonly-members` resource when the first read-only user is
granted access; the provider requires at least one member and an absent
membership resource represents the currently empty group.

Create users without an `initialPassword`; Google establishes the federated
identity at first sign-in. For offboarding, first remove the username from all
membership lists and set `enabled: false`. Keep disabled imported users in Git
for auditability: imported users use `deletionPolicy: Orphan`, so deleting only
the Kubernetes resource does not delete the Keycloak account. Role and group
resources use `deletionPolicy: Delete`; removing one is therefore an explicit,
destructive access-model change.

Verify reconciliation without reading credentials:

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl get providers.pkg.crossplane.io provider-keycloak
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl get roles.role.keycloak.crossplane.io,groups.group.keycloak.crossplane.io
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl get users.user.keycloak.crossplane.io,memberships.group.keycloak.crossplane.io
```

To make an operational realm backup, use the supported Keycloak export command
outside Flux (preferably during a maintenance window):

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n keycloak exec keycloak-0 -- \
  /opt/keycloak/bin/kc.sh export --realm Platform \
  --file=/tmp/platform-realm-export.json
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n keycloak cp keycloak-0:/tmp/platform-realm-export.json \
  ./platform-realm-export.json
```

Treat that file as an operational backup, not a Flux-managed input; it may
contain user and client credentials.

The K3s API and browser helper retain the existing OIDC contract:
`https://keycloak.platform.home.arpa/realms/Platform` is the issuer and
`kubernetes` is the client ID. Assign users the required `kubectl-readonly` or
`kubectl-admin` realm/group claims as part of the separate provisioning
workflow. The repository's OIDC RBAC bindings continue to map those groups to
cluster access.

### Deploy Headlamp

The platform Flux layer installs Headlamp from the official Helm repository and
publishes it at `https://headlamp.platform.home.arpa` behind the Traefik
ingress. Headlamp uses the Keycloak `Platform` realm with the `headlamp`
confidential client and passes each user's OIDC token to Kubernetes; the
service account has no cluster RBAC binding.

Users must be members of the `kubectl-admin` or `kubectl-readonly` Keycloak
group and have a verified email address. K3s uses `email` as the OIDC username
claim and rejects ID tokens with `email_verified: false`. The Kubernetes API
applies the corresponding group RBAC policy; the default read-only `view`
binding permits namespaced resources but not cluster-scoped Nodes.

Crossplane manages the confidential `headlamp` client in Keycloak. Its
connection Secret is published to OpenBao at
`platform/keycloak/clients/headlamp`. Run `tools/configure-openbao-access.py`
after the Keycloak publisher is healthy to install the dedicated read-only
`headlamp-oidc-reader` Kubernetes auth role. External Secrets then creates
`kube-system/headlamp-oidc` with only `OIDC_CLIENT_ID` and
`OIDC_CLIENT_SECRET`; Headlamp's Helm chart consumes these as environment
variables. No OIDC client secret belongs in Git or Headlamp's service account.
The Keycloak client mapper adds `kubernetes` to the ID token audience, while
the groups mapper emits `kubectl-admin` or `kubectl-readonly` in `groups`.
Both claims are required by the K3s OIDC authenticator and its RBAC bindings.

Headlamp mounts only the public `ca.crt` item from its cert-manager-issued
`kube-system/headlamp.platform.home.arpa-tls` Secret and sets `SSL_CERT_FILE`
so the backend trusts Keycloak's private-CA-signed OIDC discovery endpoint.

Flux pins the official Headlamp chart and image at `0.47.0`.
`config.oidc.autoLogin: true` starts Keycloak sign-in in the current tab.
The [upstream callback](https://github.com/kubernetes-sigs/headlamp/blob/v0.47.0/frontend/src/components/oidcauth/index.tsx)
distinguishes full-page logins from popups. The old custom frontend treated
every callback as a popup and could leave a successful login stuck at `/auth`.
Recovery no longer requires building or publishing a patched image.
The old GCP repository was retired. For rollback, use an official image,
not a Helm revision that references the removed custom build.

After recovery, open `https://headlamp.platform.home.arpa/` in a private
window. Sign in to Keycloak and verify that the same tab reaches `/c/main/`
without a refresh. Open **Workloads → Pods** and confirm the list loads.
Repeat from `https://headlamp.platform.home.arpa/oidc?cluster=main` with
the Keycloak session still active. Both flows must leave `/auth` automatically.
An HTTP 200 at the ingress alone does not test the callback or Kubernetes RBAC.

The OIDC callback is:

```text
https://headlamp.platform.home.arpa/oidc-callback
```

Check the public route and Secret sync without revealing credentials:

```bash
dig @192.168.1.4 headlamp.platform.home.arpa +short
KUBECONFIG=terraform/layers/03-compute/kubeconfig
export KUBECONFIG
kubectl -n kube-system get secretstore openbao-headlamp
kubectl -n kube-system get externalsecret headlamp-oidc
kubectl -n kube-system get deployment headlamp
curl --cacert ~/.config/homelab/keycloak-ca.crt \
  -I https://headlamp.platform.home.arpa/
```

The dashboard is also available locally when needed:

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n kube-system port-forward service/headlamp 8080:80
```

Apply and verify the platform layer:

```bash
cd terraform/layers/04-platform
tofu init
tofu plan -input=false
tofu apply -auto-approve -input=false

# Verify cert-manager and issued application certificates.
kubectl -n cert-manager get deployment cert-manager
kubectl get clusterissuer homelab-private-ca
kubectl -n keycloak get certificate,secret keycloak.platform.home.arpa-tls

# Verify the retained recovery secret without printing secret data.
gcloud secrets versions list homelab-private-ca --project="$GCP_PROJECT_ID"
```

The recovery workflow applies the platform layer only after the K3s API
readiness check. For a manual platform-only reconciliation, after confirming
the API is reachable through the fetched kubeconfig:
```bash
cd terraform/layers/04-platform
tofu init
tofu plan -input=false
tofu apply -auto-approve -input=false
```


### Tekton Dashboard

Flux installs the read-only Tekton Dashboard v0.64.0 in `tekton-pipelines`
alongside the already-running Tekton Pipelines v1.6.0 controller. Both
release URLs are pinned; v0.64.0 supports the v1.6.x Pipelines LTS series.
The Dashboard uses its own cluster-wide **view** service account, so it can
display pipelines, runs, and logs but cannot create or edit them.

The Dashboard has **no login of its own**. The LAN-only
`https://tekton.platform.home.arpa/` route terminates TLS with the homelab
private CA and sends every request through oauth2-proxy before reaching the
ClusterIP Dashboard service. oauth2-proxy uses the Platform Keycloak realm,
and only members of the `kubectl-admin` group can view the UI and its
cluster-wide run logs. AdGuard rewrites the name to the private Traefik
ingress address; there is no public DNS record or Cloudflare Tunnel. Trust
the homelab CA in the browser to complete the Keycloak login.

Crossplane provisions the confidential `tekton-dashboard` Keycloak client.
Its connection secret is published to OpenBao and synced to the proxy via
External Secrets, using scoped Kubernetes service accounts. External Secrets
generates the proxy's session-cookie key once; neither credential is stored
in Git or Terraform state. Run `python3 tools/configure-openbao-access.py`
after the Keycloak client and its publisher and reader service accounts have
been created to provision their scoped OpenBao policies and roles. On
recovery, check the Tekton client, PushSecret, ExternalSecret and proxy
Deployment before troubleshooting the Ingress. If oauth2-proxy is
unavailable, the Ingress does not route around it to the Dashboard.

For break-glass access from this host, an authorized kubeconfig can bypass
Traefik by forwarding the ClusterIP service:

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n tekton-pipelines port-forward --address 127.0.0.1 \
  service/tekton-dashboard 9097:9097
```

The forwarded UI is at `http://127.0.0.1:9097/`. The Dashboard's About page
reports `ReadOnly: True`, Dashboard v0.64.0, and Pipelines v1.6.0.
The bootc VM build and GHCR publishing pipeline is a **separate future change**:
no build jobs, image publication credentials, or external registry triggers
are installed by this Dashboard deployment.

### Keycloak database credentials

`05-gcp` stores the existing Keycloak PostgreSQL password in the dedicated
`keycloak-db-credentials` Secret Manager secret. The `keycloak` namespace's
`keycloak-db-credentials` ExternalSecret reads it through the existing
`gcp-secret-manager` ClusterSecretStore. Preserve the Terraform-managed
`random_password.keycloak_db_password` state and the Secret Manager version
when recovering the database: regenerating the password without changing
PostgreSQL breaks Keycloak logins. This GCP bootstrap dependency must remain
available independently of any future secrets manager.

### OpenBao

Deploy OpenBao with `ansible/apps.yml`; the existing Flux Helm controller
reconciles the app playbook's HelmRelease. On an existing cluster, run this
before publishing the change that removes OpenBao from the platform Flux
inventory. The app play marks those existing resources exempt from updates
and pruning by the old inventory; do not uninstall the release or recreate its volumes.

```bash
ansible-playbook -i ansible/inventory.ini ansible/apps.yml --tags openbao
```

OpenBao 2.7.1 uses chart 0.30.3. Raft mode requires `ha.enabled`, but
`replicas: 1` runs exactly one server. Its 8Gi PVC uses `local-path-retain`;
the PV and its data remain if the Helm release is removed. Traefik serves
`https://openbao.platform.home.arpa` with the homelab private CA.

Clients must trust the homelab private CA. On Fedora, install only its public
certificate and restart the browser:

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n cert-manager get secret homelab-private-ca \
  -o jsonpath='{.data.tls\.crt}' | base64 -d > /tmp/homelab-ca.crt
sudo install -m 0644 /tmp/homelab-ca.crt \
  /etc/pki/ca-trust/source/anchors/homelab-ca.crt
sudo update-ca-trust
```

OpenBao auto-unseals through the first-party GCP KMS plugin. The dedicated
`openbao-unseal-in` key ring and key in `asia-south1` are protected against
accidental Terraform destruction. A scoped `openbao-unseal` service account
can only inspect, encrypt, and decrypt with that key. External Secrets syncs
its JSON credential from the `openbao-kms-credentials` GCP secret into the
`openbao` namespace; OpenBao mounts it read-only. The service account key
is sensitive Terraform state, not a Git-managed value.

The original one-share Shamir seal was migrated to GCP KMS. Its share became
the recovery key and remains, along with the initial root token, in the
`openbao-recovery` GCP Secret Manager version. The JSON field is still named
`unseal_keys_b64` because it is the original initialization record; **do not
use it to manually unseal this KMS-sealed server**. Terraform manages only
the recovery secret container, not that version. Keep access restricted.

After a restart, OpenBao unseals automatically if GCP KMS and its credential
are reachable. Check with:

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n openbao exec openbao-0 -- bao status
```

Never disable or destroy any KMS key version used by this seal. Recovery
shares cannot decrypt OpenBao without the KMS key, even from a Raft backup.

For normal operator sign-in, select **OIDC** at the OpenBao UI, leave the role
blank (default `platform-operators`), and authenticate through the Keycloak
`Platform` realm. The `openbao` confidential client, `openbao-admin` group,
membership, and group claim mapper are managed by Crossplane through Flux.
Only members of `openbao-admin` receive the OpenBao operator policy. The
group's membership list is in
`clusters/platform/identity/keycloak-gitops/openbao-oidc.yaml`.

Two GitOps-managed confidential clients publish their generated `clientID`
and `clientSecret` from Crossplane connection Secrets in `keycloak` through
separate namespaced ESO `PushSecret` resources:

| Client | Connection Secret | OpenBao KV v2 path |
| --- | --- | --- |
| `openbao` | `keycloak/openbao-oidc-client` | `platform/keycloak/clients/openbao` |
| `headlamp` | `keycloak/headlamp-oidc-client` | `platform/keycloak/clients/headlamp` |

Each publisher uses its own Kubernetes service account, auth role, and policy
restricted to its single KV path. No client secret or OpenBao token is stored
in Git. The `kubernetes` client is public and has **no client secret** to
publish; Keycloak's built-in administrative clients are not application
credentials. For another confidential client, declare the Crossplane client
and connection Secret, then add a separate publisher, path, role, and policy.
Publishing Headlamp's client credential does not configure Headlamp's
`kube-system/headlamp-oidc` runtime Secret; that consumer still needs its own
delivery path.

The OIDC and Kubernetes auth mounts, KV mount, roles, and policies require
privileged initial configuration; Flux must not hold the root token.
After Crossplane has produced `keycloak/openbao-oidc-client` and the OpenBao
Helm release is ready, run from the repository root with `gcloud` access,
the bootstrap kubeconfig, and the private CA at
`~/.config/homelab/keycloak-ca.crt`:

```bash
tools/configure-openbao-access.py
KUBECONFIG=terraform/layers/03-compute/kubeconfig \
  kubectl -n keycloak get pushsecrets \
  openbao-oidc-client headlamp-oidc-client \
  -o custom-columns=NAME:.metadata.name,READY:.status.conditions[0].status
```

The idempotent utility reads the recovery root token from GCP Secret Manager
and the OIDC client secret from the Kubernetes connection Secret into process
memory; it does not print either. Rerun it after rotating the Keycloak client
secret. Keep the initial root token in GCP as break-glass access when Keycloak
is unavailable; do not use it for normal login. To retrieve it privately for
emergency use (this command **prints a privileged credential**):

```bash
gcloud secrets versions access latest --secret=openbao-recovery \
  --project=learninggcp-470023 |
  python3 -c 'import json,sys; print(json.load(sys.stdin)["root_token"])'
```

OpenBao Raft is snapshotted every six hours (UTC) by
`openbao/openbao-backup`. Its Kubernetes auth role can only read
`sys/storage/raft/snapshot`; the job uploads a unique object to
`gs://hmx-openbao-backups-in/raft/` and verifies the remote SHA-256 and length
before succeeding. Its GCP identity cannot delete objects. Do not confuse this
off-node copy with the retained local PVC. The snapshot contains secrets:
restrict access to the bucket, its GCP Secret Manager credential
`openbao-backup-gcs`, and the Terraform state.

Keycloak's CNPG `ScheduledBackup` (`keycloak-db-daily`) creates a PostgreSQL
base backup each day at 02:00 (the CNPG controller's time zone), with
continuous WAL archival by the Barman Cloud plugin. Both are stored under
`gs://hmx-keycloak-backups-in/keycloak/keycloak-db/`. The Barman GCP identity
has only bucket-scoped read, write, multipart upload, and overwrite rights;
overwrites of `backup.info` require `storage.objects.delete`. The bucket
versions overwritten objects. A separate GCP KMS key encrypts each bucket:
`platform-backups-in/openbao-backups-in` and
`platform-backups-in/keycloak-backups-in` in `asia-south1`, respectively.
Neither backup uses the OpenBao auto-unseal key. Both buckets have 14-day
GCS retention and soft deletion, plus 90-day lifecycle cleanup (including
noncurrent Keycloak generations). Keep backup KMS key versions enabled: GCS
cannot read CMEK-encrypted objects after a required key version is disabled.
These keys, buckets, bucket IAM, and backup service account keys are in
`terraform/layers/05-gcp/platform-backups.tf`. The credentials live in GCP
Secret Manager and are synced into Kubernetes by External Secrets; restoring
either backup does not require a working OpenBao instance.

Run and inspect an OpenBao backup without waiting for the next schedule:

```bash
KUBECONFIG=terraform/layers/03-compute/kubeconfig
export KUBECONFIG
backup_job="openbao-backup-manual-$(date +%s)"
kubectl -n openbao create job "$backup_job" --from=cronjob/openbao-backup
kubectl -n openbao wait --for=condition=complete "job/$backup_job" --timeout=180s
kubectl -n openbao logs "job/$backup_job" -c backup
gcloud storage ls -l gs://hmx-openbao-backups-in/raft/
```

For Keycloak, create a one-off `postgresql.cnpg.io/v1` `Backup` in `keycloak`
with `spec.cluster.name: keycloak-db`, `spec.method: plugin`, and
`spec.pluginConfiguration.name: barman-cloud.cloudnative-pg.io`. Wait for
`.status.phase: completed`; check that GCS contains both `base/<backup-id>/`
and `wals/` under the Keycloak path. A failed `Backup` or an archived WAL
alone does not prove that a recoverable base backup exists. Confirm object
`kms_key` with `gcloud storage objects describe gs://... --format=json`.

Restore drills must never reuse the production OpenBao PVC or CNPG cluster
name. For OpenBao, start a disposable Raft server and empty data volume in
a different namespace with the **same GCP unseal KMS plugin/configuration**,
using an ExternalSecret for `openbao-kms-credentials`. Initialize the empty
auto-unseal server with one recovery share, download a snapshot from GCS,
then send it to that disposable server's
`sys/storage/raft/snapshot-force` endpoint with its disposable root token.
Force is necessary because the new server has different barrier keys; do
not send a snapshot to the production endpoint. After restore, authenticate
with the original root token in the `openbao-recovery` GCP secret and read
`platform/keycloak/clients/openbao` (check keys, not secret values). Keep
snapshot bytes and privileged tokens off persistent local storage and logs;
delete the disposable namespace afterward. This was exercised with a fresh
emptyDir-backed server, without changing `openbao/openbao-0`.

For an isolated Keycloak restore, while `keycloak/keycloak-gcs` and its
ExternalSecret are healthy, apply a **new** CNPG `Cluster` in `keycloak`:

```yaml
apiVersion: postgresql.cnpg.io/v1
kind: Cluster
metadata:
  name: keycloak-db-restore-drill
  namespace: keycloak
spec:
  instances: 1
  imageName: ghcr.io/cloudnative-pg/postgresql:17
  bootstrap:
    recovery:
      source: keycloak-db-source
  externalClusters:
    - name: keycloak-db-source
      plugin:
        name: barman-cloud.cloudnative-pg.io
        parameters:
          barmanObjectName: keycloak-gcs
          serverName: keycloak-db
  storage:
    size: 8Gi
    storageClass: local-path
```

Wait for `kubectl -n keycloak wait --for=condition=Ready
cluster/keycloak-db-restore-drill --timeout=240s`, then query the restored
database without exposing credentials:

```bash
kubectl -n keycloak exec keycloak-db-restore-drill-1 -c postgres -- \
  psql -U postgres -d keycloak -At \
  -c "SELECT name, (SELECT count(*) FROM client WHERE realm_id = realm.id) AS clients FROM realm WHERE name = 'Platform';"
```

This recovery cluster has no WAL archiver: it must **not** write to the source
archive. Delete only the disposable cluster and its `local-path` PVC after
verification. For a real cutover, retain the restored PVC, configure a
distinct backup destination before enabling archival, and switch Keycloak's
database connection explicitly. Preserve `keycloak-db-credentials` in GCP;
recreating its password independently of PostgreSQL breaks Keycloak logins.


### Stateful database safety

The Keycloak PostgreSQL cluster is protected by
`clusters/platform/policies/database-safety.yaml`.

- `ValidatingAdmissionPolicy` blocks deletion of the CNPG clusters and their
  PVCs.
- `local-path-retain` is the StorageClass for newly created platform database
  volumes.
- Existing database PVs have been changed to `Retain`.
- Flux prune is disabled on the CNPG Cluster resources.

Do not remove a protected database resource to force reconciliation. Recovery
must restore the existing PVC or restore a verified CNPG backup into a new
cluster, then switch the application explicitly.

Crossplane does not protect database data. In this repository it provisions
Keycloak API objects such as clients, groups, roles, and protocol mappers.
Those are control-plane resources stored in Keycloak's PostgreSQL database.
Crossplane cannot restore a deleted CNPG PVC, reconstruct Keycloak realm data,
or prevent another controller from deleting the database. Database durability
belongs to CNPG, storage reclaim policy, backup/restore, and admission
controls.

## Run the local Ollama assistant

Ollama and Whisper use `podman-compose` and a separate rootless store. The
`assets` phase copies the stopped services' images and data, leaving the
desktop toolbox and original containers alone. Do not start both copies.
Inspect the migrated store with:

```bash
CONTAINERS_STORAGE_CONF=/var/lib/homelab-vm/models/storage.conf \
CONTAINERS_CONF_OVERRIDE=/var/lib/homelab-vm/models/containers.conf podman ps -a
```

`ansible/apps.yml` starts Ollama on `127.0.0.1:11434` and pulls missing
tags from `apps/ollama/models.yml`. Removing a tag from the catalog does
not delete installed models. In OpenWhispr's Assistant on Bluefin, use
`https://ollama.platform.home.arpa/v1` with model ID `qwen2.5:0.5b`.

Both HTTPS model endpoints use Traefik and `homelab-private-ca` on standard
port 443. Trust the homelab CA in the client and leave the API key blank.
Traefik only accepts model API requests from Bluefin and does not publish
Ollama's model-management API. The local loopback endpoints still work
without the cluster.

`ansible/apps.yml` deploys the routes by default; use `--tags model_ingress`
to refresh just the routes, host bridges, and DNS rewrites. The Traefik
LoadBalancer must preserve client IPs (`externalTrafficPolicy: Local`),
configured in Terraform's `04-platform` layer.

Ollama and Whisper boot startup is opt-in. The default app deployment does
not enable `homelab-models.service`. To enable it explicitly for existing
containers, run
`ansible-playbook -i ansible/inventory.ini ansible/apps.yml --tags model_boot`.
Inspect it with `systemctl --user status homelab-models.service`.

## Run Whisper with OpenVINO

Whisper runs on Bluefin in rootless Podman. OpenVINO runs the multilingual
`large-v3-turbo` FP16 encoder on the Intel iGPU; whisper.cpp runs the
`q5_0` decoder on CPU.
The Containerfile pins whisper.cpp and OpenVINO. To change the active model,
edit `apps/whisper/models.yml` with the GGML file and matching OpenVINO
encoder artifacts and SHA-256 checksums, then redeploy. HTTP clients
cannot load models or supply a model filesystem path.

On Bluefin, the upload page is at `https://whisper.platform.home.arpa/`.
It is also available on loopback at `http://127.0.0.1:8178/`. For another
machine, forward the loopback port over SSH rather than publishing it on
the LAN.

`ansible/apps.yml` deploys Whisper by default. To redeploy only Whisper:

```bash
ansible-playbook -i ansible/inventory.ini ansible/apps.yml --tags whisper
```

Upload WAV, FLAC, MP3, M4A, or other supported audio through the browser or
the `/inference` endpoint. WAV is decoded in memory when supported; FFmpeg
converts other uploads to 16 kHz PCM. No local conversion is needed.

```bash
curl -fsS -F file=@recording.flac -F response_format=json \
  http://127.0.0.1:8178/inference
```

Whisper's automatic language detection picks one language for the request.
For Hindi-heavy Hindi/English recordings, try a Hindi hint and a bilingual
prompt. This can preserve English words alongside Hindi in Devanagari, but
does not guarantee accurate transcription at language switches:

```bash
curl -fsS -F file=@recording.flac -F language=hi -F response_format=vtt \
  -F 'prompt=नमस्ते, आप कैसे हैं? This conversation switches between Hindi and English. हिंदी देवनागरी में लिखें, and keep English words in English.' \
  http://127.0.0.1:8178/inference > recording.vtt
```

In [Vocalinux Remote API](https://vocalinux.com/remote-api/), set the base URL
to `http://127.0.0.1:8178` and select **Whisper.cpp (`/inference`)**. Vocalinux
sends 16 kHz mono WAV, so these requests skip FFmpeg. If you know the spoken
language, set it in Vocalinux to skip Whisper's separate language-detection
pass. On a different machine, first forward the port with
`ssh -N -L 8178:127.0.0.1:8178 user@bluefin`.

For OpenWhispr self-hosted dictation on Bluefin, enter
`https://whisper.platform.home.arpa/v1` as the endpoint URL and
`ggml-large-v3-turbo-q5_0` as the model ID. Leave the API key blank. The
service supports `/v1/models` and `/v1/audio/transcriptions`; it does not
serve assistant chat.

The `encoder-cache` Podman volume retains OpenVINO's compiled model across
restarts. Keep it between deploys to avoid recompiling on a cold start.

For OpenVINO CPU encoding on Bluefin, set `WHISPER_OPENVINO_DEVICE=CPU` when
deploying. The default is `GPU` using `/dev/dri/renderD128`.

## Deploy host applications: Trilium

Run the Trilium play on the local Docker host with `--tags trilium`. It
requires an initialized, unsealed OpenBao with the `platform` KV v2 mount,
plus Docker Compose and OpenTofu.

`terraform/modules/dns_record` accepts `zone_id`, fully qualified `name`,
`type`, and `content`; `proxied` defaults to `false` and `ttl` defaults to
Cloudflare automatic (`1`). The caller supplies its configured Cloudflare
provider. `public_ingress` passes the tunnel hostname and CNAME target to
this module; it does not create a second record. Existing DNS state is moved
into the child module without replacing the record.

1. For the **one-time** `06-app-secrets` setup, authenticate to OpenBao with
   permission to create and read `platform/metadata/apps/cloudflare`. Set
   `VAULT_ADDR` to `https://openbao.platform.home.arpa`, `VAULT_CACERT` to
   the trusted homelab CA certificate, and `VAULT_TOKEN` in the operator
   environment for this step. Create the secret metadata entry with:

   ```bash
   tofu -chdir=terraform/layers/06-app-secrets init
   tofu -chdir=terraform/layers/06-app-secrets apply
   ```

   Terraform creates only the metadata entry. OpenBao KV v2 path
   `platform/apps/cloudflare` currently has a scoped Cloudflare API token
   under `api_token`; the provider uses bearer-token authentication. Rotate
   the token by creating a new secret version, not by changing Terraform.
   The apps layer uses an ephemeral OpenBao KV read, so the API token is not
   copied into its Terraform state.
2. `07-apps` defaults to account `ce2c13dc20ba8de1db482e430b408fd5`,
   zone `c9e0a4d0e328d189813cd553dcda1bd7`, and hostname
   `trilium.hmx86.cloud`. The host playbook does **not** need an operator
   OpenBao token or `VAULT_*` environment variables. It needs an active
   `gcloud` login authorized to read the `openbao-recovery` Secret Manager
   secret and sudo for system directories and Docker service management:

   ```bash
   ansible-playbook -i ansible/inventory.ini ansible/apps.yml \
     --tags trilium --ask-become-pass
   ```

   `tools/mint-trilium-vault-token.py` reads the existing GCP-held recovery
   root token in memory and exchanges it for a 30-minute orphan token with
   only `platform/data/apps/cloudflare` read access and self-lookup access.
   OpenTofu reads that scoped token from a mode-`0600` temporary file; the
   playbook removes the file even if apply fails. The recovery token is
   never passed to OpenTofu, written to disk, or logged. TLS uses the
   existing `~/.config/homelab/keycloak-ca.crt`, already trusted for
   OpenBao; certificate verification is not disabled. **Access to the GCP
   recovery secret is effectively OpenBao root access**: grant it only to
   trusted operators and never use the recovery token directly as the
   OpenTofu provider token. `07-apps` still uses an ephemeral KV read so
   the Cloudflare API token does not enter its state.

   The playbook applies `07-apps` and `08-app-backups`, deploys Trilium with
   a 1 GiB container memory limit, and installs a daily GCS backup timer.
   Trilium listens only on `127.0.0.1:8080`. Its data persists under
   `/var/lib/homelab/apps/trilium`. A first run does **not** start the
   Cloudflare connector: open `http://127.0.0.1:8080` on the host and
   complete Trilium setup, including a password.

   On this Docker-enabled host, local setup can start before the privileged
   playbook: `docker compose -f apps/trilium/compose.yaml up -d trilium`.
   This starts only Trilium, not cloudflared; ensure the host data directory
   remains mode `0700`. Run the playbook later to install the connector token
   and reconcile the system deployment before publishing.
3. Only after setup, publish the service:

   ```bash
   ansible-playbook -i ansible/inventory.ini ansible/apps.yml \
     --tags trilium --ask-become-pass -e trilium_public_enabled=true
   ```

   Rerunning without the flag keeps an already-running connector active;
   it does not retract a published application. Trilium and cloudflared
   share only the project-scoped `trilium_origin` Compose bridge. The
   connector uses `http://trilium:8080` on that bridge, runs non-root with
   a read-only filesystem and no Linux capabilities, and has no published
   ports, host network, or Docker socket. Docker publishes Trilium only on
   loopback. The connector still requires outbound Internet access to
   Cloudflare; this bridge does not enforce Cloudflare-only egress.
   Its token is stored in the restricted `07-apps` GCS state and installed
   as a read-only `/opt/homelab/apps/trilium/trilium-tunnel-token` host file,
   not an environment variable or CLI argument. Restrict access to both.
   Publishing the hostname exposes Trilium to the Internet; this setup
   uses Trilium's own login, not Cloudflare Access.
   Before resetting or restoring Trilium to an uninitialized data directory,
   stop the connector with `sudo docker compose -f
   /opt/homelab/apps/trilium/compose.yaml --profile public stop cloudflared`;
   an existing connector survives normal playbook reruns and would otherwise
   expose the first-run setup screen again.

### Trilium off-node backups

`08-app-backups` provisions `gs://hmx-trilium-backups-in/` in `asia-south1`
with a dedicated CMEK key, enforced public-access prevention, 14-day
unlocked object retention and soft deletion, and lifecycle deletion after
90 days. The `trilium-backup` service account can create, read, and list
objects in this bucket but cannot delete them. Its JSON key is in GCP Secret
Manager as `trilium-backup-gcs` and in the restricted Terraform state.
GCS CMEK encrypts objects **at rest**; these archives are not separately
client-side encrypted. Restrict access to the bucket, key, Secret Manager
secret, host credential file, and state. Keep the KMS key versions enabled
for the lifetime of the backups.

`ansible/apps.yml --tags trilium --ask-become-pass` installs the key as
`/etc/homelab/trilium-backup-gcs.json` (root-only), a
`trilium-backup.service`, and a persistent daily timer scheduled for
03:15 UTC (up to 10 minutes randomized delay). The timer is **not active
until the privileged playbook succeeds**. The service snapshots live
`document.db` with SQLite's online backup API, checks its integrity, and
archives it with persistent data-directory files such as `config.ini` and
`session_secret.txt`. It excludes live WAL/SHM, logs, temporary files,
and Trilium's local backups. Each run uploads a unique archive and checks
its remote size and MD5; GCS retention/lifecycle, not the writer identity,
handles deletion. A real GCS upload and isolated restore have been
exercised; this does not prove the timer is installed on the host.

After installing the timer, trigger and inspect a service run:

```bash
sudo systemctl start trilium-backup.service
sudo systemctl status trilium-backup.timer
sudo journalctl -u trilium-backup.service -n 30 --no-pager
gcloud storage ls --recursive gs://hmx-trilium-backups-in/trilium/
```

For a restore drill, choose an exact `gs://...tar.gz` object URI from that
listing and restore into a new, empty directory **outside** the live data
directory. The tool rejects symlink/traversal archive members and checks
SQLite integrity before placing files in the destination:

```bash
read -r -p "Exact backup object URI: " backup_object
sudo python3 tools/restore-trilium.py \
  --object "$backup_object" \
  --destination /var/tmp/trilium-restore-drill \
  --credentials /etc/homelab/trilium-backup-gcs.json \
  --gcloud-bin "$(command -v gcloud)"
```

Never restore over a running Trilium instance. For an actual recovery,
stop the public connector before exposing a first-run instance, stop
Trilium, verify the isolated restore, and only then arrange an explicit
cutover of the data directory.
