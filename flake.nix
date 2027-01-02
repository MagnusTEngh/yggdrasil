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
      flateVersion = "0.8.3";
      flateHashes = {
        x86_64-linux = "94dbde7a1cbfaea607379cf30142dce65b2d12e5a95cc7951fb4f738982c18cc"; # home-operations/flate v0.8.3
        aarch64-linux = "f7bc9ec34b6de9da686e76ea94a8b4be2ff6abf0c4c87c4fab0760cefc12a720"; # home-operations/flate v0.8.3
        x86_64-darwin = "332c0f7f534f06c303c1f814cf2324bba3285cadb0398094d9c15ebccccf4ff1"; # home-operations/flate v0.8.3
        aarch64-darwin = "9e1116fede10db2702ead348a2ade7161264cf57d243f7356949e15b7171df7d"; # home-operations/flate v0.8.3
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
      fluxSchemaVersion = "0.9.0";
      fluxSchemaHashes = {
        x86_64-linux = "104b764a53bcec30ec856a6a3efaecd13abf606099f0b057932027d755313cdb"; # fluxcd/flux-schema v0.9.0
        aarch64-linux = "9fd66772ccc834647f01228b71ff49fab3afe707e792f5ca0532f0d35f7697c6"; # fluxcd/flux-schema v0.9.0
        x86_64-darwin = "6463b8207b8bf802d1413a02699357d8fee6bf0a522cdff364d5f32db6c633de"; # fluxcd/flux-schema v0.9.0
        aarch64-darwin = "46d565350421303e476168580648903b677e58ccd3bf038ef180d2856e92642b"; # fluxcd/flux-schema v0.9.0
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
              "e5b39e360cf11ba81c10aa906a77fc52e6ffd56e5a1e010d31e88c7808a3b1ed"; # fluxcd/flux-schema v0.9.0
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
          (python3.withPackages (python: [
            python.cryptography
            python.pyyaml
          ]))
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
