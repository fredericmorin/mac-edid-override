#!/bin/bash
set -e

INSTALL_DIR="$HOME/.config/edid-override"
EDID_DIR="$INSTALL_DIR/edids"
LAUNCH_AGENT="$HOME/Library/LaunchAgents/com.edid-override.plist"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

echo "=== mac-edid-override installer ==="
echo ""

# Check for Xcode Command Line Tools
if ! xcode-select -p &>/dev/null; then
    echo "ERROR: Xcode Command Line Tools required."
    echo "Install with: xcode-select --install"
    exit 1
fi

# Compile
echo "Compiling..."
clang -fmodules -framework Foundation -framework CoreGraphics -framework IOKit -framework AppKit \
    -o "$SCRIPT_DIR/edid_override" "$SCRIPT_DIR/edid_override.m"
clang -fmodules -framework Foundation -framework CoreGraphics -framework IOKit \
    -o "$SCRIPT_DIR/edid_check" "$SCRIPT_DIR/edid_check.m"
echo "  OK"

fail() {
    echo "ERROR: $1"
    echo ""
    echo "Usage: ./install.sh MONITOR_ID EDID_FILE [MONITOR_ID EDID_FILE ...]"
    echo "Example: ./install.sh 10AC0843 edids/dell-u4025qw.bin"
    echo "With no arguments, reinstalls and keeps the EDIDs already installed."
    echo ""
    echo "Connected monitors:"
    "$SCRIPT_DIR/edid_override" --status || true
    exit 1
}

# Check every MONITOR_ID EDID_FILE pair before installing anything
if [ $(($# % 2)) -ne 0 ]; then
    fail "Each EDID file needs a monitor ID."
fi
if [ $# -eq 0 ] && ! ls "$EDID_DIR"/*.bin &>/dev/null; then
    fail "No EDID installed yet. Pass a monitor ID and an EDID file."
fi

MONITOR_IDS=()
EDID_FILES=()
while [ $# -gt 0 ]; do
    MONITOR_ID="$(echo "$1" | tr 'a-f' 'A-F')"
    EDID_FILE="$2"
    shift 2

    if [[ ! "$MONITOR_ID" =~ ^[0-9A-F]{8}$ ]]; then
        fail "Invalid monitor ID: $MONITOR_ID (expected 8 hex digits, like 10AC0843)"
    fi
    if [ ! -f "$EDID_FILE" ]; then
        fail "EDID file not found: $EDID_FILE"
    fi
    FILE_ID="$("$SCRIPT_DIR/edid_override" --id "$EDID_FILE" 2>/dev/null)" || fail "Not a valid EDID file: $EDID_FILE"
    if [ "$FILE_ID" != "$MONITOR_ID" ]; then
        fail "$EDID_FILE is for monitor $FILE_ID, not $MONITOR_ID"
    fi

    MONITOR_IDS+=("$MONITOR_ID")
    EDID_FILES+=("$EDID_FILE")
done

echo "Install dir: $INSTALL_DIR"
echo ""

# Install files
echo "Installing..."
mkdir -p "$EDID_DIR"
# Stop the daemon and delete the old binaries: macOS kills a signed binary that was overwritten in place
if [ -f "$LAUNCH_AGENT" ]; then
    launchctl unload "$LAUNCH_AGENT" 2>/dev/null || true
fi
rm -f "$INSTALL_DIR/edid_override" "$INSTALL_DIR/edid_check"
cp "$SCRIPT_DIR/edid_override" "$INSTALL_DIR/edid_override"
cp "$SCRIPT_DIR/edid_check" "$INSTALL_DIR/edid_check"
for i in "${!MONITOR_IDS[@]}"; do
    cp "${EDID_FILES[$i]}" "$EDID_DIR/${MONITOR_IDS[$i]}.bin"
done
chmod +x "$INSTALL_DIR/edid_override" "$INSTALL_DIR/edid_check"
echo "  Binaries installed to $INSTALL_DIR"
echo "  Installed EDIDs:"
ls -1 "$EDID_DIR"

# Enable daemon and inject EDID
echo "Enabling EDID override..."
"$INSTALL_DIR/edid_override" --enable

echo ""
echo "Checking display status..."
"$INSTALL_DIR/edid_check"

echo ""
echo "=== Installation complete ==="
echo ""
echo "Installed EDIDs are applied to matching monitors now, on login and on reconnect."
echo "You should see high refresh rate options in System Settings > Displays."
echo ""
echo "Useful commands:"
echo "  $INSTALL_DIR/edid_check              # Check current status"
echo "  $INSTALL_DIR/edid_override --reset   # Stop daemon and remove override"
echo "  $INSTALL_DIR/edid_override           # Re-enable daemon and inject"
echo "  $INSTALL_DIR/edid_override --enable  # Explicit alias for the same action"
echo "  ./uninstall.sh                       # Full uninstall"
