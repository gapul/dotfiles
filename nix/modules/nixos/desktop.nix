{
  config,
  pkgs,
  lib,
  ...
}:
{
  services.espanso = {
    enable = true;
    package = pkgs.espanso-wayland;
    # The tools the package's PATH wrapper would have supplied (see below).
    extraPackages = with pkgs; [
      libnotify
      setxkbmap
      kdotool
      wl-clipboard
    ];
  };
  # nixpkgs now wraps bin/espanso in a shell script that prefixes PATH, and the capability
  # wrapper the module builds around it refuses a script target (ensure-wrapper-integrity),
  # failing the whole system build. Point it at the ELF behind the script, with the same
  # override the module applies. Drop this once nixpkgs fixes the module.
  security.wrappers.espanso.source = lib.mkForce "${
    pkgs.espanso-wayland.override { securityWrapperPath = config.security.wrapperDir; }
  }/bin/.espanso-wrapped";

  time.timeZone = lib.mkDefault "Asia/Tokyo";
  i18n.defaultLocale = lib.mkDefault "en_US.UTF-8";
  # The console takes its keymap from the xkb settings so Caps Lock is Ctrl there too (the
  # greeter and TTYs). Nothing here enables X; Hyprland has its own kb_options.
  services.xserver.xkb = {
    layout = lib.mkDefault "us"; # "jp" for a JIS layout
    options = lib.mkDefault "ctrl:nocaps";
  };
  console.useXkbConfig = true;
  # xremap (home/xremap.nix) runs as the user, reads the keyboards and writes to /dev/uinput.
  # uinput already carries systemd's uaccess tag; the keyboards get it here, so the logged-in user
  # on the active seat can read them. That is narrower than the input group, which would give every
  # process of the user every input device even from an ssh session, and it applies without a
  # re-login. The file name has to sort before 73-seat-late.rules (see nixos-laptop-vivado.nix).
  hardware.uinput.enable = true;
  services.udev.packages = [
    (pkgs.writeTextFile {
      name = "fusuma-touchpad-uaccess";
      destination = "/lib/udev/rules.d/70-fusuma-touchpad.rules";
      text = ''
        SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_TOUCHPAD}=="1", TAG+="uaccess"
      '';
    })
    (pkgs.writeTextFile {
      name = "xremap-keyboard-uaccess";
      destination = "/lib/udev/rules.d/70-xremap-keyboard.rules";
      text = ''
        SUBSYSTEM=="input", KERNEL=="event*", ENV{ID_INPUT_KEYBOARD}=="1", TAG+="uaccess"
      '';
    })
  ];

  # Countermeasure for clock drift when dual-booting with Windows.
  # NixOS treats the RTC as UTC. Align Windows to UTC as well with
  #   reg add "HKLM\SYSTEM\CurrentControlSet\Control\TimeZoneInformation" /v RealTimeIsUniversal /t REG_DWORD /d 1 /f
  # so the time matches on both OSes (see docs/NIXOS_DUALBOOT.md for the procedure).

  # --- Desktop: niri (scrollable tiling), with Hyprland kept as the fallback session ---
  # niri is what greetd starts (below); its config is home/niri.nix. The nixpkgs module also
  # sets up the GNOME portal niri uses for screencasts. Nautilus stays out: file pickers keep
  # going through the GTK portal, as under Hyprland.
  programs.niri = {
    enable = true;
    useNautilus = false;
  };
  # X11 apps under niri: xwayland-satellite, in systemPackages below.

  # Hyprland itself + xdg-desktop-portal-hyprland + XWayland, still listed in the greeter.
  programs.hyprland = {
    enable = true;
    # uwsm (a systemd-managed way to start Hyprland) is not used here; the session is started
    # the plain way. The greeter still lists "Hyprland (uwsm-managed)", because that entry is
    # shipped inside the Hyprland package itself, not by this option: pick "Hyprland".
    withUWSM = false;
  };

  # Electron clients such as T3 need Secret Service to encrypt saved connection tokens.
  # Password login unlocks the keyring via PAM; fingerprint login still needs a keyring prompt.
  services.gnome.gnome-keyring.enable = true;

  # Login: greetd + ReGreet (GTK greeter under cage) on the same generated wallpaper the
  # desktop uses (home/stylix.nix), in the palette's colours. It lists the Wayland sessions
  # NixOS knows about (niri and Hyprland) and remembers the last user/session.
  # The module sets greetd's default_session itself. Fingerprint works as before: pam_fprintd
  # is in the greetd stack and ReGreet shows its "place your finger" prompt.
  services.greetd = {
    enable = true;
    settings = {
      default_session.user = "greeter";
    };
  };
  services.displayManager.regreet =
    let
      data = builtins.fromJSON (builtins.readFile ../../../configs/theme/palettes.json);
      c = data.palettes.${data.active};
      wallpaper = import ../../lib/wallpaper.nix {
        inherit pkgs;
        p = c;
        name = data.active;
      };
    in
    {
      enable = true;
      cageArgs = [
        "-s"
        "-d"
        "-m"
        "last"
      ];
      font = {
        package = pkgs.dejavu_fonts;
        name = "DejaVu Sans";
        size = 14;
      };
      iconTheme = {
        package = pkgs.papirus-icon-theme;
        name = "Papirus-Dark";
      };
      cursorTheme = {
        package = pkgs.rose-pine-cursor;
        name = "BreezeX-RosePine-Linux";
      };
      settings = {
        background = {
          path = "${wallpaper}";
          fit = "Cover";
        };
        GTK.application_prefer_dark_theme = c.variant == "dark";
        widget.clock = {
          format = "%Y-%m-%d %H:%M";
          resolution = "60s";
          timezone = config.time.timeZone;
        };
      };
      # Translucent card in the palette's surface colour, so the form sits on the wallpaper
      # like the bar and hyprlock do rather than as a stock grey Adwaita box.
      extraCss = ''
        window { background: transparent; }
        box.horizontal > box, box.vertical > box.login {
          background: alpha(#${c.surface}, 0.85);
          border-radius: 16px;
          padding: 24px;
        }
        * { color: #${c.text}; }
        entry, combobox, button {
          background: alpha(#${c.overlay}, 0.9);
          border-radius: 10px;
        }
        button.suggested-action { background: #${c.iris}; color: #${c.base}; }
        entry:focus { outline: 2px solid #${c.iris}; }
      '';
    };

  # polkit agent for GUI privilege-escalation dialogs (specified explicitly since Hyprland ships no DE).
  security.polkit.enable = true;

  # Screen lock: provide hyprlock's PAM/security wrapper on the system side
  # (visual config and the hypridle daemon go in home/hyprland.nix on the home-manager side).
  programs.hyprlock.enable = true;

  # Run Electron/Chromium and Firefox natively on Wayland (avoids HiDPI blurriness).
  environment.sessionVariables = {
    NIXOS_OZONE_WL = "1";
    MOZ_ENABLE_WAYLAND = "1";
  };
  # dconf, where GTK app settings are stored (required by some GUI apps).
  programs.dconf.enable = true;
  # GTK provides a standalone file picker without Home Manager configuration.
  xdg.portal.extraPortals = [ pkgs.xdg-desktop-portal-gtk ];

  # The keyboard layout is set via Hyprland's input{kb_layout}. The console uses services.xserver.xkb.
  # fcitx5 Japanese input is handled by i18n.inputMethod below, including the IM env vars.

  # Japanese input: fcitx5 with SKK, set up after macSKK on the mac (configs/ime/skk/README.md).
  # Mozc stays installed but out of the group; add it back from fcitx5-configtool if it is ever wanted.
  # macSKK's skkserv (azooKey skkserv on localhost:1178) runs here too, as a user service in
  # home/fcitx5-skk.nix (the Linux build of the same server). fcitx5-skk is the fork that sends the
  # text around the cursor to that server (pkgs/fcitx5-skk-context.nix).
  # The dictionaries and the kana rule are user-side, in home/fcitx5-skk.nix.
  # Hyprland runs no XDG autostart, so the daemon is started from its exec-once (home/hyprland.nix);
  # before that, nothing ever started fcitx5 and neither IM worked.
  i18n.inputMethod = {
    enable = true;
    type = "fcitx5";
    fcitx5 = {
      addons = with pkgs; [
        (callPackage ../../pkgs/fcitx5-skk-context.nix { })
        fcitx5-mozc
      ];
      # Apps talk to fcitx5 over Wayland's text-input protocol instead of the GTK/Qt IM modules
      # (GTK_IM_MODULE / QT_IM_MODULE are no longer set; XMODIFIERS stays, for XWayland apps).
      # Through the GTK module Ghostty dropped every candidate picked from the window (a/s/d...),
      # committing nothing; over text-input it takes them. fcitx5 itself warns about the GTK
      # module on startup, as upstream advises against it under Hyprland.
      waylandFrontend = true;
      # Written to /etc/xdg/fcitx5. A ~/.config/fcitx5 that fcitx5-configtool saves takes precedence.
      settings = {
        # The preedit (▽…) is drawn in fcitx5's own popup, not inside the app: under niri, browsers
        # and T3 Code kept each successive SKK preedit string as text (2026-10-16), so apps only
        # ever receive committed text.
        globalOptions.Behavior.PreeditEnabledByDefault = "False";
        # The input method group (SKK alone) is user-side in home/fcitx5-skk.nix: fcitx5 rewrites
        # ~/.config/fcitx5/profile on every exit, and that copy would shadow one written here.
        # Taken from macSKK's settings (configs/ime/skk/macSKK.plist), option by option:
        addons.skk.globalSection = {
          Rule = lib.mkDefault "default"; # Hosts may select a Home Manager-provided rule.
          PunctuationStyle = "Japanese"; # punctuation = 0: 、。
          # Starts in latin, so a new window (a terminal, nvim) takes ASCII until C-j.
          InitialInputMode = "Latin";
          "Candidate Layout" = "Horizontal"; # candidateListDirection = 1
          # selectCandidateKeys = "ASDFGHJKL": the home row picks, nine to a page.
          CandidateChooseKey = "Qwerty Center Row (a,s,d,...)";
          PageSize = 9;
          # inlineCandidateCount = 5: five candidates cycle in place before the window opens.
          NTriggersToShowCandWin = 5;
          # enterNewLine = false (macSKK's default): Enter only commits, it does not also send a newline.
          EggLikeNewLine = "True";
          ShowAnnotation = "True";
        };
      };
    };
  };

  services.printing.enable = true;
  # USB transport for iPhone tools. Android USB access uses systemd uaccess rules.
  services.usbmuxd.enable = true;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
    # JACK clients are wrapped with pw-jack in home/linux-gui.nix; avoid a global
    # LD_LIBRARY_PATH for the entire desktop session. No separate jackd is needed.
  };
  # Without rtkit PipeWire's audio thread runs at normal priority and the DAW crackles at small
  # buffers. The audio-group limits let JACK clients (Bitwig's engine) take SCHED_FIFO directly.
  security.rtkit.enable = true;
  security.pam.loginLimits = [
    {
      domain = "@audio";
      item = "rtprio";
      type = "-";
      value = "95";
    }
    {
      domain = "@audio";
      item = "memlock";
      type = "-";
      value = "unlimited";
    }
  ];

  # Bluetooth (keyboard/earphones etc.).
  hardware.bluetooth.enable = true;
  # Discoverable mode ends on its own after three minutes (BlueZ's stock value). It had been
  # left on with no timeout, which broadcast the fixed public address and name everywhere.
  hardware.bluetooth.settings.General.DiscoverableTimeout = 180;
  services.blueman.enable = true;
  # LibrePods 0.2.5 ranks SBC above PipeWire's default A2DP (AAC on AirPods).
  # It also keeps a BLE discovery running with no timeout whenever the AirPods are not
  # connected, only to show their battery from the case. On this machine that discovery ran
  # for days, flooding the system bus with device signals until dbus-broker hit UID 1000's
  # byte quota and dropped every session peer at once (waybar, wireplumber, T3 Code;
  # 2026-10-27). startScan becomes a no-op; battery still comes over the AAP link once connected.
  nixpkgs.overlays = [
    (_final: prev: {
      librepods = prev.librepods.overrideAttrs (old: {
        postPatch = (old.postPatch or "") + ''
          substituteInPlace media/mediacontroller.cpp \
            --replace-fail 'QStringList profiles = {"a2dp-sink-sbc_xq", "a2dp-sink-sbc", "a2dp-sink"};' \
              'QStringList profiles = {"a2dp-sink", "a2dp-sink-sbc_xq", "a2dp-sink-sbc"};'
          substituteInPlace ble/blemanager.cpp \
            --replace-fail 'LOG_DEBUG("Starting BLE scan...");' 'return;'
        '';
      });
    })
  ];

  # Fonts (Nerd Font glyphs for ghostty/waybar + Japanese/emoji).
  fonts.packages = with pkgs; [
    nerd-fonts.jetbrains-mono
    hackgen-nf-font # HackGen Console NF, assumed by the ghostty config
    noto-fonts-cjk-sans
    noto-fonts-color-emoji
  ];

}
