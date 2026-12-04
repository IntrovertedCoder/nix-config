{ inputs, ... }: {
  # The post-quantum age identity agenix decrypts with. Since 2026-12 every
  # secret is encrypted to age1pq recipients (ML-KEM-768 + X25519), never to
  # SSH keys: age's SSH recipients are classical X25519, and this repo is
  # public, so anything encrypted that way could be recorded now and opened
  # later. Public halves: secrets/recipients/<host>.pub (see secrets.nix).
  #
  # The private half lives directly on /persistent (neededForBoot, so it is
  # there before agenix runs). Cluster nodes get it pre-seeded at install
  # from secrets/agekeys/<node>.age (cluster-testlab); other hosts by hand:
  #
  #   age-keygen -pq | sudo install -D -m 0600 /dev/stdin /persistent/etc/age/identity
  #
  # The SSH host keys stay identities too, so a rollback to a generation
  # whose secrets were still encrypted to them keeps working.
  flake.nixosModules.ageIdentity = { config, lib, ... }: {
    imports = [ inputs.agenix.nixosModules.default ];
    age.identityPaths =
      map (k: k.path) (lib.filter (k: k.type == "ed25519" || k.type == "rsa") config.services.openssh.hostKeys)
      ++ [ "/persistent/etc/age/identity" ];
  };
}
