# agenix recipients file. Consumed by the `agenix` CLI (not by the flake
# itself) whenever you run `agenix -e secrets/<name>.age`, and read by
# update.nix and healthchecks.nix to see which secrets a node can open.
#
# Recipients are post-quantum age keys (age1pq..., ML-KEM-768 + X25519), one
# per host plus yours -- never SSH keys. age encrypts to an SSH key with
# classical X25519 only, and this repo is public: those files could be
# recorded now and decrypted once that breaks. age refuses to mix the two
# kinds in one file. The public halves are in secrets/recipients/; the
# private halves are ~/.ssh/nixos-age (yours -- keep an offline copy) and
# /persistent/etc/age/identity on each host (modules/fleet/age-identity.nix).
#
# From a workstation (agenix only looks for SSH keys by default; TMPDIR keeps
# the plaintext in RAM, since /tmp is on disk):
#   TMPDIR=/dev/shm nix run --inputs-from . agenix#default -- -e secrets/<name>.age -i ~/.ssh/nixos-age
# `agenix -c` can't check age1pq recipients; to see who a file is for:
#   grep -a '^-> ' secrets/<name>.age
let
  recipient = name: builtins.replaceStrings [ "\n" ] [ "" ]
    (builtins.readFile (./secrets/recipients + "/${name}.pub"));

  vmtest = recipient "vmtest";
  cache = recipient "cache";   # the cluster's cache VM, vmtest's successor
  traefik = recipient "traefik";
  authelia = recipient "authelia";
  monitoring = recipient "monitoring";
  shot = recipient "shot";

  # Each cluster's nodes (modules/cluster/_clusters.nix). What a node needs to
  # be itself -- host keys, identity, the mesh SSH key -- only its own cluster
  # can open; the accounts they share, every cluster's nodes can (clusterKeys).
  clusters = import ./modules/cluster/_clusters.nix;
  keysOf = c: map (h: h.ageKey) (builtins.attrValues c.hosts);
  clusterKeys = builtins.concatMap keysOf (builtins.attrValues clusters);
in
{
  "secrets/discord-webhook.age".publicKeys = [ shot vmtest cache ] ++ clusterKeys;
  "secrets/discord-urgent-webhook.age".publicKeys = [ shot vmtest cache monitoring ] ++ clusterKeys;
  # shot too (it used to be vmtest only), so a rekey can run from a workstation.
  "secrets/healthchecks-ping-url.age".publicKeys = [ shot vmtest cache ];
  # Cloudflare API token: DNS of trotnic.xyz and arinshot.xyz, nothing else.
  # For the certificates (modules/services/traefik.nix).
  "secrets/cloudflare-dns.age".publicKeys = [ shot traefik ];
  # Who may log in to the web apps (nix run .#authelia-user), and the keys
  # Authelia protects its database and its links with. Lose the storage one
  # and every code app has to be added again.
  "secrets/authelia-users.age".publicKeys = [ shot authelia ];
  "secrets/authelia-storage.age".publicKeys = [ shot authelia ];
  "secrets/authelia-jwt.age".publicKeys = [ shot authelia ];
  "secrets/cluster-healthchecks-ping-key.age".publicKeys = [ shot monitoring ] ++ clusterKeys;

  # Tailscale OAuth client secret (auth keys: write, tag:cluster only) -- lets
  # a freshly installed node join the tailnet on its own. See
  # modules/cluster/tailscale.nix.
  "secrets/tailscale-cluster-oauth.age".publicKeys = [ shot ] ++ clusterKeys;

  # SSH key the `cluster` tool uses to reach shot on the other nodes over the
  # mesh (fd9a:7af:74af:ff::<id>). See modules/cluster/tools.nix.
  "secrets/cluster-ssh-key.age".publicKeys = [ shot ] ++ keysOf clusters.lab;
  "secrets/cluster-ssh-key-elements.age".publicKeys = [ shot ] ++ keysOf clusters.elements;

  # The cache VM's own (modules/services/cache.nix): what it signs its builds
  # with (public half in cache-client.nix), and the key it pushes to GitHub with
  # (public half: secrets/cache-github.pub).
  "secrets/cache-signing-key.age".publicKeys = [ shot cache ];
  "secrets/cache-github.age".publicKeys = [ shot cache ];

  # The UniFi gear's SSH login (the controller's Device SSH Authentication),
  # "username=..." and "password=..." lines. With it the switch and AP can
  # be pointed at a rebuilt controller (`set-inform`) without a factory
  # reset, which the AP's location makes hard.
  "secrets/unifi-device-ssh.age".publicKeys = [ shot ] ++ clusterKeys;
}
# Each service instance's age identity, which cluster-instance-key puts on its
# state volume. Only yours to open: a node has no use for it.
// builtins.listToAttrs (map (name: {
  name = "secrets/agekeys/${name}.age"; value.publicKeys = [ shot ];
}) [ "cache" "traefik" "authelia" "monitoring" ])
# Each cluster node's SSH host private key and age identity, shipped by the
# cluster-testlab app at install. Every node can decrypt the keys of every node
# in its cluster, so any working node can rebuild a broken one.
// builtins.listToAttrs (builtins.concatMap (c: builtins.concatMap (name: [
  { name = "secrets/hostkeys/${name}.age"; value.publicKeys = [ shot ] ++ keysOf c; }
  { name = "secrets/hostkeys/${name}-mldsa44.age"; value.publicKeys = [ shot ] ++ keysOf c; }
  { name = "secrets/agekeys/${name}.age"; value.publicKeys = [ shot ] ++ keysOf c; }
]) (builtins.attrNames c.hosts)) (builtins.attrValues clusters))
