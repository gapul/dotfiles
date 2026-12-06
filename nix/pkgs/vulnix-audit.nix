{
  writeShellApplication,
  python3,
  vulnix,
  libnotify,
}:
writeShellApplication {
  name = "vulnix-audit";
  runtimeInputs = [
    python3
    vulnix
    libnotify
  ];
  text = ''
    exec python3 ${../../configs/bin/vulnix-audit.py}
  '';
}
