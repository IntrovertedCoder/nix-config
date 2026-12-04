{ self, inputs, ... }: {
  flake.nixosModules.ssh = { pkgs, ...}: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
    ];

    preservation.preserveAt."/persistent" = {
      users.shot = {
        directories = [
          { directory = ".ssh"; mode = "0700"; }
        ];
      };
    };

    home-manager.users.shot = {
      home.packages = with pkgs; [
        sshfs
      ];
      programs.ssh = {
        enable = true;
        enableDefaultConfig = false;
        settings = {
          "*" = {
            ServerAliveInterval = 60;
            AddKeysToAgent = "yes";
            ForwardAgent = "no";
          };
          "10.123.*.*" = {
            User = "shot";
            # The post-quantum key first; ~/.ssh/nixos for what doesn't take
            # it yet (rescue ISOs built before 2026-12, other services).
            IdentityFile = [ "~/.ssh/nixos-pq" "~/.ssh/nixos" ];
            IdentitiesOnly = "yes";
          };
        };
      };
    };
  };
}
