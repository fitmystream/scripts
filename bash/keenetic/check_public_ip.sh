#!/usr/bin/env bash

set -euo pipefail

# Optional env file with variables like SLACK_WEBHOOK_URL and PRIMARY_IP.
ENV_FILE="${ENV_FILE:-$(dirname "$0")/.env}"

if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

# Main provider public IP.
PRIMARY_IP="${PRIMARY_IP:-217.21.59.64}"

# URL checked from the cloud server. Any HTTP response means the primary IP is reachable.
TARGET_URL="${TARGET_URL:-http://$PRIMARY_IP}"

# Slack incoming webhook URL.
SLACK_WEBHOOK_URL="${SLACK_WEBHOOK_URL:-}"

# Where the script stores the last known state to avoid alert spam.
STATE_FILE="${STATE_FILE:-/tmp/check_public_ip.state}"

# Anti-flapping settings.
CHECK_RETRIES="${CHECK_RETRIES:-3}"
CHECK_RETRY_DELAY="${CHECK_RETRY_DELAY:-2}"
CONNECT_TIMEOUT="${CONNECT_TIMEOUT:-3}"
REQUEST_TIMEOUT="${REQUEST_TIMEOUT:-8}"
FAIL_THRESHOLD="${FAIL_THRESHOLD:-3}"
RECOVERY_THRESHOLD="${RECOVERY_THRESHOLD:-2}"

# Optional label shown in Slack messages.
HOST_LABEL="${HOST_LABEL:-$(hostname)}"
SERVER_NAME="${SERVER_NAME:-$HOST_LABEL}"

log() {
  printf '%s %s\n' "$(date '+%F %T')" "$*"
}

check_primary_reachable() {
  local http_code attempt

  for ((attempt = 1; attempt <= CHECK_RETRIES; attempt++)); do
    http_code="$(curl -4 -sS \
      --connect-timeout "$CONNECT_TIMEOUT" \
      --max-time "$REQUEST_TIMEOUT" \
      -o /dev/null \
      -w '%{http_code}' \
      "$TARGET_URL" 2>/dev/null || true)"
    if [[ "$http_code" =~ ^[0-9]{3}$ ]] && [[ "$http_code" != "000" ]]; then
      return 0
    fi

    if (( attempt < CHECK_RETRIES )); then
      sleep "$CHECK_RETRY_DELAY"
    fi
  done

  return 1
}

send_slack() {
  local text="$1"
  local payload tmp_body http_code response_body

  if [[ -z "$SLACK_WEBHOOK_URL" ]]; then
    log "SLACK_WEBHOOK_URL is empty, message not sent: $text"
    return 1
  fi

  payload="$(printf '{"text":"%s"}' "$(printf '%s' "$text" | sed 's/\\/\\\\/g; s/"/\\"/g')")"
  tmp_body="$(mktemp)"

  http_code="$(
    curl -sS --max-time 10 \
      -o "$tmp_body" \
      -w '%{http_code}' \
      -X POST \
      -H 'Content-Type: application/json' \
      --data "$payload" \
      "$SLACK_WEBHOOK_URL"
  )"
  response_body="$(tr -d '\r\n' <"$tmp_body")"
  rm -f "$tmp_body"

  if [[ "$http_code" != "200" ]]; then
    log "Slack webhook request failed: http_code=$http_code body=${response_body:-<empty>}"
    return 1
  fi
}

load_state() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE"
  else
    LAST_STATUS=""
    LAST_DETAIL=""
    FAIL_STREAK=0
    SUCCESS_STREAK=0
  fi

  FAIL_STREAK="${FAIL_STREAK:-0}"
  SUCCESS_STREAK="${SUCCESS_STREAK:-0}"
}

save_state() {
  local status="$1"
  local detail="$2"
  local fail_streak="$3"
  local success_streak="$4"

  cat >"$STATE_FILE" <<STATEEOF
LAST_STATUS="$status"
LAST_DETAIL="$detail"
FAIL_STREAK="$fail_streak"
SUCCESS_STREAK="$success_streak"
STATEEOF
}

main() {
  local observed_status detail message server_badge current_status
  local fail_streak success_streak

  load_state

  if check_primary_reachable; then
    observed_status="PRIMARY"
    detail="reachable"
    fail_streak=0
    success_streak=$((SUCCESS_STREAK + 1))
  else
    observed_status="BACKUP"
    detail="http_unreachable"
    fail_streak=$((FAIL_STREAK + 1))
    success_streak=0
  fi

  current_status="${LAST_STATUS:-}"
  if [[ -z "$current_status" ]]; then
    current_status="$observed_status"
  elif [[ "$observed_status" == "BACKUP" ]] && (( fail_streak >= FAIL_THRESHOLD )); then
    current_status="BACKUP"
  elif [[ "$observed_status" == "PRIMARY" ]] && (( success_streak >= RECOVERY_THRESHOLD )); then
    current_status="PRIMARY"
  fi

  server_badge="• *$SERVER_NAME*"

  # First run: initialize state without sending alerts.
  if [[ -z "${LAST_STATUS:-}" ]]; then
    save_state "$current_status" "$detail" "$fail_streak" "$success_streak"
    log "Initial state saved: status=$current_status detail=$detail fail_streak=$fail_streak success_streak=$success_streak"
    exit 0
  fi

  # No state change: update details silently and exit.
  if [[ "$current_status" == "$LAST_STATUS" ]]; then
    save_state "$current_status" "$detail" "$fail_streak" "$success_streak"
    log "No transition: status=$current_status observed=$observed_status detail=$detail fail_streak=$fail_streak success_streak=$success_streak"
    exit 0
  fi

  if [[ "$current_status" == "BACKUP" ]]; then
    message="[$HOST_LABEL] ALERT: primary IP $PRIMARY_IP is unreachable from the cloud check endpoint ($TARGET_URL) $server_badge"
  else
    message="[$HOST_LABEL] OK: primary IP $PRIMARY_IP is reachable again via $TARGET_URL $server_badge"
  fi

  send_slack "$message"
  save_state "$current_status" "$detail" "$fail_streak" "$success_streak"
  log "Notification sent: $message fail_streak=$fail_streak success_streak=$success_streak"
}

main "$@"

