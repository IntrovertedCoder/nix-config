{ lib, ... }: {
  # Test nodes only: root login, so Claude Code can manage the lab unattended
  # (deploys, reinstalls, drills) with ~/.ssh/nixos or ~/.ssh/nixos-pq.
  # Imported only for hosts with `test = true` in _hosts.nix (hosts.nix). The
  # real nodes have setup-access.nix instead, and only during setup.
  flake.nixosModules.clusterTestAccess = { config, lib, ... }: {
    services.openssh.settings.PermitRootLogin = lib.mkForce "prohibit-password";
    # nixos-anywhere talks to the kexec installer on 22 after the first hop,
    # so cluster-testlab just uses 22 throughout.
    services.openssh.ports = [ 22 ];
    users.users.root.openssh.authorizedKeys.keys =
      config.users.users.shot.openssh.authorizedKeys.keys;

    # SSH from the home LAN (the testLan side door), ping for debugging.
    var.nftFirewall.interfaces.${config.var.cluster.host.testLan} = {
      allowedTCPPorts = config.services.openssh.ports;
      allowPing = true;
    };
  };
}
