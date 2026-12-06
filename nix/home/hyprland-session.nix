{
  config,
  lib,
  pkgs,
  desktopScripts,
  ...
}:
let
  c = import ../lib/theme.nix;
  inherit (desktopScripts)
    launcher
    settingsMenu
    screenshotRegion
    cheatsheet
    ;
  desktop = config.dotfiles.desktop;
in
{
  # nwg-displays writes its result here. The file is created empty if missing (tmpfiles `f`, run
  # at activation whenever the rule set changes and at every login) so the source line never
  # points at nothing (Hyprland shows a config-error banner for that), and is never overwritten
  # afterwards. Rules for a named output win over the catch-all `monitor` line in settings, so an
  # empty file simply means "preferred, auto".
  systemd.user.tmpfiles.rules = [
    "f ${config.xdg.configHome}/hypr/monitors.conf 0644 - - -"
  ];

  # package = null: use the system Hyprland, HM manages only the config.
  wayland.windowManager.hyprland = {
    enable = true;
    package = null;
    portalPackage = null;
    # Hyprland 0.55+ reads a Lua config (hyprland.lua); the hyprlang .conf is deprecated and
    # goes away in 0.57. home-manager renders `settings` as hl.<name>(...) calls: attribute
    # values with `_args` are multi-argument calls, `_var` entries become locals, and
    # mkLuaInline values are raw Lua. Hyprland's API reference: the `hl.meta.lua` stubs in
    # the package (share/hypr/stubs) and https://wiki.hypr.land/Configuring/Start/.
    configType = "lua";
    # Curves before the animations that name them, options before the binds that use them.
    importantPrefixes = [
      "curve"
      "config"
      "monitor"
      "gesture"
      "on"
    ];
    # The overview plugin stays off (its touchpad hooks broke two-finger scrolling,
    # 2026-10-11). To try again: plugins = [ pkgs.hyprlandPlugins.hyprtasking ]; and a bind
    # to hl.dsp "hyprtasking:toggle", then log in afresh and test scrolling.
    settings =
      let
        inherit (lib.generators) mkLuaInline;
        # Super, which xremap also sends for left Ctrl, left Alt and Copilot-then-key
        # (home/xremap.nix). The same key as niri's Mod (home/niri.nix).
        key = k: mkLuaInline ''mod .. " + ${k}"'';
        shiftKey = k: mkLuaInline ''mod .. " + SHIFT + ${k}"'';
        exec = cmd: mkLuaInline "hl.dsp.exec_cmd(${builtins.toJSON cmd})";
        bind = k: dsp: {
          _args = [
            k
            dsp
          ];
        };
        bindOpts = k: dsp: opts: {
          _args = [
            k
            dsp
            opts
          ];
        };
      in
      {
        mod._var = "SUPER";
        terminal._var = lib.escapeShellArgs desktop.apps.terminal;
        menu._var = "${lib.getExe launcher} toggle";

        monitor = [
          {
            output = "";
            mode = "preferred";
            position = "auto";
            scale = 1;
          }
          # The 4K monitor at 1.5: 2560x1440 logical, so text is the same size as on the panel.
          # nwg-displays' monitors.conf (read in extraConfig below) wins over this if it names
          # the output.
          {
            output = "DP-1";
            mode = "preferred";
            position = "auto";
            scale = 1.5;
          }
        ];

        config = {
          # Hyprland's stock background (its logo on a gradient) and the splash one-liner are
          # off; background_color is what shows between the compositor starting and awww
          # painting the wallpaper.
          misc = {
            background_color = "rgb(${c.base})";
            force_default_wallpaper = 0;
            disable_hyprland_logo = true;
            disable_splash_rendering = true;
            # If hyprlock dies while the session is locked, the compositor keeps holding the
            # lock and the screen stays black; with this on, a fresh hyprlock takes the
            # orphaned lock over. Seen for real: a rebuild restarted the session's units out
            # from under a running hyprlock and left the machine unusable except over ssh.
            allow_session_lock_restore = true;
          };
          input = {
            kb_layout = "us"; # use "jp" for a JIS layout
            # Caps Lock is Ctrl (also in hosts/nixos-laptop.nix for the console and greeter).
            kb_options = "ctrl:nocaps";
            follow_mouse = 1;
            touchpad = {
              natural_scroll = true;
              tap_to_click = true;
            };
          };
          general = {
            gaps_in = 5;
            gaps_out = 10;
            border_size = 2;
            col = {
              active_border = {
                colors = [
                  "rgb(${c.iris})"
                  "rgb(${c.foam})"
                ];
                angle = 45;
              };
              inactive_border = "rgb(${c.overlay})";
            };
            layout = "dwindle";
          };
          decoration = {
            rounding = 8;
            # Off while window transparency is set aside (2026-10-23); nothing to blur.
            blur = {
              enabled = false;
              size = 6;
              passes = 2;
            };
            # Unfocused windows a shade darker, and a soft shadow under every window, so the
            # focused one reads at a glance.
            dim_inactive = true;
            dim_strength = 0.12;
            shadow = {
              enabled = true;
              range = 24;
              render_power = 3;
              color = "rgba(${c.base}cc)";
            };
          };
          animations.enabled = true;
        };

        curve = [
          # ease-out, for things settling
          {
            _args = [
              "ease"
              {
                type = "bezier";
                points = [
                  [
                    0.16
                    1
                  ]
                  [
                    0.3
                    1
                  ]
                ];
              }
            ];
          }
          # a touch of overshoot, for things appearing
          {
            _args = [
              "snap"
              {
                type = "bezier";
                points = [
                  [
                    0.2
                    0.9
                  ]
                  [
                    0.1
                    1.05
                  ]
                ];
              }
            ];
          }
        ];
        animation = [
          {
            leaf = "windows";
            enabled = true;
            speed = 5;
            bezier = "snap";
            style = "popin 85%";
          }
          {
            leaf = "windowsOut";
            enabled = true;
            speed = 4;
            bezier = "ease";
            style = "popin 85%";
          }
          {
            leaf = "fade";
            enabled = true;
            speed = 6;
            bezier = "ease";
          }
          {
            leaf = "layers";
            enabled = true;
            speed = 4;
            bezier = "ease";
            style = "fade";
          }
          {
            leaf = "border";
            enabled = true;
            speed = 8;
            bezier = "ease";
          }
          {
            leaf = "workspaces";
            enabled = true;
            speed = 5;
            bezier = "ease";
            style = "slide";
          }
        ];

        # Touchpad: three fingers sideways switch workspaces. Four fingers belong to fusuma
        # (home/linux-gui.nix).
        gesture = {
          fingers = 3;
          direction = "horizontal";
          action = "workspace";
        };

        # Shared daemons are managed by wayland-services.nix.
        bind = [
          (bind (key desktop.keys.terminal) (mkLuaInline "hl.dsp.exec_cmd(terminal)"))
          (bind (key "Q") (mkLuaInline "hl.dsp.window.close()"))
          (bind (shiftKey "M") (mkLuaInline "hl.dsp.exit()")) # quit Hyprland
          (bind (key desktop.keys.files) (exec (lib.escapeShellArgs desktop.apps.files))) # file manager
          (bind (key "R") (mkLuaInline "hl.dsp.exec_cmd(menu)"))
          (bind (key desktop.keys.launcher) (mkLuaInline "hl.dsp.exec_cmd(menu)")) # Win+Space, like Cmd+Space
          (bind (key "V") (mkLuaInline ''hl.dsp.window.float({ action = "toggle" })''))
          (bind (key "F") (mkLuaInline "hl.dsp.window.fullscreen()"))
          (bind (key "L") (exec (lib.escapeShellArgs desktop.apps.lock))) # manual lock
          (bind (key desktop.keys.clipboard) (
            exec "cliphist list | wofi --dmenu | cliphist decode | wl-copy"
          )) # paste from history
          (bind (key desktop.keys.emoji) (exec (lib.escapeShellArgs desktop.apps.emoji))) # emoji picker, like Cmd+Ctrl+Space on the mac
          (bind (key "slash") (exec (lib.getExe cheatsheet))) # every keybind, searchable
          # Power menu. Three tiles a row with a wide margin, so the tiles are not the whole screen.
          (bind (key "Escape") (
            exec "wlogout --buttons-per-row 3 --margin 240 --column-spacing 16 --row-spacing 16"
          ))
          (bind (key desktop.keys.settings) (exec (lib.getExe settingsMenu))) # settings picker (Cmd+, on the mac)
          # screenshot / color picker
          (bind (key desktop.keys.screenshotRegion) (exec (lib.getExe screenshotRegion))) # region -> satty -> clipboard
          (bind (shiftKey "P") (exec "hyprshot -m window -o ${config.xdg.userDirs.pictures}/Screenshots")) # window -> save
          (bind (shiftKey "C") (exec "hyprpicker -a")) # pick a color and copy
          # night light (switch color temperature 4000K / 6500K)
          (bind (shiftKey "N") (
            exec "busctl --user set-property rs.wl-gammarelay / rs.wl.gammarelay Temperature q 4000"
          ))
          (bind (shiftKey "D") (
            exec "busctl --user set-property rs.wl-gammarelay / rs.wl.gammarelay Temperature q 6500"
          ))
          # move focus
          (bind (key "left") (mkLuaInline ''hl.dsp.focus({ direction = "left" })''))
          (bind (key "right") (mkLuaInline ''hl.dsp.focus({ direction = "right" })''))
          (bind (key "up") (mkLuaInline ''hl.dsp.focus({ direction = "up" })''))
          (bind (key "down") (mkLuaInline ''hl.dsp.focus({ direction = "down" })''))
          # move / resize windows with the mouse
          (bindOpts (key "mouse:272") (mkLuaInline "hl.dsp.window.drag()") { mouse = true; })
          (bindOpts (key "mouse:273") (mkLuaInline "hl.dsp.window.resize()") { mouse = true; })
          # volume / brightness (work while locked, repeat while held)
          (bindOpts "XF86AudioRaiseVolume" (exec "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%+") {
            locked = true;
            repeating = true;
          })
          (bindOpts "XF86AudioLowerVolume" (exec "wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-") {
            locked = true;
            repeating = true;
          })
          (bindOpts "XF86MonBrightnessUp" (exec "brightnessctl set 5%+") {
            locked = true;
            repeating = true;
          })
          (bindOpts "XF86MonBrightnessDown" (exec "brightnessctl set 5%-") {
            locked = true;
            repeating = true;
          })
          (bindOpts "XF86AudioMute" (exec "wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle") { locked = true; })
          (bindOpts "XF86AudioPlay" (exec "playerctl play-pause") { locked = true; })
          (bindOpts "XF86AudioNext" (exec "playerctl next") { locked = true; })
          (bindOpts "XF86AudioPrev" (exec "playerctl previous") { locked = true; })
        ]
        # Super+1..9,0 switch to workspaces 1..10; with Shift, move the window there.
        ++ builtins.concatLists (
          builtins.genList (
            i:
            let
              n = toString (i + 1);
              k = toString (if i + 1 == 10 then 0 else i + 1);
            in
            [
              (bind (key k) (mkLuaInline "hl.dsp.focus({ workspace = ${n} })"))
              (bind (shiftKey k) (mkLuaInline "hl.dsp.window.move({ workspace = ${n} })"))
            ]
          ) 10
        );
      };
    # nwg-displays writes its result as hyprlang ("monitor=NAME,MODE,POSITION,SCALE[,...]"),
    # which the Lua config cannot `source`; read it here and hand each line to hl.monitor, so
    # a named output still wins over the catch-all above. (The file is created empty on
    # first activation, see systemd.user.tmpfiles.rules above.)
    extraConfig = ''
      do
        local path = (os.getenv("XDG_CONFIG_HOME") or (os.getenv("HOME") .. "/.config")) .. "/hypr/monitors.conf"
        local f = io.open(path)
        if f then
          for line in f:lines() do
            local spec = line:match("^%s*monitor%s*=%s*(.-)%s*$")
            if spec and spec ~= "" then
              local parts = {}
              for part in (spec .. ","):gmatch("%s*([^,]*)%s*,") do parts[#parts + 1] = part end
              if parts[2] == "disable" then
                hl.monitor({ output = parts[1], disabled = true })
              else
                hl.monitor({
                  output = parts[1],
                  mode = (parts[2] ~= "" and parts[2]) or "preferred",
                  position = (parts[3] ~= "" and parts[3]) or "auto",
                  scale = (parts[4] ~= "" and parts[4]) or "auto",
                })
              end
            end
          end
          f:close()
        end
      end
    '';
  };

}
