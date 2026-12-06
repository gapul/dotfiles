{
  buildEnv,
  callPackage,
  python3,
  openssl,
  zip,
  unzip,
  ideviceinstaller,
}:
buildEnv {
  name = "ios-probe-tools";
  paths = [
    python3
    openssl
    zip
    unzip
    ideviceinstaller
    (callPackage ./zsign-probe.nix { })
  ];
}
