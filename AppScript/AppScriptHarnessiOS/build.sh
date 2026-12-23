#!/bin/bash
set -e

APPSCRIPT_DIR="/Users/leeg/iamleeg/asu/appscript/AppScript"
HARNESS_DIR="$APPSCRIPT_DIR/AppScriptHarnessiOS"
DERIVED_DATA="/Users/leeg/Library/Developer/Xcode/DerivedData/AppScript-dzjrjdobffaaewadobrghvcvlyih"
FRAMEWORK_PATH="$DERIVED_DATA/Build/Products/Debug-iphoneos/AppScript.framework"
IOS_SDK=$(xcrun --sdk iphoneos --show-sdk-path)
BUILD_DIR="/tmp/ios_harness_build"
APP_DIR="$BUILD_DIR/AppScriptHarnessiOS.app"

echo "=== Cleaning build directory ==="
rm -rf "$BUILD_DIR"
mkdir -p "$APP_DIR"

echo "=== Compiling harness sources ==="
clang -arch arm64 \
    -isysroot "$IOS_SDK" \
    -miphoneos-version-min=26.0 \
    -fobjc-arc \
    -fmodules \
    -I"$FRAMEWORK_PATH/Headers" \
    -F"$DERIVED_DATA/Build/Products/Debug-iphoneos" \
    -framework AppScript \
    -framework UIKit \
    -framework Foundation \
    "$HARNESS_DIR/main.m" \
    "$HARNESS_DIR/ASiOSAppDelegate.m" \
    -o "$APP_DIR/AppScriptHarnessiOS" \
    2>&1

echo "=== Copying framework ==="
mkdir -p "$APP_DIR/Frameworks"
cp -rf "$FRAMEWORK_PATH" "$APP_DIR/Frameworks/"

echo "=== Copying scripts ==="
cp -rf "$HARNESS_DIR/Scripts" "$APP_DIR/"

echo "=== Generating BridgeSupport metadata ==="
mkdir -p /tmp/bs_gen_ios
gen_bridge_metadata -f Foundation --arm64e \
    -c "-isysroot $IOS_SDK" \
    -o /tmp/bs_gen_ios/Foundation.bridgesupport \
    "$IOS_SDK/System/Library/Frameworks/Foundation.framework/Headers/Foundation.h" \
    2>/dev/null

# Tree-shake and copy to app bundle
python3 "$APPSCRIPT_DIR/tree_shake_bridgesupport.py" \
    --output-dir "$APP_DIR" \
    --search-path /tmp/bs_gen_ios \
    --search-path /System/Library/Frameworks \
    --scripts "$HARNESS_DIR/Scripts/"*.appscript \
    2>&1

echo "=== Creating Info.plist ==="
cat > "$APP_DIR/Info.plist" << 'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>AppScriptHarnessiOS</string>
    <key>CFBundleIdentifier</key>
    <string>com.chironcodex.AppScriptHarnessiOS</string>
    <key>CFBundleName</key>
    <string>AppScriptHarnessiOS</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSRequiresIPhoneOS</key>
    <true/>
    <key>UILaunchScreen</key>
    <dict/>
    <key>UISupportedInterfaceOrientations</key>
    <array>
        <string>UIInterfaceOrientationPortrait</string>
        <string>UIInterfaceOrientationLandscapeLeft</string>
        <string>UIInterfaceOrientationLandscapeRight</string>
    </array>
</dict>
</plist>
PLIST

echo "=== Build complete: $APP_DIR ==="
ls -la "$APP_DIR"
