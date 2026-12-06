{
  writeShellApplication,
  python313,
  callPackage,
}:
let
  mobile = callPackage ./pymobiledevice3.nix { };
  python = python313.withPackages (_: [ mobile ]);
in
writeShellApplication {
  name = "ios-network";
  text = ''
    exec ${python}/bin/python3 ${../../configs/bin/ios-network.py} "$@"
  '';
}
