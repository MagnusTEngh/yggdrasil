{
  description = "Nix flake for Yggdrasil";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "x86_64-darwin"
        "aarch64-darwin"
      ];
      forEachSystem = nixpkgs.lib.genAttrs systems;

      commonPackages =
        pkgs: with pkgs; [
          uv
          prek
          statix
          deadnix
        ];

    in
    {
      packages = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          # Default package (can be overridden)
          default = pkgs.hello;
        }
      );

      # Used by the `nixfmt` prek hook
      formatter = forEachSystem (system: nixpkgs.legacyPackages.${system}.nixfmt-tree);

      devShells = forEachSystem (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
        in
        {
          default = pkgs.mkShell {
            name = "Yggdrasil dev environment";

            # Include uv for Python development
            packages = commonPackages pkgs;

            # Environment variables
            shellHook = ''
              echo "Welcome to Yggdrasil development environment!"
              echo "uv is available for Python package management"
            '';
          };
        }
      );
    };
}
