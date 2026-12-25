{ self, ... }: {
  # The way in to every web page (modules/cluster/_sites.nix): one address,
  # real certificates, and Authelia's login page in front of what asks for it.
  #
  # Certificates come from Let's Encrypt by DNS: Traefik puts a record in
  # Cloudflare, so nothing here has to be reachable from the internet. They
  # and the account are in /state/traefik, and are renewed 30 days early.
  #
  # Trusted reaches it over IPv6 like every service; the tailnet by its own
  # Tailscale address. The routers' DNS gives each the one it can use.
  flake.nixosModules.traefikService = { config, lib, ... }: let
    lan = import ../cluster/_lan.nix;
    table = import ../cluster/_instances.nix;
    sites = import ../cluster/_sites.nix;
    v6 = name: "[${lan.services.v6}::${toString table.${name}.host}]";
    domainOf = name: lib.concatStringsSep "." (lib.drop 1 (lib.splitString "." name));
    id = lib.replaceStrings [ "." ] [ "-" ];
    urlOf = s: "${if s.https or false then "https" else "http"}://${
      if s ? instance then v6 s.instance else "${lan.segments.infra.v4}.${toString s.infra}"
    }:${toString s.port}";
    # Let's Encrypt's staging side, for trying things: no limits, but no
    # browser trusts it. Its own file, so neither uses the other's.
    staging = config.var.instance.acmeStaging or false;
  in {
    imports = [ self.nixosModules.serviceTailnet ];

    age.secrets.cloudflare-dns = { file = ../../secrets/cloudflare-dns.age; owner = "traefik"; };
    systemd.services.traefik = {
      environment.CF_DNS_API_TOKEN_FILE = config.age.secrets.cloudflare-dns.path;
      # nixpkgs' limit is five starts a day, then it stays down.
      startLimitIntervalSec = lib.mkForce 0;
      serviceConfig.RestartSec = 5;
    };

    services.traefik = {
      enable = true;
      dataDir = "/state/traefik";
      staticConfigOptions = {
        global = { checkNewVersion = false; sendAnonymousUsage = false; };
        log.level = "INFO";
        accessLog.filters.statusCodes = [ "400-599" ];   # only what went wrong
        entryPoints = {
          web = { address = ":80"; http.redirections.entryPoint = { to = "websecure"; scheme = "https"; }; };
          websecure = {
            address = ":443";
            # Remote_User and the like: some apps read it as Remote-User.
            http.aliasHeadersStrategy = "delete";
          };
          health.address = ":8080";
          metrics.address = ":${toString config.var.instance.metrics.traefik}";
        };
        ping.entryPoint = "health";
        metrics.prometheus = { entryPoint = "metrics"; addRoutersLabels = true; };
        certificatesResolvers.letsencrypt.acme = {
          storage = "/state/traefik/acme${lib.optionalString staging "-staging"}.json";
          caServer = "https://acme-${lib.optionalString staging "staging-"}v02.api.letsencrypt.org/directory";
          dnsChallenge = {
            provider = "cloudflare";
            # Asked directly: is the record there yet?
            resolvers = [ "1.1.1.1:53" "9.9.9.9:53" ];
          };
        };
      };
      dynamicConfigOptions = {
        # A name no certificate covers gets no connection at all; one of ours
        # that isn't in the table, a 404.
        tls.options.default = { minVersion = "VersionTLS12"; sniStrict = true; };
        http = {
          routers = lib.mapAttrs' (name: s: lib.nameValuePair (id name) {
            rule = "Host(`${name}`)";
            entryPoints = [ "websecure" ];
            service = id name;
            middlewares = [ "hsts" ] ++ lib.optional (s.login != "none") "authelia";
            tls = { certResolver = "letsencrypt"; domains = [{ main = "*.${domainOf name}"; }]; };
          }) sites;
          services = lib.mapAttrs' (name: s: lib.nameValuePair (id name) {
            loadBalancer = { servers = [{ url = urlOf s; }]; }
              // lib.optionalAttrs (s.https or false) { serversTransport = "own-certificate"; };
          }) sites;
          serversTransports.own-certificate.insecureSkipVerify = true;
          middlewares = {
            hsts.headers.stsSeconds = 31536000;
            # Every request is shown to Authelia first; without a login it
            # sends the browser to its own page. Authelia down: no access.
            authelia.forwardAuth = {
              address = "http://${v6 "authelia"}:9091/api/authz/forward-auth";
              trustForwardHeader = false;      # Traefik says who asks, not the browser
              maxResponseBodySize = 1048576;
              authResponseHeaders = [ "Remote-User" "Remote-Groups" "Remote-Name" "Remote-Email" ];
            };
          };
        };
      };
    };
    networking.firewall.allowedTCPPorts = [ 80 443 8080 ];
  };
}
