{ lib, ... }: {
  # Root login on a real cluster's nodes while they're being set up: the
  # workstation apps (nix run .#cluster-*) work as root@<node>, port 22. On
  # while the cluster's setupRoot is true (_clusters.nix). Your post-quantum
  # key only, and only from the Trusted segment: not from the tailnet, not
  # from the home LAN. (The lab's nodes have test-access.nix.)
  flake.nixosModules.clusterSetupAccess = { config, lib, ... }: let
    inherit (config.var.cluster) settings;
    trusted = (import ./_lan.nix).segments.trusted;
  in lib.mkIf settings.setupRoot {
    services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";
    services.openssh.ports = [ 22 ];
    users.users.root.openssh.authorizedKeys.keys = [
      ''from="${trusted.v4}.0/${toString trusted.plen},${trusted.v6}::/64" ${
        lib.removeSuffix "\n" (builtins.readFile ../programs/services/authorized-keys/alaptop.pub)}''
    ];
    # node.nix opens every sshd port to the tailnet; the setup one stays shut.
    var.nftFirewall.interfaces.tailscale0.allowedTCPPorts = lib.mkForce [ 20530 ];

    warnings = lib.optional settings.live
      "cluster ${settings.name}: root login for setup is on; set setupRoot = false (_clusters.nix) once it's set up";
  };
}
