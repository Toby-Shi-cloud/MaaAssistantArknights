#!/usr/bin/env zsh

set -eu -o pipefail

[[ "$(arch)" == "arm64" ]] && arch="arm64" || arch="x86_64"
basedir=$(dirname "$0")/..
maa_debug=${MAA_DEBUG:-0}
framework_prefix=${MAAFRAMEWORK_INSTALL_DIR:-}
[[ -z $framework_prefix ]] || framework_prefix=${framework_prefix:A}
pushd "${basedir}"

build_arch() {
    local cpu=$1 config=$2 triplet=x64-osx native=OFF
    [[ $cpu != arm64 ]] || triplet=arm64-osx
    local stage="$PWD/build-$cpu/macnative"
    if [[ -n $framework_prefix && $cpu == arm64 ]]; then
        native=ON
        local lib
        for lib in libMaaFramework libMaaMacOSControlUnit libMaaUtils; do
            lipo -verify_arch arm64 "$framework_prefix/bin/$lib.dylib"
        done
        if ! grep -q MaaMacOSInputMethod_Gesture "$framework_prefix/include/MaaFramework/MaaDef.h"; then
            print -u2 "MAAFRAMEWORK_INSTALL_DIR must contain a MaaFramework install with macOS Gesture support."
            return 1
        fi
        mkdir -p "$stage/include" "$stage/lib"
        rsync -a --delete "$framework_prefix/include/MaaFramework/" "$stage/include/MaaFramework/"
        cp -f "$framework_prefix/bin/libMaaUtils.dylib" "$stage/lib/libMaaFrameworkUtils.dylib"
        install_name_tool -id @rpath/libMaaFrameworkUtils.dylib "$stage/lib/libMaaFrameworkUtils.dylib"
        for lib in libMaaFramework libMaaMacOSControlUnit; do
            cp -f "$framework_prefix/bin/$lib.dylib" "$stage/lib/"
            install_name_tool -change @rpath/libMaaUtils.dylib @loader_path/libMaaFrameworkUtils.dylib "$stage/lib/$lib.dylib"
        done
        for lib in "$stage"/lib/*.dylib; do
            codesign --force --sign - "$lib"
        done
    fi

    python3 tools/maadeps-download.py --cache-asset "$triplet"

    if command -v ccache >/dev/null; then
        export CMAKE_C_COMPILER_LAUNCHER=ccache
        export CMAKE_CXX_COMPILER_LAUNCHER=ccache
    fi

    cmake -B "build-$cpu" -GNinja -DCMAKE_BUILD_TYPE="$config" -DCMAKE_EXPORT_COMPILE_COMMANDS=ON \
        -DCMAKE_OSX_ARCHITECTURES="$cpu" -DWITH_MAC_NATIVE="$native"
    cmake --build "build-$cpu"
    cmake --install "build-$cpu" --prefix "install-$cpu"
}

if [[ ${maa_debug} -eq 1 ]]; then
    build_arch "${arch}" Debug
elif [[ ${maa_debug} -eq 0 ]]; then
    build_arch arm64 Release
    build_arch x86_64 Release
else
    echo "Invalid MAA_DEBUG value: ${maa_debug}, please set to 0 or 1."
    exit 1
fi

make -f tools/xcframework.makefile MAA_DEBUG=${maa_debug} MAC_NATIVE=${framework_prefix:+1} -j$(sysctl -n hw.ncpu) all

popd
