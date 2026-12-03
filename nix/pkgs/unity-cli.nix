{
  lib,
  stdenvNoCC,
  fetchurl,
}:

let
  version = "1.2.0";
  sources = {
    aarch64-darwin = {
      platform = "darwin-arm64";
      hash = "sha256-DrFQkMjVY8Pt2hKAiOzHEJtovD0JyorLxvXAP6I1p50=";
    };
    x86_64-darwin = {
      platform = "darwin-x64";
      hash = "sha256-5J0sOUcyT0pqGxxXI5mKdgKkevnufbof5BDp/8GRNs0=";
    };
    aarch64-linux = {
      platform = "linux-arm64";
      hash = "sha256-oQ01Cs5q6CXsaP7lCa6cF9K8caLSi8gkan7Qqy+kT2s=";
    };
    x86_64-linux = {
      platform = "linux-x64";
      hash = "sha256-EIBGoCkVJN8fW9Nb1oLhNeKlfiuIJDZPDbmNO3RO0ZA=";
    };
  };
  source = sources.${stdenvNoCC.hostPlatform.system};
in
stdenvNoCC.mkDerivation {
  pname = "unity-cli";
  inherit version;

  src = fetchurl {
    url = "https://public-cdn.cloud.unity3d.com/hub/prod/cli/${version}/unity-${source.platform}";
    inherit (source) hash;
  };

  dontUnpack = true;

  installPhase = ''
    runHook preInstall
    install -Dm755 $src $out/bin/unity
    runHook postInstall
  '';

  meta = {
    description = "Official standalone CLI for managing Unity Editors, modules, and projects";
    homepage = "https://docs.unity.com/en-us/unity-cli/";
    license = lib.licenses.unfree;
    mainProgram = "unity";
    platforms = builtins.attrNames sources;
  };
}
