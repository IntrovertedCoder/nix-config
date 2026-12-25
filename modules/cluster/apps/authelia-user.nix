{ ... }: {
  perSystem = { pkgs, lib, ... }: lib.mkIf pkgs.stdenv.hostPlatform.isLinux {
    packages.authelia-user = pkgs.writeShellApplication {
      name = "authelia-user";
      runtimeInputs = [ pkgs.age pkgs.libargon2 pkgs.yq-go pkgs.openssl pkgs.git ];
      text = /* bash */ ''
        # Add a login for the web apps, or give one a new password
        # (modules/services/authelia.nix):
        #
        #   nix run .#authelia-user -- [name]      (shot, if left out)
        #
        # The list is secrets/authelia-users.age. It holds only hashes, and
        # neither those nor the password touch the disk here. The new list
        # reaches Authelia with its next update.
        user=''${1:-shot}
        [[ $user =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "a name of small letters, digits, - and _, please" >&2; exit 1; }
        AGE_IDENTITY=''${AGE_IDENTITY:-$HOME/.ssh/nixos-age}
        file=secrets/authelia-users.age
        [ -f "$file" ] || { echo "run this from the nix-config checkout" >&2; exit 1; }

        read -rsp "Password for $user: " pw; echo
        [ "''${#pw}" -ge 12 ] || { echo "at least 12 characters, please" >&2; exit 1; }
        read -rsp "Again: " again; echo
        [ "$pw" = "$again" ] || { echo "those differ" >&2; exit 1; }

        hash=$(printf %s "$pw" | argon2 "$(openssl rand -hex 8)" -id -t 3 -m 16 -p 4 -l 32 -e)
        # The address is never used, but Authelia wants one for its codes.
        new=$(age -d -i "$AGE_IDENTITY" "$file" \
          | U=$user H=$hash yq '.users[env(U)] = {"displayname": env(U), "password": strenv(H), "email": env(U) + "@localhost"}')
        age -R secrets/recipients/shot.pub -R secrets/recipients/authelia.pub -o "$file.new" <<<"$new"
        mv "$file.new" "$file"
        git add "$file"
        echo "saved in $file. Logins in it:"
        yq '.users | keys | .[]' <<<"$new"
      '';
    };
  };
}
