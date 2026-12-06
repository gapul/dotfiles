{
  pkgs,
  lib,
  user,
  ...
}:
# Vivado 2025.2 is the default; keep 2020.2 for older coursework projects.
# AMD's installer manages the proprietary tools outside the Nix store. Nix provides
# the FHS runtime, versioned commands and desktop entry. Run the installer inside
# xilinx-shell too. Since 2025.1 the layout is <root>/<version>/Vivado.
let
  installDir = "/opt/Xilinx";
  version = "2025.2";
  vivadoDir = "${installDir}/${version}/Vivado";

  # Only the legacy runtime needs GTK2; keep its retirement exception package-local.
  gtk2ForVivado = pkgs.gtk2.overrideAttrs (old: {
    meta = old.meta // {
      problems = builtins.removeAttrs (old.meta.problems or { }) [ "broken" ];
    };
  });

  fhs =
    name: runScript: legacy:
    pkgs.buildFHSEnv {
      inherit name runScript;
      targetPkgs =
        p:
        with p;
        [
          bash
          coreutils
          which
          procps
          nettools # hostname/ifconfig, read by the license manager for the host ID
          lsb-release # the installer refuses to start without it
          stdenv.cc.cc.lib
          zlib
          pixman # loaded by the 2025.2 Tcl runtime
          libpng
          ncurses # libtinfo.so.6 for 2025.2
          ncurses5 # 2025.2 also loads libncurses.so.5 via libxv_commontasks
          libxcrypt-legacy # libcrypt.so.1, which glibc no longer ships
          libuuid
          libusb1 # hw_server, for the JTAG cables
          glib
          gtk3
          fontconfig
          freetype
          libx11
          libxext
          libxrender
          libxtst
          libxi
          libxft
          libxcb
          graphviz
          gnumake
          # xsim compiles the elaborated design to native code and insists on /usr/bin/gcc
          # ("XSIM 43-3388 /usr/bin/gcc not found"), so behavioral simulation needs a compiler here.
          gcc
          binutils
          unzip
        ]
        # Bundled DPI-C GCC needs system headers. xsc additionally needs
        # --gcc_link_options -B/usr/bin/: binutils 2.37 cannot read glibc RELR.
        ++ lib.optionals (!legacy) [ p.glibc.dev ]
        ++ lib.optionals legacy [
          gtk2ForVivado
        ];
      profile = ''
        # The 2020.2 Tcl/Java runtime misparses numbers under non-English locales.
        export LC_ALL=en_US.UTF-8
        # Java AWT draws an empty grey window under a non-reparenting WM such as Hyprland.
        export _JAVA_AWT_WM_NONREPARENTING=1
        # Vivado's own binaries resolve libraries through the loader's built-in search path,
        # which in the FHS env is glibc's store path, so libtinfo.so.5 under /usr/lib64 is never
        # found ("couldn't load file librdi_commontasks.so"). Its launcher prepends to this.
        export LD_LIBRARY_PATH=/usr/lib64''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
      '';
    };
  vivado = fhs "vivado" "${vivadoDir}/bin/vivado" false;
in
{
  environment.systemPackages = [
    vivado
    (fhs "vivado-2025.2" "${vivadoDir}/bin/vivado" false)
    (fhs "vivado-2020.2" "${installDir}/Vivado/2020.2/bin/vivado" true)
    (fhs "xilinx-shell" "bash" false) # for the installer, and for anything else under installDir
    (fhs "xilinx-shell-2020.2" "bash" true) # legacy installer and command-line tools
    # Launcher entry (the installer's own shortcuts were turned off: they point into installDir
    # without the FHS env). Started from $HOME/cpuex so vivado.log/.jou land there, not in $HOME.
    (pkgs.makeDesktopItem {
      name = "vivado";
      desktopName = "Vivado ${version}";
      # A script rather than sh -c: Exec= reserves `$` and quotes, so $HOME can't be written there.
      exec = "${
        pkgs.writeShellApplication {
          name = "vivado-launch";
          bashOptions = [ ];
          text = ''
            mkdir -p "$HOME/cpuex" && cd "$HOME/cpuex" && exec ${vivado}/bin/vivado "$@"
          '';
        }
      }/bin/vivado-launch";
      icon = "${vivadoDir}/doc/images/vivado_logo.png";
      categories = [ "Development" ];
    })
  ];

  # Owned by the user so the installer runs without root.
  systemd.tmpfiles.rules = [ "d ${installDir} 0755 ${user.username} users -" ];

  # JTAG/UART access to Digilent and Xilinx boards for the logged-in user, instead of the
  # world-writable MODE 666 that Xilinx's own install_drivers script drops into /etc/udev.
  services.udev.packages = [
    # The file name matters: uaccess tags only turn into ACLs if they are set before
    # 73-seat-late.rules runs. services.udev.extraRules lands in 99-local.rules, too late, which
    # left the JTAG cable root-only (found 2026-10-08 with the board plugged in).
    (pkgs.writeTextFile {
      name = "xilinx-jtag-udev-rules";
      destination = "/lib/udev/rules.d/70-xilinx-jtag.rules";
      text = ''
        SUBSYSTEM=="usb", ATTR{idVendor}=="1443", TAG+="uaccess"
        SUBSYSTEM=="usb", ATTR{idVendor}=="0403", ATTR{manufacturer}=="Digilent", TAG+="uaccess"
        SUBSYSTEM=="usb", ATTR{idVendor}=="0403", ATTR{manufacturer}=="Xilinx", TAG+="uaccess"
        SUBSYSTEM=="usb", ATTR{idVendor}=="03fd", TAG+="uaccess"
        # The board's USB-UART (the FT2232's second channel), for the loader and server.py,
        # instead of putting the user in dialout.
        SUBSYSTEM=="tty", ATTRS{idVendor}=="0403", ATTRS{manufacturer}=="Digilent", TAG+="uaccess"
      '';
    })
  ];
}
