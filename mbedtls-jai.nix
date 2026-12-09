# The mbedTLS that stdlib/Extensions/Tls links against, built the way the compiler repository
# builds it: the pinned mbedTLS source, the repository's configuration header, its C glue and its
# pkparse patch, all driven by the repository's own native-library builder (mbedtls-driver.py).
#
# The build is pure: the source is fetched once and pinned by hash, and nothing reaches the network
# during the build. `tools` is jacket's tools tree (builder, glue, manifest) at the pinned rev, taken
# from the flake's jacket input via sourceInfo.outPath. The mbedtls version and hash below must match
# that rev's tools/native/native-libs.json (sources.mbedtls); the driver reads the unit list from it.
{
  lib,
  stdenv,
  fetchurl,
  python3,
  tools,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "mbedtls-jai";
  version = "3.6.7";

  # Pinned by tools/native/native-libs.json (sources.mbedtls); the hash is that file's sha256 in
  # SRI form. Bump both together when the repository moves the pin.
  src = fetchurl {
    url = "https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-3.6.7/mbedtls-3.6.7.tar.bz2";
    hash = "sha256-p+i8vsDm92G0ryTyVndiazX3YvaO73nAhnejYyEtEfY=";
  };
  sourceRoot = "mbedtls-3.6.7";

  # cc links the shared library; ar/nm pack the archive and check it; python3 runs the driver.
  nativeBuildInputs = [
    python3
    stdenv.cc
    stdenv.cc.bintools
  ];

  # The platform directory name the repository's builder uses (its host_platform()).
  jaiTargetPlatform =
    if stdenv.hostPlatform.isDarwin then
      "macos-" + (if stdenv.hostPlatform.isAarch64 then "arm64" else "x64")
    else if stdenv.hostPlatform.isLinux then
      "linux-" + (if stdenv.hostPlatform.isx86_64 then "x64" else "arm64")
    else
      throw "mbedtls-jai: unsupported platform ${stdenv.hostPlatform.system}";

  # The builder derives the checkout root from its own location, so the tools tree is copied to
  # <build>/repo/tools and the builder runs from there; mbedTLS is compiled from the unpacked src.
  # Staging under $out keeps the build and install phases free of any working-directory assumptions.
  buildPhase = ''
    runHook preBuild
    mkdir -p repo "$out/stage"
    cp -r ${tools} repo/tools
    export JAGENT_TOOLS="$PWD/repo/tools"
    export MBEDTLS_SRC="$PWD"
    export MBEDTLS_OUT="$out/stage"
    export MBEDTLS_PLAT=${finalAttrs.jaiTargetPlatform}
    python3 ${./mbedtls-driver.py}
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    mkdir -p $out/lib
    cp "$out/stage/libmbedtls.a" "$out/stage/libmbedtls.so" $out/lib/
    cp -r "$out/stage/licenses" "$out/lib/licenses"
    rm -rf "$out/stage"
    runHook postInstall
  '';

  meta = with lib; {
    description = "mbedTLS with the Jai glue, built for stdlib/Extensions/Tls";
    longDescription = ''
      The mbedTLS 3.6.7 that the Jai standard library's Tls and Http modules bind, compiled with
      the repository's configuration, C glue and pkparse patch via its own native-library builder.
      jaic links it with -lmbedtls from a JAIC_NATIVE_LIBS directory containing libmbedtls.a/.so.
    '';
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
      "aarch64-darwin"
    ];
  };
})
