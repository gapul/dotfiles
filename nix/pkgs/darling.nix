# Darling, the Darwin/macOS translation layer for Linux. Revived from nixpkgs, which dropped it on
# 2025-05-11 (it vendors Python 2; its last version there was a 2024-02-03 snapshot), and moved to
# a current upstream snapshot. hosts/nixos-laptop-darling.nix installs it setuid.
#
# The build is about an hour on the laptop (26k ninja steps, all of the Darwin userland).
{
  clangStdenv,
  lib,
  runCommandWith,
  writeShellScript,
  fetchFromGitHub,
  fetchurl,
  coreutils,

  freetype,
  libjpeg,
  libpng,
  libtiff,
  giflib,
  libX11,
  libXext,
  libXrandr,
  libXcursor,
  libxkbfile,
  libXi,
  wayland,
  libxkbcommon,
  pipewire,
  cairo,
  libglvnd,
  fontconfig,
  dbus,
  libGLU,
  ffmpeg,
  pulseaudio,

  makeWrapper,
  python2,
  python3,
  cmake,
  ninja,
  pkg-config,
  bison,
  flex,

  libbsd,
  libxml2,
  openssl,

  xdg-user-dirs,

  addDriverRunpath,

  # Whether to pre-compile Python 2 bytecode for performance.
  compilePy2Bytecode ? false,
}:
let
  stdenv = clangStdenv;

  # darling-dmg (hdiutil) is written against the FUSE 2 API, and nixpkgs removed fuse2 on
  # 2026-10-25 (`fuse` is FUSE 3 now). Only the library is built: mounting goes through the
  # system's setuid fusermount, so util/ (fusermount, mount.fuse) is left out.
  fuse2 = stdenv.mkDerivation {
    pname = "fuse";
    version = "2.9.9";
    src = fetchurl {
      url = "https://github.com/libfuse/libfuse/releases/download/fuse-2.9.9/fuse-2.9.9.tar.gz";
      hash = "sha256-0OadXWCMwi/0hDeRrQl/VU3TJUDdyb7XY4zG/qfBtLU=";
    };
    configureFlags = [
      "--disable-util"
      "--disable-example"
    ];
    meta.license = lib.licenses.lgpl2Only;
  };

  # The build system invokes clang to compile Darwin executables.
  # In this case, our cc-wrapper must not be used.
  ccWrapperBypass =
    runCommandWith
      {
        inherit stdenv;
        name = "cc-wrapper-bypass";
        runLocal = false;
        derivationArgs = {
          template = writeShellScript "template" ''
            for (( i=1; i<=$#; i++)); do
              j=$((i+1))
              if [[ "''${!i}" == "-target" && "''${!j}" == *"darwin"* ]]; then
                # their flags must take precedence
                exec @unwrapped@ "$@" $NIX_CFLAGS_COMPILE
              fi
            done
            exec @wrapped@ "$@"
          '';
        };
      }
      ''
        unwrapped_bin=${stdenv.cc.cc}/bin
        wrapped_bin=${stdenv.cc}/bin

        mkdir -p $out/bin

        unwrapped=$unwrapped_bin/$CC wrapped=$wrapped_bin/$CC \
          substituteAll $template $out/bin/$CC
        unwrapped=$unwrapped_bin/$CXX wrapped=$wrapped_bin/$CXX \
          substituteAll $template $out/bin/$CXX

        chmod +x $out/bin/$CC $out/bin/$CXX
      '';

  wrappedLibs = [
    # To find all of them: rg -w wrap_elf

    # src/native/CMakeLists.txt
    freetype
    libjpeg
    libpng
    libtiff
    giflib
    libX11
    libXext
    libXrandr
    libXcursor
    libxkbfile
    # added upstream in 2026-11: X11 input (Xi), the Wayland backend, and PipeWire audio
    libXi
    wayland
    libxkbcommon
    pipewire
    cairo
    libglvnd
    fontconfig
    dbus
    libGLU

    # src/external/darling-dmg/CMakeLists.txt
    fuse2

    # src/CoreAudio/CMakeLists.txt
    ffmpeg
    pulseaudio
  ];
in
stdenv.mkDerivation {
  pname = "darling";
  version = "0-unstable-2026-11-30";

  # Build this on a case-sensitive Linux machine only. The tree has files that differ only in case
  # (src/frameworks/OpenCL/include/OpenCL/{OpenCL,opencl}.h, AGL/{AGL,agl}.h), and the darwin-hosted
  # linux builder in /etc/nix/machines both fetches and unpacks on a case-insensitive
  # filesystem: the fetch came out one header short with a different hash, and with the right
  # source the build still lost agl.h. On nixos-laptop: `sudo nixos-rebuild switch --option
  # max-jobs 8 --option builders ''`.
  src = fetchFromGitHub {
    owner = "darlinghq";
    repo = "darling";
    rev = "faf2aca8d2e88cd156f8d0b4d1860772ab5fd6ec";
    fetchSubmodules = true;
    # darling-icu's ICU data (icudt78l.dat.xz) and darling-swift's prebuilt Swift runtime
    # dylibs are Git LFS objects; without this they check out as 132-byte pointer files and the
    # build dies at `xz -d icudt78l.dat.xz` ("File format not recognized").
    fetchLFS = true;
    hash = "sha256-A3BmBk28lWZtht0DoYipPiiEtUiu4Y4i5AdHzia4FNE=";
    # Remove 500MB of dependency test files to get under Hydra output limit
    postFetch = ''
      rm -rf $out/src/external/openjdk/test
      rm -rf $out/src/external/libmalloc/tests
      rm -rf $out/src/external/libarchive/libarchive/tar/test
    '';
  };

  outputs = [
    "out"
    "sdk"
  ];

  postPatch = ''
    # We have to be careful - Patching everything indiscriminately
    # would affect Darwin scripts as well. darlingserver is the Linux-side half and none of its
    # scripts land in the Darwin root; since 2026-11 its tests/host/*.sh generate headers at build time.
    chmod +x src/external/bootstrap_cmds/migcom.tproj/mig.sh
    patchShebangs \
      src/external/bootstrap_cmds/migcom.tproj/mig.sh \
      src/external/darlingserver \
      src/external/openssl_certificates/scripts

    # Hardcoded /bin paths do not exist in the sandbox. (cmake/mig.cmake used to call /bin/mkdir
    # too; upstream switched it to `cmake -E make_directory` in 2026-11.)
    substituteInPlace src/external/bootstrap_cmds/migcom.tproj/mig.sh --replace-fail /bin/rmdir rmdir
    # build-mig is made executable with an absolute /bin/chmod (a bare `chmod` would bind to Darling's
    # own Darwin chmod target and make a dependency cycle, upstream's comment says).
    substituteInPlace src/external/bootstrap_cmds/CMakeLists.txt --replace-fail /bin/chmod ${coreutils}/bin/chmod

    substituteInPlace src/startup/CMakeLists.txt --replace SETUID ""

    # darlingserver's host unit tests (tests/, new in 2026-11) are developer-only and installed
    # nowhere, and one of them does not compile against glibc's headers here
    # ('sys/_symbol_aliasing.h' not found from duct-tape's cdefs.h). Darling itself does not need them.
    substituteInPlace src/external/darlingserver/CMakeLists.txt --replace-fail 'add_subdirectory(tests)' ""

    # `make install` (since 2026-11) first runs tools/shutdown-user.sh to stop running Darling
    # containers, which re-execs itself through sudo. There is nothing running in the sandbox and
    # no sudo: run `true` instead (exit 0, arguments ignored).
    substituteInPlace CMakeLists.txt --replace-fail 'execute_process(COMMAND bash' 'execute_process(COMMAND true'
    substituteInPlace src/external/basic_cmds/CMakeLists.txt --replace SETGID ""
  '';

  nativeBuildInputs = [
    bison
    ccWrapperBypass
    cmake
    flex
    makeWrapper
    ninja
    pkg-config
    python3
  ]
  ++ lib.optional compilePy2Bytecode python2;
  buildInputs = wrappedLibs ++ [
    libbsd
    libxml2 # darlingserver, since 2026-11
    openssl
    stdenv.cc.libc.linuxHeaders
  ];

  # Breaks valid paths like
  # Developer/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/usr/include
  dontFixCmake = true;

  # src/external/objc4 forces OBJC_IS_DEBUG_BUILD=1, which conflicts with NDEBUG
  # TODO: Fix in a better way
  cmakeBuildType = " ";

  cmakeFlags = [
    "-DTARGET_i386=OFF"
    # `stock` minus `python`: the python component is Apple's Python 2.7.16 for the Darwin root's
    # /usr/bin/python, the vendored Python 2 that got Darling dropped from nixpkgs (#405727).
    # Scripts that call /usr/bin/python inside the prefix will not find it; nothing else needs it.
    "-DCOMPONENTS=cli,ruby,perl,dev_gui_common,dev_gui_frameworks_common,dev_gui_stubs_common,gui_frameworks,gui_stubs"
    "-DCOMPILE_PY2_BYTECODE=${if compilePy2Bytecode then "ON" else "OFF"}"
    "-DDARLINGSERVER_XDG_USER_DIR_CMD=${xdg-user-dirs}/bin/xdg-user-dir"
  ];

  env.NIX_CFLAGS_COMPILE = "-Wno-macro-redefined -Wno-unused-command-line-argument";

  # Linux .so's are dlopen'd by wrapgen during the build
  env.LD_LIBRARY_PATH = lib.makeLibraryPath wrappedLibs;

  # Breaks shebangs of Darwin scripts
  dontPatchShebangs = true;

  # The Darwin root ships symlinks to files Darling does not build (zdiff, bzip2, cupsaccept,
  # groff man pages); that is upstream's state and harmless
  dontCheckForBrokenSymlinks = true;

  postInstall = ''
    # Install the SDK as a separate output
    mkdir -p $sdk

    sdkDir=$(readlink -f ../Developer)

    while read -r path; do
      dst="$sdk/Developer/''${path#$sdkDir}"

      if [[ -L "$path" ]]; then
        target=$(readlink -m "$path")
        if [[ -e "$target" && "$target" == "$NIX_BUILD_TOP"* && "$target" != "$sdkDir"* ]]; then
          # dereference
          cp -r -L "$path" "$dst"
        elif [[ -e "$target" ]]; then
          # preserve symlink
          cp -d "$path" "$dst"
        else
          # ignore symlink
          >&2 echo "Ignoring symlink $path -> $target"
        fi
      elif [[ -f $path ]]; then
        cp "$path" "$dst"
      elif [[ -d $path ]]; then
        mkdir -p "$dst"
      fi
    done < <(find $sdkDir)

    mkdir -p $sdk/bin
    cp src/external/cctools-port/cctools/ld64/src/*-ld $sdk/bin
    cp src/external/cctools-port/cctools/ar/*-{ar,ranlib} $sdk/bin
  '';

  postFixup = ''
    echo "Checking for references to $NIX_STORE in Darling root..."

    # Linux ELF files in the Darling root run on the host and may point into the store (mldr,
    # and since 2026-11 bin/darling-binfmt, usr/bin/darpath and the DarlingCLT host ld); only
    # Darwin-side files must not, except usr/bin/darpath (Mach-O): it translates between host and
    # Darwin paths and embeds the install prefix ($out/libexec/darling) as a string by design.
    bad=$(grep -rl "$NIX_STORE" $out/libexec/darling | while read -r f; do
      [[ "$f" == "$out/libexec/darling/usr/bin/darpath" ]] && continue
      [[ "$(head -c 4 "$f")" == $'\x7fELF' ]] || echo "$f"
    done)
    if [[ -n "$bad" ]]; then
      echo "Found references to $NIX_STORE in Darling root:"
      echo "$bad"
      exit 1
    fi

    patchelf --add-rpath "${lib.makeLibraryPath wrappedLibs}:${addDriverRunpath.driverLink}/lib" \
      $out/libexec/darling/usr/libexec/darling/mldr
  '';

  meta = with lib; {
    description = "Open-source Darwin/macOS emulation layer for Linux";
    homepage = "https://www.darlinghq.org";
    changelog = "https://github.com/darlinghq/darling/releases";
    license = licenses.gpl3Plus;
    platforms = [ "x86_64-linux" ];
    mainProgram = "darling";
  };
}
