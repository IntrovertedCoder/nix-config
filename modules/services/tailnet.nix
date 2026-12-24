{ ... }: {
  # A service instance on the tailnet, under its own name: for the few that
  # your devices use directly (storage, cache). Everything else is reached
  # through Traefik.
  #
  # Joining is once, by hand, from a node; the login then lives on the state
  # volume. A tag, so the login never expires:
  #
  #   incus exec <name> -- tailscale up --advertise-tags=tag:services
  #
  # and open the link it prints. The tailnet policy needs the tag first:
  #   "tagOwners": { "tag:services": ["autogroup:admin"] }
  flake.nixosModules.serviceTailnet = { ... }: {
    services.tailscale = {
      enable = true;
      openFirewall = true;   # a direct path, not a relay
      disableUpstreamLogging = true;
      extraDaemonFlags = [ "--state=/state/tailscale/tailscaled.state" "--statedir=/state/tailscale" ];
    };
    systemd.tmpfiles.rules = [ "d /state/tailscale 0700 root root -" ];
  };
}
