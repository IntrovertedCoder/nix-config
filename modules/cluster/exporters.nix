{ ... }: {
  # What a node tells Prometheus (modules/services/monitoring.nix), at the
  # ports in _metrics.nix: itself, its clock, and its part of Ceph and Incus.
  # On its Trusted address, and only to the monitoring instance.
  flake.nixosModules.clusterExporters = { config, lib, pkgs, ... }: let
    inherit (config.var.cluster) host;
    lan = import ./_lan.nix;
    ports = (import ./_metrics.nix).node;
    monitoring = "${lan.services.v6}::${toString (import ./_instances.nix).monitoring.host}";
    mgmtIf = "br-trunk.${toString host.vlans.trusted}";
    allow = ''
      iifname "${mgmtIf}" ip6 saddr ${monitoring} tcp dport { ${lib.concatMapStringsSep ", " toString (lib.attrValues ports)} } accept
    '';
  in {
    services.prometheus.exporters = {
      node = { enable = true; port = ports.node; enabledCollectors = [ "systemd" ]; };
      chrony = { enable = true; port = ports.chrony; };
    };
    var.nftFirewall.interfaces.${mgmtIf}.extraRules = allow;
    networking.firewall.extraInputRules = allow;

    # Ceph's and Incus's own exporters are settings in their databases, not
    # files. Set again at every boot, so a new cluster has them too; waits
    # for as long as either isn't there yet.
    systemd.services.cluster-metrics = {
      description = "Switch on the metrics of Ceph and Incus";
      wantedBy = [ "multi-user.target" ];
      after = [ "ceph.target" "incus.service" ];
      path = [ pkgs.ceph pkgs.coreutils config.virtualisation.incus.clientPackage ];
      serviceConfig = { Type = "simple"; Restart = "on-failure"; RestartSec = "30s"; };
      unitConfig.StartLimitIntervalSec = 0;
      script = /* bash */ ''
        timeout 60 ceph mgr module enable prometheus
        # Each disk's speed and delays too; left out unless asked for.
        timeout 60 ceph config set mgr mgr/prometheus/exclude_perf_counters false
        # Per node. No certificate asked: the firewall decides who may read.
        timeout 60 incus config set core.metrics_authentication=false core.metrics_address='[::]:${toString ports.incus}' </dev/null
      '';
    };
  };
}
