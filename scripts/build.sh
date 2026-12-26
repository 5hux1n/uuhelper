#!/bin/bash
set -euo pipefail
export LC_ALL=C
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode-16.4.app/Contents/Developer}"

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

RELEASE_VERSION="${PACKAGE_VERSION:-$(sed -n 's/^Version: //p' control)}"
BUILD_ARGS=("PACKAGE_VERSION=$RELEASE_VERSION")
SIGN_ARGS=(
    "TARGET_CODESIGN=/opt/homebrew/bin/ldid"
    "TARGET_CODESIGN_ALLOCATE=/Applications/Xcode-16.4.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/codesign_allocate"
)
BUILD_TMP="$(mktemp -d /tmp/uuhelper-build.XXXXXX)"
trap 'rm -rf "$BUILD_TMP" "$ROOT/packages"' EXIT

OBFUSCATE="${OBFUSCATE:-0}"
COMPILER_ARGS=()

if [[ "$OBFUSCATE" == "1" ]]; then
    HIKARI_ROOT="${HIKARI_ROOT:-/Volumes/Applications/Hikari-LLVM}"
    LLVM_BIN="${HIKARI_LLVM_BIN:-/opt/homebrew/opt/llvm@22/bin}"
    HIKARI_APPLE_CLANG="${HIKARI_APPLE_CLANG:-/Applications/Xcode-16.4.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/clang}"
    export HIKARI_APPLE_CLANG HIKARI_LLVM_BIN="$LLVM_BIN"
    export HIKARI_PLUGIN="${HIKARI_PLUGIN:-$HIKARI_ROOT/cmake-build-arm64e/libHikari.so}"
    export HIKARI_FLAGS="${HIKARI_FLAGS:--enable-splitobf}"
    export HIKARI_APPLE_OPT="${HIKARI_APPLE_OPT:-0}"
    export HIKARI_REPORT_DIR="${HIKARI_REPORT_DIR:-$BUILD_TMP/hikari-reports}"
    COMPILER_ARGS+=("TARGET_CC=$HIKARI_ROOT/hikari/hikari-clang.py")
fi

rm -rf dist packages
mkdir -p dist

# 1. Rootful (iphoneos-arm, /)
make clean THEOS=/Users/manjunhong/theos THEOS_PACKAGE_SCHEME= ${COMPILER_ARGS[@]+"${COMPILER_ARGS[@]}"} "${SIGN_ARGS[@]}" >/dev/null
make package THEOS=/Users/manjunhong/theos THEOS_PACKAGE_SCHEME= \
    "${BUILD_ARGS[@]}" SYSROOT=/Users/manjunhong/theos/sdks/iPhoneOS16.5.sdk \
    ${COMPILER_ARGS[@]+"${COMPILER_ARGS[@]}"} "${SIGN_ARGS[@]}" \
    THEOS_PACKAGE_DIR="$BUILD_TMP/rootful"
RF_DEB="$(find "$BUILD_TMP/rootful" -maxdepth 1 -name '*.deb' -print -quit)"
VER_RF="$(/opt/homebrew/bin/dpkg-deb -f "$RF_DEB" Version)"
cp "$RF_DEB" "dist/uu远控增强_${VER_RF}_rootful.deb"

# 2. Rootless (iphoneos-arm64, /var/jb)
make clean THEOS=/Users/manjunhong/theos THEOS_PACKAGE_SCHEME=rootless ${COMPILER_ARGS[@]+"${COMPILER_ARGS[@]}"} "${SIGN_ARGS[@]}" >/dev/null
make package THEOS=/Users/manjunhong/theos THEOS_PACKAGE_SCHEME=rootless \
    "${BUILD_ARGS[@]}" SYSROOT=/Users/manjunhong/theos/sdks/iPhoneOS16.5.sdk \
    ${COMPILER_ARGS[@]+"${COMPILER_ARGS[@]}"} "${SIGN_ARGS[@]}" \
    THEOS_PACKAGE_DIR="$BUILD_TMP/rootless"
RL_DEB="$(find "$BUILD_TMP/rootless" -maxdepth 1 -name '*.deb' -print -quit)"
VER="$(/opt/homebrew/bin/dpkg-deb -f "$RL_DEB" Version)"
cp "$RL_DEB" "dist/uu远控增强_${VER}_rootless.deb"
[ "$VER" = "$VER_RF" ]

# 3. RootHide (iphoneos-arm64e, native roothide)
make clean THEOS=/Users/manjunhong/theos-roothide THEOS_PACKAGE_SCHEME=roothide ${COMPILER_ARGS[@]+"${COMPILER_ARGS[@]}"} "${SIGN_ARGS[@]}" >/dev/null
make package THEOS=/Users/manjunhong/theos-roothide THEOS_PACKAGE_SCHEME=roothide \
    "${BUILD_ARGS[@]}" SYSROOT=/Users/manjunhong/theos-roothide/sdks/iPhoneOS16.5.sdk \
    ${COMPILER_ARGS[@]+"${COMPILER_ARGS[@]}"} "${SIGN_ARGS[@]}" \
    THEOS_PACKAGE_DIR="$BUILD_TMP/roothide"
RH_DEB="$(find "$BUILD_TMP/roothide" -maxdepth 1 -name '*.deb' -print -quit)"
VER_RH="$(/opt/homebrew/bin/dpkg-deb -f "$RH_DEB" Version)"
cp "$RH_DEB" "dist/uu远控增强_${VER_RH}_roothide.deb"
[ "$VER" = "$VER_RH" ]

# 4. Verification checklist (package skill §5)
python3 - "$ROOT/dist/uu远控增强_${VER_RF}_rootful.deb" "$ROOT/dist/uu远控增强_${VER}_rootless.deb" "$ROOT/dist/uu远控增强_${VER_RH}_roothide.deb" <<'PY'
import io, plistlib, subprocess, sys, tarfile, tempfile, pathlib

rf_deb, rl_deb, rh_deb = [pathlib.Path(p) for p in sys.argv[1:4]]

def check_deb(deb, expect_pkg, expect_arch, expect_prefix, expect_rpath):
    meta = subprocess.check_output(['/opt/homebrew/bin/dpkg-deb', '-f', str(deb)], text=True)
    fields = dict(line.split(': ', 1) for line in meta.strip().splitlines() if ': ' in line and not line.startswith(' '))
    assert fields['Package'] == expect_pkg, fields
    assert fields['Architecture'] == expect_arch, fields
    if expect_arch == 'iphoneos-arm64e':
        assert fields['Name'].endswith(' (Roothide)'), fields
    assert fields['Author'] == 'junhong', fields
    assert fields['Maintainer'] == 'junhong', fields
    assert not {'Depends', 'Conflicts', 'Replaces'} & fields.keys(), fields
    assert fields['Version'] in deb.name, fields
    for flag in ['--ctrl-tarfile', '--fsys-tarfile']:
        archive = subprocess.check_output(['/opt/homebrew/bin/dpkg-deb', flag, str(deb)])
        with tarfile.open(fileobj=io.BytesIO(archive)) as contents:
            for member in contents:
                assert not any(p.startswith('._') or p in ('.DS_Store', '__MACOSX')
                               for p in pathlib.PurePosixPath(member.name).parts), member.name
                assert not any(k.startswith(('LIBARCHIVE.', 'SCHILY.xattr.')) or 'com.apple.' in k
                               for k in member.pax_headers), member.pax_headers

    with tempfile.TemporaryDirectory() as td:
        subprocess.check_call(['/opt/homebrew/bin/dpkg-deb', '-x', str(deb), td])
        dylib = pathlib.Path(td) / expect_prefix.lstrip('/') / 'Library/MobileSubstrate/DynamicLibraries/uuhelper.dylib'
        plist = pathlib.Path(td) / expect_prefix.lstrip('/') / 'Library/MobileSubstrate/DynamicLibraries/uuhelper.plist'
        assert dylib.is_file(), f"Missing {dylib}"
        assert plist.is_file(), f"Missing {plist}"
        archs = subprocess.check_output(['lipo', '-archs', str(dylib)], text=True).split()
        assert 'arm64' in archs and 'arm64e' in archs, archs
        if expect_rpath:
            otool_l = subprocess.check_output(['otool', '-l', str(dylib)], text=True)
            assert otool_l.count('cmd LC_RPATH') >= 2, "Missing LC_RPATH in roothide dylib"
        assert plistlib.loads(plist.read_bytes()) == {'Filter': {'Executables': ['nrd-ios-client']}}
        undefined = subprocess.check_output(['nm', '-u', str(dylib)], text=True)
        for symbol in ['_uu_send_wheel_packet', '_uuss_build_wheel_packet']:
            assert symbol not in undefined, f"Unresolved helper {symbol}"
        data = dylib.read_bytes()
        for s in ['_TtC14nrd_ios_client24CombineKeyViewController', '_TtC14nrd_ios_client9MouseView', 'Shift+Enter', '_TtC14nrd_ios_client13RemoteToolBar', '_TtC14nrd_ios_client25MineSettingTableViewModel', '_TtC14nrd_ios_client22MineSettingsSwitchCell', 'im.mjh.uuhelper', 'displaySwitch', 'https://t.me/junhongdev', 'uu_presentViewController:animated:completion:', 'connectionHandle', 'sendControlData:size:toHandle:']:
            assert s.encode('utf-8') in data or s.encode('utf-16-le') in data, f"Missing string {s}"
    print(f"[OK] {deb.name}: Package={fields['Package']} Arch={fields['Architecture']} Version={fields['Version']}")

check_deb(rf_deb, 'uuhelper', 'iphoneos-arm', '/', False)
check_deb(rl_deb, 'uuhelper', 'iphoneos-arm64', '/var/jb', False)
check_deb(rh_deb, 'uuhelper.roothide', 'iphoneos-arm64e', '/', True)
PY
