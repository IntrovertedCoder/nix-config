{ self, inputs, ... }: {
  flake.nixosModules.gui = { pkgs, ...}: {
    imports = [
      inputs.home-manager.nixosModules.home-manager
      self.nixosModules.mango
      self.nixosModules.swaybg
      self.nixosModules.foot
      self.nixosModules.uwsm
      self.nixosModules.tuigreet
      self.nixosModules.launcher
      self.nixosModules.pipewire
      self.nixosModules.easyeffects
      self.nixosModules.pulsemixer

      self.nixosModules.firefox
      self.nixosModules.hyprlock
      self.nixosModules.hypridle
      self.nixosModules.polkit
      self.nixosModules.flameshot
      self.nixosModules.cliphist
      self.nixosModules.mako
      self.nixosModules.rbw
      self.nixosModules.displayConfigure
      self.nixosModules.radaromega
      self.nixosModules.gammastep
      self.nixosModules.Vial
      self.nixosModules.imv
      self.nixosModules.mpv
      self.nixosModules.zathura
      self.nixosModules.moonlight
      self.nixosModules.music
      self.nixosModules.anki
    ];
    environment.systemPackages = with pkgs; [
    ];
    home-manager.users.shot = {
      xdg.mimeApps.enable = true;
      home.packages = with pkgs; [
      ];
    };
  };
}
