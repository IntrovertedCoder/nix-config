# The UniFi controller: UniFi OS Server (modules/cluster/unifi-os.nix), a
# NixOS VM on Ceph, directly on the untagged infra segment at 10.4.0.10.
#
# The VM is disposable: the console's state lives on the unifi-os-data
# volume (/var/lib/uosserver). An update = a new image from the flake -> the
# instance is replaced, the volume stays. The app passes the image paths
# (var.images, from modules/cluster/_instances.nix). Its web UI:
# https://10.4.0.10:11443 (from Trusted).

resource "incus_image" "unifi_os" {
  source_file = {
    metadata_path = var.images["unifi-os"].metadata
    data_path     = var.images["unifi-os"].data
  }
}

resource "incus_storage_volume" "unifi_os_data" {
  name         = "unifi-os-data"
  pool         = incus_storage_pool.remote.name
  content_type = "block" # ext4 inside the VM (formatted on first boot)
  config = {
    size = "20GiB"
    # Ceph snapshots: undo a bad update or a wrong click. (Losing Ceph is
    # what the nodes' weekly copy of UniFi's own backups is for.)
    "snapshots.schedule" = "@weekly"
    "snapshots.expiry"   = "2w"
    "snapshots.pattern"  = "weekly-{{ creation_date|date:'2006-01-02' }}"
  }

  # The console's whole state (podman's storage with its volumes, its id).
  lifecycle { prevent_destroy = true }
}

resource "incus_instance" "unifi_os" {
  name     = "unifi-os"
  type     = "virtual-machine"
  image    = incus_image.unifi_os.fingerprint
  profiles = ["default"] # root disk on remote; evacuate = migrate

  config = {
    "limits.cpu"          = "2"
    "limits.memory"       = "4GiB" # ~2 GiB in use; loading a new console image takes 3
    "boot.autostart"      = "true"
    "migration.stateful"  = "true"  # live around planned reboots
    # ...and in an evacuation or a restore (cluster restore). Left on auto,
    # Incus would stop it for those: it counts a NIC on a host bridge
    # (br-trunk), not an Incus network, as one that can't migrate.
    "cluster.evacuate"    = "live-migrate"
    "security.secureboot" = "false" # NixOS's systemd-boot isn't signed
  }

  # Untagged on the trunk = infra. The address follows the MAC (unifi-os.nix):
  # :0a is infra .10, the old controller's address and MAC. Both had to
  # move: the gear keeps the controller's MAC in its ARP cache and ignores
  # a gratuitous ARP (found in the switchover test, 2026-10-26).
  device {
    name = "eth0"
    type = "nic"
    properties = {
      nictype = "bridged"
      parent  = "br-trunk"
      hwaddr  = "02:74:af:04:00:0a"
      name    = "eth0"
    }
  }

  # The system and the console's image (about 3 GiB)
  device {
    name = "root"
    type = "disk"
    properties = {
      pool = incus_storage_pool.remote.name
      path = "/"
      size = "12GiB"
    }
  }

  # "data": the VM finds it as /dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_incus_data
  device {
    name = "data"
    type = "disk"
    properties = {
      pool   = incus_storage_pool.remote.name
      source = incus_storage_volume.unifi_os_data.name
    }
  }
}
