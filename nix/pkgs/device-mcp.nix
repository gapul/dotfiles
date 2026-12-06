{
  lib,
  stdenvNoCC,
  fetchurl,
  _7zz,
}:
stdenvNoCC.mkDerivation {
  pname = "device-mcp";
  version = "1.9.0";
  src = fetchurl {
    url = "https://assets.proxyman.com/devicemcp/production/1.9.0/10900/DeviceMCP_1.9.0_10900.dmg";
    hash = "sha256-8jIOzZdYfCMBsdI+vwW2wyEjj2bGJQ9YUjAMLayQw6s=";
  };
  nativeBuildInputs = [ _7zz ];
  unpackPhase = "7zz x -snld $src";
  dontFixup = true;
  installPhase = ''
    # 7zz materializes APFS extended attributes as files; omit those sidecars.
    find "Device MCP.app" -type f -name "*:com.apple.*" -delete
    mkdir -p "$out/Applications"
    cp -R "Device MCP.app" "$out/Applications/"
  '';
  meta = {
    description = "Local MCP and CLI for physical device automation";
    homepage = "https://devicemcp.ai";
    license = lib.licenses.unfree;
    platforms = [ "aarch64-darwin" ];
  };
}
