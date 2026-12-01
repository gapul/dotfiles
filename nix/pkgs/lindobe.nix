# LinDobe (formerly AdobeWine): Wine 11.20 plus the community patches that Adobe Creative Cloud,
# Photoshop, Illustrator, Premiere and the rest need, and the `adobewine` command that builds a
# prefix for them. https://github.com/le-birnes/LinDobe
#
# Upstream builds Wine with scripts/build-wine.sh into ~/.local/share/adobewine/runtime. Here the
# same tag and the same patches go through nixpkgs' wine (unstableFull, so GStreamer, FFmpeg,
# OpenCL and Vulkan are in), and the runtime is linked next to the scripts: bin/env.sh prefers
# "$ADOBEWINE_SRC/runtime" when it exists. Everything mutable (the prefix, DXVK/vkd3d-proton
# downloads, wine-gecko/mono, the Adobe apps) stays in ~/.local/share/adobewine as upstream lays
# it out; `adobewine setup` fetches those pinned by sha256.
#
# Not packaged: scripts/build-gpu-deps.sh (the patched vkd3d-proton/nvcuda DLLs for D3D11
# interop). setup works without them and says so.
#
# The patches are written against wine-11.20 exactly. Bump `rev` and the Wine tag together, as
# upstream's build-wine.sh does; a newer nixpkgs Wine is not a drop-in base for them.
{
  lib,
  stdenvNoCC,
  fetchFromGitHub,
  fetchurl,
  makeWrapper,
  pkgsCross,
  wineWow64Packages,
  bash,
  coreutils,
  findutils,
  gnugrep,
  gnused,
  gawk,
  gnutar,
  xz,
  zstd,
  curl,
  cabextract,
  unzip,
  p7zip,
  procps,
  util-linux,
  fontconfig,
  libnotify,
  winetricks,
  python3,
}:
let
  src = fetchFromGitHub {
    owner = "le-birnes";
    repo = "LinDobe";
    rev = "f511175b2cc1cf90f05a8af657009b8b10995bac"; # 0.6.3 + fixes, 2026-11-19
    hash = "sha256-mLLxj4FqYRKtOIAemL+2vFkOW6jXF68Ms3MKCeh7UFg=";
  };

  patchDir = "${src}/patches";
  patches = map (n: "${patchDir}/${n}") (
    lib.sort lib.lessThan (
      lib.filter (n: lib.hasSuffix ".patch" n) (builtins.attrNames (builtins.readDir patchDir))
    )
  );

  wine = wineWow64Packages.unstableFull.overrideAttrs (old: {
    pname = "wine-lindobe";
    version = "11.20";
    src = fetchurl {
      url = "https://dl.winehq.org/wine/source/11.x/wine-11.20.tar.xz";
      hash = "sha256-6sjKRI+cAIf5YwJrTcJ20eK3+7ZAVu3Ak+Wbu35W/ig=";
    };
    patches = (old.patches or [ ]) ++ patches;
    doCheck = false;
  });

  # bin/adobewine and setup-prefix.sh compile three small Windows helpers with MinGW on first use
  # and write them to "$ADOBEWINE_SRC/lib", which is read-only here. A packaged lib/ is what they
  # look for first, so build them once: winclose.exe (`adobewine off` asks the apps to save and
  # close), d3d12.dll (the shim in front of vkd3d-proton for Adobe's AI features) and
  # d3d12fl.exe (probes the Direct3D 12 feature level Photoshop's GPU check wants).
  winTools = pkgsCross.mingwW64.stdenv.mkDerivation {
    pname = "lindobe-win-tools";
    version = "2026-11-19";
    inherit src;
    dontConfigure = true;
    buildPhase = ''
      runHook preBuild
      $CC -O2 -o winclose.exe tools/winclose/winclose.c
      $CC -O2 -shared -o d3d12.dll shims/d3d12/d3d12shim.c shims/d3d12/d3d12.def -Wl,--enable-stdcall-fixup
      $CC -O2 -o d3d12fl.exe tools/d3d12fl/d3d12fl.c
      runHook postBuild
    '';
    installPhase = ''
      install -Dm644 -t $out winclose.exe d3d12.dll d3d12fl.exe
    '';
  };

  runtimeDeps = [
    bash
    coreutils
    findutils
    gnugrep
    gnused
    gawk
    gnutar
    xz
    zstd
    curl
    cabextract
    unzip
    p7zip
    procps
    util-linux
    fontconfig
    libnotify
    winetricks
    (python3.withPackages (ps: [ ps.pillow ]))
  ];
in
stdenvNoCC.mkDerivation {
  pname = "lindobe";
  version = "0.6.3-unstable-2026-11-19";
  inherit src;

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall
    mkdir -p $out/share/lindobe $out/bin
    cp -r bin config scripts shims tools VERSION $out/share/lindobe/
    ln -s ${winTools} $out/share/lindobe/lib
    ln -s ${wine} $out/share/lindobe/runtime
    patchShebangs $out/share/lindobe
    # ADOBEWINE_EXEC: the menu entries `adobewine launchers` writes call the command on PATH, not
    # this store path, so they keep working after the next rebuild and garbage collection.
    makeWrapper $out/share/lindobe/bin/adobewine $out/bin/adobewine \
      --prefix PATH : ${lib.makeBinPath runtimeDeps} \
      --set-default ADOBEWINE_EXEC adobewine
    runHook postInstall
  '';

  passthru = { inherit wine winTools; };

  meta = {
    description = "Wine with the patches Adobe Creative Cloud needs, and a prefix manager for it";
    homepage = "https://github.com/le-birnes/LinDobe";
    license = lib.licenses.lgpl21Plus;
    platforms = [ "x86_64-linux" ];
    mainProgram = "adobewine";
  };
}
