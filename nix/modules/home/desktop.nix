# Portable intent only. Platform/compositor modules translate these into native config.
# Override dotfiles.desktop.apps/keys in a host or role, not in individual adapters.
# Commands are argv lists; explicitly use [ "sh" "-c" ... ] for shell pipelines.
# Packages and OS-specific command-line flags remain owned by their platform modules.
{ lib, ... }:
let
  command =
    default: description:
    lib.mkOption {
      type = lib.types.nonEmptyListOf lib.types.str;
      inherit default description;
    };
  key =
    default:
    lib.mkOption {
      type = lib.types.str;
      inherit default;
      description = "Key after the session's primary modifier (XKB keysym).";
    };
in
{
  options.dotfiles.desktop = {
    apps = {
      terminal = command [ "ghostty" ] "Terminal command as an argument vector.";
      files = command [ "ghostty" "-e" "yazi" ] "File manager command as an argument vector.";
      lock = command [ "hyprlock" ] "Wayland screen lock command.";
      clipboard = command [
        "sh"
        "-c"
        "cliphist list | wofi --dmenu | cliphist decode | wl-copy"
      ] "Wayland clipboard picker command.";
      emoji = command [ "wofi-emoji" ] "Wayland emoji picker command.";
    };
    keys = {
      terminal = key "Return";
      files = key "E";
      launcher = key "space";
      clipboard = key "C";
      emoji = key "period";
      settings = key "comma";
      screenshotRegion = key "P";
    };
  };
}
