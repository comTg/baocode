{
  lib,
  stdenvNoCC,
  stdenv,
  fetchurl,
  dpkg,
  autoPatchelfHook,
  makeShellWrapper,
  wrapGAppsHook3,
  fontconfig,
  gtk3,
  libepoxy,
  libglvnd,
  libx11,
  libxdamage,
  libxext,
  libxfixes,
  libxmu,
  libxrandr,
  libxtst,
  util-linux,
  xz,
  libnotify,
  libsecret,
  xdg-utils,
  version,
  asset,
}:

stdenvNoCC.mkDerivation {
  pname = "baocode";
  inherit version;
  src = fetchurl { inherit (asset) url sha256; };

  nativeBuildInputs = [
    autoPatchelfHook
    dpkg
    makeShellWrapper
    wrapGAppsHook3
  ];

  buildInputs = [
    stdenv.cc.cc.lib
    fontconfig
    gtk3
    libepoxy
    libx11
    libxdamage
    libxext
    libxfixes
    libxmu
    libxrandr
    libxtst
    util-linux
    xz
  ];

  # Flutter also opens EGL and GLES at runtime.
  runtimeDependencies = [ (lib.getLib libglvnd) ];
  dontUnpack = true;
  dontWrapGApps = true;
  dontStrip = true;

  installPhase = ''
    runHook preInstall
    dpkg-deb --extract "$src" unpacked
    mkdir -p "$out/libexec" "$out/bin"
    cp -a unpacked/opt/baocode "$out/libexec/"
    cp -a unpacked/usr/share "$out/"
    substituteInPlace "$out/share/applications/baocode.desktop" \
      --replace-fail 'Exec=baocode %U' "Exec=$out/bin/baocode %U"
    runHook postInstall
  '';

  postFixup = ''
    makeWrapper "$out/libexec/baocode/baocode" "$out/bin/baocode" \
      "''${gappsWrapperArgs[@]}" \
      --prefix PATH : ${
        lib.makeBinPath [
          libnotify
          libsecret
          xdg-utils
        ]
      }
  '';

  meta = {
    description = "Desktop app for AI coding agents";
    homepage = "https://github.com/comTg/baocode";
    license = lib.licenses.gpl3Only;
    platforms = [
      "x86_64-linux"
      "aarch64-linux"
    ];
    mainProgram = "baocode";
  };
}
