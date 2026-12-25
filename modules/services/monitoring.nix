{ self, ... }: {
  # What the cluster measures about itself, and what it says when something
  # is wrong:
  #
  #   Prometheus     asks every node, router and service instance twice a
  #                  minute (ports: modules/cluster/_metrics.nix and `metrics`
  #                  in _instances.nix) and checks the rules below
  #   Alertmanager   sends what they find to Discord's action-required
  #                  channel; https://alerts.<domain> to silence one
  #   Grafana        the graphs, https://grafana.<domain>
  #
  # Both pages are behind Authelia, and Grafana takes the name from there:
  # one login. healthchecks.io stays the outside watcher (healthchecks.nix):
  # it notices when the cluster can't say anything any more, and this too, by
  # its check elements-monitoring, which an always-firing alert keeps up.
  #
  # The numbers are on the state volume, up to a year of them or three
  # quarters of its size, whichever comes first.
  flake.nixosModules.monitoringService = { config, lib, pkgs, ... }: let
    lan = import ../cluster/_lan.nix;
    sites = import ../cluster/_sites.nix;
    ports = import ../cluster/_metrics.nix;
    # An instance doesn't know which cluster it's in; its entry says so.
    cluster = (import ../cluster/_clusters.nix).${config.var.instance.cluster or "elements"};
    services = lib.filterAttrs (_: i: i ? host) cluster.instances;

    v6 = prefix: n: "[${prefix}::${toString n}]";
    target = role: name: addr: port: { targets = [ "${addr}:${toString port}" ]; labels = { instance = name; inherit role; }; };
    nodes = port: lib.mapAttrsToList (n: h: target "node" n (v6 lan.segments.trusted.v6 h.lanId) port) cluster.hosts;
    routers = port: lib.mapAttrsToList (n: h: target "router" "${n}-router" (v6 lan.segments.transit.v6 (h.id + 1)) port) cluster.hosts;
    instance = n: port: target "service" n (v6 lan.services.v6 services.${n}.host) port;
    ownJobs = lib.concatLists (lib.mapAttrsToList (n: i:
      lib.mapAttrsToList (job: port: { job_name = job; static_configs = [ (instance n port) ]; }) (i.metrics or { })) services);

    siteOf = port: lib.findFirst (n: (sites.${n}.instance or "") == "monitoring" && sites.${n}.port == port)
      (throw "_sites.nix: nothing for monitoring's port ${toString port}") (lib.attrNames sites);
    grafanaPort = 3000;
    alertsPort = 9093;
    traefik = "${lan.services.v6}::${toString cluster.instances.traefik.host or (import ../cluster/_instances.nix).traefik.host}";

    # Three quarters of the volume, in MB (Prometheus wants whole numbers).
    keep = "${toString (lib.toInt (lib.removeSuffix "GiB" config.var.instance.volumes.state.size) * 750)}MB";

    alert = name: expr: for: severity: summary: {
      alert = name; inherit expr for;
      labels = { inherit severity; };
      annotations = { inherit summary; };
    };
    disk = ''{fstype!~"tmpfs|ramfs|squashfs|overlay|virtiofs|fuse.*"}'';
    rules = [
      # ---- is it there
      # Not Ceph's managers: the two standing by never answer (missing
      # numbers have their own rule below).
      (alert "Not answering" ''up{job!="ceph"} == 0'' "10m" "critical"
        "{{ $labels.instance }} doesn't answer ({{ $labels.job }})")
      (alert "Service failed" ''node_systemd_unit_state{state="failed"} == 1'' "15m" "warning"
        "{{ $labels.name }} has failed on {{ $labels.instance }}")
      (alert "Ring link down" ''node_network_up{role="node", device=~"${lib.concatStringsSep "|" (lib.unique (lib.concatMap (h: h.ring) (lib.attrValues cluster.hosts)))}"} == 0'' "10m" "warning"
        "{{ $labels.device }} on {{ $labels.instance }} has no link: the ring has lost its spare path")

      # ---- space, memory, heat, time
      (alert "Disk nearly full" ''node_filesystem_avail_bytes${disk} / node_filesystem_size_bytes${disk} < 0.10'' "15m" "critical"
        "{{ $labels.mountpoint }} on {{ $labels.instance }} has {{ $value | humanizePercentage }} left")
      (alert "Disk filling up" ''node_filesystem_avail_bytes${disk} / node_filesystem_size_bytes${disk} < 0.40 and predict_linear(node_filesystem_avail_bytes${disk}[12h], 3 * 86400) < 0 and count_over_time(node_filesystem_avail_bytes${disk}[12h]) > 1200'' "2h" "warning"
        "{{ $labels.mountpoint }} on {{ $labels.instance }} is full within 3 days at this pace")
      (alert "Out of memory" ''node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes < 0.05'' "15m" "warning"
        "{{ $labels.instance }} has {{ $value | humanizePercentage }} of its memory left")
      (alert "Hot" ''max by (instance) (node_hwmon_temp_celsius{role="node"}) > 95'' "10m" "warning"
        "{{ $labels.instance }} is at {{ $value }} °C")
      # Ceph's monitors stop agreeing at 0.05 s.
      (alert "Clock drifting" ''abs(chrony_tracking_last_offset_seconds) > 0.02'' "5m" "warning"
        "{{ $labels.instance }}'s clock is off by {{ $value | humanizeDuration }}")

      # ---- Ceph
      (alert "Ceph is broken" ''ceph_health_status == 2'' "5m" "critical" "Ceph says HEALTH_ERR: cluster debug")
      # What it is about, by name; not the reboots of a weekly update.
      (alert "Ceph warning" ''ceph_health_detail == 1'' "30m" "warning" "Ceph: {{ $labels.name }}")
      # (Both of these only judge once they have nearly their whole window:
      # minutes of numbers predict anything.)
      (alert "Ceph filling up" ''predict_linear(ceph_cluster_total_used_bytes[3d], 14 * 86400) > 0.85 * ceph_cluster_total_bytes and count_over_time(ceph_cluster_total_used_bytes[3d]) > 7200'' "6h" "warning"
        "Ceph is 85% full within two weeks at this pace")
      (alert "Ceph's numbers are missing" ''absent(ceph_health_status)'' "15m" "warning" "No manager gives Ceph's numbers")

      # ---- the web pages
      (alert "Certificate running out" ''traefik_tls_certs_not_after - time() < 14 * 86400'' "1h" "critical"
        "The certificate for {{ $labels.cn }} runs out in {{ $value | humanizeDuration }}: Traefik isn't renewing it")
      (alert "DNS failing" ''sum by (instance) (rate(blocky_error_total[10m])) > 1'' "10m" "warning"
        "Blocky on {{ $labels.instance }} fails {{ $value | humanize }} lookups a second")

      # Always firing, so its silence means this isn't working.
      { alert = "Watchdog"; expr = "vector(1)"; labels.severity = "none"; annotations.summary = "Alerts work"; }
    ];

    dashboard = id: rev: hash: pkgs.fetchurl {
      name = "grafana-${toString id}.json";
      url = "https://grafana.com/api/dashboards/${toString id}/revisions/${toString rev}/download";
      inherit hash;
    };
    # Ready-made ones. Made for importing by hand: the names of their data
    # source filled in, and the panels that want Loki (logs) left out.
    dashboards = pkgs.runCommand "dashboards" { nativeBuildInputs = [ pkgs.jq ]; } (''
      mkdir $out
    '' + lib.concatStrings (lib.mapAttrsToList (name: file: ''
      sed -e 's/''${DS_INCUS}/prometheus/g' -e 's/''${VAR_BLOCKY_URL}//g' ${file} \
        | jq --arg t "${name}" 'def noloki: map(select((.datasource? | tostring | test("LOKI")) | not) | if .panels then .panels |= noloki else . end);
            del(.__inputs, .__requires, .id) | .title = $t | .uid = ($t | ascii_downcase | gsub("[^a-z]+"; "-")) | .panels |= noloki' \
        > "$out/${name}.json"
    '') {
      "Machines" = dashboard 1860 46 "sha256-5Y3cXcU11MkB+U2pZIvD49Wue2946Y4YW86LKJlhzqM=";
      "Ceph" = dashboard 2842 18 "sha256-PhLzUsftkdO5RAx46oywVJIVyqbi2ot433QTIqTaNAI=";
      "Instances" = dashboard 19727 2 "sha256-3+f11v3qfTmM6poCwjUAlQmyZNs9X0TwcCdxFTreyuQ=";
      "Web" = dashboard 17346 9 "sha256-OtMp0nNxIPMvZ6qwg/JFtVTqXE7IN4/u5xlu9ruffak=";
      "Ad blocking" = dashboard 13768 8 "sha256-gwPOcnVC7BXTlhOCRvENAXZfGdQGVCPEUrLCl4ASkVE=";
      "DNS" = dashboard 9604 2 "sha256-rDwPBgOPBpjVwWLm0S0+T7wpAvm1Y8KSr6EQAaWafnw=";
    }));
  in {
    # ------------------------------------------------------------ Prometheus
    services.prometheus = {
      enable = true;
      listenAddress = "[::1]";
      globalConfig = { scrape_interval = "30s"; evaluation_interval = "30s"; };
      retentionTime = "1y";
      extraFlags = [ "--storage.tsdb.retention.size=${keep}" ];
      scrapeConfigs = [
        { job_name = "node"; static_configs = nodes ports.node.node ++ routers ports.router.node
            ++ map (n: instance n ports.instance.node) (lib.attrNames services); }
        { job_name = "chrony"; static_configs = nodes ports.node.chrony; }
        # Every manager is asked, and the active one answers: the same
        # series, whichever that is.
        { job_name = "ceph"; honor_labels = true; static_configs = nodes ports.node.ceph;
          metric_relabel_configs = [ { target_label = "instance"; replacement = "ceph"; } { regex = "role"; action = "labeldrop"; } ]; }
        # Each member answers for the instances on it.
        { job_name = "incus"; scheme = "https"; metrics_path = "/1.0/metrics";
          tls_config.insecure_skip_verify = true;   # a certificate of its own making
          static_configs = nodes ports.node.incus; }
        { job_name = "blocky"; static_configs = routers ports.router.blocky; }
        { job_name = "unbound"; static_configs = routers ports.router.unbound; }
      ] ++ ownJobs;
      alertmanagers = [{ static_configs = [{ targets = [ "[::1]:${toString alertsPort}" ]; }]; }];
      rules = [ (builtins.toJSON { groups = [{ name = "elements"; inherit rules; }]; }) ];
    };

    # ---------------------------------------------------------- Alertmanager
    age.secrets = {
      discord-urgent-webhook.file = ../../secrets/discord-urgent-webhook.age;
      cluster-healthchecks-ping-key.file = ../../secrets/cluster-healthchecks-ping-key.age;
    };
    services.prometheus.alertmanager = {
      enable = true;
      port = alertsPort;
      webExternalUrl = "https://${siteOf alertsPort}";
      extraFlags = [ "--cluster.listen-address=" ];   # there's only one
      configuration = {
        route = {
          receiver = "discord";
          group_by = [ "alertname" ];
          group_wait = "1m";
          group_interval = "10m";
          repeat_interval = "1d";
          routes = [{
            matchers = [ ''alertname="Watchdog"'' ];
            receiver = "healthchecks";
            # Every 5 minutes. The repeat has to be the shorter one, or every
            # other ping is skipped as too soon.
            group_wait = "0s"; group_interval = "5m"; repeat_interval = "4m";
          }];
        };
        # A machine that's gone: not also each thing on it.
        inhibit_rules = [{
          source_matchers = [ ''alertname="Not answering"'' ''job="node"'' ];
          target_matchers = [ ''alertname=~"Not answering|Clock drifting|Ring link down"'' ''job!="node"'' ];
          equal = [ "instance" ];
        }];
        receivers = [
          { name = "discord"; discord_configs = [{
              webhook_url_file = "/run/credentials/alertmanager.service/discord";
              send_resolved = true;
              title = ''{{ if eq .Status "firing" }}{{ .CommonLabels.alertname }}{{ else }}Over: {{ .CommonLabels.alertname }}{{ end }}'';
              message = "{{ range .Alerts }}- {{ .Annotations.summary }}\n{{ end }}";
            }]; }
          { name = "healthchecks"; webhook_configs = [{ url_file = "/run/alertmanager/watchdog"; send_resolved = false; }]; }
        ];
      };
    };
    systemd.services.alertmanager = {
      serviceConfig = {
        LoadCredential = [
          "discord:${config.age.secrets.discord-urgent-webhook.path}"
          "ping-key:${config.age.secrets.cluster-healthchecks-ping-key.path}"
        ];
        RuntimeDirectory = "alertmanager";
        RuntimeDirectoryMode = "0700";
        # A user of its own, so its files (silences) can be on /state.
        DynamicUser = lib.mkForce false;
        User = "alertmanager";
        BindPaths = [ "/state/alertmanager:/var/lib/alertmanager" ];
      };
      preStart = ''
        printf 'https://hc-ping.com/%s/${cluster.label}-monitoring?create=1' \
          "$(cat "$CREDENTIALS_DIRECTORY/ping-key")" > /run/alertmanager/watchdog
      '';
    };

    # --------------------------------------------------------------- Grafana
    services.grafana = {
      enable = true;
      dataDir = "/state/grafana";
      # Not part of Grafana any more; without this it fetches it at start.
      declarativePlugins = [ pkgs.grafanaPlugins.prometheus ];
      settings = {
        server = {
          http_addr = "::"; http_port = grafanaPort;
          domain = siteOf grafanaPort; root_url = "https://${siteOf grafanaPort}/";
        };
        # Who it is comes from Authelia, through Traefik and nobody else.
        "auth.proxy" = {
          enabled = true; header_name = "Remote-User"; header_property = "username";
          headers = "Name:Remote-Name"; auto_sign_up = true; whitelist = traefik;
        };
        auth.disable_login_form = true;
        users = { auto_assign_org_role = "Admin"; default_theme = "system"; };
        security = {
          disable_initial_admin_creation = true;
          secret_key = "$__file{/state/grafana/secret-key}";
        };
        analytics = { reporting_enabled = false; check_for_updates = false; check_for_plugin_updates = false; };
        news.news_feed_enabled = false;
        dashboards.default_home_dashboard_path = "${dashboards}/Machines.json";
      };
      provision = {
        enable = true;
        datasources.settings.datasources = [{
          name = "Prometheus"; uid = "prometheus"; type = "prometheus"; access = "proxy";
          url = "http://[::1]:${toString config.services.prometheus.port}"; isDefault = true;
          jsonData.timeInterval = "30s";
        } {
          name = "Alerts"; uid = "alerts"; type = "alertmanager"; access = "proxy";
          url = "http://[::1]:${toString alertsPort}"; jsonData.implementation = "prometheus";
        }];
        dashboards.settings.providers = [{ name = "elements"; options.path = dashboards; }];
      };
    };
    systemd.services.grafana.preStart = lib.mkBefore ''
      [ -s /state/grafana/secret-key ] || (umask 077; head -c 32 /dev/urandom | base64 -w0 > /state/grafana/secret-key)
    '';

    # ----------------------------------------------------------------- state
    users.users.alertmanager = { isSystemUser = true; group = "alertmanager"; };
    users.groups.alertmanager = { };
    systemd.services.prometheus.serviceConfig.BindPaths = [ "/state/prometheus:/var/lib/${config.services.prometheus.stateDir}" ];
    systemd.tmpfiles.rules = [
      "d /state/prometheus 0700 prometheus prometheus -"
      "d /state/alertmanager 0700 alertmanager alertmanager -"
      "d /state/grafana 0750 grafana grafana -"
    ];

    # Only through Traefik; the nodes may check on Grafana.
    networking.firewall.extraInputRules = ''
      ip6 saddr ${traefik} tcp dport { ${toString grafanaPort}, ${toString alertsPort} } accept
      ip6 saddr ${lan.segments.trusted.v6}::/64 tcp dport ${toString grafanaPort} accept
    '';
  };
}
