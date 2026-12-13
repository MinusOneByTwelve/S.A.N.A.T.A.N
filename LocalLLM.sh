#!/usr/bin/env bash
# Local Qwen4 + Strata + Open WebUI launcher for PrathamOS
set -Eeuo pipefail

BASE="/opt/LocalLLM"
BASEMOUNTPOINT="/media/prathamos/Work"
STRATA_DATA="$BASE/strata-data"
LOG_DIR="$BASE/logs"
UI_DATA="$BASE/open-webui-data"
STATE_DIR="$BASE/run"
STRATA_PID="$STATE_DIR/strata.pid"
STRATA_LOG_FILE="$STATE_DIR/strata-log.path"
UI_BOOTSTRAP_MARKER="$STATE_DIR/open-webui-admin-created"
API_KEY_FILE="$BASE/strata-api-key"
UI_CONTAINER="open-webui"
UI_IMAGE="ghcr.io/open-webui/open-webui:v0.14.0"
UI_LOCAL_IMAGE="$BASE/Images/open_webui_v0.14.0.tar.xz"
STRATA_PORT=1956
UI_PORT=23612
MODEL_ID="qwen4-35b-a3b-balanced"
API_URL="http://127.0.0.1:${STRATA_PORT}/v1"
UI_URL="http://127.0.0.1:${UI_PORT}"

log() { printf '\n[%s] %s\n' "$(date '+%F %T')" "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"; }

check_storage() {
  mountpoint -q $BASEMOUNTPOINT || die "$BASEMOUNTPOINT is not mounted. Refusing to use another storage location."
  [[ -d "$BASE" ]] || die "$BASE does not exist; refusing to create a different storage layout."
  mkdir -p "$STRATA_DATA" "$LOG_DIR" "$UI_DATA" "$STATE_DIR"
}

check_docker() {
  need_cmd docker
  docker info >/dev/null 2>&1 || die "Docker is unavailable. Start Docker, then retry."
}

prepare_start() {
  check_storage
  for cmd in curl jq openssl setsid ss xz; do need_cmd "$cmd"; done
  command -v strata >/dev/null 2>&1 || die "Strata is not on PATH for this user."
  check_docker
  [[ -s "$API_KEY_FILE" ]] || { umask 077; openssl rand -hex 32 > "$API_KEY_FILE"; }
  chmod 600 "$API_KEY_FILE"
}

api_ready() {
  [[ -s "$API_KEY_FILE" ]] || return 1
  curl -fsS --max-time 4 -H "Authorization: Bearer $(<"$API_KEY_FILE")" "$API_URL/models" >/dev/null 2>&1
}

start_strata() {
  local reasoning="${1:-}" launch_log
  case "$reasoning" in ""|off|low|high|xhigh) ;; *) die "Invalid reasoning '$reasoning'. Use off, low, high, xhigh, or omit for Strata default." ;; esac
  if api_ready; then log "Strata API already responds on port $STRATA_PORT."; return; fi
  if [[ -s "$STRATA_PID" ]] && kill -0 "$(<"$STRATA_PID")" 2>/dev/null; then
    log "Recorded Strata launcher is already running; waiting for API."
  else
    launch_log="$LOG_DIR/strata-$(date '+%Y%m%d-%H%M%S').log"
    printf '%s\n' "$launch_log" > "$STRATA_LOG_FILE"
    chmod 600 "$STRATA_LOG_FILE"
    export STRATA_API_KEY
    STRATA_API_KEY=$(<"$API_KEY_FILE")
    local -a args=(--family qwen4-35b-a3b --model Balanced --ple q8 --data-dir "$STRATA_DATA" --context 64k --parallel 1 --vision on --mtp auto --access local --port "$STRATA_PORT" --api-key-env STRATA_API_KEY --tune skip --no-tui --yes)
    [[ -z "$reasoning" ]] || args+=(--effort "$reasoning")
    log "Launching $MODEL_ID; reasoning ${reasoning:-Strata default}; log: $launch_log"
    setsid strata launch "${args[@]}" >>"$launch_log" 2>&1 &
    echo $! > "$STRATA_PID"
    chmod 600 "$STRATA_PID"
  fi
  log "Waiting up to 10 minutes for Strata API."
  for _ in $(seq 1 300); do
    if api_ready; then log "Strata API is ready."; return; fi
    sleep 2
  done
  die "Strata did not become ready. Inspect $(<"$STRATA_LOG_FILE")."
}

wait_ui_health() {
  for _ in $(seq 1 90); do
    if curl -fsS --max-time 3 "$UI_URL/health" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

create_ui_container() {
  local key="$1" admin_name="${2:-}" admin_email="${3:-}" admin_password="${4:-}"
  local -a env_args=(-e HOST=127.0.0.1 -e PORT="$UI_PORT" -e WEBUI_URL="http://localhost:${UI_PORT}" -e WEBUI_SECRET_KEY="$(<"$STATE_DIR/webui-secret")" -e ENABLE_OPENAI_API=true -e OPENAI_API_BASE_URLS="$API_URL" -e OPENAI_API_KEYS="$key")
  if [[ -n "$admin_email" && -n "$admin_password" ]]; then
    env_args+=(-e WEBUI_ADMIN_NAME="$admin_name" -e WEBUI_ADMIN_EMAIL="$admin_email" -e WEBUI_ADMIN_PASSWORD="$admin_password")
  fi
  docker run -d --name "$UI_CONTAINER" --restart unless-stopped --network host \
    "${env_args[@]}" -v "$UI_DATA:/app/backend/data" "$UI_IMAGE" >/dev/null
}

notify_user() {
  local title="$1" message="$2"
  if command -v notify-send >/dev/null 2>&1 && [[ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]]; then
    notify-send -t 2000 "$title" "$message" >/dev/null 2>&1 || true
  fi
}

ensure_ui_image() {
  if docker image inspect "$UI_IMAGE" >/dev/null 2>&1; then
    log "Open WebUI image is already available locally: $UI_IMAGE"
    return 0
  fi
  [[ -s "$UI_LOCAL_IMAGE" ]] || die "Open WebUI image is missing locally and its offline archive is unavailable: $UI_LOCAL_IMAGE. No online pull will be attempted."
  need_cmd xz
  log "Open WebUI image not found. Validating and loading offline archive: $UI_LOCAL_IMAGE"
  xz -t "$UI_LOCAL_IMAGE" || die "Offline Open WebUI image archive failed xz integrity validation."
  if ! xz -dc -- "$UI_LOCAL_IMAGE" | docker load; then
    die "Could not load Open WebUI from $UI_LOCAL_IMAGE. Archive retained; no online pull attempted."
  fi
  docker image inspect "$UI_IMAGE" >/dev/null 2>&1 || die "Archive loaded, but required image tag $UI_IMAGE is still missing. Check the archive's image tag."
  log "Verified local Open WebUI image: $UI_IMAGE"
}

open_webui_browser() {
  if [[ -x /opt/firefox/firefox ]]; then
    log "Opening Open WebUI in Firefox."
    nohup /opt/firefox/firefox "$UI_URL" >/dev/null 2>&1 &
  else
    log "Firefox not found at /opt/firefox/firefox; open $UI_URL manually."
  fi
}

bootstrap_ui_admin() {
  local name email password confirm payload response
  if [[ -e "$UI_BOOTSTRAP_MARKER" ]]; then return 0; fi
  log "First Open WebUI setup: create the initial administrator account."
  read -r -p "Administrator display name: " name
  [[ -n "$name" ]] || die "Administrator name cannot be empty."
  read -r -p "Administrator email: " email
  [[ "$email" == *@*.* ]] || die "Please enter a valid email address."
  #read -r -s -p "Administrator password (minimum 12 characters): " password; printf '\n'
  #[[ ${#password} -ge 12 ]] || die "Use a password of at least 12 characters."
  read -r -s -p "Administrator password: " password; printf '\n'
  read -r -s -p "Confirm password: " confirm; printf '\n'
  [[ "$password" == "$confirm" ]] || die "Passwords do not match."

  ensure_ui_image
  log "Starting Open WebUI with one-time administrator bootstrap."
  create_ui_container "$(<"$API_KEY_FILE")" "$name" "$email" "$password"
  unset confirm
  if ! wait_ui_health; then docker logs --tail 100 "$UI_CONTAINER" >&2 || true; die "Open WebUI did not become healthy. Admin bootstrap not marked complete."; fi

  # Verify the new account can authenticate before removing bootstrap credentials from the container config.
  payload=$(jq -n --arg email "$email" --arg password "$password" '{email:$email,password:$password}')
  local authenticated=false
  for _ in $(seq 1 30); do
    response=$(curl -fsS --max-time 5 -H 'Content-Type: application/json' -d "$payload" "$UI_URL/api/v1/auths/signin" 2>/dev/null || true)
    if jq -e '(.token // .access_token // "") | length > 0' >/dev/null 2>&1 <<<"$response"; then authenticated=true; break; fi
    sleep 2
  done
  unset payload response password
  [[ "$authenticated" == true ]] || die "Open WebUI is up, but admin sign-in verification failed. Container kept for diagnosis; inspect docker logs $UI_CONTAINER."

  # Recreate without bootstrap credentials; the account remains in the persistent database.
  log "Administrator verified. Removing bootstrap credentials from the container configuration."
  docker rm -f "$UI_CONTAINER" >/dev/null
  create_ui_container "$(<"$API_KEY_FILE")"
  wait_ui_health || die "Open WebUI did not recover after removing bootstrap credentials."
  install -m 600 /dev/null "$UI_BOOTSTRAP_MARKER"
  log "Initial administrator account created and bootstrap credentials removed from container configuration."
}

start_ui() {
  local key
  key=$(<"$API_KEY_FILE")
  if docker container inspect "$UI_CONTAINER" >/dev/null 2>&1; then
    if [[ "$(docker inspect --format '{{.State.Running}}' "$UI_CONTAINER")" != true ]]; then docker start "$UI_CONTAINER" >/dev/null; fi
    log "Existing Open WebUI container is running."
    return
  fi
  [[ -s "$STATE_DIR/webui-secret" ]] || { umask 077; openssl rand -hex 32 > "$STATE_DIR/webui-secret"; }
  chmod 600 "$STATE_DIR/webui-secret"

  if [[ ! -e "$UI_BOOTSTRAP_MARKER" && -s "$UI_DATA/webui.db" ]]; then
    install -m 600 /dev/null "$UI_BOOTSTRAP_MARKER"
    log "Existing Open WebUI database detected; preserving its administrator account."
  fi

  if docker container inspect "$UI_CONTAINER" >/dev/null 2>&1; then
    if [[ "$(docker inspect --format '{{.State.Running}}' "$UI_CONTAINER")" != true ]]; then
      docker start "$UI_CONTAINER" >/dev/null
    fi
    if wait_ui_health; then
      log "Existing Open WebUI container is healthy; leaving it unchanged."
      return 0
    fi
    log "Existing Open WebUI container is not healthy; recreating it while preserving its data."
    docker logs --tail 50 "$UI_CONTAINER" >&2 || true
    docker rm -f "$UI_CONTAINER" >/dev/null
  fi

  ensure_ui_image
  if [[ ! -e "$UI_BOOTSTRAP_MARKER" ]]; then
    bootstrap_ui_admin
  else
    log "Starting Open WebUI from the locally cached image."
    create_ui_container "$key"
    wait_ui_health || { docker logs --tail 100 "$UI_CONTAINER" >&2 || true; die "Open WebUI did not become healthy."; }
  fi
}

# Stop every process belonging to the installed Strata runtime, including detached
# engine/vision workers whose original `strata launch` parent has exited.
# Identification uses /proc executable + comm, not a loose command-line substring.
stop_strata() {
  local -a targets=() remaining=()
  local pid exe comm base attempt
  declare -A seen=()

  need_cmd ps
  need_cmd readlink

  log "Scanning /proc for Strata launcher, engine, and vision processes."
  while read -r pid; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    [[ -r "/proc/$pid/comm" ]] || continue
    comm=$(<"/proc/$pid/comm")
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
    base=${exe##*/}

    # Strata's installed Python/launcher lives below this private install tree;
    # native inference workers identify themselves as strata / strata-vision.
    if [[ "$exe" == *"/.local/share/strata/"* || "$comm" == "strata" || "$comm" == "strata-vision" || "$base" == "strata" || "$base" == "strata-vision" ]]; then
      [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
      if [[ -z "${seen[$pid]+x}" ]]; then
        targets+=("$pid")
        seen["$pid"]=1
        log "Identified Strata process PID $pid ($comm; $exe)"
      fi
    fi
  done < <(ps -e -o pid=)

  # Include a process reported by the API listener socket, but only if its
  # executable identity independently confirms that it belongs to Strata.
  if command -v ss >/dev/null 2>&1; then
    while read -r pid; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      [[ -r "/proc/$pid/comm" ]] || continue
      comm=$(<"/proc/$pid/comm")
      exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
      base=${exe##*/}
      if [[ "$exe" == *"/.local/share/strata/"* || "$comm" == "strata" || "$comm" == "strata-vision" || "$base" == "strata" || "$base" == "strata-vision" ]]; then
        if [[ -z "${seen[$pid]+x}" ]]; then targets+=("$pid"); seen["$pid"]=1; fi
      else
        log "Port $STRATA_PORT has a non-Strata owner PID $pid ($comm); it will not be killed."
      fi
    done < <(ss -H -ltnp "sport = :$STRATA_PORT" 2>/dev/null | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u || true)
  fi

  if ((${#targets[@]} == 0)); then
    log "No Strata runtime processes found. Checking API port."
  else
    log "Sending SIGTERM to ${#targets[@]} identified Strata process(es)."
    for pid in "${targets[@]}"; do
      kill -TERM "$pid" 2>/dev/null || true
    done

    for attempt in $(seq 1 15); do
      remaining=()
      for pid in "${targets[@]}"; do
        if [[ -d "/proc/$pid" ]]; then remaining+=("$pid"); fi
      done
      ((${#remaining[@]} == 0)) && break
      sleep 1
    done

    if ((${#remaining[@]} > 0)); then
      log "Some Strata processes ignored SIGTERM; escalating to SIGKILL."
      for pid in "${remaining[@]}"; do
        # Re-check identity immediately before the forceful signal to avoid PID reuse.
        [[ -r "/proc/$pid/comm" ]] || continue
        comm=$(<"/proc/$pid/comm")
        exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
        base=${exe##*/}
        if [[ "$exe" == *"/.local/share/strata/"* || "$comm" == "strata" || "$comm" == "strata-vision" || "$base" == "strata" || "$base" == "strata-vision" ]]; then
          kill -KILL "$pid" 2>/dev/null || true
        fi
      done
    fi
  fi

  rm -f "$STRATA_PID"
  sleep 1

  # Final verification: any surviving Strata runtime is a hard failure.
  remaining=()
  while read -r pid; do
    [[ "$pid" =~ ^[0-9]+$ && -r "/proc/$pid/comm" ]] || continue
    comm=$(<"/proc/$pid/comm")
    exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null || true)
    base=${exe##*/}
    if [[ "$exe" == *"/.local/share/strata/"* || "$comm" == "strata" || "$comm" == "strata-vision" || "$base" == "strata" || "$base" == "strata-vision" ]]; then
      remaining+=("$pid:$comm")
    fi
  done < <(ps -e -o pid=)

  if ((${#remaining[@]} > 0)); then
    log "ERROR: Strata processes remain after TERM/KILL: ${remaining[*]}"
    log "If these belong to another user, rerun with sudo or inspect: sudo ps -fp ${remaining[*]%%:*}"
    return 1
  fi

  if command -v ss >/dev/null 2>&1 && ss -H -ltn "sport = :$STRATA_PORT" 2>/dev/null | grep -q .; then
    log "ERROR: Port $STRATA_PORT is still listening although no Strata runtime process was identified. Inspect: sudo ss -ltnp 'sport = :$STRATA_PORT'"
    return 1
  fi

  log "VERIFIED: no Strata launcher/engine/vision processes remain; API port $STRATA_PORT is free."
}
remove_ui_container() {
  if docker container inspect "$UI_CONTAINER" >/dev/null 2>&1; then
    log "Removing Open WebUI container; its persistent data directory is retained."
    docker rm -f "$UI_CONTAINER" >/dev/null
  else
    log "Open WebUI container is already absent."
  fi
}

reset_ui() {
  check_storage
  check_docker
  echo "THIS DELETES Open WebUI account(s), chats, settings, database and the cached Docker image."
  echo "The offline archive at $UI_LOCAL_IMAGE is retained."
  echo "It does NOT delete Strata models, API key, Milvus, or embeddings."
  read -r -p "Type DELETE-OPEN-WEBUI to continue: " confirmation
  [[ "$confirmation" == "DELETE-OPEN-WEBUI" ]] || die "Reset cancelled."
  remove_ui_container
  rm -rf -- "$UI_DATA"
  mkdir -p "$UI_DATA"
  chmod 777 "$UI_DATA"
  rm -f "$UI_BOOTSTRAP_MARKER" "$STATE_DIR/webui-secret"
  docker image rm "$UI_IMAGE" >/dev/null 2>&1 || log "Open WebUI image was not present or is still referenced."
  log "Open WebUI reset complete. The next start will ask for initial admin details."
}

status() {
  echo "Strata API:"
  if api_ready; then curl -fsS -H "Authorization: Bearer $(<"$API_KEY_FILE")" "$API_URL/models" | jq .; else echo "  not responding on $API_URL"; fi
  echo
  echo "Strata processes:"
  pgrep -af '[s]trata' || true
  echo
  echo "Open WebUI:"
  docker ps -a --filter "name=^/${UI_CONTAINER}$" --format '  {{.Names}} | {{.Status}} | {{.Ports}}'
  [[ ! -s "$STRATA_LOG_FILE" ]] || echo "Strata log: $(<"$STRATA_LOG_FILE")"
}

main() {
  local action="${1:-start}"
  case "$action" in
    stop)
      check_storage
      # Do not require Docker daemon or Strata CLI just to stop Strata.
      if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then remove_ui_container; else log "Docker daemon unavailable; cannot remove/stop Open WebUI container now."; fi
      stop_strata
      log "Stop action finished."
      ;;
    reset-ui) reset_ui ;;
    start|restart)
      prepare_start
      if [[ "$action" == restart ]]; then remove_ui_container; stop_strata; fi
      notify_user "J.A.R.V.I.S" "Starting Strata..."
      start_strata "${2:-}"
      notify_user "J.A.R.V.I.S" "Starting Open WebUI..."
      start_ui
      open_webui_browser
      echo
      echo "Local AI workstation"
      echo "  Model:  $MODEL_ID"
      echo "  Strata: $API_URL"
      echo "  Web UI: $UI_URL"
      [[ ! -s "$STRATA_LOG_FILE" ]] || echo "  Log:    $(<"$STRATA_LOG_FILE")"
      ;;
    status)
      check_storage
      need_cmd pgrep
      if command -v docker >/dev/null 2>&1 && docker info >/dev/null 2>&1; then status; else pgrep -af '[s]trata' || true; fi
      ;;
    logs)
      check_storage
      need_cmd tail
      local log_file=""
      [[ ! -s "$STRATA_LOG_FILE" ]] || log_file=$(<"$STRATA_LOG_FILE")
      if [[ -z "$log_file" || ! -f "$log_file" ]]; then log_file=$(find "$LOG_DIR" -maxdepth 1 -type f -name 'strata-*.log' -printf '%T@ %p\n' | sort -nr | head -n1 | cut -d' ' -f2-); fi
      [[ -n "$log_file" && -f "$log_file" ]] || die "No Strata log file found in $LOG_DIR"
      tail -n 100 -f "$log_file"
      ;;
    *) die "Usage: $0 {start [off|low|high|xhigh]|restart [off|low|high|xhigh]|stop|status|logs|reset-ui}" ;;
  esac
}

main "$@"
