{
  pkgs ? import ../../utils/default/pkgs.nix,
  os ? import ../../utils/default/os.nix,
  arch ? pkgs.callPackage ../../utils/default/arch.nix { },
}:

let
  name = "libsmb2";
  packageLock = (import ../../../packages.lock.nix).${name};
  inherit (packageLock) version;

  oses = import ../../utils/constants/oses.nix;
  callPackage = pkgs.lib.callPackageWith { inherit pkgs os arch; };

  pname = import ../../utils/name/package.nix name;
  src = callPackage ../../utils/fetch-tarball/default.nix {
    name = "${pname}-source-${version}";
    inherit (packageLock) url sha256;
  };

  xcode = "${pkgs.darwin.xcode}";
  toolchain = "${xcode}/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin";

  platformName =
    if os == oses.macos then
      "MacOSX"
    else if os == oses.ios then
      "iPhoneOS"
    else
      "iPhoneSimulator";

  sysroot = "${xcode}/Contents/Developer/Platforms/${platformName}.platform/Developer/SDKs/${platformName}.sdk";

  cmakeArch =
    if arch == "arm64" then
      "arm64"
    else
      "x86_64";

  # Keep the deployment targets in sync with the meson cross-files.
  deploymentTarget =
    if os == oses.macos then
      "10.9"
    else if os == oses.iossimulator && arch == "arm64" then
      "12.0"
    else
      "9.0";

  patchedSource = pkgs.runCommand "${pname}-patched-source-${version}" { } ''
    cp -r ${src} src
    chmod -R 777 src
    export src=$PWD/src

    # Upstream only looks for GSSAPI and links it into core_DEPENDS when IOS is
    # set; enable the Kerberos/GSSAPI wrapper on every Apple platform so macOS
    # gets the same support as iOS.
    sed -i 's/elseif(IOS)/elseif(APPLE)/g' $src/CMakeLists.txt

    # libsmb2.h uses size_t, uint8_t and SMB2_GUID_SIZE (from smb2.h) without
    # including the headers that define them; prepend the missing includes so
    # consumers such as ffmpeg's libsmb2 protocol compile cleanly.
    hdr=$src/include/smb2/libsmb2.h
    if ! grep -q 'stddef.h' "$hdr"; then
      tmp=$(mktemp)
      {
        printf '#include <time.h>\n'
        printf '#include <stdint.h>\n'
        printf '#include <stddef.h>\n'
        printf '#include "smb2.h"\n'
        cat "$hdr"
      } > "$tmp"
      mv "$tmp" "$hdr"
    fi

    cp -r $src $out
    find $out -type d -exec chmod 755 {} +
    find $out -type f -exec chmod 644 {} +
  '';

  # System libraries needed to resolve symbols from the static libsmb2.a
  # once linked into ffmpeg's shared libraries. libkrb5 is only present on
  # macOS (iOS and the simulator have no krb5 libraries in their SDK).
  frameworks =
    if os == oses.macos then
      "-framework GSS -framework CoreFoundation -lresolv -lkrb5"
    else
      "-framework GSS -framework CoreFoundation -lresolv";
in

pkgs.stdenvNoCC.mkDerivation {
  name = "${pname}-${os}-${arch}-${version}";
  pname = pname;
  inherit version;
  src = patchedSource;
  dontUnpack = true;
  enableParallelBuilding = true;
  nativeBuildInputs = [
    pkgs.cmake
    pkgs.ninja
    pkgs.pkg-config
  ];
  configurePhase = ''
    cmake -S $src -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_INSTALL_PREFIX=$out \
      -DCMAKE_INSTALL_LIBDIR=lib \
      -DBUILD_SHARED_LIBS=OFF \
      -DENABLE_EXAMPLES=OFF \
      -DCMAKE_OSX_ARCHITECTURES=${cmakeArch} \
      -DCMAKE_OSX_SYSROOT=${sysroot} \
      -DCMAKE_OSX_DEPLOYMENT_TARGET=${deploymentTarget} \
      -DCMAKE_C_COMPILER=${toolchain}/clang \
      -DCMAKE_AR=${toolchain}/ar \
      -DCMAKE_RANLIB=${toolchain}/ranlib \
      -DCMAKE_INSTALL_NAME_TOOL=${toolchain}/install_name_tool \
      ${pkgs.lib.optionalString (os != oses.macos) "-DCMAKE_SYSTEM_NAME=iOS"}
  '';
  buildPhase = ''
    cmake --build build -v --parallel $NIX_BUILD_CORES
  '';
  installPhase = ''
    cmake --install build

    # Upstream's pkg-config file omits the smb2/ include subdirectory and the
    # Apple frameworks required to link the static library.
    pc=$out/lib/pkgconfig/libsmb2.pc
    sed -i 's|Cflags: -I''${includedir}|Cflags: -I''${includedir} -I''${includedir}/smb2|' "$pc"
    sed -i 's|Libs: -L''${libdir} -lsmb2|Libs: -L''${libdir} -lsmb2 ${frameworks}|' "$pc"
  '';
}
