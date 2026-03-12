# OpenClaw Watchdog

Keeps your OpenClaw gateway alive. Monitors health every 5 minutes, auto-recovers from common failures, and sends Telegram alerts when things go wrong (or come back up).

## What It Does

Every 5 minutes the watchdog checks:

| Check | What it verifies |
|---|---|
| **Gateway process** | `openclaw-gateway` process is running |
| **HTTP health** | `/health` endpoint returns 200 |
| **CLI auth** | `openclaw cron list` succeeds (token is valid) |
| **Config validity** | `openclaw.json` is valid JSON |
| **Sentinel freshness** | Heartbeat sentinel updated within last 10 min |

If anything fails, it runs a **progressive recovery ladder**:

1. **Level 1** — Send `SIGUSR1` to gateway (soft reload)
2. **Level 2** — `launchctl kickstart` (full restart)
3. **Level 3** — Re-sync CLI auth token + restart
4. **Level 4** — Restore last-known-good config + restart
5. **Level 5** — Send Telegram alert: manual intervention needed

Crash loop protection kicks in if 3+ restarts happen within 15 minutes — it pauses recovery for 30 minutes and alerts you.

## Requirements

- macOS (uses `launchctl` for process management)
- [OpenClaw](https://openclaw.ai) installed and configured
- A Telegram bot + your chat ID (for alerts)
- Node.js (included with OpenClaw)
- `curl`, `python3`, `shasum` (all standard on macOS)

## Quick Install

```bash
git clone https://github.com/CinovaTech-Inc/openclaw-watchdog.git
cd openclaw-watchdog
bash install.sh
```

The installer will ask for your Telegram bot token and chat ID, then register a LaunchAgent that runs every 5 minutes automatically.

### Getting Your Telegram Credentials

1. **Bot token**: Message [@BotFather](https://t.me/botfather) on Telegram → `/newbot` → copy the token
2. **Chat ID**: Message [@userinfobot](https://t.me/userinfobot) on Telegram → it replies with your chat ID

## Manual Install (if you prefer)

```bash
# 1. Copy scripts
cp watchdog.sh ~/.openclaw/watchdog.sh
cp repair-cli-auth.js ~/.openclaw/workspace/tools/repair-cli-auth.js
chmod +x ~/.openclaw/watchdog.sh

# 2. Set env vars and run manually to test
OPENCLAW_WATCHDOG_BOT_TOKEN="your-token" \
OPENCLAW_WATCHDOG_CHAT_ID="your-chat-id" \
bash ~/.openclaw/watchdog.sh

# 3. Install LaunchAgent manually (edit the plist template in install.sh)
```

## Environment Variables

| Variable | Description | Default |
|---|---|---|
| `OPENCLAW_WATCHDOG_BOT_TOKEN` | Telegram bot token | (required for alerts) |
| `OPENCLAW_WATCHDOG_CHAT_ID` | Telegram chat ID | (required for alerts) |
| `OPENCLAW_WATCHDOG_PORT` | Gateway HTTP port | `18789` |
| `OPENCLAW_WATCHDOG_BIN` | Path to `openclaw` binary | auto-detected |

> Alerts are optional — the watchdog still auto-recovers without Telegram configured. You just won't get notified.

## Useful Commands

```bash
# View live watchdog logs
tail -f ~/.openclaw/watchdog.log

# Run manually right now
bash ~/.openclaw/watchdog.sh

# Check watchdog state (restart count, last healthy, etc.)
cat ~/.openclaw/watchdog-state.json

# Stop the watchdog
launchctl unload ~/Library/LaunchAgents/com.openclaw.watchdog.plist

# Restart the watchdog
launchctl unload ~/Library/LaunchAgents/com.openclaw.watchdog.plist
launchctl load ~/Library/LaunchAgents/com.openclaw.watchdog.plist
```

## Files

| File | Purpose |
|---|---|
| `watchdog.sh` | Main watchdog script |
| `repair-cli-auth.js` | Repairs CLI device token after gateway restart |
| `install.sh` | Interactive installer (sets up LaunchAgent) |

## How the CLI Auth Repair Works

After a gateway restart, the OpenClaw CLI device token can go stale — `openclaw cron list` starts failing even though the gateway is up. `repair-cli-auth.js` fixes this by:

1. Connecting to the gateway WebSocket using the gateway shared token (which never expires)
2. Rotating the CLI device token
3. Saving the new token to `~/.openclaw/identity/device-auth.json`
4. Auto-approving any pending pairing requests

This happens automatically at Level 3 recovery. You can also run it manually:

```bash
node ~/.openclaw/workspace/tools/repair-cli-auth.js
```

## Telling Your OpenClaw Agent About It

Add this to your agent's heartbeat check (in `HEARTBEAT.md`):

```bash
# CLI auth self-heal (run on every heartbeat)
openclaw cron list >/dev/null 2>&1 || node ~/.openclaw/workspace/tools/repair-cli-auth.js
```

The watchdog handles OS-level recovery. The in-agent check above handles token repairs during active sessions.

## Troubleshooting

**"Cannot find package 'ws'"** — OpenClaw's `ws` module path wasn't found. Check that OpenClaw is installed at `/opt/homebrew/lib/node_modules/openclaw` or set `OPENCLAW_WATCHDOG_BIN`.

**Watchdog runs but never alerts** — Check that `OPENCLAW_WATCHDOG_BOT_TOKEN` and `OPENCLAW_WATCHDOG_CHAT_ID` are set in the LaunchAgent plist (or as env vars).

**Watchdog keeps restarting gateway** — Check `~/.openclaw/watchdog.log` for the specific failing check. Most common cause: CLI auth token is stale after a config change.

**Crash loop declared** — If you see this in logs, the gateway has a deeper problem. Check `openclaw gateway status` and `openclaw doctor`.
