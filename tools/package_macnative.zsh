#!/usr/bin/env zsh
set -eu -o pipefail

output=$1
shift
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
bundle="$stage/MaaCore.framework"
version="$bundle/Versions/A"
mkdir -p "$version"/{Headers,Modules,Resources,Frameworks}
ln -s A "$bundle/Versions/Current"
for item in Headers Modules Resources Frameworks MaaCore; do
    ln -s "Versions/Current/$item" "$bundle/$item"
done

if (( $# == 1 )); then
    cp "$1" "$version/MaaCore"
else
    lipo -create "$@" -output "$version/MaaCore"
fi
install_name_tool -id @rpath/MaaCore.framework/Versions/A/MaaCore \
    -add_rpath @loader_path/Frameworks "$version/MaaCore"
cp include/*.h "$version/Headers/"
sed 's/^module MaaCore/framework module MaaCore/' include/module.modulemap > "$version/Modules/module.modulemap"
cp install-arm64/lib{MaaFramework,MaaMacOSControlUnit,MaaFrameworkUtils}.dylib "$version/Frameworks/"
cat > "$version/Resources/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.maaassistant.MaaCore</string>
<key>CFBundleExecutable</key><string>MaaCore</string>
<key>CFBundlePackageType</key><string>FMWK</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
</dict></plist>
PLIST
# Nested code must share the app's signing team for hardened distribution builds.
identity=${CODE_SIGN_IDENTITY:--}
for lib in "$version"/Frameworks/*.dylib; do
    codesign --force --sign "$identity" "$lib"
done
codesign --force --sign "$identity" "$bundle"
xcodebuild -create-xcframework -framework "$bundle" -output "$stage/MaaCore.xcframework"
rm -rf "$output"
mv "$stage/MaaCore.xcframework" "$output"
