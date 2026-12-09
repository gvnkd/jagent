{
  description = "jagent — a minimal Jai agent harness, and the dev shell that builds it";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    # Pinned to b13c7d94 (2026-12-07, jaic 0.45.0). jacket@master from 75aaa557 on adds
    # crates/jaic-syntax/src/citations.rs, which include_str!s docs/sources/*.md, but
    # nix/jaic.nix's fileset still strips docs/ from the flake source, so those revs fail
    # to build. Unpin once upstream ships docs/sources in the jaic fileset.
    jacket.url = "github:matteopolak/jacket/b13c7d94b9a98181efb7ea7de90844ff0425452a";
    jacket.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs =
    {
      self,
      nixpkgs,
      jacket,
      ...
    }@inputs:
    let
      inherit (nixpkgs) lib;
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      forAllSystems = lib.genAttrs systems;
      pkgsFor = system: nixpkgs.legacyPackages.${system};

      # The source tree nix fetched for the jacket input (its flake source, git-filtered). Its
      # tools/ holds the native-library builder, the mbedTLS glue and the manifest; its stdlib/ is
      # the standard library jaic compiles against.
      jacketSrc = jacket.sourceInfo.outPath;

      # The mbedTLS that stdlib/Extensions/Tls links, built with the glue from that same rev.
      mbedtlsJaiFor = system: (pkgsFor system).callPackage ./mbedtls-jai.nix { tools = "${jacketSrc}/tools"; };
    in
    {
      packages = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          mbedtls = mbedtlsJaiFor system;
        in
        {
          inherit mbedtls;
          default = mbedtls;

          # The harness itself, so `nix build .#packages.<system>.jagent` works
          # and the check below can run it against the mock.
          jagent = pkgs.stdenv.mkDerivation {
            pname = "jagent";
            version = "0.1.0";
            src = lib.cleanSource ./.;

            nativeBuildInputs = [
              jacket.packages.${system}.default # jaic
              mbedtls
              pkgs.stdenv.cc
              pkgs.stdenv.cc.bintools
            ];

            JAIC_STDLIB = "${jacketSrc}/stdlib";
            JAIC_NATIVE_LIBS = "${mbedtls}/lib";

            buildPhase = ''
              runHook preBuild
              # jaic unpacks/builds its crash runtime under a cache dir; the
              # sandbox has no HOME, so point it at the build dir.
              export HOME=$TMPDIR
              export JAIC_CACHE_DIR=$TMPDIR/jaic-cache
              jaic jagent.jai -exe jagent
              runHook postBuild
            '';

            installPhase = ''
              runHook preInstall
              install -Dm755 jagent -t $out/bin
              runHook postInstall
            '';
          };
        }
      );

      # End-to-end test: starts mock_server.py and asserts the harness's
      # streaming/non-streaming tool loops, the env overrides and the timeout
      # path. Offline: no API key, no network.
      checks = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          jagent = self.packages.${system}.jagent;
        in
        rec {
          # The test binds 127.0.0.1 mock servers; the nix sandbox forbids
          # loopback networking, so this check runs without a chroot (like
          # most network tests in nixpkgs, marked __noChroot).
          default = pkgs.runCommand "jagent-test" {
            nativeBuildInputs = [ jagent pkgs.python3 ];
            __noChroot = true;
          } ''
            cp ${./test.sh} $TMPDIR/test.sh
            cp ${./mock_server.py} $TMPDIR/mock_server.py
            chmod +x $TMPDIR/test.sh
            HOME=$TMPDIR $TMPDIR/test.sh $(command -v jagent)
            touch $out
          '';
        }
      );

      devShells = forAllSystems (
        system:
        let
          pkgs = pkgsFor system;
          mbedtls = self.packages.${system}.mbedtls;
        in
        {
          default = pkgs.mkShell {
            packages = [
              jacket.packages.${system}.default # jaic, jailsp, jailint
              mbedtls # libmbedtls.a/.so with the Jai glue, for -lmbedtls
              pkgs.stdenv.cc # cc, the linker driver jaic runs
              pkgs.stdenv.cc.bintools # ar, nm, ld
              pkgs.python3 # the mock server and the repository's tooling
              pkgs.cacert # TLS trust anchors
            ];

            # The jacket jaic already finds its stdlib beside the binary; setting this also makes an
            # externally built jaic (cargo build -p jaic-cli) work in this shell.
            JAIC_STDLIB = "${jacketSrc}/stdlib";
            # Where jaic links -lmbedtls from: libmbedtls.a/.so carrying the Jai TLS glue. Nixpkgs'
            # own mbedtls lacks that glue, so it cannot be used here.
            JAIC_NATIVE_LIBS = "${mbedtls}/lib";

            shellHook = ''
              # The Jai TLS glue reads SSL_CERT_FILE for its trust anchors; NixOS has no /etc bundle,
              # and the cacert hook only exports NIX_SSL_CERT_FILE (the same file). A bare SSL_CERT_FILE
              # mkShell attribute does not reach the interactive shell here, unlike the JAIC_* vars
              # below, so it is exported in the hook — which runs on every nix develop entry path.
              export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"

              echo "jagent dev shell"
              echo "  jaic:             $(command -v jaic || echo 'not found')"
              echo "  JAIC_STDLIB:      $JAIC_STDLIB"
              echo "  JAIC_NATIVE_LIBS: $JAIC_NATIVE_LIBS"
              echo "build with:  jaic jagent.jai -exe jagent && ./jagent \"your task\""
            '';
          };
        }
      );
    };
}
