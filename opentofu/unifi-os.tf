# The UniFi controller: UniFi OS Server (modules/cluster/unifi-os.nix), a
# NixOS VM on Ceph, directly on the untagged infra segment at 10.4.0.10.
#
# The VM is born from an image of its system (the Incus alias
# unifi-os-birth, which nix run .#tofu imports when it's missing, or anew
# with --refresh-images) and from then on updates in place: each week
# cluster-update installs its new system inside and restarts it once
# (update.nix; _instances.nix says how). The console's state lives on the
# unifi-os-data volume (/var/lib/uosserver), so the VM itself can still be
# replaced (apply -replace=incus_instance.unifi_os): it comes up on the
# birth image's system, and the next update brings it current. Its web UI:
# https://10.4.0.10:11443 (from Trusted).

# The image was a resource here until 2026-11: each week's new image
# replaced the instance (~9 min, 7 of them Incus unpacking the image).
# Forgotten, not deleted: it stays in Incus until removed by hand.
removed {
  from = incus_image.unifi_os
  lifecycle { destroy = false }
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
  image    = "unifi-os-birth" # only where it starts: see the top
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
    # Shutting a whole node down: Incus pulls the plug after 30 s by default,
    # but the console may take its 123 s to stop (unifi-os.nix), plus the VM.
    "boot.host_shutdown_timeout" = "180"
  }

  # The image only says what a new instance starts from; a newer birth image
  # isn't a reason to replace this one.
  lifecycle { ignore_changes = [image] }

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
