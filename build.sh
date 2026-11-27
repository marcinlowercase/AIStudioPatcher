#!/bin/bash
set -euo pipefail

APP_NAME="AI Studio Patcher"
EXEC_NAME="AIStudioPatcher"
BUNDLE_DIR="/Applications/${APP_NAME}.app"
CONTENTS_DIR="${BUNDLE_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

mkdir -p "${MACOS_DIR}"

swiftc \
  -parse-as-library \
  -target arm64-apple-macosx14.0 \
  -O \
  AIStudioPatcherApp.swift \
  -o "${MACOS_DIR}/${EXEC_NAME}"

cat > "${CONTENTS_DIR}/Info.plist" << 'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>AIStudioPatcher</string>
    <key>CFBundleIdentifier</key>
    <string>com.local.aistudiopatcher</string>
    <key>CFBundleName</key>
    <string>AI Studio Patcher</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundleVersion</key>
    <string>1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "${BUNDLE_DIR}"

echo "Built and installed: ${BUNDLE_DIR}"
