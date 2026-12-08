{ self, inputs, ... }: {
  flake.nixosModules.devenv = { pkgs, lib, ...}: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
    ];

    preservation.preserveAt."/persistent" = {
      users.shot = {
        directories = [
          ".local/share/devenv"
          ".cache/devenv"
        ];
      };
    };

    environment.systemPackages = with pkgs; [
    ];
    home-manager.users.shot = {
      programs.fish.interactiveShellInit = lib.mkAfter /* fish */ ''
        devenv hook fish -- | source
      '';
      home.packages = with pkgs; [
        devenv
      ];
    };
  };
}
