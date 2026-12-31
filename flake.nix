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

      # What GitHub releases call each system
      releaseNames = {
        x86_64-linux = "linux_amd64";
        aarch64-linux = "linux_arm64";
        x86_64-darwin = "darwin_amd64";
        aarch64-darwin = "darwin_arm64";
      };

      # nixpkgs is behind on talosctl, so take the official release.
      # Its version is also the version of Talos on every machine. Kubernetes has its
      # own, in nodes/shared/versions.yaml.
      # renovate: datasource=github-releases depName=siderolabs/talos
      talosctlVersion = "1.15.0";
      talosctlReleases = {
        x86_64-linux = {
          name = "linux-amd64";
          sha256 = "609de34d0484df86edd70c75b6718e5de7260f11ca7b55cd68bc629d8fccd8da"; # siderolabs/talos v1.15.0
        };
        aarch64-linux = {
          name = "linux-arm64";
          sha256 = "039f7b831dabb96a7811d9e7330a974e9cbf16d6e6f81406a54b1a47ec146399"; # siderolabs/talos v1.15.0
        };
        x86_64-darwin = {
          name = "darwin-amd64";
          sha256 = "159d7bc16ed1bf167b695bbf452037293d9cdc5b12621b22ff3b7666e6d4b4a7"; # siderolabs/talos v1.15.0
        };
        aarch64-darwin = {
          name = "darwin-arm64";
          sha256 = "09128abdc02211ad46ff4061fddb35e677f899b01cb4d27eb88029a0a9fe88e6"; # siderolabs/talos v1.15.0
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

      # flate and flux-schema are not in nixpkgs, so take the official releases
      # renovate: datasource=github-releases depName=home-operations/flate
      flateVersion = "0.8.2";
      flateHashes = {
        x86_64-linux = "04ace7eae3a7f4ed3b3636ce08aeb5f5146866476501005c820efbde0656f2a1"; # home-operations/flate v0.8.2
        aarch64-linux = "f7397ec4f0bc5dd490619497338c04b0771a59814c875be104def7dc3c26e741"; # home-operations/flate v0.8.2
        x86_64-darwin = "1d7722dc35bbc735b33ba88a90ce2e4123c25d16f5083ea5c69eb009c9a16c24"; # home-operations/flate v0.8.2
        aarch64-darwin = "cc64c10e315d163066719a962e3284d946ea7c794f093cc06e47464c056429ab"; # home-operations/flate v0.8.2
      };
      flate =
        pkgs:
        let
          inherit (pkgs.stdenv.hostPlatform) system;
          archive = pkgs.fetchurl {
            url = "https://github.com/home-operations/flate/releases/download/v${flateVersion}/flate_${flateVersion}_${releaseNames.${system}}.tar.gz";
            sha256 = flateHashes.${system};
          };
        in
        pkgs.runCommand "flate-${flateVersion}" { } ''
          tar -xzf ${archive} flate
          install -D -m 0755 flate $out/bin/flate
        '';

      # renovate: datasource=github-releases depName=fluxcd/flux-schema
      fluxSchemaVersion = "0.18.1";
      fluxSchemaHashes = {
        x86_64-linux = "35cc7d9f48defb6f433af6583604ee426a25572aedbb9614cbc6b40856f58057"; # fluxcd/flux-schema v0.18.1
        aarch64-linux = "62b0de83f3814454b0707461caca4f182c91eca2b18d7cb8d299cebd9a82e93b"; # fluxcd/flux-schema v0.18.1
        x86_64-darwin = "d3d2ae67cb79f7bc9e9453fcb4739f40536fec866de5e477713f281e94917d87"; # fluxcd/flux-schema v0.18.1
        aarch64-darwin = "0c369947ccfa080e989f25898aa8302ec0e551e6d3d0a58dfa89a8735c02e848"; # fluxcd/flux-schema v0.18.1
      };
      fluxSchemaRelease =
        pkgs: file: sha256:
        pkgs.fetchurl {
          url = "https://github.com/fluxcd/flux-schema/releases/download/v${fluxSchemaVersion}/flux-schema_${fluxSchemaVersion}_${file}.tar.gz";
          inherit sha256;
        };
      fluxSchema =
        pkgs:
        let
          inherit (pkgs.stdenv.hostPlatform) system;
          archive = fluxSchemaRelease pkgs releaseNames.${system} fluxSchemaHashes.${system};
        in
        pkgs.runCommand "flux-schema-${fluxSchemaVersion}" { } ''
          tar -xzf ${archive} flux-schema
          install -D -m 0755 flux-schema $out/bin/flux-schema
        '';
      # flux-schema fetches its newest schemas from the internet unless it is given a folder,
      # so take the ones that belong to the release
      fluxSchemaCatalog =
        pkgs:
        let
          source =
            fluxSchemaRelease pkgs "source_code"
              "bd47f792a001cbbbdcf70e874e25a9fa264bc65af2f3dd013b05fabc5567c870"; # fluxcd/flux-schema v0.18.1
        in
        pkgs.runCommand "flux-schema-catalog-${fluxSchemaVersion}" { } ''
          mkdir $out
          tar -xzf ${source} --strip-components=2 -C $out catalog/latest
        '';

      commonPackages =
        pkgs: with pkgs; [
          uv
          prek
          statix
          deadnix
          markdownlint-cli
          gitleaks
          (python3.withPackages (python: [ python.pyyaml ]))
          (flate pkgs)
          (fluxSchema pkgs)
          nixdoc
          zensical
          (talosctl pkgs)
          kubectl
          fluxcd
          kubernetes-helm
          kyverno
          crane
          restic
          restic-rest-server
          versitygw
          wget
          curl
          victoriametrics
          jq
          sops
          age
          openssh
          postgresql
          gh
          renovate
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
            FLUX_SCHEMA_CATALOG = fluxSchemaCatalog pkgs;

            shellHook = ''
              echo "Welcome to Yggdrasil development environment!"
              echo "uv is available for Python package management"
            '';
          };
        }
      );
    };
}
