# The Incus instances built from this flake, as plain data -- like
# _hosts.nix for the nodes. The birth images (apps/tofu.nix), the weekly
# in-place updates (update.nix), the checks (`cluster vm-debug`, `cluster
# selftest`) and the backups read this list;
# nothing else names an instance to build, update, check or back it up. (The
# leading underscore keeps import-tree from loading this as a flake module.)
#
#   <name> = {                       # the Incus instance's name
#     system  = "<x>";               # its system: nixosConfigurations.<x>
#     type    = "virtual-machine";   # picks the birth image (only VMs so far)
#     update  = "auto";              # "auto": the weekly update installs its
#                                    # new system and restarts it once (boot,
#                                    # never switch); "manual": left alone
#     build   = "self";              # who builds that system: "self", inside
#                                    # the instance, from the update's checkout
#                                    # (a VM); "cache", vmtest builds it and the
#                                    # nodes copy it in (a container, or a VM
#                                    # whose build doesn't fit in its memory)
#     buildMemory = "1536M";         # optional, "self": the build's MemoryMax
#                                    # inside the instance (default 1536M; the
#                                    # console's evaluation peaks at ~620 MB)
#     checks  = { "<what>" = "<http(s)://... or host:port>"; };
#                                    # what it offers, checked from the node
#                                    # running it: any HTTP answer, or a TCP
#                                    # connection
#     clusters = [ "lab" ... ];      # which clusters run it (_clusters.nix);
#                                    # left out: only the real one, so the
#                                    # lab stays small
#     net     = true;                # it needs the internet: cluster selftest
#                                    # checks a ping and a name from inside
#     backups = true;                # every node copies its backups
#   };                               # (unifi.nix); vm-debug checks their age
#
# The OpenTofu side (its devices, limits, volumes) stays in opentofu/: *.tf
# there is for every cluster, opentofu/<cluster>/*.tf for that one only.
let
  infra = (import ./_lan.nix).segments.infra.v4;
in {
  # The UniFi controller: UniFi OS Server (unifi-os.nix, opentofu/unifi-os.tf).
  # Its address follows unifi-os.tf's hwaddr: :0a is infra .10.
  unifi-os = {
    clusters = [ "lab" "elements" ];
    system = "unifi-os";
    type = "virtual-machine";
    update = "auto";
    build = "self";
    checks = {
      "web UI" = "https://${infra}.10:11443/";
      # Asks Network itself: the port alone is open even while it crashes.
      "device inform" = "http://${infra}.10:8080/status";
    };
    net = true;  # UniFi's cloud access and its own updates
    backups = true;
  };
}
