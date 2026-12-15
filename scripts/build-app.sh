#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

INSTALL_APP=false
DISABLE_SANDBOX=false

for arg in "$@"; do
    case "$arg" in
        --install)
            INSTALL_APP=true
            ;;
        --disable-sandbox)
            DISABLE_SANDBOX=true
            ;;
        *)
            echo "Unknown option: $arg" >&2
            echo "Usage: $0 [--install] [--disable-sandbox]" >&2
            exit 1
            ;;
    esac
done

cd "$REPO_ROOT"

if [[ "$DISABLE_SANDBOX" == false ]]; then
    if ! /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true >/dev/null 2>&1; then
        DISABLE_SANDBOX=true
    fi
fi

BUILD_ARGS=(-c release)
if [[ "$DISABLE_SANDBOX" == true ]]; then
    BUILD_ARGS+=(--disable-sandbox)
    if [[ -z "${TMPDIR:-}" ]] || ! { probe="$(mktemp "${TMPDIR%/}/quotabar-probe.XXXXXX" 2>/dev/null)" && rm -f "$probe"; }; then
        export TMPDIR="/tmp"
    fi
    export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-/tmp/clang-cache}"
    export SWIFT_MODULECACHE_PATH="${SWIFT_MODULECACHE_PATH:-/tmp/swift-cache}"
    export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-/tmp/swiftpm-module-cache}"
fi

swift build "${BUILD_ARGS[@]}"
BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"
EXECUTABLE_PATH="$BIN_DIR/QuotaBar"

if [[ ! -x "$EXECUTABLE_PATH" ]]; then
    echo "Error: Built executable not found at $EXECUTABLE_PATH" >&2
    exit 1
fi

APP_DIR="$REPO_ROOT/build/QuotaBar.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR"

cp "$EXECUTABLE_PATH" "$MACOS_DIR/QuotaBar"
chmod +x "$MACOS_DIR/QuotaBar"

cat > "$CONTENTS_DIR/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>QuotaBar</string>
    <key>CFBundleDisplayName</key>
    <string>QuotaBar</string>
    <key>CFBundleIdentifier</key>
    <string>com.hunghanguyen.quotabar</string>
    <key>CFBundleExecutable</key>
    <string>QuotaBar</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0.0</string>
    <key>CFBundleVersion</key>
    <string>1</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
</dict>
</plist>
EOF

codesign --force --deep --sign - "$APP_DIR"
echo "Built $APP_DIR"

if [[ "$INSTALL_APP" == true ]]; then
    DEST="/Applications/QuotaBar.app"
    rm -rf "$DEST"
    cp -R "$APP_DIR" "$DEST"
    echo "Installed $DEST"
fi
