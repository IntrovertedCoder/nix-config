# The Incus instances built from this flake, as plain data -- like
# _hosts.nix for the nodes. The birth images (apps/tofu.nix), the weekly
# in-place updates (update.nix), the checks (`cluster vm-debug`, `cluster
# selftest`) and the backups read this list;
# nothing else names an instance to build, update, check or back it up. (The
# leading underscore keeps import-tree from loading this as a flake module.)
#
#   <name> = {                       # the Incus instance's name
#     system  = "<x>";               # its system: nixosConfigurations.<x>
#     type    = "virtual-machine";   # or "container"; picks the birth image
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
# With an address on the services network it is a service instance: its NixOS
# module is flake.nixosModules.<name>Service (modules/services/<name>.nix),
# and opentofu/services.tf creates it from these fields:
#
#     host    = 21;                  # 10.90.0.<host> and ...:90::<host>
#     cpu     = 2;
#     memory  = "4GiB";
#     disk    = "8GiB";              # its root disk, in the pool `remote`
#     volumes.<volume> = { pool; size; path; };
#                                    # data that outlives the instance, in the
#                                    # pool remote, media or important; `state`
#                                    # at /state holds its age identity too.
#                                    # Bigger later is fine, smaller isn't
#     allowFrom.plex = [ 2049 ];     # optional: TCP ports another instance may open
#                                    # here. Otherwise only Traefik (_sites.nix) and
#                                    # monitoring get in from the services network
#     lanV4Ports = [ 32400 ];        # optional: TCP ports Trusted may reach over
#                                    # IPv4 too (router.nix). Services are
#                                    # IPv6-only otherwise
#     metrics.<job> = 8082;          # optional: its own numbers for Prometheus,
#                                    # at /metrics, only for monitoring
#     acmeStaging = true;            # Traefik only: test certificates
#     cluster = "lab";               # monitoring only: whose nodes it watches
#                                    # (elements, if left out)
#
# The OpenTofu side (its devices, limits, volumes) stays in opentofu/: *.tf
# there is for every cluster, opentofu/<cluster>/*.tf for that one only.
let
  lan = import ./_lan.nix;
  infra = lan.segments.infra.v4;
  svc = host: "[${lan.services.v6}::${toString host}]";
in {
  # The fleet's build server and cache, instead of vmtest. It builds the
  # desktops too, hence the size.
  cache = {
    system = "cache";
    type = "virtual-machine";
    update = "manual";   # updates itself every Monday (modules/fleet/)
    build = "self";
    checks."binary cache" = "http://${svc 20}:5000/nix-cache-info";
    net = true;
    host = 20;
    cpu = 8;
    memory = "16GiB";
    disk = "150GiB";
    volumes.state = { pool = "remote"; size = "10GiB"; path = "/state"; };
  };

  # The file server (NFS) for media and important files.
  storage = {
    system = "storage";
    type = "virtual-machine";
    update = "auto";
    build = "cache";
    checks."NFS" = "${svc 21}:2049";
    allowFrom.plex = [ 2049 ];
    net = true;   # Tailscale
    host = 21;
    cpu = 4;
    memory = "4GiB";
    disk = "8GiB";
    volumes = {
      state = { pool = "remote"; size = "2GiB"; path = "/state"; };
      # Erasure-coded (_media-pool.nix): 4 TiB full of films takes 6 of the
      # 10.9 TiB there are, and the 3-copy pools share the rest.
      media = { pool = "media"; size = "4TiB"; path = "/export/media"; };
      important = { pool = "important"; size = "100GiB"; path = "/export/important"; };
    };
  };

  plex = {
    system = "plex";
    type = "virtual-machine";
    update = "auto";
    build = "cache";
    checks."Plex" = "http://${lan.services.v4}.22:32400/identity";
    lanV4Ports = [ 32400 ];   # it doesn't listen on IPv6 (modules/services/plex.nix)
    net = true;
    host = 22;
    cpu = 6;             # no hardware transcoding, as before
    memory = "4GiB";
    disk = "40GiB";      # transcoding's scratch space is on it
    volumes.state = { pool = "remote"; size = "60GiB"; path = "/state"; };
  };

  # The web names and their certificates (_sites.nix).
  traefik = {
    system = "traefik";
    type = "virtual-machine";
    update = "auto";
    build = "cache";
    checks = {
      "Traefik" = "http://${svc 23}:8080/ping";
      "HTTPS" = "${svc 23}:443";
    };
    net = true;   # Let's Encrypt, Cloudflare, Tailscale
    host = 23;
    cpu = 2;
    memory = "1GiB";
    disk = "8GiB";
    metrics.traefik = 8082;
    volumes.state = { pool = "remote"; size = "1GiB"; path = "/state"; };
  };

  # The login page in front of them.
  authelia = {
    system = "authelia";
    type = "container";
    update = "auto";
    build = "cache";
    checks."Authelia" = "http://${svc 24}:9091/api/health";
    host = 24;
    cpu = 1;
    memory = "512MiB";
    disk = "4GiB";
    metrics.authelia = 9959;
    volumes.state = { pool = "remote"; size = "1GiB"; path = "/state"; };
  };

  # Prometheus, Grafana and Alertmanager.
  monitoring = {
    system = "monitoring";
    type = "container";
    update = "auto";
    build = "cache";
    checks."Grafana" = "http://${svc 25}:3000/api/health";
    net = true;   # Discord, healthchecks.io
    host = 25;
    cpu = 2;
    memory = "2GiB";
    disk = "8GiB";
    volumes.state = { pool = "remote"; size = "40GiB"; path = "/state"; };
  };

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
