{ ... }:
{
  # --- Containers (podman: rootless + docker-compatible) ---
  # The `docker` command can be used as an alias for podman (dockerCompat).
  virtualisation.podman = {
    enable = true;
    dockerCompat = true;
    defaultNetwork.settings.dns_enabled = true; # name resolution between containers
  };

}
