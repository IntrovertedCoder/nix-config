# Every cluster's nodes as plain data -- the one place hardware differs between
# the test cluster and the real one. (What differs between the clusters as a
# whole is in _clusters.nix.) Modules never hardcode an interface
# name or disk path; they read it from here. (The leading underscore keeps
# import-tree from loading this as a flake module; hosts.nix imports it.)
#
# `id`, 1-3 within its cluster, drives every derived address: mesh loopback fd9a:7af:74af:ff::<id>,
# OpenFabric NET 49.0001.0000.0000.000<id>.00.
let
  # A host's post-quantum age recipient (secrets/recipients/<name>.pub).
  ageRecipient = name: builtins.replaceStrings [ "\n" ] [ "" ]
    (builtins.readFile (../../secrets/recipients + "/${name}.pub"));

  testNode = id: sshAddr: hostKey: previousHostKey: rec {
    inherit id;
    cluster = "lab";   # which cluster it belongs to (_clusters.nix)
    test = true;
    # Where the workstation apps (nix run .#cluster-*) reach the node as root.
    # Test lab: the home-LAN side door (testLan below, DHCP reservation). The
    # real nodes: their management address (10.1.0.<lanId>).
    inherit sshAddr;
    # SSH host keys, pre-seeded at install from secrets/hostkeys/<name>.age
    # (Ed25519) and <name>-mldsa44.age (post-quantum, ML-DSA-44 + Ed25519) so
    # a reinstalled node keeps its identity. The Ed25519 one is also the
    # node's admin key on its router VM (router.nix).
    inherit hostKey;
    hostKeyPq = builtins.replaceStrings [ "\n" ] [ "" ]
      (builtins.readFile (./hostkeys + "/test-node${toString id}.pub"));
    # The Ed25519 host key this one replaced (2026-12): the router VM still
    # accepts it while the switch rolls out. null once it's done.
    inherit previousHostKey;
    # What other machines pin for this node (the cluster tool's mesh SSH,
    # the workstation apps): the post-quantum key only. ssh prefers a key
    # type it already knows, so this is the one checked.
    knownKeys = [ hostKeyPq ];
    # The node's agenix recipient (secrets.nix, modules/fleet/age-identity.nix):
    # its identity is pre-seeded at install from secrets/agekeys/<name>.age,
    # so it can decrypt agenix secrets on first boot.
    ageKey = ageRecipient "test-node${toString id}";
    # Management: a static address on the Trusted VLAN of the trunk (node.nix,
    # _lan.nix): 10.1.0.<lanId>, fd9a:7af:74af:1::<lanId>, and the fixed
    # link-local fe80::<lanId> for break-glass. The real nodes use their
    # atomic numbers (77 Ir, 78 Pt, 76 Os); the test nodes 11-13.
    lanId = 10 + id;
    # Test lab only: a side door on the home LAN (DHCP, UniFi reservation by
    # MAC) with no default route or DNS, so the nodes still depend on the
    # router VMs like the real ones but stay reachable if the routers fail.
    testLan = "ens18";
    ring = [ "ens19" "ens20" ];  # Thunderbolt ring stand-in, point-to-point bridges
    wan = "ens21";           # router VMs' WAN -- VLAN 30 in the test lab
    trunk = "ens22";         # Trusted / IoT / Guest VLAN trunk
    # Router VM (router.nix). The real nodes pass the WAN NIC through by PCI
    # address; the test VMs can't (nested passthrough), so their router gets
    # a macvtap on `wan` instead.
    wanPci = null;
    # VLAN IDs on the trunk. The test lab's only need to avoid VLAN 30 (the
    # test WAN) and the home network's VLANs; the real cluster uses its own (below).
    vlans = { trusted = 31; iot = 32; guest = 33; transit = 34; };
    ringMtu = 1500;          # real Thunderbolt links run 65520
    # One per cluster (uuidgen).
    cephFsid = "6b1f3c2e-0d7a-4f43-9c1e-7a52e1d0b9a4";
    # 2 OSDs in a ~10 GB VM; the 4 GiB default per OSD doesn't fit.
    osdMemoryTarget = 1536 * 1024 * 1024;
    bootDisk = "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_test-node${toString id}-boot";
    osdDisks = [
      "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_test-node${toString id}-osd-a"
      "/dev/disk/by-id/scsi-0QEMU_QEMU_HARDDISK_test-node${toString id}-osd-b"
    ];
  };
  # The real nodes: three Minisforum MS-01s, the same but for the disks (read
  # off the machines 2026-12-23). The PCI addresses, and the NIC names made
  # from them, can move when a card is added or the BIOS changes: check them
  # again after the BIOS update, before the install.
  realNode = name: { id, lanId, hostKey, bootDisk, osdDisks }: rec {
    inherit id lanId hostKey bootDisk osdDisks;
    cluster = "elements";
    test = false;
    sshAddr = "10.1.0.${toString lanId}";
    hostKeyPq = builtins.replaceStrings [ "\n" ] [ "" ]
      (builtins.readFile (./hostkeys + "/${name}.pub"));
    knownKeys = [ hostKeyPq ];
    ageKey = ageRecipient name;
    # Thunderbolt: the kernel numbers these links in the order they come up,
    # so they're named by controller (mesh.nix).
    ring = [ "en05" "en06" ];
    ringPci = { en05 = "0000:00:0d.2"; en06 = "0000:00:0d.3"; };
    ringMtu = 65520;
    wan = "enp87s0";             # I226-V, passed through to the router VM
    wanPci = "0000:57:00.0";     # the same port; alone in its IOMMU group
    trunk = "enp90s0";           # I226-LM, the port Intel AMT also answers on
    # Not 1, 30 or 252 (in use on the home network, whose switches carry
    # Trusted upstairs), nor the lab's. As the subnets: 10.1, 10.2, 10.3, 10.91.
    vlans = { trusted = 101; iot = 102; guest = 103; transit = 191; };
    cephFsid = "2083aa3f-134c-4757-8b7b-17ab0b51e59f";
  };
  inland = serial: "/dev/disk/by-id/nvme-Inland_TN320_NVMe_SSD_${serial}";
  crucial = serial: "/dev/disk/by-id/nvme-CT2000P3PSSD8_${serial}";
in {
  test-node1 = testNode 1 "10.123.58.148" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIAUGMZEgzVYKNuN+phswprrHvZdlFUImPuY6E+j/eS2t root@test-node1" null;
  test-node2 = testNode 2 "10.123.97.55" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAID9nUfOplB87zEnD0Azx5L48Phlh6v+ynP2PAyikg78J root@test-node2" null;
  test-node3 = testNode 3 "10.123.135.218" "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOZw+8+PJXcrfYw/0142Bg9C2WdjyFcV7yTi/fO/Hiue root@test-node3" null;

  iridium = realNode "iridium" {
    id = 1; lanId = 77;
    hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIN9f5DowS5kS/3I8eG2tKuZCjqyi7cfLWij9VduUOaaO root@iridium";
    bootDisk = inland "IB25OD0256P00075";
    osdDisks = [ (crucial "2502E99E270A") (crucial "2502E99E2427") ];
  };
  platinum = realNode "platinum" {
    id = 2; lanId = 78;
    hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIEN/H6TTOf3o63hOwG3lX/Csq/iOKx+y6qpwSL8LjVqo root@platinum";
    bootDisk = inland "IB25OD0256P00059";
    osdDisks = [ (crucial "2504E9A22FB8") (crucial "2502E99E241D") ];
  };
  osmium = realNode "osmium" {
    id = 3; lanId = 76;
    hostKey = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIH6PMJEjuCtkiFQViNn3KjBBUTvsML4Dvj2AJ0ZwYjE+ root@osmium";
    bootDisk = inland "IB25OD0256P00597";
    osdDisks = [ (crucial "2407E8971449") (crucial "2441E98E3AE5") ];
  };
}
