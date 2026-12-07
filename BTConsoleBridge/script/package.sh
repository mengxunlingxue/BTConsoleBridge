#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"
mode="${1:---local}"
configuration=release
architectures=(arm64 x86_64)
make_dmg=false
sign_identity=-
sign_options=(--timestamp=none)

case "$mode" in
    --local)
        destination="$root/dist/local"
        version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Resources/AppInfo.plist)"
        dmg_name="BTConsoleBridge-$version-local.dmg"
        make_dmg=true
        ;;
    --release)
        destination="$root/dist/release"
        dmg_name=BTConsoleBridge.dmg
        make_dmg=true
        : "${BTCONSOLE_SIGN_IDENTITY:?Set a Developer ID Application signing identity}"
        : "${BTCONSOLE_NOTARY_PROFILE:?Set the name of the notarytool keychain profile}"
        sign_identity="$BTCONSOLE_SIGN_IDENTITY"
        sign_options=(--timestamp)
        ;;
    --debug-app)
        configuration=debug
        architectures=("$(uname -m)")
        destination="$root/dist/debug"
        ;;
    --xcode-app)
        destination="$root/dist/xcode"
        if [[ "${CONFIGURATION:-Debug}" == Debug ]]; then
            configuration=debug
            architectures=("$(uname -m)")
        fi
        ;;
    *)
        echo "Usage: $0 [--local|--release|--debug-app|--xcode-app]" >&2
        exit 2
        ;;
esac

mkdir -p "$destination"
stage="$(mktemp -d "$destination/.stage.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/BTConsoleBridge.app"
gui="$app/Contents/MacOS/BTConsoleBridge"
agent="$app/Contents/Helpers/BTConsoleAgent"
mkdir -p "$(dirname "$gui")" "$(dirname "$agent")" "$app/Contents/Library/LaunchAgents" "$app/Contents/Resources"
cp Resources/AppInfo.plist "$app/Contents/Info.plist"
cp Resources/BTConsoleBridge.icns "$app/Contents/Resources/"
cp Resources/com.btconsole.BTConsoleBridge.Agent.plist "$app/Contents/Library/LaunchAgents/"
plutil -lint "$app/Contents/Info.plist" Resources/AgentInfo.plist "$app/Contents/Library/LaunchAgents/"*.plist

gui_slices=()
agent_slices=()
export MACOSX_DEPLOYMENT_TARGET=14.0
for architecture in "${architectures[@]}"; do
    # Isolate products because only the helper embeds an Info.plist in its Mach-O.
    for product in BTConsoleBridge BTConsoleAgent; do
        build=(swift build --package-path "$root" --scratch-path "$root/.build/packaging/$architecture/$product" --triple "$architecture-apple-macosx14.0" --configuration "$configuration")
        flags=()
        if [[ "$product" == BTConsoleAgent ]]; then
            flags=(-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$root/Resources/AgentInfo.plist")
        fi
        "${build[@]}" --product "$product" ${flags[@]+"${flags[@]}"}
        binary="$("${build[@]}" --show-bin-path)/$product"
        # Some SwiftPM build systems use the same Release path for either triple.
        slice="$stage/$product-$architecture"
        cp "$binary" "$slice"
        xcrun lipo -verify_arch "$architecture" "$slice"
        case "$product" in
            BTConsoleBridge) gui_slices+=("$slice") ;;
            BTConsoleAgent) agent_slices+=("$slice") ;;
        esac
    done
done

install_slices() {
    local output="$1"
    shift
    if [[ "$#" -eq 1 ]]; then cp "$1" "$output"; else xcrun lipo -create "$@" -output "$output"; fi
    chmod 755 "$output"
    for arch in "${architectures[@]}"; do
        xcrun lipo -verify_arch "$arch" "$output"
        xcrun vtool -arch "$arch" -show-build "$output" | awk '
            $1 == "platform" && $2 == "MACOS" { macos = 1 }
            $1 == "minos" && $2 ~ /^14[.]0([.]0)?$/ { version = 1 }
            END { exit !(macos && version) }
        ' || { echo "Unexpected deployment target in $output ($arch)" >&2; return 1; }
    done
}
install_slices "$gui" "${gui_slices[@]}"
install_slices "$agent" "${agent_slices[@]}"

codesign --force --sign "$sign_identity" --identifier com.btconsole.BTConsoleBridge.Agent --options runtime "${sign_options[@]}" "$agent"
if [[ "$configuration" == debug ]]; then sign_options+=(--entitlements "$root/Resources/Debug.entitlements"); fi
codesign --force --sign "$sign_identity" --options runtime "${sign_options[@]}" "$app"
codesign --verify --strict --all-architectures --verbose=2 "$agent"
codesign --verify --deep --strict --all-architectures --verbose=2 "$app"

if [[ "$mode" == --release ]]; then
    # Verify the identity actually selected by codesign before external submission.
    details="$(codesign -dv --verbose=4 "$app" 2>&1)"
    [[ "$details" == *"Authority=Developer ID Application:"* ]] || { echo 'A Developer ID Application certificate is required.' >&2; exit 1; }
    ditto -c -k --keepParent "$app" "$stage/BTConsoleBridge.zip"
    xcrun notarytool submit "$stage/BTConsoleBridge.zip" --keychain-profile "$BTCONSOLE_NOTARY_PROFILE" --wait
    xcrun stapler staple "$app"
    xcrun stapler validate "$app"
    spctl --assess --type execute --verbose=2 "$app"
fi

if [[ "$make_dmg" == true ]]; then
    mkdir "$stage/image"
    ditto "$app" "$stage/image/BTConsoleBridge.app"

    ln -s /Applications "$stage/image/Applications"
    hdiutil create -fs HFS+ -format UDZO -volname "BTConsole Bridge" -srcfolder "$stage/image" "$stage/$dmg_name"
    if [[ "$mode" == --release ]]; then
        codesign --sign "$sign_identity" --timestamp "$stage/$dmg_name"
        xcrun notarytool submit "$stage/$dmg_name" --keychain-profile "$BTCONSOLE_NOTARY_PROFILE" --wait
        xcrun stapler staple "$stage/$dmg_name"
        xcrun stapler validate "$stage/$dmg_name"
        spctl --assess --type open --context context:primary-signature --verbose=2 "$stage/$dmg_name"
    fi
    hdiutil verify "$stage/$dmg_name"
fi

if [[ -e "$destination/BTConsoleBridge.app" ]]; then
    mv "$destination/BTConsoleBridge.app" "$stage/previous.app"
fi
mv "$app" "$destination/BTConsoleBridge.app"
echo "$destination/BTConsoleBridge.app"
if [[ "$make_dmg" == true ]]; then
    mv -f "$stage/$dmg_name" "$destination/$dmg_name"
    echo "$destination/$dmg_name"
fi
