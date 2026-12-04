{
  lib,
  stdenvNoCC,
  fetchurl,
}:

let
  version = "1.3.0";
  sources = {
    aarch64-darwin = {
      platform = "darwin-arm64";
      hash = "sha256-R4xKSszXckZXuZErhET4WULBYOHEEIywsAw17Dsepqw=";
    };
    x86_64-darwin = {
      platform = "darwin-x64";
      hash = "sha256-gQY85GUNnmPNL8ZIe2LwcClf2BJs8hROmt1l8Turpt8=";
    };
    aarch64-linux = {
      platform = "linux-arm64";
      hash = "sha256-xfI/lXEh7U9KOyS+mNyRxfKRzlp+tbZNEgETGIenCck=";
    };
    x86_64-linux = {
      platform = "linux-x64";
      hash = "sha256-ay4vr2OwaNC0Yxa/apjIH7FAK3s1h/Vd1dcOJfPDj9A=";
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
