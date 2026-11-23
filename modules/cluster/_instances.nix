# The Incus instances built from this flake, as plain data -- like
# _hosts.nix for the nodes. The image builds (apps/tofu.nix, vmtest's
# cache), the checks (`cluster vm-debug`, `cluster selftest`) and the
# backups read this list;
# nothing else names an instance to build, check or back it up. (The
# leading underscore keeps import-tree from loading this as a flake module.)
#
#   <name> = {                       # the Incus instance's name
#     system  = "<x>";               # its system: nixosConfigurations.<x>
#     type    = "virtual-machine";   # picks the image (only VMs so far)
#     checks  = { "<what>" = "<https://... or host:port>"; };
#                                    # what it offers, checked from the node
#                                    # running it: any HTTP answer, or a TCP
#                                    # connection
#     net     = true;                # it needs the internet: cluster selftest
#                                    # checks a ping and a name from inside
#     backups = true;                # every node copies its backups
#   };                               # (unifi.nix); vm-debug checks their age
#
# The OpenTofu side (its devices, limits, volumes) stays in opentofu/.
let
  infra = (import ./_lan.nix).segments.infra.v4;
in {
  # The UniFi controller: UniFi OS Server (unifi-os.nix, opentofu/unifi-os.tf).
  # Its address follows unifi-os.tf's hwaddr: :0a is infra .10.
  unifi-os = {
    system = "unifi-os";
    type = "virtual-machine";
    checks = {
      "web UI" = "https://${infra}.10:11443/";
      "device inform" = "${infra}.10:8080";
    };
    net = true;  # UniFi's cloud access and its own updates
    backups = true;
  };
}
