#!/bin/sh
set -eu

cd "$(dirname "$0")/../.."
if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
fi
destination=${1:-.build/AirSign.app}
case "$destination" in
    *.app) ;;
    *) echo "目标路径应以 .app 结尾。" >&2; exit 1 ;;
esac
case "$destination" in
    /*) ;;
    *) destination="$PWD/$destination" ;;
esac
if [ -e "$destination" ] || [ -L "$destination" ]; then
    echo "目标已存在，请指定新路径。" >&2
    exit 1
fi

swift build -c release
bin=$(swift build -c release --show-bin-path)
parent=$(dirname "$destination")
mkdir -p "$parent"
stage=$(mktemp -d "$parent/.airsign.XXXXXXXX")
trap 'rm -rf "$stage"' EXIT
app="$stage/AirSign.app"
contents="$app/Contents"
mkdir -p "$contents/MacOS" "$contents/Library/LaunchAgents" "$contents/Resources"
cp "$bin/AirSignUI" "$bin/airsign" "$bin/AirSignAgent" "$contents/MacOS/"
cp -R "$bin/AirSign_AirSignCore.bundle" "$contents/Resources/"
cp AirSignAgent/Packaging/Info.plist "$contents/"
cp AirSignAgent/Packaging/org.airsign.agent.plist "$contents/Library/LaunchAgents/"

xcrun --sdk macosx actool --platform macosx --target-device mac --app-icon AppIcon \
    --minimum-deployment-target "$(plutil -extract LSMinimumSystemVersion raw "$contents/Info.plist")" \
    --output-partial-info-plist "$stage/Assets.plist" --compile "$contents/Resources" \
    AirSignUI/Assets/Assets.xcassets
test -f "$contents/Resources/AppIcon.icns"
test -f "$contents/Resources/Assets.car"
plutil -lint "$contents/Info.plist" "$contents/Library/LaunchAgents/org.airsign.agent.plist"

identity=${AIRSIGN_MAC_IDENTITY:--}
codesign --force --sign "$identity" --identifier org.airsign.agent "$contents/MacOS/AirSignAgent"
codesign --force --sign "$identity" --identifier org.airsign.cli "$contents/MacOS/airsign"
codesign --force --sign "$identity" "$app"
codesign --verify --deep --strict "$app"
mv -n "$app" "$destination"
if [ -e "$app" ]; then
    echo "无法创建目标应用。" >&2
    exit 1
fi
echo "$destination/Contents/MacOS/airsign"
