{ self, inputs, ... }: {
  flake.nixosModules.mullvad = { pkgs, ...}: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
    ];

    preservation.preserveAt."/persistent" = {
      directories = [
        "/etc/mullvad-vpn"
      ];
      users.shot = {
        directories = [
          ".config/Mullvad VPN"
        ];
      };
    };

    environment.systemPackages = with pkgs; [
    ];
    services.mullvad-vpn = {
      enable = true;
      # 26.11: pkgs.mullvad-vpn is the GUI alone; the daemon is pkgs.mullvad
      # (the default package), the GUI an option of its own.
      gui.enable = true;
    };
    home-manager.users.shot = {
      home.packages = with pkgs; [
      ];
    };
  };
}
