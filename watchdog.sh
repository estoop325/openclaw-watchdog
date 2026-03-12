#!/bin/bash
# OpenClaw Gateway Watchdog v4
# - Multi-signal liveness: HTTP, CLI auth, config JSON validity, sentinel freshness
# - Progressive recovery ladder: SIGUSR1 -> kickstart -> auth repair+restart -> config restore+restart -> alert
# - Boot notification if host recently rebooted
# - Preserves log rotation, state tracking, crash-loop backoff, and recovery notifications

set -euo pipefail

# ============================================================
# USER CONFIGURATION — edit these before running
# ============================================================

# Your Telegram bot token (get from @BotFather)
TELEGRAM_BOT_TOKEN="${OPENCLAW_WATCHDOG_BOT_TOKEN:-}"

# Your Telegram chat ID (your personal chat ID with the bot)
TELEGRAM_CHAT_ID="${OPENCLAW_WATCHDOG_CHAT_ID:-}"

# OpenClaw gateway port (default 18789)
GATEWAY_PORT="${OPENCLAW_WATCHDOG_PORT:-18789}"

# Path to openclaw binary (auto-detected if empty)
OPENCLAW_BIN="${OPENCLAW_WATCHDOG_BIN:-$(which openclaw 2>/dev/null || echo /opt/homebrew/bin/openclaw)}"

# ============================================================
# Auto-detected paths (no need to change)
# ============================================================
OPENCLAW_DIR="$HOME/.openclaw"
CONFIG="$OPENCLAW_DIR/openclaw.json"
BACKUPS_DIR="$OPENCLAW_DIR/backups"
LOGFILE="$OPENCLAW_DIR/watchdog.log"
STATE_FILE="$OPENCLAW_DIR/watchdog-state.json"
LAST_GOOD_PRIMARY="$OPENCLAW_DIR/openclaw.json.lastgood"
LAST_GOOD_FALLBACK="$BACKUPS_DIR/openclaw.json.lastgood"
SENTINEL_FILE="$OPENCLAW_DIR/watchdog-sentinel.txt"
SENTINEL_MAX_AGE=600
HEALTH_URL="http://localhost:${GATEWAY_PORT}/health"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AUTH_REPAIR_SCRIPT="$SCRIPT_DIR/repair-cli-auth.js"
GATEWAY_SERVICE="gui/$(id -u)/ai.openclaw.gateway"
CONFIG_RESTORE_WAIT=30
MAX_LOG_BYTES=1048576
CRASH_LOOP_WINDOW=900
CRASH_LOOP_THRESHOLD=3
CRASH_LOOP_BACKOFF=1800
NOTIFY_COOLDOWN=1800
BOOT_NOTIFY_WINDOW=300
COOLDOWN_SECONDS=120

# --- Logging ---
log() {
  local level="$1"; shift
  echo "$(date '+%Y-%m-%d %H:%M:%S') [$level] $*" >> "$LOGFILE"
}

log_separator() {
  echo "---" >> "$LOGFILE"
}

rotate_log() {
  if [ -f "$LOGFILE" ] && [ "$(stat -f%z "$LOGFILE" 2>/dev/null || echo 0)" -gt "$MAX_LOG_BYTES" ]; then
    mv "$LOGFILE" "$LOGFILE.old"
    echo "$(date '+%Y-%m-%d %H:%M:%S') [INFO] Log rotated (exceeded ${MAX_LOG_BYTES} bytes)" >> "$LOGFILE"
  fi
}

# --- State ---
default_state() {
  echo '{"restart_times":[],"last_healthy":0,"last_config_hash":"","consecutive_failures":0,"last_notification_at":0,"crash_loop_declared_at":0,"outage_started_at":0,"last_boot_notified":0,"last_failure_summary":""}'
}

read_state() {
  if [ -f "$STATE_FILE" ]; then
    cat "$STATE_FILE"
  else
    default_state
  fi
}

write_state() {
  echo "$1" > "$STATE_FILE"
}

get_state_field() {
  echo "$1" | python3 -c "import sys,json; d=json.load(sys.stdin); v=d.get('$2',''); print(v if not isinstance(v,list) else ' '.join(str(x) for x in v))" 2>/dev/null || echo ""
}

update_state() {
  echo "$1" | python3 -c "
import sys, json
state = json.load(sys.stdin)
key = '$2'
val = '$3'
if key == 'restart_times':
    state[key] = json.loads(val)
elif key in ('last_healthy','consecutive_failures','last_notification_at','crash_loop_declared_at','outage_started_at','last_boot_notified'):
    state[key] = int(float(val)) if str(val).strip() else 0
else:
    state[key] = val
json.dump(state, sys.stdout)
" 2>/dev/null || echo "$1"
}

record_restart() {
  local state="$1"
  local new_times
  new_times=$(echo "$state" | python3 -c '
import sys, json, time
state = json.load(sys.stdin)
now = int(time.time())
times = [t for t in state.get("restart_times", []) if now - int(t) < 3600]
times.append(now)
print(json.dumps(times))
' 2>/dev/null || echo "[$(date +%s)]")
  state=$(update_state "$state" "restart_times" "$new_times")
  local failures
  failures=$(get_state_field "$state" "consecutive_failures")
  failures=$(( ${failures:-0} + 1 ))
  state=$(update_state "$state" "consecutive_failures" "$failures")
  write_state "$state"
}

# --- Telegram ---
send_telegram() {
  local message="$1"
  local force="${2:-0}"

  if [ -z "$TELEGRAM_BOT_TOKEN" ] || [ -z "$TELEGRAM_CHAT_ID" ]; then
    log "WARN" "Telegram not configured — skipping notification"
    return 0
  fi

  local state now last_notified
  state=$(read_state)
  now=$(date +%s)
  last_notified=$(get_state_field "$state" "last_notification_at")
  last_notified="${last_notified:-0}"

  if [ "$force" != "1" ] && [ "$((now - last_notified))" -lt "$NOTIFY_COOLDOWN" ]; then
    log "INFO" "Telegram throttled"
    return 0
  fi

  curl -s -X POST "https://api.telegram.org/bot${TELEGRAM_BOT_TOKEN}/sendMessage" \
    -d chat_id="$TELEGRAM_CHAT_ID" \
    --data-urlencode text="$message" \
    > /dev/null 2>&1 || true

  state=$(update_state "$state" "last_notification_at" "$now")
  write_state "$state"
}

format_duration() {
  local seconds="$1"
  if [ "$seconds" -lt 60 ]; then
    echo "${seconds}s"
  elif [ "$seconds" -lt 3600 ]; then
    echo "$((seconds / 60))m"
  else
    echo "$((seconds / 3600))h $((seconds % 3600 / 60))m"
  fi
}

config_hash() {
  if [ -f "$CONFIG" ]; then
    shasum -a 256 "$CONFIG" | awk '{print $1}'
  else
    echo "MISSING"
  fi
}

get_last_good_path() {
  if [ -f "$LAST_GOOD_PRIMARY" ]; then
    echo "$LAST_GOOD_PRIMARY"
  elif [ -f "$LAST_GOOD_FALLBACK" ]; then
    echo "$LAST_GOOD_FALLBACK"
  else
    echo ""
  fi
}

save_last_good() {
  if [ ! -f "$CONFIG" ]; then
    log "WARN" "Skipping last-known-good save — config missing"
    return
  fi
  if ! python3 - <<'PY' "$CONFIG" >/dev/null 2>&1
import json, sys
json.load(open(sys.argv[1]))
PY
  then
    log "WARN" "Skipping last-known-good save — config invalid JSON"
    return
  fi

  local current_hash existing good_hash
  current_hash=$(config_hash)
  existing=$(get_last_good_path)
  if [ -n "$existing" ]; then
    good_hash=$(shasum -a 256 "$existing" | awk '{print $1}')
    if [ "$current_hash" = "$good_hash" ]; then
      return
    fi
  fi

  cp "$CONFIG" "$LAST_GOOD_PRIMARY"
  mkdir -p "$BACKUPS_DIR"
  cp "$CONFIG" "$LAST_GOOD_FALLBACK"
  log "INFO" "Saved current config as last-known-good (hash: ${current_hash:0:12})"
}

check_http_health() {
  local http_code
  http_code=$(curl -s -o /dev/null -w "%{http_code}" --max-time 10 "$HEALTH_URL" 2>/dev/null) || http_code="000"
  [ "$http_code" = "200" ]
}

check_cli_auth() {
  "$OPENCLAW_BIN" cron list >/dev/null 2>&1
}

check_config_valid() {
  [ -f "$CONFIG" ] || return 1
  python3 - <<'PY' "$CONFIG" >/dev/null 2>&1
import json, sys
json.load(open(sys.argv[1]))
PY
}

check_sentinel_fresh() {
  [ -f "$SENTINEL_FILE" ] || return 1
  local now mtime age
  now=$(date +%s)
  mtime=$(stat -f %m "$SENTINEL_FILE" 2>/dev/null || echo 0)
  age=$((now - mtime))
  [ "$age" -le "$SENTINEL_MAX_AGE" ]
}

get_gateway_pid() {
  pgrep -f "openclaw-gateway" | head -n 1 || true
}

is_process_running() {
  local pid
  pid=$(get_gateway_pid)
  [ -n "$pid" ]
}

collect_failures() {
  local failures=()
  if ! is_process_running; then
    failures+=("gateway process missing")
  fi
  if ! check_http_health; then
    failures+=("health endpoint not 200")
  fi
  if ! check_cli_auth; then
    failures+=("CLI auth check failed (openclaw cron list)")
  fi
  if ! check_config_valid; then
    failures+=("openclaw.json missing or invalid JSON")
  fi
  if ! check_sentinel_fresh; then
    failures+=("watchdog sentinel missing/stale (>10m)")
  fi

  if [ "${#failures[@]}" -eq 0 ]; then
    return 0
  fi

  local IFS='; '
  printf '%s' "${failures[*]}"
  return 1
}

check_crash_loop() {
  local state="$1"
  local now count times t
  now=$(date +%s)
  times=$(get_state_field "$state" "restart_times")
  count=0
  for t in $times; do
    if [ "$((now - t))" -lt "$CRASH_LOOP_WINDOW" ]; then
      count=$((count + 1))
    fi
  done
  [ "$count" -ge "$CRASH_LOOP_THRESHOLD" ]
}

mark_recovered() {
  local state="$1"
  local failure_summary="$2"
  local fix_summary="$3"
  local now outage_started downtime duration
  now=$(date +%s)
  outage_started=$(get_state_field "$state" "outage_started_at")
  outage_started="${outage_started:-0}"

  if [ "$outage_started" -gt 0 ]; then
    downtime=$((now - outage_started))
    duration=$(format_duration "$downtime")
    send_telegram "✅ OpenClaw watchdog recovered.\n\nFailed checks: ${failure_summary}\nFixed by: ${fix_summary}\nDowntime: ${duration}" "1"
  else
    send_telegram "✅ OpenClaw watchdog recovered.\n\nFailed checks: ${failure_summary}\nFixed by: ${fix_summary}" "1"
  fi

  state=$(update_state "$state" "consecutive_failures" "0")
  state=$(update_state "$state" "last_healthy" "$now")
  state=$(update_state "$state" "crash_loop_declared_at" "0")
  state=$(update_state "$state" "outage_started_at" "0")
  state=$(update_state "$state" "last_failure_summary" "")
  write_state "$state"
  save_last_good
}

maybe_notify_boot() {
  local state boot_epoch uptime_secs last_boot_notified
  state=$(read_state)
  boot_epoch=$(python3 - <<'PY'
import subprocess, re, time
out = subprocess.check_output(["sysctl", "-n", "kern.boottime"], text=True)
m = re.search(r"sec = (\d+)", out)
print(m.group(1) if m else 0)
PY
)
  [ -n "$boot_epoch" ] || return 0
  uptime_secs=$(( $(date +%s) - boot_epoch ))
  last_boot_notified=$(get_state_field "$state" "last_boot_notified")
  last_boot_notified="${last_boot_notified:-0}"

  if [ "$uptime_secs" -lt "$BOOT_NOTIFY_WINDOW" ] && [ "$last_boot_notified" -ne "$boot_epoch" ]; then
    send_telegram "✅ OpenClaw is back online after reboot." "1"
    state=$(update_state "$state" "last_boot_notified" "$boot_epoch")
    write_state "$state"
    log "INFO" "Sent reboot notification (uptime ${uptime_secs}s)"
  fi
}

record_outage_start_if_needed() {
  local state="$1"
  local outage_started
  outage_started=$(get_state_field "$state" "outage_started_at")
  if [ "${outage_started:-0}" -eq 0 ]; then
    state=$(update_state "$state" "outage_started_at" "$(date +%s)")
    write_state "$state"
  fi
}

recover_level_1() {
  local pid
  pid=$(get_gateway_pid)
  if [ -z "$pid" ]; then
    log "WARN" "Level 1 skipped: no gateway PID for SIGUSR1"
    return 1
  fi
  kill -USR1 "$pid" 2>/dev/null || return 1
  log "WARN" "Level 1: sent SIGUSR1 to gateway PID $pid"
}

recover_level_2() {
  launchctl kickstart -k "$GATEWAY_SERVICE" >> "$LOGFILE" 2>&1
  log "WARN" "Level 2: launchctl kickstart -k $GATEWAY_SERVICE"
}

recover_level_3() {
  node "$AUTH_REPAIR_SCRIPT" >> "$LOGFILE" 2>&1
  log "WARN" "Level 3: ran auth repair script"
  launchctl kickstart -k "$GATEWAY_SERVICE" >> "$LOGFILE" 2>&1
  log "WARN" "Level 3: restarted gateway after auth repair"
}

recover_level_4() {
  local src
  src=$(get_last_good_path)
  if [ -z "$src" ]; then
    log "ERROR" "Level 4 failed: no openclaw.json.lastgood found"
    return 1
  fi
  cp "$src" "$CONFIG"
  log "WARN" "Level 4: restored config from $src"
  launchctl kickstart -k "$GATEWAY_SERVICE" >> "$LOGFILE" 2>&1
  log "WARN" "Level 4: restarted gateway after config restore"
}

progressive_recovery() {
  local failure_summary="$1"
  local state recovery_ok=1
  state=$(read_state)
  record_outage_start_if_needed "$state"
  state=$(read_state)
  state=$(update_state "$state" "last_failure_summary" "$failure_summary")
  write_state "$state"

  log "ERROR" "Health check failed: $failure_summary"

  if recover_level_1; then
    sleep "$CONFIG_RESTORE_WAIT"
    if collect_failures >/tmp/watchdog_failures.$$ 2>/dev/null; then
      mark_recovered "$(read_state)" "$failure_summary" "Level 1 soft recovery (SIGUSR1)"
      rm -f /tmp/watchdog_failures.$$
      return 0
    fi
    failure_summary=$(cat /tmp/watchdog_failures.$$ 2>/dev/null || echo "$failure_summary")
  fi

  recover_level_2 || true
  sleep "$CONFIG_RESTORE_WAIT"
  if collect_failures >/tmp/watchdog_failures.$$ 2>/dev/null; then
    record_restart "$(read_state)"
    mark_recovered "$(read_state)" "$failure_summary" "Level 2 gateway restart"
    rm -f /tmp/watchdog_failures.$$
    return 0
  fi
  failure_summary=$(cat /tmp/watchdog_failures.$$ 2>/dev/null || echo "$failure_summary")
  record_restart "$(read_state)"

  if recover_level_3; then
    sleep "$CONFIG_RESTORE_WAIT"
    if collect_failures >/tmp/watchdog_failures.$$ 2>/dev/null; then
      record_restart "$(read_state)"
      mark_recovered "$(read_state)" "$failure_summary" "Level 3 CLI auth repair + restart"
      rm -f /tmp/watchdog_failures.$$
      return 0
    fi
    failure_summary=$(cat /tmp/watchdog_failures.$$ 2>/dev/null || echo "$failure_summary")
    record_restart "$(read_state)"
  fi

  if recover_level_4; then
    sleep "$CONFIG_RESTORE_WAIT"
    if collect_failures >/tmp/watchdog_failures.$$ 2>/dev/null; then
      record_restart "$(read_state)"
      mark_recovered "$(read_state)" "$failure_summary" "Level 4 config restore + restart"
      rm -f /tmp/watchdog_failures.$$
      return 0
    fi
    failure_summary=$(cat /tmp/watchdog_failures.$$ 2>/dev/null || echo "$failure_summary")
    record_restart "$(read_state)"
  fi

  rm -f /tmp/watchdog_failures.$$
  send_telegram "🚨 OpenClaw watchdog recovery failed. Manual intervention needed.\n\nFailed checks: ${failure_summary}\nTried: SIGUSR1, kickstart restart, CLI auth repair + restart, config restore + restart." "1"
  log "ERROR" "Level 5 alert sent after failed recovery ladder"
  return 1
}

# ============================================================
# MAIN
# ============================================================
rotate_log
log_separator
maybe_notify_boot

NOW=$(date +%s)
STATE=$(read_state)

# Cooldown after recent restart attempts
LAST_RESTART_TIMES=$(get_state_field "$STATE" "restart_times")
if [ -n "$LAST_RESTART_TIMES" ]; then
  LATEST=0
  for t in $LAST_RESTART_TIMES; do
    [ "$t" -gt "$LATEST" ] && LATEST=$t
  done
  ELAPSED=$((NOW - LATEST))
  if [ "$ELAPSED" -lt "$COOLDOWN_SECONDS" ] && ! collect_failures >/dev/null 2>&1; then
    log "INFO" "Cooldown: last restart ${ELAPSED}s ago (need ${COOLDOWN_SECONDS}s) — healthy, skipping extra work"
    exit 0
  fi
fi

if check_crash_loop "$STATE"; then
  FAILURES=$(get_state_field "$STATE" "consecutive_failures")
  CRASH_DECLARED=$(get_state_field "$STATE" "crash_loop_declared_at")
  CRASH_DECLARED="${CRASH_DECLARED:-0}"

  if [ "$CRASH_DECLARED" -eq 0 ]; then
    STATE=$(update_state "$STATE" "crash_loop_declared_at" "$NOW")
    write_state "$STATE"
    send_telegram "🚨 OpenClaw watchdog detected a crash loop (${FAILURES} restart attempts in 15 minutes). Pausing aggressive recovery for 30 minutes." "1"
    log "ERROR" "Crash loop declared"
    exit 1
  fi

  TIME_IN_CRASH=$((NOW - CRASH_DECLARED))
  if [ "$TIME_IN_CRASH" -lt "$CRASH_LOOP_BACKOFF" ]; then
    WAIT_MIN=$(( (CRASH_LOOP_BACKOFF - TIME_IN_CRASH) / 60 ))
    log "INFO" "Crash loop backoff active — ${WAIT_MIN}m remaining"
    exit 0
  fi

  log "WARN" "Crash loop backoff expired — allowing one fresh recovery pass"
  STATE=$(update_state "$STATE" "crash_loop_declared_at" "0")
  write_state "$STATE"
fi

if FAILURE_SUMMARY=$(collect_failures); then
  CURRENT_HASH=$(config_hash)
  FAILURES=$(get_state_field "$STATE" "consecutive_failures")
  if [ "${FAILURES:-0}" -gt 0 ]; then
    PREV_FAILURE=$(get_state_field "$STATE" "last_failure_summary")
    PREV_FAILURE="${PREV_FAILURE:-previous health check failure}"
    mark_recovered "$STATE" "$PREV_FAILURE" "service healthy again"
    STATE=$(read_state)
  fi

  STATE=$(update_state "$STATE" "last_healthy" "$NOW")
  if [ "$CURRENT_HASH" != "MISSING" ]; then
    STATE=$(update_state "$STATE" "last_config_hash" "$CURRENT_HASH")
  fi
  write_state "$STATE"
  save_last_good
  log "INFO" "OK: Gateway healthy (HTTP 200, CLI auth OK, config valid, sentinel fresh)"
  exit 0
fi

progressive_recovery "$FAILURE_SUMMARY"
exit $?
