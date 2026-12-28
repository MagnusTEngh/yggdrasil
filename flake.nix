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

      # nixpkgs is behind on talosctl, so take the official release.
      # Its version also decides the Talos and Kubernetes versions of the test cluster.
      talosctlVersion = "1.15.0";
      talosctlReleases = {
        x86_64-linux = {
          name = "linux-amd64";
          sha256 = "609de34d0484df86edd70c75b6718e5de7260f11ca7b55cd68bc629d8fccd8da";
        };
        aarch64-linux = {
          name = "linux-arm64";
          sha256 = "039f7b831dabb96a7811d9e7330a974e9cbf16d6e6f81406a54b1a47ec146399";
        };
        x86_64-darwin = {
          name = "darwin-amd64";
          sha256 = "159d7bc16ed1bf167b695bbf452037293d9cdc5b12621b22ff3b7666e6d4b4a7";
        };
        aarch64-darwin = {
          name = "darwin-arm64";
          sha256 = "09128abdc02211ad46ff4061fddb35e677f899b01cb4d27eb88029a0a9fe88e6";
        };
      };
      talosctl =
        pkgs:
        let
          release = talosctlReleases.${pkgs.stdenv.hostPlatform.system};
          binary = pkgs.fetchurl {
            url = "https://github.com/siderolabs/talos/releases/download/v${talosctlVersion}/talosctl-${release.name}";
            inherit (release) sha256;
          };
        in
        pkgs.runCommand "talosctl-${talosctlVersion}" { } ''
          install -D -m 0755 ${binary} $out/bin/talosctl
        '';

      commonPackages =
        pkgs: with pkgs; [
          uv
          (python3.withPackages (python: [ python.pyyaml ]))
          prek
          statix
          deadnix
          (talosctl pkgs)
          kubectl
          fluxcd
          kubernetes-helm
          sops
          age
          gh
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
