# Non-secret values. The API token lives in secrets.sops.yaml.

# Proxmox cluster "furies" at the second site. The API endpoint is megaera's, but any
# node serves the whole cluster.
proxmox_hosts = {
  megaera   = "10.0.20.1"
  alecto    = "10.0.20.2"
  tisiphone = "10.0.20.3"
}
proxmox_endpoint = "https://10.0.20.1:8006/"
vm_datastore     = "local-lvm"
image_datastore  = "local"
bridge           = "vmbr0"

# = talosVersion in talos/topf.yaml, so the nodes don't upgrade right after install.
talos_version      = "1.14.7"
talos_schematic_id = "88d1f7a5c4f1d3aba7df787c448c1d3d008ed29cfb34af53fa0df4336a56040b"

gateway = "10.0.0.1" # the second site's router

# One VM per host (6 cores, 16GB each): 4 cores and 12GB leave ~4GB for Proxmox, and
# for dns-2 on megaera. A cores/memory change reboots the VM: apply one node at a
# time (drain first), with -target='proxmox_virtual_environment_vm.talos["<name>"]'.
nodes = {
  "talos-1" = { proxmox_node = "megaera", ip = "10.0.21.1/16", cores = 4, memory_mb = 12288, system_disk_gb = 50, longhorn_disk_gb = 256 }
  "talos-2" = { proxmox_node = "alecto", ip = "10.0.21.2/16", cores = 4, memory_mb = 12288, system_disk_gb = 50, longhorn_disk_gb = 256 }
  "talos-3" = { proxmox_node = "tisiphone", ip = "10.0.21.3/16", cores = 4, memory_mb = 12288, system_disk_gb = 50, longhorn_disk_gb = 256 }
}
