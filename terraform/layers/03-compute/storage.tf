# The encrypted filesystem and directory pool are prerequisites from storage.yml.
resource "libvirt_volume" "k3s_data" {
  name   = "k3s-pvc.raw"
  pool   = "homelab-db"
  format = "raw"
  size   = 128 * 1024 * 1024 * 1024

  lifecycle {
    prevent_destroy = true
  }
}
