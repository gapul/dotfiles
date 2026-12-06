# Compatibility entry point used by the laptop profile. Shared desktop services and
# appearance must not belong to a compositor; add new adapters in wayland-desktop.nix.
{ ... }:
{
  imports = [ ./wayland-desktop.nix ];
}
