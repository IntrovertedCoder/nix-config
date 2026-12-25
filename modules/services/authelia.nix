{ ... }: {
  # The login page in front of the web apps: Traefik asks it about every
  # request to a site whose `login` (modules/cluster/_sites.nix) isn't "none".
  # One login covers every site of a domain.
  #
  # Who may log in is secrets/authelia-users.age, a password hash each:
  #
  #   nix run .#authelia-user            # you; asks for the password
  #
  # The code app (TOTP) is added on its own page, https://auth.<domain>. It
  # confirms that with a one-time code "by mail", which here is a file:
  #
  #   incus exec authelia -- cat /state/authelia/notification.txt
  #
  # /state/authelia holds the registered code apps (sqlite, encrypted with
  # secrets/authelia-storage.age). Logins are in memory: a restart, so every
  # weekly update, asks everyone to log in again.
  flake.nixosModules.autheliaService = { config, lib, pkgs, ... }: let
    lan = import ../cluster/_lan.nix;
    table = import ../cluster/_instances.nix;
    sites = import ../cluster/_sites.nix;
    domainOf = name: lib.concatStringsSep "." (lib.drop 1 (lib.splitString "." name));
    protected = lib.filterAttrs (_: s: s.login != "none") sites;
    secret = name: { file = ../../secrets/${name}.age; owner = "authelia-main"; };
  in {
    age.secrets = {
      authelia-users = secret "authelia-users";
      authelia-storage = secret "authelia-storage";
      authelia-jwt = secret "authelia-jwt";
    };

    services.authelia.instances.main = {
      enable = true;
      secrets = {
        storageEncryptionKeyFile = config.age.secrets.authelia-storage.path;
        jwtSecretFile = config.age.secrets.authelia-jwt.path;
      };
      settings = {
        theme = "auto";
        default_2fa_method = "totp";
        log = { level = "info"; format = "text"; };
        server.address = "tcp://:9091/";
        telemetry.metrics = { enabled = true; address = "tcp://:${toString config.var.instance.metrics.authelia}"; };
        authentication_backend = {
          file.path = config.age.secrets.authelia-users.path;
          # The file is a secret in the repo, not something it can change.
          password_reset.disable = true;
          password_change.disable = true;
        };
        totp.issuer = "elements";
        session.cookies = map (domain: {
          inherit domain;
          authelia_url = "https://auth.${domain}";
        }) (lib.unique (map domainOf (lib.attrNames protected)));
        storage.local.path = "/state/authelia/db.sqlite3";
        notifier.filesystem.filename = "/state/authelia/notification.txt";
        # Off by more than a few seconds matters to the codes; no internet
        # doesn't: log in all the same.
        ntp.disable_failure = true;
        access_control = {
          default_policy = "deny";
          rules = lib.mapAttrsToList (domain: s: { inherit domain; policy = s.login; }) protected;
        };
      };
    };
    environment.systemPackages = [ pkgs.authelia ];   # `authelia storage user totp`: a lost phone
    systemd.services.authelia-main.serviceConfig.ReadWritePaths = [ "/state/authelia" ];
    systemd.tmpfiles.rules = [ "d /state/authelia 0700 authelia-main authelia-main -" ];

    # Only Traefik, which tells it who is asking, and Trusted (the nodes'
    # checks): anyone else could claim to be somewhere else.
    networking.firewall.extraInputRules = ''
      ip6 saddr { ${lan.services.v6}::${toString table.traefik.host}, ${lan.segments.trusted.v6}::/64 } tcp dport 9091 accept
    '';
  };
}
