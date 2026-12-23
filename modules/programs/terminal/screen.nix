{ self, inputs, ... }: {
  flake.nixosModules.screen = { pkgs, ...}: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
    ];
    environment.systemPackages = with pkgs; [
    ];
    home-manager.users.shot = {
      programs.screen.enable = true;
    };
  };
}
