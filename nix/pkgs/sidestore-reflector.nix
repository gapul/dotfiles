{
  lib,
  rustPlatform,
  fetchFromGitHub,
}:
# Swaps src/dst of every IPv4 packet addressed to REFLECT_ADDR on its TUN, so an
# iOS device reaching it over the tailnet ends up talking to its own lockdownd.
# Used by homelab/sidestore-reflector.nix in place of LocalDevVPN.
rustPlatform.buildRustPackage {
  pname = "sidestore-reflector";
  version = "0.1.0-unstable-2026-10-02";

  src = fetchFromGitHub {
    owner = "shiqi917";
    repo = "sidestore-vpn-tailscale";
    rev = "94cf7c15d37cec8ee3709464894c2225c58e17b0";
    hash = "sha256-7jFNCk4t1s5n/AAjip74ko8K+VaYZQmmAOX7SdTEKeo=";
  };

  cargoHash = "sha256-DU5UT8N7n+qkPX7Gf4ue8E7bZZbfBp8dIKTWHMmAqMk=";

  meta = {
    description = "Packet reflector that lets SideStore refresh over Tailscale without LocalDevVPN";
    homepage = "https://github.com/shiqi917/sidestore-vpn-tailscale";
    license = lib.licenses.unlicense;
    mainProgram = "sidestore-vpn";
    platforms = lib.platforms.linux;
  };
}
