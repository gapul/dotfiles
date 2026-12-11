# ArtCraft's crafting apps (getartcraft.com/apps): open-source, pure-Rust
# clean-room takes on the Adobe suite - PhotoCraft (Photoshop), VectorCraft
# (Illustrator), FilmCraft (Premiere), LightCraft (Lightroom), PdfCraft
# (Acrobat), EffectCraft (After Effects), DesignCraft (InDesign) - plus the
# later ones outside Adobe: WordCraft (Word), GridCraft (Excel), DeckCraft
# (PowerPoint), SoundCraft (Pro Tools) and CADCraft (AutoCAD).
#
# Not in nixpkgs and no casks, so the official builds are repackaged: the universal
# dmg on darwin, the x86_64 tarball on Linux (nixos-laptop).
# All twelve share one release layout under github.com/storytold, so one list.
# Upstream is early alpha and releases near-daily; bump version + hash here.
#
# The dmgs are HFS+ and hdiutil cannot attach inside the build sandbox, so 7zz
# reads them. 7zz writes extended attributes out as `name:com.apple.*` sidecar
# files, which would break the code seal; they are deleted so the bundles stay
# "Notarized Developer ID" (Storytold, DJ6XS33FX8).
{
  lib,
  stdenv,
  stdenvNoCC,
  fetchurl,
  _7zz,
  autoPatchelfHook,
  makeWrapper,
  alsa-lib,
  dbus,
  libGL,
  libxkbcommon,
  vulkan-loader,
  wayland,
  libx11,
  libxcursor,
  libxi,
  libxcb,
}:
let
  mkCraftDarwin =
    {
      name,
      version,
      hash,
      ...
    }:
    let
      pname = lib.toLower name;
    in
    stdenvNoCC.mkDerivation {
      inherit pname version;

      src = fetchurl {
        url = "https://github.com/storytold/${pname}/releases/download/v${version}/${pname}-${version}-macos-universal.dmg";
        inherit hash;
      };

      nativeBuildInputs = [ _7zz ];

      unpackPhase = ''
        runHook preUnpack
        7zz x -snld $src
        find . -name '*:com.apple.*' -delete
        runHook postUnpack
      '';

      # The volume folder is "<Name> <version>" for most apps but just "<Name>" for
      # some releases, so the bundle is located rather than assumed.
      sourceRoot = ".";

      dontFixup = true;

      installPhase = ''
        runHook preInstall
        mkdir -p $out/Applications
        cp -R "$(find . -maxdepth 2 -name ${name}.app -print -quit)" $out/Applications/
        runHook postInstall
      '';

      meta = {
        description = "${name}, an open-source pure-Rust creative app from ArtCraft";
        homepage = "https://github.com/storytold/${pname}";
        platforms = lib.platforms.darwin;
        sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
      };
    };

  # The Linux builds link only libc, libgcc and (FilmCraft/EffectCraft) ALSA; the
  # window, GPU and portal libraries are dlopen()ed at runtime (winit, wgpu, zbus),
  # which autoPatchelf cannot see, so they go on LD_LIBRARY_PATH instead.
  runtimeLibs = [
    vulkan-loader
    libGL
    wayland
    libxkbcommon
    libx11
    libxcursor
    libxi
    libxcb
    dbus
  ];

  mkCraftLinux =
    {
      name,
      version,
      linuxHash,
      ...
    }:
    let
      pname = lib.toLower name;
    in
    stdenv.mkDerivation {
      inherit pname version;

      src = fetchurl {
        url = "https://github.com/storytold/${pname}/releases/download/v${version}/${pname}-${version}-linux-x86_64.tar.gz";
        hash = linuxHash;
      };

      nativeBuildInputs = [
        autoPatchelfHook
        makeWrapper
      ];
      buildInputs = [
        stdenv.cc.cc.lib
        alsa-lib
      ];

      installPhase = ''
        runHook preInstall
        mkdir -p $out
        cp -R bin share $out/
        for b in $out/bin/*; do
          wrapProgram "$b" --prefix LD_LIBRARY_PATH : ${lib.makeLibraryPath runtimeLibs}
        done
        runHook postInstall
      '';

      meta = {
        description = "${name}, an open-source pure-Rust creative app from ArtCraft";
        homepage = "https://github.com/storytold/${pname}";
        platforms = [ "x86_64-linux" ];
        mainProgram = pname;
        sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
      };
    };

  mkCraft = if stdenvNoCC.hostPlatform.isDarwin then mkCraftDarwin else mkCraftLinux;
in
map mkCraft [
  {
    name = "PhotoCraft";
    version = "0.24.6";
    hash = "sha256-JzdKNISTMABZJzysS49i3cLXMrlGuQvsQoIOtvgPIRc=";
    linuxHash = "sha256-tP4llN8UgaPCQ0js+qsmEehZT3Vzc7cJdfWAJjWieFk=";
  }
  {
    name = "VectorCraft";
    version = "0.25.3";
    hash = "sha256-FAAkzi8hrUZyB/TYeqfoFQJM/B5Jw+SrJtGalCE1xvE=";
    linuxHash = "sha256-58MxsmYnN5KEMUS7vaWJrZXNvLecIQ/zPV4Q/zU5lfE=";
  }
  {
    name = "FilmCraft";
    version = "0.21.1";
    hash = "sha256-mGOISvLkyz7zV9Xd03P2LGJNYvj+yfMdCaE2skPVM8M=";
    linuxHash = "sha256-iZ6ILgsJ7Lt/OQOzurxh53T7nFFwdOPwxHr7G5G5oXI=";
  }
  {
    name = "LightCraft";
    version = "0.22.0";
    hash = "sha256-KWWDqXcdXBRSXTKkP3AnVpkwOmkQd09J8U5NyvMajCQ=";
    linuxHash = "sha256-EDsxeAR752jSn4hhYwhgSjR0wwVXW9QvkiEDk58VJGw=";
  }
  {
    name = "PdfCraft";
    version = "0.23.2";
    hash = "sha256-Jq7/9az1VkEbpxVYak4pkpBGam5FyZUMmLKAa5d6xWQ=";
    linuxHash = "sha256-gihdRb2cpFCsRTEyjUW7JfGmBjzpqO8+gMp2V46khX4=";
  }
  {
    name = "EffectCraft";
    version = "0.26.0";
    hash = "sha256-DlIvUkFovgVtV1whb4/wyU7PkX87H4BuNSyCr2AgkXk=";
    linuxHash = "sha256-0XYDXv1auwqLVeOHUEqpz3HQC0+9Vi0g9o+t9v7HN1c=";
  }
  {
    name = "DesignCraft";
    version = "0.22.0";
    hash = "sha256-Rq2cmCbsWRXUaC0ita3W2rluNLSxrne9rsIoRBLdNEM=";
    linuxHash = "sha256-zvOVbLvU3xCHvIRSAOWeXEeGZqQLGCnUuWWS4Af9m6Y=";
  }
  {
    name = "WordCraft";
    version = "0.21.0";
    hash = "sha256-4IY5uqHkXu0zQeSpG6s352tc+8JZ3YVr8ogaAmSCPPo=";
    linuxHash = "sha256-wlKKkqGO7Te9GUOTI8+G+2fQUIi1ye+SWlEFwum13ec=";
  }
  {
    name = "GridCraft";
    version = "0.20.0";
    hash = "sha256-IZu3fKjc0aMtBdskHD/+9dz6JjdAxT291EojXkxZoJg=";
    linuxHash = "sha256-yZC7gRaNUDgqxRlLCcuT20zTeiHM1RfBkPVVf1cjMWU=";
  }
  {
    name = "DeckCraft";
    version = "0.20.0";
    hash = "sha256-6CDujw1M+TjeHnWWB6ReY2ERHJOOyhSRx5bVgl1urYY=";
    linuxHash = "sha256-O6J2y5lLWYqiDfw9MqqjmgJd7qxZrquixVwSCwfZIMg=";
  }
  {
    name = "SoundCraft";
    version = "0.21.0";
    hash = "sha256-aGmfZBynT/BSFyV7EWREpnLUqdRHWXiOtx1oVUu851I=";
    linuxHash = "sha256-hlwAQwX4cE/FVouUoo229s5cKAmgo840oC9iwH/az5g=";
  }
  {
    name = "CADCraft";
    version = "0.21.0";
    hash = "sha256-5bZDITk65NLdOiTDIOV7fY1Jd8Cxt+xifuEaQwgBnBw=";
    linuxHash = "sha256-tjan5+WkF/PzQlFnATuEipgpuWHyE3JgNlSlUjUk3/Q=";
  }
]
