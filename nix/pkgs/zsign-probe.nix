{
  stdenv,
  fetchurl,
  pkg-config,
  openssl,
}:
stdenv.mkDerivation {
  pname = "zsign-probe";
  version = "1.1.3";
  src = fetchurl {
    url = "https://github.com/zhlynn/zsign/archive/refs/tags/v1.1.3.tar.gz";
    sha256 = "a18493f399208dde3293efd753642cdda05e0506c3b05270ad6eb893d0a061af";
  };
  nativeBuildInputs = [ pkg-config ];
  buildInputs = [ openssl ];
  # zsign accepts multiple profiles but only one entitlements template. Resolve
  # the application ID per profile so the extension never inherits the app ID.
  postPatch = ''
    substituteInPlace src/openssl.cpp --replace-fail \
      'm_strTeamId = jvProv["TeamIdentifier"][0].as_cstr();' \
      'm_strTeamId = jvProv["TeamIdentifier"][0].as_cstr(); ZUtil::StringReplace(m_strEntitleData, "PROBE_APPLICATION_IDENTIFIER", m_strApplicationId);'
  '';
  buildPhase = "make -C build/linux -j2 VERSION=1.1.3";
  installPhase = ''
    mkdir -p "$out/bin"
    install -m755 bin/zsign "$out/bin/zsign"
  '';
}
