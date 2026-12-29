# The encrypted filesystem and directory pool are prerequisites from Ansible.
resource "libvirt_volume" "k3s_data" {
  name   = "k3s-pvc.raw"
  pool   = var.pool_name
  format = "raw"
  size   = 32 * 1024 * 1024 * 1024

  lifecycle {
    prevent_destroy = true
  }
}
