{
  description = "QNix Installation ISO";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      disko,
      ...
    }@inputs:
    let
      system = "x86_64-linux";
      pkgs = import nixpkgs {
        inherit system;
      };
    in
    {
      nixosConfigurations.iso = nixpkgs.lib.nixosSystem {
        inherit system;
        modules = [
          "${nixpkgs}/nixos/modules/installer/cd-dvd/installation-cd-minimal.nix"
          ./modules/iso.nix
          disko.nixosModules.disko
        ];
        specialArgs = { inherit inputs self; };
      };

      packages.${system} = {
        iso = self.nixosConfigurations.iso.config.system.build.isoImage;

        # Script to copy ISO with proper permissions for libvirt
        copy-iso =
          let
            isoPath = self.nixosConfigurations.iso.config.system.build.isoImage;
          in
          pkgs.writeShellApplication {
            name = "copy-qnix-iso";
            runtimeInputs = [
              pkgs.coreutils
              pkgs.findutils
            ];
            text = ''
              set -e
              ISO_SRC=$(find "${isoPath}/iso" -name "*.iso" -type f | head -1)
              if [ -z "$ISO_SRC" ] || [ ! -f "$ISO_SRC" ]; then
                echo "Error: ISO not found. Build it first with: nix build .#iso"
                exit 1
              fi

              DEST_DIR="''${1:-$HOME/Documents}"
              mkdir -p "$DEST_DIR"
              ISO_NAME=$(basename "$ISO_SRC")
              DEST="$DEST_DIR/$ISO_NAME"

              echo "Copying ISO to $DEST..."
              cp "$ISO_SRC" "$DEST"
              chmod 644 "$DEST"
              echo "✓ ISO copied to $DEST with proper permissions"
              echo "  You can now use this ISO with virt-manager"
            '';
          };
      };
    };
}
