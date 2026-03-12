#!/bin/bash
# OpenClaw Watchdog — One-Line Installer
# Usage: bash install.sh
#
# This installs the watchdog as a macOS LaunchAgent that runs every 5 minutes.
# It also installs repair-cli-auth.js to ~/.openclaw/workspace/tools/

set -euo pipefail

OPENCLAW_DIR="$HOME/.openclaw"
WORKSPACE="$OPENCLAW_DIR/workspace"
TOOLS_DIR="$WORKSPACE/tools"
PLIST_DIR="$HOME/Library/LaunchAgents"
PLIST_FILE="$PLIST_DIR/com.openclaw.watchdog.plist"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WATCHDOG_DEST="$OPENCLAW_DIR/watchdog.sh"
REPAIR_DEST="$TOOLS_DIR/repair-cli-auth.js"

echo "=== OpenClaw Watchdog Installer ==="
echo ""

# --- Collect Telegram config ---
echo "Enter your Telegram bot token (from @BotFather):"
read -r BOT_TOKEN

echo "Enter your Telegram chat ID (your personal chat ID with the bot):"
read -r CHAT_ID

echo ""

# --- Copy files ---
mkdir -p "$TOOLS_DIR" "$PLIST_DIR"

cp "$SCRIPT_DIR/watchdog.sh" "$WATCHDOG_DEST"
chmod +x "$WATCHDOG_DEST"

cp "$SCRIPT_DIR/repair-cli-auth.js" "$REPAIR_DEST"
chmod +x "$REPAIR_DEST"

echo "✅ watchdog.sh → $WATCHDOG_DEST"
echo "✅ repair-cli-auth.js → $REPAIR_DEST"

# --- Write LaunchAgent plist ---
cat > "$PLIST_FILE" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key>
    <string>com.openclaw.watchdog</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/bash</string>
        <string>${WATCHDOG_DEST}</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>OPENCLAW_WATCHDOG_BOT_TOKEN</key>
        <string>${BOT_TOKEN}</string>
        <key>OPENCLAW_WATCHDOG_CHAT_ID</key>
        <string>${CHAT_ID}</string>
    </dict>
    <key>StartInterval</key>
    <integer>300</integer>
    <key>RunAtLoad</key>
    <true/>
    <key>StandardOutPath</key>
    <string>${OPENCLAW_DIR}/watchdog-launchd.log</string>
    <key>StandardErrorPath</key>
    <string>${OPENCLAW_DIR}/watchdog-launchd.log</string>
</dict>
</plist>
PLIST

echo "✅ LaunchAgent plist → $PLIST_FILE"

# --- Load the LaunchAgent ---
launchctl unload "$PLIST_FILE" 2>/dev/null || true
launchctl load "$PLIST_FILE"

echo ""
echo "✅ Watchdog installed and running!"
echo ""
echo "Useful commands:"
echo "  View logs:    tail -f $OPENCLAW_DIR/watchdog.log"
echo "  Test now:     bash $WATCHDOG_DEST"
echo "  Stop:         launchctl unload $PLIST_FILE"
echo "  Restart:      launchctl unload $PLIST_FILE && launchctl load $PLIST_FILE"
