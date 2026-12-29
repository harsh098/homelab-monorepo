---
type: "query"
date: "2026-12-28T13:46:15.056266+00:00"
question: "can I use this homelab to manage VMs on the host device ?"
contributor: "graphify"
outcome: "useful"
source_nodes: ["Homelab", "libvirt_domain.k8s_node"]
---

# Q: can I use this homelab to manage VMs on the host device ?

## Answer

Expanded from original query via vocab: [homelab, libvirt, domain, management, uri]. The homelab uses host libvirt/KVM. README.md:15-20 and terraform/layers/03-compute/main.tf:28 describe one managed K3s VM. Use host Cockpit Virtual Machines or virt-manager for independent guests; define additional libvirt domains for declarative management.

## Outcome

- Signal: useful

## Source Nodes

- Homelab
- libvirt_domain.k8s_node