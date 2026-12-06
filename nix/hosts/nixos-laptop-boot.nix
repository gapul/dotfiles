{
  config,
  pkgs,
  lib,
  ...
}:
{
  # --- Bootloader: lanzaboote (Secure Boot support) ---
  # Disable the usual systemd-boot and replace it with lanzaboote, which uses signed UKIs.
  # The menu itself is systemd-boot based, so Windows Boot Manager is also auto-detected
  # (detects EFI/Microsoft/Boot on the ESP; no os-prober needed).
  #
  # ⚠️ From initial install until key enrollment, keep Secure Boot OFF for now.
  #    For the `sbctl create-keys` → `sbctl enroll-keys --microsoft` → Secure Boot ON in BIOS
  #    procedure, see Phase 8 of docs/NIXOS_DUALBOOT.md.
  boot.loader.systemd-boot.enable = lib.mkForce false;
  boot.loader.efi.canTouchEfiVariables = true;
  # Menu display seconds. Since both Windows and NixOS are used, allow enough time to not miss the menu.
  boot.loader.timeout = 5;
  # The menu is systemd-boot's text menu (lanzaboote keeps that; a graphical loader such as
  # rEFInd would have to be signed by hand to keep Secure Boot). "max" draws it at the panel's
  # native resolution instead of the firmware's 80x25 text mode, so it is small and sharp.
  boot.loader.systemd-boot.consoleMode = "max";
  # No kernel command line editing at the menu (lanzaboote copies this into its loader.conf).
  boot.loader.systemd-boot.editor = false;
  boot.lanzaboote = {
    enable = true;
    # Where sbctl places keys. Match the `sbctl create-keys` default.
    pkiBundle = "/var/lib/sbctl";
    configurationLimit = 8; # If the ESP is only 100MB, lower to 3-5
  };
  # --- Boot screen ---
  # Plymouth draws the boot (and the LUKS PIN prompt) instead of the kernel log: a themed
  # animation from adi1090x's set, picked by name below (the package has ~70 of them; only the
  # chosen one is built, the full set is ~500 MB). The console is kept quiet so nothing scrolls
  # under it; the log is still in `journalctl -b`, and Esc shows it during boot.
  boot.plymouth = {
    enable = true;
    theme = "rings";
    themePackages = [ (pkgs.adi1090x-plymouth-themes.override { selected_themes = [ "rings" ]; }) ];
  };
  boot.consoleLogLevel = 3;
  # The newest stable kernel rather than nixpkgs' LTS default: Lunar Lake is recent hardware,
  # and nothing here builds an out-of-tree module (no ZFS) that would pin the version.
  boot.kernelPackages = pkgs.linuxPackages_latest;
  boot.kernelParams = [
    "quiet"
    "splash"
    "udev.log_level=3"
    "rd.udev.log_level=3"
    "rd.systemd.show_status=false"
    "systemd.show_status=false"
    "vt.global_cursor_default=0" # no blinking cursor on the brief text console
    # fbcon binds to the GPU's framebuffer as soon as it appears (while Plymouth still owns
    # the display, so nothing shows) instead of deferring until the first console output,
    # which came after fbcon-unbind had run and put the text console on screen for a
    # moment between the greeter and Hyprland's first frame.
    "fbcon=nodefer"
  ];
  # Hand the screen from Plymouth to the greeter without a text console in between. Stock
  # order is: Plymouth quits (screen cleared, console shows) -> greetd starts -> cage draws a
  # second later. Instead, as GDM does: greetd no longer waits for Plymouth; it deactivates
  # it first (the splash stays, the DRM device is released), cage draws over the splash, and
  # only then Plymouth quits, keeping its last frame rather than clearing.
  services.greetd.greeterManagesPlymouth = true;
  systemd.services.greetd.serviceConfig.ExecStartPre = "-${pkgs.plymouth}/bin/plymouth deactivate";
  systemd.services.plymouth-quit = {
    after = [ "greetd.service" ];
    serviceConfig.ExecStart = [
      ""
      "-${pkgs.bash}/bin/sh -c 'sleep 3; ${pkgs.plymouth}/bin/plymouth quit --retain-splash'" # "-": fine if plymouthd is not running
    ];
  };

  # --- OS menu: rEFInd in front of systemd-boot ---
  # systemd-boot's menu is text only, and lanzaboote keeps it that way. rEFInd gives the
  # choice between NixOS and Windows a graphical menu (icons on the same ASCII wallpaper as
  # the desktop, the rEFInd-minimal theme's flat icons). Nothing in nixpkgs' refind module is
  # used, because that module lays out its own unsigned kernels, which Secure Boot would
  # refuse. Instead the script below copies rEFInd's binary to the ESP, signs it
  # with the sbctl keys (the same db key that signs the UKIs, so PCR 7 and the LUKS TPM
  # binding are unchanged), writes a refind.conf whose NixOS entry points at the newest
  # lanzaboote UKI (with the safe specialisation and older generations in its submenu, and
  # systemd-boot itself as the last resort), and puts rEFInd first in the firmware's boot
  # order. systemd-boot stays installed and second in the order: if the firmware ever
  # refuses rEFInd, the next entry is the old menu.
  #
  # It runs right after lanzaboote's install, not as an activation script: refind.conf has to
  # be written from the UKIs lanzaboote has just laid out. `nh os switch` activates first
  # (switch-to-configuration test) and installs the bootloader after (... boot), so an
  # activation script always saw the previous generation as the newest; once that generation
  # was garbage-collected, rEFInd's NixOS entry pointed at a UKI that was gone ("Invalid
  # loader file!", 2026-10-27).
  system.build.installBootLoader =
    let
      theme = pkgs.fetchFromGitHub {
        owner = "EvanPurkhiser";
        repo = "rEFInd-minimal";
        rev = "56a06a4bd9ed76c05523a22017056dbecca4145d";
        hash = "sha256-ALDa8bhgiHyIRmyGh8/1P56TvEG/gqC0qOqAWbtURyg=";
      };
      inherit (builtins.fromJSON (builtins.readFile ../../configs/theme/palettes.json)) palettes;
      wallpaper = import ../lib/wallpaper.nix {
        inherit pkgs;
        p = palettes.rose-pine;
        name = "rose-pine";
      };
      # The panel's size (rEFInd scales the banner to the screen anyway). The ASCII characters
      # at full strength fought with the icons and labels, so the picture is dimmed to a faint
      # texture behind them.
      background =
        pkgs.runCommand "refind-background.png" { nativeBuildInputs = [ pkgs.imagemagick ]; }
          ''
            magick ${wallpaper} -resize 1920x1200 -fill "#${palettes.rose-pine.base}" -colorize 55% PNG24:$out
          '';
      # The theme's icons are black, drawn for its light background; on the dark wallpaper
      # they vanished. Inverted to white here (alpha kept), and the selection marks are made
      # from the palette instead of the theme's dark ones: a translucent iris rounded square.
      icons = pkgs.runCommand "refind-icons" { nativeBuildInputs = [ pkgs.imagemagick ]; } ''
        mkdir -p $out
        # Scaled here to the sizes refind.conf asks for (big_icon_size / small_icon_size), so
        # rEFInd never scales at boot: its scaler failed on these and drew hatched squares.
        # PNG32 forces true-colour RGBA (ImageMagick would otherwise write palette PNGs).
        for f in ${theme}/icons/os_*.png; do
          magick "$f" -channel RGB -negate +channel -resize 192x192 "PNG32:$out/$(basename "$f")"
        done
        for f in ${theme}/icons/func_*.png; do
          magick "$f" -channel RGB -negate +channel -resize 72x72 "PNG32:$out/$(basename "$f")"
        done
        # Tools the theme has no icon for (rEFInd draws a hatched square then): Nerd Font
        # glyphs in the same thin white, info / eye-slash / microchip. The glyphs are given
        # as UTF-8 bytes so the build's locale does not matter.
        font=${pkgs.nerd-fonts.jetbrains-mono}/share/fonts/truetype/NerdFonts/JetBrainsMono/JetBrainsMonoNerdFont-Regular.ttf
        glyph() { magick -size 72x72 xc:none -font "$font" -pointsize 54 -fill white -gravity center -annotate +0+0 "$(printf "$2")" "PNG32:$out/$1.png"; }
        glyph func_about '\xef\x81\x9a'
        glyph func_hidden '\xef\x81\xb0'
        glyph func_firmware '\xef\x8b\x9b'
        magick -size 208x208 xc:none -fill "#${palettes.rose-pine.iris}59" -stroke "#${palettes.rose-pine.iris}" -strokewidth 3 \
          -draw "roundrectangle 3,3 204,204 24,24" PNG32:$out/selection_big.png
        magick -size 88x88 xc:none -fill "#${palettes.rose-pine.iris}59" -stroke "#${palettes.rose-pine.iris}" -strokewidth 2 \
          -draw "roundrectangle 2,2 85,85 14,14" PNG32:$out/selection_small.png
      '';
      conf = pkgs.writeText "refind.conf" ''
        timeout 5
        # No "resolution" line: on this HP firmware the mode rEFInd picked for "max" came up
        # with the red channel missing (everything blue); the mode the firmware is already in
        # is the panel's native one anyway.
        # Graphics mode for both: without "linux" rEFInd drops to a text screen ("Starting
        # nixos-generation-...", "Using load options") before the kernel, which is worse than
        # the menu's frame showing for an instant when the Xe driver takes over.
        use_graphics_for linux,windows
        hideui singleuser,hints,arrows,badges
        # Larger text and icons than the defaults (14px font, 128px icons) on the 1920x1200 panel.
        font fonts/ubuntu-mono-24.png
        big_icon_size 192
        small_icon_size 72
        icons_dir theme/icons
        banner theme/background.png
        banner_scale fillscreen
        selection_big theme/selection_big.png
        selection_small theme/selection_small.png
        # Only the tools the theme has flat icons for (it has none for "firmware").
        showtools shutdown,reboot
        # Windows is found by scanning the ESP; the UKIs, systemd-boot and the fallback copy
        # of it are hidden, since the stanza written below covers them in one entry.
        scanfor manual,internal
        dont_scan_dirs ESP:/EFI/Linux,ESP:/EFI/systemd,ESP:/EFI/BOOT,ESP:/EFI/nixos
        default_selection NixOS
        # refind.log at the ESP root, for reading what it loaded and why after a boot.
        log_level 1
      '';
      install = pkgs.writeShellApplication {
        name = "refind-install";
        bashOptions = [
          "errexit"
          "nounset"
        ];
        # The generation listing below relies on ls (sorted, newest first) over the ESP's
        # nixos-generation-N-*.efi names, which never contain spaces or newlines.
        excludeShellChecks = [
          "SC2010"
          "SC2012"
        ];
        text = ''
          PATH=${
            lib.makeBinPath [
              pkgs.coreutils
              pkgs.gnused
              pkgs.gnugrep
              pkgs.util-linux
              pkgs.sbctl
              pkgs.efibootmgr
            ]
          }
          esp=/boot
          d=$esp/EFI/refind
          mkdir -p "$d/theme/icons"

          # The binary, signed. Re-signed only when rEFInd's package changes or the signature
          # is missing, so a normal switch does not touch it.
          if ! cmp -s ${pkgs.refind}/share/refind/refind_x64.efi "$d/refind_x64.efi.unsigned" 2>/dev/null; then
            cp ${pkgs.refind}/share/refind/refind_x64.efi "$d/refind_x64.efi.unsigned"
            cp "$d/refind_x64.efi.unsigned" "$d/refind_x64.efi"
          fi
          # (sbctl verify exits 0 either way; its check mark is the answer.)
          if ! sbctl verify "$d/refind_x64.efi" 2>&1 | grep -q '✓'; then
            sbctl sign "$d/refind_x64.efi" >/dev/null
          fi

          # Theme and background.
          cp ${icons}/selection_big.png ${icons}/selection_small.png "$d/theme/"
          cp ${icons}/*.png "$d/theme/icons/"
          rm -f "$d/theme/icons/selection_big.png" "$d/theme/icons/selection_small.png"
          cp ${background} "$d/theme/background.png"
          mkdir -p "$d/fonts"
          cp ${pkgs.refind}/share/refind/fonts/ubuntu-mono-24.png "$d/fonts/"

          # The NixOS entry: the newest generation's UKI, its safe specialisation, the three
          # generations before it, and systemd-boot (every generation, the old text menu).
          gen_of() { basename "$1" | sed -n 's/^nixos-generation-\([0-9]*\)-.*/\1/p'; }
          date_of() { date -d "@$(stat -c %Y "/nix/var/nix/profiles/system-$1-link" 2>/dev/null || echo 0)" '+%Y-%m-%d %H:%M'; }
          latest=""; latest_n=0
          for f in "$esp"/EFI/Linux/nixos-generation-*.efi; do
            case "$f" in *specialisation*) continue ;; esac
            n=$(gen_of "$f"); [ "$n" -gt "$latest_n" ] && { latest_n=$n; latest=$f; }
          done
          [ -n "$latest" ] || { echo "refind: no UKI in $esp/EFI/Linux" >&2; exit 0; }
          {
            cat ${conf}
            echo
            echo "menuentry \"NixOS\" {"
            # (a stanza's icon path is relative to the volume root, unlike icons_dir and banner)
            echo "    icon EFI/refind/theme/icons/os_nixos.png"
            # use_graphics_for only covers entries rEFInd found itself; a stanza needs these
            # two, or it drops to a text screen ("Starting nixos-generation-...") before the
            # kernel. ostype also picks the Linux handling for the entry.
            echo "    ostype Linux"
            echo "    graphics on"
            echo "    loader /EFI/Linux/$(basename "$latest")"
            safe=$(ls "$esp"/EFI/Linux/nixos-generation-"$latest_n"-specialisation-safe-*.efi 2>/dev/null | head -n 1)
            [ -n "$safe" ] && {
              echo "    submenuentry \"Generation $latest_n, safe mode (no Hyprland, no GPU)\" {"
              echo "        loader /EFI/Linux/$(basename "$safe")"
              echo "    }"
            }
            for f in $(ls "$esp"/EFI/Linux/nixos-generation-*.efi | grep -v specialisation | sort -t- -k3,3nr); do
              n=$(gen_of "$f"); [ "$n" -lt "$latest_n" ] || continue
              echo "    submenuentry \"Generation $n, $(date_of "$n")\" {"
              echo "        loader /EFI/Linux/$(basename "$f")"
              echo "    }"
            done | head -n 12
            echo "    submenuentry \"systemd-boot (every generation)\" {"
            echo "        loader /EFI/systemd/systemd-bootx64.efi"
            echo "    }"
            echo "}"
          } > "$d/refind.conf.new"
          mv "$d/refind.conf.new" "$d/refind.conf"

          # Firmware entry, first in the order. systemd-boot's entry stays as the fallback.
          dev=$(findmnt -no SOURCE "$esp")
          disk=/dev/$(lsblk -no PKNAME "$dev")
          part=$(cat "/sys/class/block/$(basename "$dev")/partition")
          # (efibootmgr prints "Boot0005* rEFInd<tab>HD(...)": the label ends at a tab.)
          if ! efibootmgr | grep -q "^Boot[0-9A-F]*\* rEFInd$(printf '\t')"; then
            efibootmgr -q -c -d "$disk" -p "$part" -L rEFInd -l '\EFI\refind\refind_x64.efi'
          fi
          num=$(efibootmgr | sed -n "s/^Boot\([0-9A-F]*\)\* rEFInd$(printf '\t').*/\1/p" | head -n 1)
          [ -n "$num" ] || { echo "refind: no firmware entry" >&2; exit 0; }
          order=$(efibootmgr | sed -n 's/^BootOrder: //p')
          case "$order" in
            "$num"|"$num,"*) ;;
            *) efibootmgr -q -o "$num,$(echo "$order" | sed "s/\b$num\b//; s/,,/,/; s/^,//; s/,$//")" ;;
          esac
        '';
      };
    in
    lib.mkForce (
      pkgs.writeShellScript "install-bootloader" ''
        set -e
        ${config.boot.loader.external.installHook} "$@"
        ${lib.getExe install}
      ''
    );

  # No kernel text console on the panel once the greeter is up. Every hand-over of the
  # display (Plymouth to greeter, lock and unlock, suspend and resume, the last second of a
  # shutdown) let fbcon paint its text console for an instant. Unbinding fbcon from the
  # framebuffer stops that for good: the VTs still exist (Ctrl+Alt+F2 still logs in, just
  # on a black screen), and `echo 1 > /sys/class/vtconsole/vtcon1/bind` brings the text back
  # if it is ever needed. The safe specialisation keeps the console.
  systemd.services.fbcon-unbind = {
    description = "Unbind the kernel text console from the framebuffer";
    wantedBy = [ "graphical.target" ];
    # Before the greeter: the text console was being drawn in the moment between Plymouth
    # letting go of the display and Hyprland's first frame. fbcon re-binds itself when the
    # GPU driver registers its framebuffer, so wait for that (xe's "xedrmfb") first.
    after = [ "plymouth-start.service" ];
    before = [ "greetd.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe (
        pkgs.writeShellApplication {
          name = "fbcon-unbind";
          bashOptions = [ ];
          text = ''
            for _ in $(seq 1 150); do
              grep -qs xedrmfb /sys/class/graphics/fb0/name && break
              sleep 0.1
            done
            # ... and for fbcon's own console entry, registered a moment after the framebuffer.
            for _ in $(seq 1 100); do
              grep -qs "frame buffer" /sys/class/vtconsole/vtcon*/name && break
              sleep 0.1
            done
            for v in /sys/class/vtconsole/vtcon*; do
              grep -qs "frame buffer" "$v/name" && echo 0 > "$v/bind"
            done
            exit 0
          '';
        }
      );
      # No ExecStop: re-binding the console when the unit stops at shutdown put the text
      # console on screen for the half second before Plymouth's reboot splash.
    };
  };

  # The ESP itself cannot be encrypted (firmware reads it in plaintext), but Secure Boot
  # verifies the signature of kernel/initrd (UKI), so tampering with the boot chain on the ESP is detected.
  # Since the existing Windows ESP is reused, confirm that the generated hardware-configuration.nix's
  # fileSystems."/boot" points to the ESP (vfat, e.g. /dev/nvme0n1p1).

  # --- Disk encryption (LUKS) ---
  # The actual cryptroot device (UUID) is written by nixos-generate-config into
  # hardware-configuration.nix's boot.initrd.luks.devices. For the procedure, see
  # Phase 4-5 of docs/NIXOS_DUALBOOT.md.
  # For swap, avoid a plaintext partition and use zram (in-memory, on encrypted RAM).
  zramSwap.enable = true;
  # With zram as the only swap, swapping costs a compression rather than a disk read, so the
  # kernel should prefer it to dropping page cache (the value the zram docs and Fedora use).
  boot.kernel.sysctl."vm.swappiness" = 180;

  # The initrd is systemd-based (needed for TPM2 auto-unlock); nixpkgs has removed the scripted
  # one, so there is no option left to set. Works with lanzaboote.
  # Unlock cryptroot with TPM2 + PIN. After enabling Secure Boot, enroll the key into
  #   sudo systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=7 --tpm2-with-pin=yes <LUKS partition>
  # for PCR 7 (Secure Boot state) (docs Appendix A). If not enrolled, it falls back to the
  # passphrase, so it's safe. The device itself is defined by cryptroot in hardware-configuration.nix.
  #
  # The PIN is what makes this worth anything on a machine that leaves the house. PCR 7 alone binds
  # the key to an untampered boot chain, not to a person: whoever powers the laptop on gets a
  # decrypted disk. The TPM rate-limits PIN attempts in hardware, so a short PIN is enough — this is
  # not a passphrase, and brute force is not on the table.
  # userspace TPM access (tpm2-tss + udev rules + the tss group). The LUKS slot above does not
  # need this — that runs in initrd as root — but ssh-tpm-agent talks to the TPM as the user.
  security.tpm2.enable = true;

  # tpm2-pin must match how the slot was enrolled; enrolling without --tpm2-with-pin and setting this
  # (or the reverse) just falls through to the passphrase prompt.
  boot.initrd.luks.devices.cryptroot.crypttabExtraOpts = [
    "tpm2-device=auto"
    "tpm2-pin=yes"
  ];

}
