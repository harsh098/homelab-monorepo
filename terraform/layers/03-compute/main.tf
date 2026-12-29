resource "libvirt_volume" "ubuntu_base" {
  name   = "k3s-ubuntu-base.qcow2"
  pool   = var.pool_name
  format = "qcow2"
  source = var.ubuntu_image_url
}

resource "libvirt_volume" "k8s_node" {
  name           = "k3s-node.qcow2"
  pool           = var.pool_name
  format         = "qcow2"
  base_volume_id = libvirt_volume.ubuntu_base.id
  size           = var.disk_size

  lifecycle {
    prevent_destroy = true
  }
}

resource "libvirt_cloudinit_disk" "k8s_cloudinit" {
  name = "k3s-cloudinit.iso"
  pool = var.pool_name

  user_data = templatefile("${path.module}/cloud-init.yml.tftpl", {
    ssh_public_key   = trimspace(file(pathexpand(var.ssh_public_key_path)))
    k8s_api_hostname = var.k8s_api_hostname
  })

  network_config = templatefile("${path.module}/network-config.yml.tftpl", {})
}

resource "libvirt_domain" "k8s_node" {
  name   = var.node_name
  memory = 8192
  vcpu   = 4
  # Expose the libvirt host CPU features required by current Keycloak images.
  # The default QEMU CPU only advertises SSE2 on this VM, which is below
  # Keycloak's x86-64-v2 baseline.
  cpu {
    mode = "host-passthrough"
  }

  cloudinit = libvirt_cloudinit_disk.k8s_cloudinit.id

  network_interface {
    network_name   = var.network_name
    mac            = var.node_mac
    wait_for_lease = true
  }

  disk {
    volume_id = libvirt_volume.k8s_node.id
  }

  disk {
    volume_id = libvirt_volume.k3s_data.id
  }

  lifecycle {
    prevent_destroy = true
  }

  console {
    type        = "pty"
    target_type = "serial"
    target_port = "0"
  }
}
